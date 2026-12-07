import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os

public enum AntigravityCockpitRoute: Equatable, Sendable {
    case cockpit
    case diagnosticsDetails
}

public enum AntigravityTargetSettleFeedback: Equatable, Sendable {
    case none
    case justIgnited(pid: Int32)
    case justStopped
}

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

    // MARK: - Explicit Finite State Machines & Value States (Zero Loose Booleans)

    public var selectedTarget: AntigravityLaunchTarget = .app
    public var activeRoute: AntigravityCockpitRoute = .cockpit

    public private(set) var appLifecycle: AntigravityTargetLifecycleMachine = AntigravityTargetLifecycleMachine(target: .app)
    public private(set) var cliLifecycle: AntigravityTargetLifecycleMachine = AntigravityTargetLifecycleMachine(target: .cli)
    public private(set) var appSettleFeedback: AntigravityTargetSettleFeedback = .none
    public private(set) var cliSettleFeedback: AntigravityTargetSettleFeedback = .none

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
    public private(set) var homebrewAvailable: Bool

    public let proxyHub: ProxyHubViewModel
    public let paths: AppSupportPaths

    // MARK: - Dependencies & Test Seams

    private let conflictDetector: OriginalAppConflictDetector
    private let diagnosticsService: any NetworkDiagnosticsProbing
    private let systemBridge: SystemBridge
    private let agyTerminalOpener: (@MainActor (URL) async throws -> Void)?
    private let homebrewInstaller: @Sendable (ProxyConfig) async throws -> Void
    private let appStopper: ManagedAppStopper
    private let cliStopper: AgyCLISessionStopper
    private let appLauncher: (@MainActor (LaunchPlan, ProxyConfig) async throws -> Int32)?
    private let cliPIDReader: (@Sendable (URL) async throws -> Int32?)?
    private let cliProcessAliveChecker: (@Sendable (Int32) -> Bool)?
    private let appDiscoveryProvider: @Sendable () -> [DiscoveredApp]
    private let agyCLIDiscoveryProvider: @Sendable () -> DiscoveredAgyCLI?
    private let homebrewAvailabilityProvider: @Sendable () -> Bool
    private let managedSessionStore: ManagedLaunchSessionStore?
    private let managedProcessInspector: ManagedProcessInspector?
    private let appMonitorPollInterval: Duration
    private let hasOverrideDiscoveredApps: Bool
    private let hasOverrideDiscoveredAgyCLI: Bool
    private let hasOverrideHomebrewAvailable: Bool
    private let nowProvider: @Sendable () -> Date
    private let enableIO: Bool
    private let autoStartTasks: Bool
    private let l10nProvider: (@MainActor () -> L10n)?

    private struct TargetGateSubscription {
        let runID: UInt64
        let generation: UInt64
        let sourceApp: DiscoveredApp?
        let l10n: L10n
    }

    private struct PendingGateRequest {
        let generation: UInt64
        let sourceApp: DiscoveredApp?
        let l10n: L10n
    }

    private struct DiscoverySnapshot: Sendable {
        let apps: [DiscoveredApp]?
        let agyCLI: DiscoveredAgyCLI??
        let homebrewAvailable: Bool?
    }

    private enum ManagedTaskSlot: Hashable, Sendable {
        case diagnostics
        case discovery
        case launch(AntigravityLaunchTarget)
        case stop(AntigravityLaunchTarget)
        case settle(AntigravityLaunchTarget)
        case appMonitor
        case cliMonitor
        case agyFeedbackReset
        case homebrew
        case rescanReset
    }

    @ObservationIgnored private let managedTasksLock = OSAllocatedUnfairLock<[ManagedTaskSlot: Task<Void, Never>]>(initialState: [:])
    @ObservationIgnored private var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var discoveryTask: Task<Void, Never>?
    @ObservationIgnored private var targetLaunchTasks: [AntigravityLaunchTarget: Task<Void, Never>] = [:]
    @ObservationIgnored private var targetStopTasks: [AntigravityLaunchTarget: Task<Void, Never>] = [:]
    @ObservationIgnored private var targetSettleTasks: [AntigravityLaunchTarget: Task<Void, Never>] = [:]
    @ObservationIgnored private var appMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var cliMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var agyFeedbackResetTask: Task<Void, Never>?
    @ObservationIgnored private var homebrewTask: Task<Void, Never>?
    @ObservationIgnored private var rescanResetTask: Task<Void, Never>?

    @ObservationIgnored private var gateSubscriptions: [AntigravityLaunchTarget: TargetGateSubscription] = [:]
    @ObservationIgnored private var pendingGateRequests: [AntigravityLaunchTarget: PendingGateRequest] = [:]
    @ObservationIgnored private var activeDiagnosticsTarget: AntigravityLaunchTarget?
    @ObservationIgnored private var probeGeneration: UInt64 = 0
    @ObservationIgnored private var discoveryGeneration: UInt64 = 0
    @ObservationIgnored private var homebrewGeneration: UInt64 = 0
    @ObservationIgnored private var cliActivePIDFileURL: URL?
    @ObservationIgnored private var persistedSessionLedger: ManagedLaunchSessionLedger = ManagedLaunchSessionLedger()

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
        homebrewInstaller: (@Sendable (ProxyConfig) async throws -> Void)? = nil,
        appStopper: ManagedAppStopper = .live(),
        cliStopper: AgyCLISessionStopper = .live(),
        appLauncher: (@MainActor (LaunchPlan, ProxyConfig) async throws -> Int32)? = nil,
        cliPIDReader: (@Sendable (URL) async throws -> Int32?)? = nil,
        cliProcessAliveChecker: (@Sendable (Int32) -> Bool)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        appDiscoveryProvider: (@Sendable () -> [DiscoveredApp])? = nil,
        agyCLIDiscoveryProvider: (@Sendable () -> DiscoveredAgyCLI?)? = nil,
        homebrewAvailabilityProvider: (@Sendable () -> Bool)? = nil,
        managedSessionStore: ManagedLaunchSessionStore? = nil,
        managedProcessInspector: ManagedProcessInspector? = nil,
        appMonitorPollInterval: Duration = .milliseconds(1500)
    ) {
        self.proxyHub = proxyHub
        self.paths = paths
        self.conflictDetector = conflictDetector
        self.diagnosticsService = diagnosticsService
        self.systemBridge = SystemBridge()
        self.agyTerminalOpener = agyTerminalOpener
        self.homebrewInstaller = homebrewInstaller ?? { @Sendable config in
            try await AntigravityInstaller.installViaHomebrew(proxyConfig: config)
        }
        self.appStopper = appStopper
        self.cliStopper = cliStopper
        self.appLauncher = appLauncher
        self.cliPIDReader = cliPIDReader
        if let cliProcessAliveChecker {
            self.cliProcessAliveChecker = cliProcessAliveChecker
        } else if enableIO {
            self.cliProcessAliveChecker = { @Sendable pid in
                conflictDetector.isPIDRunning(pid)
            }
        } else {
            self.cliProcessAliveChecker = nil
        }
        self.appDiscoveryProvider = appDiscoveryProvider ?? { AppDiscovery.discoverAntigravityApps() }
        self.agyCLIDiscoveryProvider = agyCLIDiscoveryProvider ?? { AgyCLIDiscovery.discover() }
        self.homebrewAvailabilityProvider = homebrewAvailabilityProvider ?? { AntigravityInstaller.detectHomebrewPath() != nil }
        self.managedSessionStore = managedSessionStore ?? (enableIO ? ManagedLaunchSessionStore(paths: paths) : nil)
        self.managedProcessInspector = managedProcessInspector ?? (enableIO ? .live() : nil)
        self.appMonitorPollInterval = appMonitorPollInterval
        self.hasOverrideDiscoveredApps = overrideDiscoveredApps != nil
        self.hasOverrideDiscoveredAgyCLI = overrideDiscoveredAgyCLI != nil
        self.hasOverrideHomebrewAvailable = overrideHomebrewAvailable != nil
        self.nowProvider = nowProvider
        self.enableIO = enableIO
        self.autoStartTasks = autoStartTasks
        self.l10nProvider = l10nProvider

        // Defer disk / $PATH / Homebrew filesystem scans off @MainActor to `bootstrap()`
        // so cold-start initialization never blocks the main thread or duplicates discovery.
        self.discoveredApps = overrideDiscoveredApps ?? []
        if let overrideDiscoveredAgyCLI {
            self.discoveredAgyCLI = overrideDiscoveredAgyCLI
        } else {
            self.discoveredAgyCLI = nil
        }
        self.homebrewAvailable = overrideHomebrewAvailable ?? false

        if enableIO {
            logApp(.debug, "Initialized AntigravityViewModel (deferredBackgroundDiscovery=true, overrides=\(overrideDiscoveredApps != nil))")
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

    // MARK: - Target FSM Helpers

    public func lifecycle(for target: AntigravityLaunchTarget) -> AntigravityTargetLifecycleMachine {
        switch target {
        case .app: return appLifecycle
        case .cli: return cliLifecycle
        }
    }

    public func settleFeedback(for target: AntigravityLaunchTarget) -> AntigravityTargetSettleFeedback {
        switch target {
        case .app: return appSettleFeedback
        case .cli: return cliSettleFeedback
        }
    }

    public func errorMessage(for target: AntigravityLaunchTarget) -> String? {
        switch target {
        case .app: return lastLaunchErrorMessage ?? appLifecycle.failureMessage
        case .cli: return lastAgyCLIErrorMessage ?? cliLifecycle.failureMessage
        }
    }

    public func canStopTarget(_ target: AntigravityLaunchTarget) -> Bool {
        lifecycle(for: target).canStop(now: nowProvider())
    }

    public func isCoyoteGuardActive(for target: AntigravityLaunchTarget) -> Bool {
        lifecycle(for: target).coyoteGuardActive(now: nowProvider())
    }

    private func mutateLifecycle(
        for target: AntigravityLaunchTarget,
        event: AntigravityTargetLifecycleMachine.Event
    ) -> [AntigravityTargetLifecycleMachine.Effect] {
        let effects: [AntigravityTargetLifecycleMachine.Effect]
        switch target {
        case .app:
            effects = appLifecycle.transition(event)
            syncAppProcessStateProjection()
        case .cli:
            effects = cliLifecycle.transition(event)
        }
        return effects
    }

    private func setSettleFeedback(_ feedback: AntigravityTargetSettleFeedback, for target: AntigravityLaunchTarget) {
        switch target {
        case .app:
            appSettleFeedback = feedback
        case .cli:
            cliSettleFeedback = feedback
        }
    }

    private func setErrorMessage(_ message: String?, for target: AntigravityLaunchTarget) {
        switch target {
        case .app:
            lastLaunchErrorMessage = message
        case .cli:
            lastAgyCLIErrorMessage = message
        }
    }

    private func syncAppProcessStateProjection() {
        switch appLifecycle.state {
        case .launching:
            processState = .launching
        case .running(let pid, _):
            processState = .running(pid: pid)
        case .stopping(let pid):
            processState = .running(pid: pid)
        case .idle, .gating, .blocked, .failed:
            processState = .notRunning
        }
    }

    private func syncLegacyLaunchGateForApp(enteringDiagnostics runID: UInt64) {
        if launchGateMachine.state != .idle {
            _ = launchGateMachine.transition(event: .reset)
        }
        _ = launchGateMachine.transition(event: .startLaunch(requireDiagnostics: true))
        _ = launchGateMachine.transition(event: .conflictCleared(requireDiagnostics: true, diagnosticsRunID: runID))
    }

    private func resetLegacyLaunchGateIfNeeded() {
        if launchGateMachine.isBusy {
            _ = launchGateMachine.transition(event: .cancel)
        }
        if launchGateMachine.state != .idle {
            _ = launchGateMachine.transition(event: .reset)
        }
    }

    private func flashTargetSettle(
        _ feedback: AntigravityTargetSettleFeedback,
        for target: AntigravityLaunchTarget,
        durationMs: Int
    ) {
        targetSettleTasks[target]?.cancel()
        setSettleFeedback(feedback, for: target)
        let task = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(durationMs))
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.targetSettleTasks[target] = nil
            self.setManagedTask(nil, for: .settle(target))
            if self.settleFeedback(for: target) == feedback {
                self.setSettleFeedback(.none, for: target)
            }
        }
        targetSettleTasks[target] = task
        setManagedTask(task, for: .settle(target))
    }

    // MARK: - Bootstrap & App Lifecycle

    public func bootstrap() async {
        guard enableIO, autoStartTasks else { return }
        await restoreManagedSessionsIfAlive()
        await refreshInstalledAppsAsync(includeHomebrew: true)
    }

    /// Reattaches live Himalaya-managed Antigravity App / CLI sessions after Himalaya restarts or upgrades.
    /// Strictly fail-closed: validates `(pid, uid, startTimestamp, executablePath)` against live Darwin process
    /// metadata and clears stale/dead entries automatically.
    public func restoreManagedSessionsIfAlive() async {
        guard let inspector = managedProcessInspector else { return }
        let store = managedSessionStore
        let selectedAppSnapshot = selectedSourceApp

        let outcome = await Task.detached(priority: .userInitiated) { () -> (
            ledger: ManagedLaunchSessionLedger,
            ledgerDirty: Bool,
            reattachedApp: ManagedLaunchSessionRecord?,
            reattachedCLI: ManagedLaunchSessionRecord?,
            recoveredViaLegacyArgv: Bool
        ) in
            var ledger = store?.loadSync() ?? ManagedLaunchSessionLedger()
            var dirty = false
            var verifiedApp: ManagedLaunchSessionRecord?
            var verifiedCLI: ManagedLaunchSessionRecord?
            var usedLegacyFallback = false

            if let appRecord = ledger.app {
                if inspector.verifyPersistedRecord(appRecord) {
                    verifiedApp = appRecord
                } else {
                    ledger.app = nil
                    dirty = true
                }
            }

            if verifiedApp == nil,
               let legacyApp = inspector.discoverLegacyHimalayaApp(selectedSourceApp: selectedAppSnapshot)
            {
                verifiedApp = legacyApp
                ledger.app = legacyApp
                dirty = true
                usedLegacyFallback = true
            }

            if let cliRecord = ledger.cli {
                if inspector.verifyPersistedRecord(cliRecord) {
                    verifiedCLI = cliRecord
                } else {
                    ledger.cli = nil
                    dirty = true
                }
            }

            return (ledger, dirty, verifiedApp, verifiedCLI, usedLegacyFallback)
        }.value

        persistedSessionLedger = outcome.ledger
        if outcome.ledgerDirty {
            store?.saveAsync(outcome.ledger)
        }

        if let appRecord = outcome.reattachedApp, appLifecycle.isIdle {
            _ = mutateLifecycle(
                for: .app,
                event: .reattachManagedProcess(pid: appRecord.pid, ignitedAt: appRecord.ignitedAt)
            )
            startAppMonitor(for: appRecord.pid, expectedStartTimestamp: appRecord.startTimestamp)
            logApp(
                .info,
                "Reattached live Himalaya-managed Antigravity App (PID \(appRecord.pid), legacyFallback=\(outcome.recoveredViaLegacyArgv))"
            )
        }

        if let cliRecord = outcome.reattachedCLI, cliLifecycle.isIdle {
            if let pidFilePath = cliRecord.pidFilePath, !pidFilePath.isEmpty {
                cliActivePIDFileURL = URL(fileURLWithPath: pidFilePath)
            }
            _ = mutateLifecycle(
                for: .cli,
                event: .reattachManagedProcess(pid: cliRecord.pid, ignitedAt: cliRecord.ignitedAt)
            )
            startCLIMonitor(for: cliRecord.pid)
            logApp(.info, "Reattached live Himalaya-managed agy CLI (PID \(cliRecord.pid))")
        }
    }

    private func recordPersistedManagedSession(
        target: AntigravityLaunchTarget,
        pid: Int32,
        ignitedAt: Date,
        executablePath: String?,
        bundleIdentifier: String?,
        pidFilePath: String?
    ) {
        guard pid > 0, let store = managedSessionStore else { return }
        let identity = managedProcessInspector?.inspect(pid: pid)
        let startTimestamp = identity?.startTimestamp ?? ProcessStartTimestamp(
            tvSec: Int64(ignitedAt.timeIntervalSince1970),
            tvUsec: 0
        )
        let record = ManagedLaunchSessionRecord(
            target: target,
            pid: pid,
            startTimestamp: startTimestamp,
            ignitedAt: ignitedAt,
            executablePath: identity?.executablePath ?? executablePath,
            bundleIdentifier: bundleIdentifier,
            pidFilePath: pidFilePath
        )
        persistedSessionLedger.setRecord(record, for: target)
        store.saveAsync(persistedSessionLedger)
    }

    private func clearPersistedManagedSession(for target: AntigravityLaunchTarget) {
        guard persistedSessionLedger.record(for: target) != nil else { return }
        persistedSessionLedger.setRecord(nil, for: target)
        managedSessionStore?.saveAsync(persistedSessionLedger)
    }

    /// App termination hook (`HimalayaApp.swift`): cancels only pending Swift async tasks.
    /// Hard Host Safety Red Line (`AGENTS.md`): NEVER terminates any launched Antigravity App or CLI process.
    public func handleApplicationWillTerminate() {
        probeGeneration &+= 1
        discoveryGeneration &+= 1
        homebrewGeneration &+= 1
        activeDiagnosticsTarget = nil
        gateSubscriptions.removeAll()
        pendingGateRequests.removeAll()
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        discoveryTask?.cancel()
        discoveryTask = nil
        for (_, task) in targetLaunchTasks {
            task.cancel()
        }
        targetLaunchTasks.removeAll()
        for (_, task) in targetStopTasks {
            task.cancel()
        }
        targetStopTasks.removeAll()
        for (_, task) in targetSettleTasks {
            task.cancel()
        }
        targetSettleTasks.removeAll()
        appMonitorTask?.cancel()
        appMonitorTask = nil
        cliMonitorTask?.cancel()
        cliMonitorTask = nil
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

    // MARK: - Policy, Target Selection & Single-Source-of-Truth ProxyConfig Mutations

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

    public var effectiveAgyCLIPath: String? {
        if let resolved = try? AgyCLILauncher.resolveEffectiveExecutablePath(
            discoveredPath: discoveredAgyCLI?.path,
            config: proxyHub.config
        ) {
            return resolved
        }
        return discoveredAgyCLI?.path
    }

    /// Commits editable launch settings into the single-source-of-truth `ProxyConfig`
    /// (`FIFOPersistenceQueue` + `AtomicFileStore`) and immediately marks diagnostics `.stale`.
    public func applyAntigravityLaunchSettings(
        selectedSourceAppPath: String?,
        blockUDP: Bool,
        noProxy: String,
        launchOverrides: AntigravityLaunchOverrides,
        l10n: L10n? = nil
    ) {
        let activeL10n = resolveL10n(l10n)
        let trimmedAppPath = selectedSourceAppPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAppPath = (trimmedAppPath?.isEmpty == false) ? trimmedAppPath : nil
        let trimmedNoProxy = noProxy.trimmingCharacters(in: .whitespacesAndNewlines)

        var updated = proxyHub.config
        updated.selectedSourceAppPath = resolvedAppPath
        updated.blockUDP = blockUDP
        updated.noProxy = trimmedNoProxy.isEmpty ? ProxyConfig.defaultNoProxy : trimmedNoProxy
        updated.launchOverrides = launchOverrides

        guard updated != proxyHub.config else { return }
        proxyHub.config = updated
        proxyHub.noProxyText = updated.noProxy
        invalidateDiagnostics(reason: .launchPolicyChanged)
        logApp(.info, "Updated Antigravity launch settings (custom=\(updated.hasCustomAntigravityLaunchSettings))")
        HimalayaToastCenter.shared.show(
            activeL10n.agParamsSavedToast,
            tone: .success,
            deduplicationKey: "antigravity.params.saved"
        )
    }

    /// Resets Antigravity launch overrides and policy fields to defaults inside `ProxyConfig`
    /// while preserving global proxy endpoint settings, and immediately marks diagnostics `.stale`.
    public func resetAntigravityLaunchDefaults(l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        var updated = proxyHub.config
        updated.resetAntigravityLaunchDefaults()
        proxyHub.config = updated
        proxyHub.noProxyText = updated.noProxy
        invalidateDiagnostics(reason: .launchPolicyChanged)
        logApp(.info, "Reset Antigravity launch settings to defaults")
        HimalayaToastCenter.shared.show(
            activeL10n.agParamsResetToast,
            tone: .info,
            deduplicationKey: "antigravity.params.reset"
        )
    }

    // MARK: - Read-Only Projections

    public var architectureLabel: String {
        AntigravityInstaller.currentArchitecture
    }

    public var isRunningDiagnostics: Bool {
        diagnosticsMachine.isBusy
    }

    public var isLaunchingOrGateActive: Bool {
        appLifecycle.isGating || appLifecycle.isLaunching || launchGateMachine.isBusy || processState.isLaunching
    }

    public var isInstallingHomebrew: Bool {
        homebrewState == .installing
    }

    public var isBusy: Bool {
        isRunningDiagnostics || appLifecycle.isBusy || cliLifecycle.isBusy || isInstallingHomebrew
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
        if diagnosticsMachine.isBusy || appLifecycle.isBusy || cliLifecycle.isBusy || homebrewState == .installing {
            return .amber
        }
        if appLifecycle.isRunning || cliLifecycle.isRunning {
            return .green
        }
        if let blockReason = appLifecycle.blockReason, blockReason != .cancelled {
            return .red
        }
        if let blockReason = cliLifecycle.blockReason, blockReason != .cancelled {
            return .red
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
            return nil
        }
    }

    // MARK: - Proxy Config Invalidation Hook

    public func handleProxyConfigChanged() {
        invalidateDiagnostics(reason: .proxyConfigChanged)
    }

    private func invalidateDiagnostics(reason: DiagnosticInvalidationReason) {
        probeGeneration &+= 1
        activeDiagnosticsTarget = nil
        pendingGateRequests.removeAll()
        let effects = diagnosticsMachine.transition(.invalidate(reason))
        for effect in effects {
            if case .cancelExecution(let runID) = effect {
                cancelDiagnosticsTask(for: runID)
            }
        }

        // Invalidate gating/blocked targets cleanly WITHOUT disrupting running/stopping processes.
        for target in AntigravityLaunchTarget.allCases {
            if lifecycle(for: target).isGating || lifecycle(for: target).isBlocked {
                gateSubscriptions.removeValue(forKey: target)
                _ = mutateLifecycle(for: target, event: .invalidate)
                setErrorMessage(nil, for: target)
            }
        }

        switch launchGateMachine.state {
        case .checkingConflict, .runningDiagnostics:
            _ = launchGateMachine.transition(event: .cancel)
            _ = launchGateMachine.transition(event: .reset)
        case .blocked:
            _ = launchGateMachine.transition(event: .reset)
        case .idle, .readyToExec:
            break
        }
        detailsDisclosure = .collapsed
    }

    // MARK: - App Discovery & Installation

    public func rescanInstalledApps() {
        guard enableIO else {
            flashRescanConfirmed()
            return
        }
        startBackgroundDiscovery(
            includeHomebrew: true,
            logRescan: true,
            flashConfirmationOnComplete: true
        )
    }

    private func refreshInstalledAppsAsync(includeHomebrew: Bool) async {
        let task = startBackgroundDiscovery(
            includeHomebrew: includeHomebrew,
            logRescan: false,
            flashConfirmationOnComplete: false
        )
        await task.value
    }

    @discardableResult
    private func startBackgroundDiscovery(
        includeHomebrew: Bool,
        logRescan: Bool,
        flashConfirmationOnComplete: Bool
    ) -> Task<Void, Never> {
        discoveryTask?.cancel()
        discoveryGeneration &+= 1
        if discoveryGeneration == 0 {
            discoveryGeneration = 1
        }
        let expectedGeneration = discoveryGeneration

        let scanApps = !hasOverrideDiscoveredApps
        let scanCLI = !hasOverrideDiscoveredAgyCLI
        let scanHomebrew = includeHomebrew && !hasOverrideHomebrewAvailable
        let appProvider = appDiscoveryProvider
        let cliProvider = agyCLIDiscoveryProvider
        let brewProvider = homebrewAvailabilityProvider

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.discoveryGeneration == expectedGeneration {
                    self.discoveryTask = nil
                    self.setManagedTask(nil, for: .discovery)
                }
            }

            let detached = Task.detached(priority: .userInitiated) { () -> DiscoverySnapshot in
                let apps = scanApps ? appProvider() : nil
                let cli: DiscoveredAgyCLI?? = scanCLI ? .some(cliProvider()) : nil
                let brew = scanHomebrew ? brewProvider() : nil
                return DiscoverySnapshot(apps: apps, agyCLI: cli, homebrewAvailable: brew)
            }
            let snapshot = await withTaskCancellationHandler {
                await detached.value
            } onCancel: {
                detached.cancel()
            }

            guard !Task.isCancelled, self.discoveryGeneration == expectedGeneration else { return }

            if let found = snapshot.apps {
                self.discoveredApps = found
                if let saved = self.proxyHub.config.selectedSourceAppPath,
                   !found.contains(where: { $0.path == saved }) {
                    self.proxyHub.config.selectedSourceAppPath = found.first?.path
                }
            }
            if let cli = snapshot.agyCLI {
                self.discoveredAgyCLI = cli
            }
            if let brew = snapshot.homebrewAvailable {
                self.homebrewAvailable = brew
            }

            if logRescan {
                self.logApp(.info, "Rescanned installed Antigravity apps (count=\(self.discoveredApps.count), agyCLI=\(self.discoveredAgyCLI != nil))")
            } else {
                self.logApp(.debug, "Completed background Antigravity discovery (discoveredApps=\(self.discoveredApps.count), agyCLI=\(self.discoveredAgyCLI != nil), homebrew=\(self.homebrewAvailable))")
            }
            if flashConfirmationOnComplete {
                self.flashRescanConfirmed()
            }
        }
        discoveryTask = task
        setManagedTask(task, for: .discovery)
        return task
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
                if self.enableIO {
                    await self.refreshInstalledAppsAsync(includeHomebrew: true)
                }
                guard self.homebrewGeneration == expectedGeneration, !Task.isCancelled else { return }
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

    // MARK: - Dual-Target Primary Dispatch (Co-Existent App & CLI FSMs)

    public func primaryAction(for target: AntigravityLaunchTarget? = nil, l10n: L10n? = nil) {
        let resolved = target ?? selectedTarget
        switch lifecycle(for: resolved).state {
        case .gating, .launching:
            cancelTarget(resolved)
        case .running:
            requestStop(target: resolved, l10n: l10n)
        case .stopping:
            break
        case .idle, .blocked, .failed:
            requestLaunch(target: resolved, l10n: l10n)
        }
    }

    /// Starts a gated launch for `target` (`.app` or `.cli`).
    /// Both `App` and `CLI` MUST pass real pre-launch diagnostics before launching.
    /// Launching one target never interrupts or overwrites the other target's running state.
    public func requestLaunch(target: AntigravityLaunchTarget, l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        guard !isInstallingHomebrew else { return }
        guard !diagnosticsMachine.isCanceling else { return }

        if target == .app && selectedSourceApp == nil {
            setErrorMessage(activeL10n.agNotInstalledTitle, for: .app)
            return
        }

        setErrorMessage(nil, for: target)
        setSettleFeedback(.none, for: target)
        let effects = mutateLifecycle(for: target, event: .requestLaunch)
        for effect in effects {
            if case .beginDiagnosticsGate(let effectTarget, let generation) = effect {
                attachOrStartDiagnosticsGate(
                    for: effectTarget,
                    generation: generation,
                    l10n: activeL10n
                )
            }
        }
    }

    /// Cancels an in-flight `.gating` or `.launching` transition for `target` ONLY.
    /// If the other target is still subscribed to the shared diagnostics run, diagnostics continues for it.
    public func cancelTarget(_ target: AntigravityLaunchTarget) {
        let effects = mutateLifecycle(for: target, event: .cancel)
        for effect in effects {
            switch effect {
            case .cancelDiagnosticsGate(let effectTarget, _):
                gateSubscriptions.removeValue(forKey: effectTarget)
                pendingGateRequests.removeValue(forKey: effectTarget)
                if effectTarget == .app {
                    resetLegacyLaunchGateIfNeeded()
                }
                if gateSubscriptions.isEmpty && diagnosticsMachine.isRunning {
                    cancelNetworkDiagnostics()
                }
            case .cancelLaunch(let effectTarget, _):
                targetLaunchTasks[effectTarget]?.cancel()
                targetLaunchTasks[effectTarget] = nil
                setManagedTask(nil, for: .launch(effectTarget))
                if effectTarget == .app {
                    resetLegacyLaunchGateIfNeeded()
                } else {
                    agyCLIFeedback = .idle
                    if let pidFile = cliActivePIDFileURL {
                        AgyCLILauncher.removePIDFile(at: pidFile)
                        cliActivePIDFileURL = nil
                    }
                }
            case .none, .beginDiagnosticsGate, .launchTarget, .terminateManagedProcess:
                break
            }
        }
    }

    /// Explicitly stops Himalaya's tracked process for `target` upon user click.
    /// Enforces the 800ms post-ignition Coyote Time guard via `AntigravityTargetLifecycleMachine`.
    public func requestStop(target: AntigravityLaunchTarget, l10n: L10n? = nil) {
        let activeL10n = resolveL10n(l10n)
        let effects = mutateLifecycle(for: target, event: .requestStop(now: nowProvider()))
        for effect in effects {
            if case .terminateManagedProcess(let effectTarget, let pid) = effect {
                executeGracefulStop(target: effectTarget, pid: pid, l10n: activeL10n)
            }
        }
    }

    /// External notification hook (for process watchers & tests) when a tracked PID exits on its own.
    public func notifyProcessExited(target: AntigravityLaunchTarget, pid: Int32) {
        _ = mutateLifecycle(for: target, event: .processExited(pid: pid))
        if target == .app, appLifecycle.managedPID == nil {
            stopAppMonitor()
            clearPersistedManagedSession(for: .app)
        } else if target == .cli, cliLifecycle.managedPID == nil {
            stopCLIMonitor()
            clearPersistedManagedSession(for: .cli)
            if let pidFile = cliActivePIDFileURL {
                AgyCLILauncher.removePIDFile(at: pidFile)
                cliActivePIDFileURL = nil
            }
        }
    }

    // MARK: - Legacy Public Launch Entry Points (StatusBarController / GUISmoke / Tests)

    public func launchAntigravity(l10n: L10n? = nil) {
        requestLaunch(target: .app, l10n: l10n)
    }

    public func cancelLaunch() {
        cancelTarget(.app)
    }

    public func toggleLaunch(l10n: L10n? = nil) {
        if appLifecycle.isGating || appLifecycle.isLaunching || launchGateMachine.isBusy {
            cancelTarget(.app)
        } else if appLifecycle.isRunning {
            requestStop(target: .app, l10n: l10n)
        } else {
            requestLaunch(target: .app, l10n: l10n)
        }
    }

    public func agyCLILaunchPlan() throws -> AgyCLILaunchPlan {
        let resolvedPath = try AgyCLILauncher.resolveEffectiveExecutablePath(
            discoveredPath: discoveredAgyCLI?.path,
            config: proxyHub.config
        ) ?? "agy"
        return try AgyCLILauncher.buildLaunchPlan(
            executablePath: resolvedPath,
            config: proxyHub.config
        )
    }

    public func launchAgyCLIInTerminal(l10n: L10n? = nil) {
        requestLaunch(target: .cli, l10n: l10n)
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

    // MARK: - Shared Single-Flight Parallel Diagnostics (Explicit NetworkDiagnosticsMachine)

    public func runNetworkDiagnostics(l10n: L10n? = nil) {
        guard !launchGateMachine.isBusy, !appLifecycle.isGating, !cliLifecycle.isGating else { return }
        if case .blocked = launchGateMachine.state {
            _ = launchGateMachine.transition(event: .reset)
            lastLaunchErrorMessage = nil
        }
        _ = startDiagnostics(trigger: .manual, target: selectedTarget, l10n: l10n)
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
            let activeTargets = Set(gateSubscriptions.keys).union(pendingGateRequests.keys)
            if !activeTargets.isEmpty {
                for target in activeTargets {
                    cancelTarget(target)
                }
            } else {
                cancelNetworkDiagnostics()
            }
        } else if !diagnosticsMachine.isCanceling {
            runNetworkDiagnostics(l10n: l10n)
        }
    }

    /// Determines whether `target` can safely coalesce onto an in-flight diagnostics session for `activeTarget`.
    /// - Same target always coalesces.
    /// - `.app` NEVER coalesces onto `.cli` because `.cli` Probe 4 skips `--host-resolver-rules`,
    ///   `customAppArguments`, and `blockUDP` validation (preventing fail-open App launches).
    /// - `.cli` may coalesce onto `.app` ONLY when `.app` Probe 4 is a strict superset of `.cli`
    ///   Probe 4 (i.e., no `.app`-only policy failures like `blockUDP == false` or invalid App args,
    ///   and no `.cli`-only override violations that `.app` Probe 4 does not check).
    private static func canCoalesceTarget(
        _ target: AntigravityLaunchTarget,
        onto activeTarget: AntigravityLaunchTarget?,
        config: ProxyConfig
    ) -> Bool {
        guard let activeTarget else { return false }
        if target == activeTarget {
            return true
        }
        guard activeTarget == .app && target == .cli else {
            return false
        }
        guard config.routingMode == .direct || config.blockUDP else {
            return false
        }
        do {
            _ = try config.launchOverrides.validatedAppArguments()
            _ = try config.launchOverrides.normalizedCustomAgyPath()
            _ = try config.launchOverrides.validatedAgyArguments()
        } catch {
            return false
        }
        return true
    }

    private func attachOrStartDiagnosticsGate(
        for target: AntigravityLaunchTarget,
        generation: UInt64,
        l10n: L10n
    ) {
        let sourceApp = (target == .app) ? selectedSourceApp : nil
        if diagnosticsMachine.isRunning {
            if Self.canCoalesceTarget(target, onto: activeDiagnosticsTarget, config: proxyHub.config) {
                let activeRunID = diagnosticsMachine.activeRunID
                gateSubscriptions[target] = TargetGateSubscription(
                    runID: activeRunID,
                    generation: generation,
                    sourceApp: sourceApp,
                    l10n: l10n
                )
                if target == .app {
                    syncLegacyLaunchGateForApp(enteringDiagnostics: activeRunID)
                }
            } else {
                pendingGateRequests[target] = PendingGateRequest(
                    generation: generation,
                    sourceApp: sourceApp,
                    l10n: l10n
                )
                if target == .app {
                    if launchGateMachine.state != .idle {
                        _ = launchGateMachine.transition(event: .reset)
                    }
                    _ = launchGateMachine.transition(event: .startLaunch(requireDiagnostics: true))
                }
            }
            return
        }

        if diagnosticsMachine.isCanceling {
            pendingGateRequests[target] = PendingGateRequest(
                generation: generation,
                sourceApp: sourceApp,
                l10n: l10n
            )
            if target == .app {
                if launchGateMachine.state != .idle {
                    _ = launchGateMachine.transition(event: .reset)
                }
                _ = launchGateMachine.transition(event: .startLaunch(requireDiagnostics: true))
            }
            return
        }

        guard let runID = startDiagnostics(
            trigger: .preLaunchGate,
            target: target,
            targetApp: sourceApp,
            l10n: l10n
        ) else {
            _ = mutateLifecycle(for: target, event: .cancel)
            return
        }

        gateSubscriptions[target] = TargetGateSubscription(
            runID: runID,
            generation: generation,
            sourceApp: sourceApp,
            l10n: l10n
        )
        if target == .app {
            syncLegacyLaunchGateForApp(enteringDiagnostics: runID)
        }
    }

    private func drainPendingGateRequestsIfPossible() {
        guard !diagnosticsMachine.isBusy, !pendingGateRequests.isEmpty else { return }
        for candidateTarget in AntigravityLaunchTarget.allCases {
            guard let pending = pendingGateRequests.removeValue(forKey: candidateTarget) else { continue }
            guard lifecycle(for: candidateTarget).isGating,
                  lifecycle(for: candidateTarget).activeGeneration == pending.generation
            else {
                continue
            }
            attachOrStartDiagnosticsGate(
                for: candidateTarget,
                generation: pending.generation,
                l10n: pending.l10n
            )
            if diagnosticsMachine.isBusy {
                return
            }
        }
    }

    @discardableResult
    private func startDiagnostics(
        trigger: DiagnosticRunTrigger,
        target: AntigravityLaunchTarget,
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

        probeGeneration &+= 1
        let expectedProbeGen = probeGeneration
        activeDiagnosticsTarget = target
        detailsDisclosure = .collapsed

        let selectedApp = targetApp ?? selectedSourceApp
        let context = NetworkDiagnosticsContext(
            config: proxyHub.config,
            target: target,
            sourceAppURL: selectedApp?.url,
            sourceBundleIdentifier: selectedApp?.bundleIdentifier,
            managedPID: appLifecycle.managedPID,
            requireAppBundlePresence: enableIO,
            discoveredAgyCLIPath: discoveredAgyCLI?.path,
            cliManagedPID: cliLifecycle.managedPID
        )
        let service = diagnosticsService

        diagnosticsTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.probeGeneration == expectedProbeGen {
                    self.diagnosticsTask = nil
                    self.setManagedTask(nil, for: .diagnostics)
                    if !self.diagnosticsMachine.isBusy {
                        self.activeDiagnosticsTarget = nil
                    }
                }
            }
            do {
                let output = try await service.runDiagnostics(
                    context: context,
                    onProbeStarted: { @Sendable probe in
                        await MainActor.run { [weak self] in
                            guard let self, self.probeGeneration == expectedProbeGen else { return }
                            _ = self.diagnosticsMachine.transition(.probeStarted(runID: runID, probe: probe))
                        }
                    },
                    onProbeCompleted: { @Sendable result in
                        await MainActor.run { [weak self] in
                            guard let self, self.probeGeneration == expectedProbeGen else { return }
                            _ = self.diagnosticsMachine.transition(.probeCompleted(runID: runID, result: result))
                        }
                    }
                )

                guard self.probeGeneration == expectedProbeGen else { return }
                if Task.isCancelled {
                    self.settleCancelledDiagnostics(runID: runID)
                    return
                }

                let finishEffects = self.diagnosticsMachine.transition(
                    .finishRun(
                        runID: runID,
                        endpointSummary: output.endpointSummary,
                        elapsedMs: output.elapsedMs
                    )
                )

                // Fail-closed protocol guard if fewer than 5 probes completed
                if self.diagnosticsMachine.isRunning && self.diagnosticsMachine.activeRunID == runID {
                    let completedCount = self.diagnosticsMachine.state.completedProbeCount
                    let violationMessage =
                        "Diagnostics service protocol violation: run #\(runID) completed only \(completedCount)/\(NetworkDiagnosticsMachine.probeCount) probes before finishing"
                    self.logApp(.error, category: .diagnostics, violationMessage)
                    Self.logger.error("\(violationMessage, privacy: .public)")

                    self.blockSubscribers(for: runID, reason: .internetFailed, l10n: activeL10n)
                    _ = self.diagnosticsMachine.transition(.requestCancel)
                    self.settleCancelledDiagnostics(runID: runID)
                    return
                }

                self.handleDiagnosticsEffects(finishEffects, l10n: activeL10n)
            } catch is CancellationError {
                guard self.probeGeneration == expectedProbeGen else { return }
                self.settleCancelledDiagnostics(runID: runID)
            } catch {
                guard self.probeGeneration == expectedProbeGen else { return }
                self.logApp(.error, category: .diagnostics, "Unexpected diagnostics execution error: \(error.localizedDescription)")
                if self.diagnosticsMachine.isRunning && self.diagnosticsMachine.activeRunID == runID {
                    _ = self.diagnosticsMachine.transition(.requestCancel)
                }
                self.blockSubscribers(for: runID, reason: .internetFailed, l10n: activeL10n)
                self.settleCancelledDiagnostics(runID: runID)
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
                activeDiagnosticsTarget = nil
                logApp(.info, category: .diagnostics, "Diagnostics session #\(cancelledRunID) cancelled")
                clearSubscriptions(forCancelledRunID: cancelledRunID)
            }
        }
        drainPendingGateRequestsIfPossible()
    }

    private func clearSubscriptions(forCancelledRunID runID: UInt64) {
        for (target, sub) in gateSubscriptions where sub.runID == runID {
            gateSubscriptions.removeValue(forKey: target)
            if lifecycle(for: target).isGating && lifecycle(for: target).activeGeneration == sub.generation {
                _ = mutateLifecycle(for: target, event: .cancel)
            }
            if target == .app {
                resetLegacyLaunchGateIfNeeded()
            }
        }
    }

    private func blockSubscribers(for runID: UInt64, reason: LaunchBlockReason, l10n: L10n) {
        let matching = gateSubscriptions.filter { $0.value.runID == runID }
        for (target, sub) in matching {
            gateSubscriptions.removeValue(forKey: target)
            _ = mutateLifecycle(for: target, event: .gateBlocked(generation: sub.generation, reason: reason))
            let reasonMessage = sub.l10n.gateBlockedReason(
                reason,
                host: proxyHub.config.formattedHostForURL,
                port: proxyHub.config.effectiveSocksPort
            )
            setErrorMessage(reasonMessage, for: target)
            if target == .app {
                _ = launchGateMachine.transition(event: .diagnosticsBlocked(runID: runID, reason: reason))
            }
        }
        if matching.isEmpty && lastLaunchErrorMessage == nil {
            lastLaunchErrorMessage = l10n.gateBlockedReason(
                reason,
                host: proxyHub.config.formattedHostForURL,
                port: proxyHub.config.effectiveSocksPort
            )
        }
    }

    private func handleDiagnosticsEffects(_ effects: [NetworkDiagnosticsMachine.Effect], l10n: L10n) {
        for effect in effects {
            switch effect {
            case .notifyVerdict(let runID, let result):
                activeDiagnosticsTarget = nil
                lastDiagnosticsCompletedAt = nowProvider()
                handleCompletedDiagnosticsVerdict(runID: runID, result: result, l10n: l10n)
            case .notifyCancelled(let runID):
                activeDiagnosticsTarget = nil
                clearSubscriptions(forCancelledRunID: runID)
            case .none, .beginExecution, .cancelExecution:
                break
            }
        }
        drainPendingGateRequestsIfPossible()
    }

    private func handleCompletedDiagnosticsVerdict(
        runID: UInt64,
        result: DiagnosticSessionResult,
        l10n: L10n
    ) {
        let subscribers = gateSubscriptions.filter { $0.value.runID == runID }
        guard !subscribers.isEmpty else { return }

        for target in AntigravityLaunchTarget.allCases {
            guard let sub = subscribers[target] else { continue }
            gateSubscriptions.removeValue(forKey: target)

            let targetVerdict = result.verdict(for: target)
            switch targetVerdict {
            case .ready:
                let effects = mutateLifecycle(for: target, event: .gatePassed(generation: sub.generation))
                if target == .app {
                    _ = launchGateMachine.transition(event: .diagnosticsPassed(runID: runID))
                }
                for effect in effects {
                    if case .launchTarget(let launchTarget, let gen) = effect {
                        executeTargetLaunch(
                            target: launchTarget,
                            generation: gen,
                            sourceApp: sub.sourceApp,
                            restrictedWarning: false,
                            l10n: sub.l10n
                        )
                    }
                }

            case .restricted:
                let effects = mutateLifecycle(for: target, event: .gatePassed(generation: sub.generation))
                if target == .app {
                    _ = launchGateMachine.transition(event: .diagnosticsPassed(runID: runID))
                }
                for effect in effects {
                    if case .launchTarget(let launchTarget, let gen) = effect {
                        executeTargetLaunch(
                            target: launchTarget,
                            generation: gen,
                            sourceApp: sub.sourceApp,
                            restrictedWarning: true,
                            l10n: sub.l10n
                        )
                    }
                }

            case .blocked(let reason):
                _ = mutateLifecycle(for: target, event: .gateBlocked(generation: sub.generation, reason: reason))
                let message = sub.l10n.gateBlockedReason(
                    reason,
                    host: proxyHub.config.formattedHostForURL,
                    port: proxyHub.config.effectiveSocksPort
                )
                setErrorMessage(message, for: target)
                if target == .app {
                    _ = launchGateMachine.transition(event: .diagnosticsBlocked(runID: runID, reason: reason))
                }
            }
        }
    }

    // MARK: - Target Execution (App & CLI)

    private func executeTargetLaunch(
        target: AntigravityLaunchTarget,
        generation: UInt64,
        sourceApp: DiscoveredApp?,
        restrictedWarning: Bool,
        l10n: L10n
    ) {
        switch target {
        case .app:
            executeAppLaunch(
                generation: generation,
                sourceApp: sourceApp ?? selectedSourceApp,
                restrictedWarning: restrictedWarning,
                l10n: l10n
            )
        case .cli:
            executeCLILaunch(
                generation: generation,
                restrictedWarning: restrictedWarning,
                l10n: l10n
            )
        }
    }

    private func executeAppLaunch(
        generation: UInt64,
        sourceApp: DiscoveredApp?,
        restrictedWarning: Bool,
        l10n: L10n
    ) {
        guard let sourceApp else {
            let msg = l10n.agNotInstalledTitle
            _ = mutateLifecycle(for: .app, event: .launchFailed(generation: generation, message: msg))
            resetLegacyLaunchGateIfNeeded()
            setErrorMessage(msg, for: .app)
            return
        }

        let configSnapshot = proxyHub.config
        let plan: LaunchPlan
        do {
            if appLauncher != nil {
                let params = try DirectOriginalEngine.buildLaunchParameters(config: configSnapshot)
                let execURL = Bundle(url: sourceApp.url)?.executableURL
                    ?? sourceApp.url.appendingPathComponent("Contents/MacOS/Antigravity")
                plan = LaunchPlan(
                    executableURL: execURL.standardizedFileURL,
                    arguments: params.arguments,
                    environment: params.environment
                )
            } else {
                let engine = DirectOriginalEngine()
                plan = try engine.prepareLaunchPlan(sourceAppURL: sourceApp.url, config: configSnapshot)
            }
        } catch {
            let message = error.localizedDescription
            _ = mutateLifecycle(for: .app, event: .launchFailed(generation: generation, message: message))
            resetLegacyLaunchGateIfNeeded()
            setErrorMessage(message, for: .app)
            logApp(.error, "Failed preparing direct App launch plan: \(message)")
            return
        }

        if let customLauncher = appLauncher {
            targetLaunchTasks[.app]?.cancel()
            let task = Task { [weak self] in
                guard let self else { return }
                defer {
                    if self.appLifecycle.activeGeneration == generation || !self.appLifecycle.isLaunching {
                        self.targetLaunchTasks[.app] = nil
                        self.setManagedTask(nil, for: .launch(.app))
                    }
                }
                do {
                    let pid = try await customLauncher(plan, configSnapshot)
                    guard !Task.isCancelled, self.appLifecycle.activeGeneration == generation else { return }
                    let ignitedAt = self.nowProvider()
                    _ = self.mutateLifecycle(
                        for: .app,
                        event: .launchSucceeded(generation: generation, pid: pid, ignitedAt: ignitedAt)
                    )
                    self.recordPersistedManagedSession(
                        target: .app,
                        pid: pid,
                        ignitedAt: ignitedAt,
                        executablePath: plan.executableURL.path,
                        bundleIdentifier: sourceApp.bundleIdentifier,
                        pidFilePath: nil
                    )
                    self.resetLegacyLaunchGateIfNeeded()
                    self.setErrorMessage(nil, for: .app)
                    self.flashTargetSettle(.justIgnited(pid: pid), for: .app, durationMs: 680)
                    HimalayaHaptics.success()
                    self.showLaunchToast(target: .app, restrictedWarning: restrictedWarning, l10n: l10n)
                } catch is CancellationError {
                    guard self.appLifecycle.activeGeneration == generation else { return }
                    _ = self.mutateLifecycle(for: .app, event: .cancel)
                    self.resetLegacyLaunchGateIfNeeded()
                } catch {
                    guard self.appLifecycle.activeGeneration == generation else { return }
                    let msg = error.localizedDescription
                    _ = self.mutateLifecycle(for: .app, event: .launchFailed(generation: generation, message: msg))
                    self.resetLegacyLaunchGateIfNeeded()
                    self.setErrorMessage(msg, for: .app)
                }
            }
            targetLaunchTasks[.app] = task
            setManagedTask(task, for: .launch(.app))
            return
        }

        guard enableIO else {
            _ = mutateLifecycle(for: .app, event: .reset)
            resetLegacyLaunchGateIfNeeded()
            return
        }

        let process = Process()
        process.executableURL = plan.executableURL
        process.arguments = plan.arguments
        process.environment = DirectOriginalEngine.applyEnvironment(
            plan.environment,
            for: configSnapshot,
            to: ProcessInfo.processInfo.environment
        )

        process.terminationHandler = { [weak self] terminated in
            let exitedPID = terminated.processIdentifier
            let exitCode = terminated.terminationStatus
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.notifyProcessExited(target: .app, pid: exitedPID)
                self.logApp(.info, "Direct-launched Antigravity process exited (PID \(exitedPID), status \(exitCode))")
            }
        }

        do {
            try process.run()
            let pid = process.processIdentifier
            let ignitedAt = nowProvider()
            _ = mutateLifecycle(
                for: .app,
                event: .launchSucceeded(generation: generation, pid: pid, ignitedAt: ignitedAt)
            )
            recordPersistedManagedSession(
                target: .app,
                pid: pid,
                ignitedAt: ignitedAt,
                executablePath: plan.executableURL.path,
                bundleIdentifier: sourceApp.bundleIdentifier,
                pidFilePath: nil
            )
            resetLegacyLaunchGateIfNeeded()
            setErrorMessage(nil, for: .app)
            flashTargetSettle(.justIgnited(pid: pid), for: .app, durationMs: 680)
            HimalayaHaptics.success()

            logApp(
                .info,
                "Launched original Antigravity directly (PID \(pid), endpoint=\(proxyHub.endpointDisplayString()), restricted=\(restrictedWarning))"
            )
            showLaunchToast(target: .app, restrictedWarning: restrictedWarning, l10n: l10n)
        } catch {
            let message = error.localizedDescription
            _ = mutateLifecycle(for: .app, event: .launchFailed(generation: generation, message: message))
            resetLegacyLaunchGateIfNeeded()
            setErrorMessage(message, for: .app)
            logApp(.error, "Failed spawning original Antigravity binary: \(message)")
        }
    }

    private func executeCLILaunch(
        generation: UInt64,
        restrictedWarning: Bool,
        l10n: L10n
    ) {
        let configSnapshot = proxyHub.config
        let resolvedPath: String
        do {
            guard let effective = try AgyCLILauncher.resolveEffectiveExecutablePath(
                discoveredPath: discoveredAgyCLI?.path,
                config: configSnapshot
            ) else {
                let message = l10n.agAgyNotDetected
                _ = mutateLifecycle(for: .cli, event: .launchFailed(generation: generation, message: message))
                setErrorMessage(message, for: .cli)
                return
            }
            resolvedPath = effective
        } catch {
            let message = error.localizedDescription
            _ = mutateLifecycle(for: .cli, event: .launchFailed(generation: generation, message: message))
            setErrorMessage(message, for: .cli)
            return
        }

        guard enableIO || agyTerminalOpener != nil || cliPIDReader != nil else {
            _ = mutateLifecycle(for: .cli, event: .reset)
            return
        }

        let pidFileURL: URL
        let plan: AgyCLILaunchPlan
        do {
            pidFileURL = try AgyCLILauncher.makeEphemeralPIDFileURL()
            plan = try AgyCLILauncher.buildLaunchPlan(
                executablePath: resolvedPath,
                config: configSnapshot,
                pidFileURL: pidFileURL
            )
        } catch {
            let message = error.localizedDescription
            _ = mutateLifecycle(for: .cli, event: .launchFailed(generation: generation, message: message))
            setErrorMessage(message, for: .cli)
            logApp(.error, "Failed preparing agy CLI launch plan: \(message)")
            return
        }

        if let stalePIDFile = cliActivePIDFileURL {
            AgyCLILauncher.removePIDFile(at: stalePIDFile)
        }
        cliActivePIDFileURL = pidFileURL
        agyCLIFeedback = .launching

        let opener = agyTerminalOpener
        let pidReader = cliPIDReader

        targetLaunchTasks[.cli]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.cliLifecycle.activeGeneration == generation || !self.cliLifecycle.isLaunching {
                    self.targetLaunchTasks[.cli] = nil
                    self.setManagedTask(nil, for: .launch(.cli))
                }
            }
            do {
                if opener != nil || self.enableIO {
                    _ = try await AgyCLILauncher.openInTerminal(
                        plan: plan,
                        terminalOpener: opener
                    )
                }

                guard !Task.isCancelled, self.cliLifecycle.activeGeneration == generation else {
                    AgyCLILauncher.removePIDFile(at: pidFileURL)
                    return
                }

                let trackedPID: Int32?
                if let pidReader {
                    trackedPID = try await pidReader(pidFileURL)
                } else {
                    trackedPID = try await AgyCLILauncher.waitForTrackedPID(
                        at: pidFileURL,
                        timeout: .seconds(6),
                        pollInterval: .milliseconds(50)
                    )
                }

                guard !Task.isCancelled, self.cliLifecycle.activeGeneration == generation else {
                    AgyCLILauncher.removePIDFile(at: pidFileURL)
                    return
                }

                guard let pid = trackedPID, pid > 0 else {
                    AgyCLILauncher.removePIDFile(at: pidFileURL)
                    if self.cliActivePIDFileURL == pidFileURL {
                        self.cliActivePIDFileURL = nil
                    }
                    self.agyCLIFeedback = .idle
                    _ = self.mutateLifecycle(for: .cli, event: .launchTimedOut(generation: generation))
                    self.setErrorMessage(self.cliLifecycle.failureMessage, for: .cli)
                    self.logApp(.warning, "Timed out waiting for agy CLI session PID")
                    return
                }

                let ignitedAt = self.nowProvider()
                _ = self.mutateLifecycle(
                    for: .cli,
                    event: .launchSucceeded(generation: generation, pid: pid, ignitedAt: ignitedAt)
                )
                self.recordPersistedManagedSession(
                    target: .cli,
                    pid: pid,
                    ignitedAt: ignitedAt,
                    executablePath: resolvedPath,
                    bundleIdentifier: nil,
                    pidFilePath: pidFileURL.path
                )
                self.setErrorMessage(nil, for: .cli)
                self.flashAgyCLIFeedback(.launched)
                self.flashTargetSettle(.justIgnited(pid: pid), for: .cli, durationMs: 680)
                HimalayaHaptics.success()
                self.startCLIMonitor(for: pid)
                self.logApp(.info, "Launched agy CLI in terminal (PID \(pid), route=\(plan.routeSummary))")
                self.showLaunchToast(target: .cli, restrictedWarning: restrictedWarning, l10n: l10n)
            } catch is CancellationError {
                AgyCLILauncher.removePIDFile(at: pidFileURL)
                if self.cliActivePIDFileURL == pidFileURL {
                    self.cliActivePIDFileURL = nil
                }
                guard self.cliLifecycle.activeGeneration == generation else { return }
                self.agyCLIFeedback = .idle
                _ = self.mutateLifecycle(for: .cli, event: .cancel)
            } catch {
                AgyCLILauncher.removePIDFile(at: pidFileURL)
                if self.cliActivePIDFileURL == pidFileURL {
                    self.cliActivePIDFileURL = nil
                }
                guard self.cliLifecycle.activeGeneration == generation else { return }
                self.agyCLIFeedback = .idle
                let message = error.localizedDescription
                _ = self.mutateLifecycle(for: .cli, event: .launchFailed(generation: generation, message: message))
                self.setErrorMessage(message, for: .cli)
                self.logApp(.error, "Failed launching agy CLI: \(message)")
            }
        }
        targetLaunchTasks[.cli] = task
        setManagedTask(task, for: .launch(.cli))
    }

    private func startAppMonitor(for pid: Int32, expectedStartTimestamp: ProcessStartTimestamp?) {
        stopAppMonitor()
        guard let inspector = managedProcessInspector else { return }
        let pollInterval = appMonitorPollInterval
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: pollInterval)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard self.appLifecycle.managedPID == pid else { return }
                let running = await Task.detached(priority: .utility) {
                    inspector.isSameProcessAlive(pid: pid, expectedStartTimestamp: expectedStartTimestamp)
                }.value
                guard !Task.isCancelled else { return }
                if !running {
                    self.notifyProcessExited(target: .app, pid: pid)
                    return
                }
            }
        }
        appMonitorTask = task
        setManagedTask(task, for: .appMonitor)
    }

    private func stopAppMonitor() {
        appMonitorTask?.cancel()
        appMonitorTask = nil
        setManagedTask(nil, for: .appMonitor)
    }

    private func startCLIMonitor(for pid: Int32) {
        stopCLIMonitor()
        guard let isAlive = cliProcessAliveChecker else { return }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(1500))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard self.cliLifecycle.managedPID == pid else { return }
                let running = await Task.detached(priority: .utility) {
                    isAlive(pid)
                }.value
                guard !Task.isCancelled else { return }
                if !running {
                    self.notifyProcessExited(target: .cli, pid: pid)
                    return
                }
            }
        }
        cliMonitorTask = task
        setManagedTask(task, for: .cliMonitor)
    }

    private func stopCLIMonitor() {
        cliMonitorTask?.cancel()
        cliMonitorTask = nil
        setManagedTask(nil, for: .cliMonitor)
    }

    private func executeGracefulStop(
        target: AntigravityLaunchTarget,
        pid: Int32,
        l10n: L10n
    ) {
        if target == .app {
            stopAppMonitor()
        } else if target == .cli {
            stopCLIMonitor()
        }

        let appStop = appStopper
        let cliStop = cliStopper
        let pidFileURL = (target == .cli) ? cliActivePIDFileURL : nil

        targetStopTasks[target]?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.lifecycle(for: target).managedPID == pid || !self.lifecycle(for: target).isStopping {
                    self.targetStopTasks[target] = nil
                    self.setManagedTask(nil, for: .stop(target))
                }
            }
            do {
                let outcome: GracefulStopOutcome
                switch target {
                case .app:
                    outcome = try await DirectOriginalEngine.stopManagedAppGracefully(
                        managedPID: pid,
                        stopper: appStop
                    )
                case .cli:
                    outcome = try await cliStop.stopSession(
                        pid: pid,
                        pidFileURL: pidFileURL
                    )
                }

                guard !Task.isCancelled, self.lifecycle(for: target).managedPID == pid else { return }

                switch outcome {
                case .terminated, .alreadyExited:
                    if target == .cli {
                        self.cliActivePIDFileURL = nil
                    }
                    self.clearPersistedManagedSession(for: target)
                    _ = self.mutateLifecycle(for: target, event: .stopCompleted(pid: pid))
                    self.setErrorMessage(nil, for: target)
                    self.flashTargetSettle(.justStopped, for: target, durationMs: 900)
                    HimalayaHaptics.tap()
                    self.logApp(.info, "Gracefully stopped managed \(target.rawValue) process (PID \(pid))")
                    HimalayaToastCenter.shared.show(
                        l10n.agStoppedToast(target),
                        tone: .info,
                        deduplicationKey: "antigravity.stop.\(target.rawValue)"
                    )

                case .timedOutStillRunning:
                    _ = self.mutateLifecycle(for: target, event: .stopTimedOut(pid: pid))
                    self.setErrorMessage(self.lifecycle(for: target).failureMessage, for: target)
                    self.logApp(.warning, "Graceful stop timed out for \(target.rawValue) (PID \(pid))")

                case .requestRejected, .invalidPID:
                    let msg = "Unable to stop \(target.rawValue) (PID \(pid))"
                    _ = self.mutateLifecycle(for: target, event: .stopFailed(pid: pid, message: msg))
                    self.setErrorMessage(msg, for: target)
                    self.logApp(.warning, msg)
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.lifecycle(for: target).managedPID == pid else { return }
                let msg = error.localizedDescription
                _ = self.mutateLifecycle(for: target, event: .stopFailed(pid: pid, message: msg))
                self.setErrorMessage(msg, for: target)
                self.logApp(.error, "Failed stopping \(target.rawValue) (PID \(pid)): \(msg)")
            }
        }
        targetStopTasks[target] = task
        setManagedTask(task, for: .stop(target))
    }

    private func showLaunchToast(target: AntigravityLaunchTarget, restrictedWarning: Bool, l10n: L10n) {
        switch target {
        case .app:
            if restrictedWarning {
                HimalayaToastCenter.shared.show(
                    l10n.agLaunchedRestrictedToast,
                    tone: .warning,
                    deduplicationKey: "antigravity.launch.app"
                )
            } else {
                HimalayaToastCenter.shared.show(
                    l10n.agLaunchedToast,
                    tone: .success,
                    deduplicationKey: "antigravity.launch.app"
                )
            }
        case .cli:
            if restrictedWarning {
                HimalayaToastCenter.shared.show(
                    l10n.agCLILaunchedRestrictedToast(),
                    tone: .warning,
                    deduplicationKey: "antigravity.launch.cli"
                )
            } else {
                HimalayaToastCenter.shared.show(
                    l10n.agAgyTerminalLaunchedToast,
                    tone: .success,
                    deduplicationKey: "antigravity.launch.cli"
                )
            }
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

    public nonisolated static func formatUptime(since ignitedAt: Date, now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(ignitedAt)))
        let minutes = elapsed / 60
        let seconds = elapsed % 60
        let minText = minutes < 10 ? "0\(minutes)" : "\(minutes)"
        let secText = seconds < 10 ? "0\(seconds)" : "\(seconds)"
        return "\(minText):\(secText)"
    }
}
