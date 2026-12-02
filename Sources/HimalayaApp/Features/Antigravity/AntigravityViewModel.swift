import AppKit
import Darwin
import Foundation
import HimalayaCore
import HimalayaInfra
import os

public enum AntigravityConfirmationKey: Hashable, Sendable {
    case rescan
    case rebuildCopy
    case cleanBuildCopy
    case uninstall
}

public enum AntigravityFeedback: Equatable, Sendable {
    case confirmed(AntigravityConfirmationKey)
    case failed(String)
}

public enum RuntimeCopyStatus: Equatable, Sendable {
    case notBuilt
    case ready
    case needsUpdate
}

public enum OperationKind: Equatable, Sendable {
    case buildCopy
    case cleanBuildCopy
    case uninstall
    case forceUninstall
    case launch
}

public enum OperationStepStatus: Equatable, Sendable {
    case pending
    case running
    case succeeded
    case skipped
    case failed
}

public struct OperationStepItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let status: OperationStepStatus
    public let detail: String?
    public let durationMs: Int?

    public init(
        id: String,
        title: String,
        status: OperationStepStatus,
        detail: String? = nil,
        durationMs: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
        self.durationMs = durationMs
    }
}

public struct AntigravityOperationRun: Equatable, Sendable {
    public let kind: OperationKind
    public let steps: [OperationStepItem]
    public let isFinished: Bool
    public let succeeded: Bool
    public let totalDurationMs: Int?
    public let failureSummary: String?
    public let canEscalateToForceUninstall: Bool

    public init(
        kind: OperationKind,
        steps: [OperationStepItem],
        isFinished: Bool = false,
        succeeded: Bool = false,
        totalDurationMs: Int? = nil,
        failureSummary: String? = nil,
        canEscalateToForceUninstall: Bool = false
    ) {
        self.kind = kind
        self.steps = steps
        self.isFinished = isFinished
        self.succeeded = succeeded
        self.totalDurationMs = totalDurationMs
        self.failureSummary = failureSummary
        self.canEscalateToForceUninstall = canEscalateToForceUninstall
    }

    public var completedStepCount: Int {
        steps.filter { step in
            switch step.status {
            case .succeeded, .skipped:
                return true
            case .pending, .running, .failed:
                return false
            }
        }.count
    }

    public var progressFraction: Double {
        guard !steps.isEmpty else { return 0 }
        if isFinished && succeeded {
            return 1.0
        }
        let finished = Double(completedStepCount)
        let runningBonus = steps.contains(where: { $0.status == .running }) ? 0.35 : 0.0
        return min(1.0, (finished + runningBonus) / Double(steps.count))
    }
}

public enum OperationAutoDismissState: Equatable, Sendable {
    case inactive
    case hoveredWhileRunning
    case countdown
    case pausedByHover
}

public enum AntigravityActivityState: Equatable, Sendable {
    case idle(feedback: AntigravityFeedback?)
    case installingHomebrew
    case rebuilding(mode: RuntimeBuildMode, stage: RuntimeBuildStage)
    case uninstalling(mode: RuntimeUninstallMode, stage: RuntimeUninstallStage)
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

    public var isCleanBuilding: Bool {
        if case .rebuilding(let mode, _) = self {
            return mode == .clean
        }
        return false
    }

    public var isUninstalling: Bool {
        if case .uninstalling = self {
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

private struct GateLastErrorRecord: Decodable, Sendable {
    let launchId: String?
    let code: Int?
    let reason: String?
    let host: String?
    let port: Int?
    let message: String?
}

@MainActor
@Observable
public final class AntigravityViewModel {
    private nonisolated static let logger = Logger(subsystem: "dev.himalaya.app", category: "AntigravityViewModel")

    public var discoveredApps: [DiscoveredApp]
    public private(set) var buildMachine: RuntimeBuildMachine
    public private(set) var uninstallMachine: RuntimeUninstallMachine = RuntimeUninstallMachine()
    public private(set) var activityState: AntigravityActivityState = .idle(feedback: nil)
    public private(set) var runtimeCopyStatus: RuntimeCopyStatus
    public private(set) var runtimeFreshnessDiagnosis: RuntimeFreshnessDiagnosis
    public private(set) var uninstallInventory: RuntimeMaintenanceInventory? = nil
    public var uninstallSelection: RuntimeUninstallSelection = .standardDefault
    public private(set) var activeOperation: AntigravityOperationRun? = nil
    public private(set) var operationAutoDismissState: OperationAutoDismissState = .inactive
    public let homebrewAvailable: Bool

    public let proxyHub: ProxyHubViewModel
    public let paths: AppSupportPaths
    public let injectionMonitor: InjectionMonitorViewModel
    private let systemBridge: SystemBridge
    private let processController: any RuntimeProcessController
    private let enableIO: Bool
    private let l10nProvider: (@MainActor () -> L10n)?
    private var confirmationTask: Task<Void, Never>?
    private var freshnessCheckTask: Task<Void, Never>?
    private var inventoryScanTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var operationStartInstant: ContinuousClock.Instant?
    private var stepStartInstant: ContinuousClock.Instant?
    private var activeBuildStageIndex: Int = 0
    private var activeBuildStages: [RuntimeBuildStage] = RuntimeBuildStage.standardStages
    private var activeUninstallStageIndex: Int = 0
    private var activeOperationID: UInt64 = 0

    public init(
        proxyHub: ProxyHubViewModel,
        paths: AppSupportPaths = AppSupportPaths(),
        systemBridge: SystemBridge = SystemBridge(),
        processController: any RuntimeProcessController = WorkspaceRuntimeProcessController(),
        enableIO: Bool = true,
        overrideDiscoveredApps: [DiscoveredApp]? = nil,
        overrideRuntimeExists: Bool? = nil,
        overrideHomebrewAvailable: Bool? = nil,
        l10nProvider: (@MainActor () -> L10n)? = nil
    ) {
        self.proxyHub = proxyHub
        self.paths = paths
        self.injectionMonitor = InjectionMonitorViewModel(paths: paths, enableIO: enableIO)
        self.systemBridge = systemBridge
        self.processController = processController
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider

        let apps = overrideDiscoveredApps ?? (enableIO ? AppDiscovery.discoverAntigravityApps() : [])
        self.discoveredApps = apps

        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        let initialRuntimeExists = overrideRuntimeExists ?? (enableIO && FileManager.default.fileExists(atPath: runtimeURL.path))
        self.buildMachine = RuntimeBuildMachine(initialState: initialRuntimeExists ? .hotReady : .notBuilt)
        self.runtimeCopyStatus = initialRuntimeExists ? .ready : .notBuilt
        self.runtimeFreshnessDiagnosis = RuntimeFreshnessDiagnosis(reason: initialRuntimeExists ? .upToDate : .notBuilt)
        self.homebrewAvailable = overrideHomebrewAvailable ?? (enableIO && AntigravityInstaller.detectHomebrewPath() != nil)

        if enableIO {
            logApp(.debug, category: .antigravity, "Initialized AntigravityViewModel (discoveredApps=\(apps.count), runtimeExists=\(initialRuntimeExists))")
            syncOriginalAppGuard()
            scheduleRuntimeFreshnessCheck()
        }
    }

    private func resolveL10n(_ explicit: L10n?) -> L10n {
        explicit ?? l10nProvider?() ?? L10n(.system)
    }

    private func logApp(_ level: AppLogLevel, category: AppLogCategory = .antigravity, _ message: String) {
        guard enableIO else { return }
        AppLogCenter.shared.log(level, category: category, source: "AntigravityViewModel", message)
    }

    // MARK: - Writable Properties (KeyPath Bindings)

    public var engineMode: AntigravityEngineMode {
        get { proxyHub.config.engineMode }
        set {
            guard proxyHub.config.engineMode != newValue else { return }
            proxyHub.config.engineMode = newValue
            if newValue != .isolatedCopy {
                injectionMonitor.closeDrawer()
            }
            logApp(.info, category: .antigravity, "Changed runtime engine mode to \(newValue.rawValue)")
            syncOriginalAppGuard()
        }
    }

    public func handleApplicationWillTerminate() {
        injectionMonitor.stopSync()
    }

    public var preLaunchGateEnabled: Bool {
        get { proxyHub.config.preLaunchGateEnabled }
        set {
            guard proxyHub.config.preLaunchGateEnabled != newValue else { return }
            proxyHub.config.preLaunchGateEnabled = newValue
            logApp(.info, category: .antigravity, "Toggled pre-launch gate: enabled=\(newValue)")
        }
    }

    public var blockUDP: Bool {
        get { proxyHub.config.blockUDP }
        set {
            guard proxyHub.config.blockUDP != newValue else { return }
            proxyHub.config.blockUDP = newValue
            logApp(.info, category: .antigravity, "Toggled UDP/QUIC blocking: enabled=\(newValue)")
        }
    }

    public var guardOriginalApp: Bool {
        get { proxyHub.config.guardOriginalApp }
        set {
            guard proxyHub.config.guardOriginalApp != newValue else { return }
            proxyHub.config.guardOriginalApp = newValue
            logApp(.info, category: .antigravity, "Toggled original app guard: enabled=\(newValue)")
            syncOriginalAppGuard()
        }
    }

    // MARK: - Derived State Projections

    public var runtimeCopyExists: Bool {
        buildMachine.hasUsableRuntime && runtimeCopyStatus != .notBuilt
    }

    public var isUninstallFlowActive: Bool {
        uninstallMachine.isScanning || uninstallMachine.isAwaitingConfirmation || uninstallMachine.isExecuting
    }

    public var isBusy: Bool {
        !activityState.isIdle || isUninstallFlowActive
    }

    public var isLaunching: Bool {
        activityState.isLaunching
    }

    public var isRebuilding: Bool {
        activityState.isRebuilding
    }

    public var isCleanBuilding: Bool {
        activityState.isCleanBuilding
    }

    public var isUninstalling: Bool {
        activityState.isUninstalling
    }

    public var isInstallingHomebrew: Bool {
        activityState.isInstallingHomebrew
    }

    public var isUninstallSheetPresented: Bool {
        get {
            uninstallMachine.isScanning || uninstallMachine.isAwaitingConfirmation
        }
        set {
            if !newValue {
                cancelUninstallFlow()
            }
        }
    }

    public var uninstallSheetMode: RuntimeUninstallMode? {
        switch uninstallMachine.state {
        case .scanning(let mode),
             .awaitingConfirmation(let mode, _, _),
             .executing(let mode, _):
            return mode
        default:
            return nil
        }
    }

    public var isScanningUninstallInventory: Bool {
        uninstallMachine.isScanning
    }

    public var removeRuntimeBundleSelected: Bool {
        get { uninstallSelection.removeRuntimeBundleAndStaging }
        set { uninstallSelection.removeRuntimeBundleAndStaging = newValue }
    }

    public var removeRuntimeStateSelected: Bool {
        get { uninstallSelection.removeRuntimeStateFiles }
        set { uninstallSelection.removeRuntimeStateFiles = newValue }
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
        activityState.feedback == .confirmed(.rebuildCopy) || activityState.feedback == .confirmed(.cleanBuildCopy)
    }

    public func runtimeBadgeTooltip(l10n: L10n) -> String {
        var lines: [String] = [l10n.freshnessReasonSummary(runtimeFreshnessDiagnosis.reason)]
        if let size = runtimeFreshnessDiagnosis.bundleSizeBytes, size > 0 {
            let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(min(size, UInt64(Int64.max))), countStyle: .file)
            if let manifest = runtimeFreshnessDiagnosis.manifest, !manifest.sourceShortVersion.isEmpty {
                lines.append("v\(manifest.sourceShortVersion) · \(formattedSize)")
            } else {
                lines.append(formattedSize)
            }
        }
        lines.append(runtimeCopyPath)
        return lines.joined(separator: "\n")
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

    public func dismissActiveOperation() {
        guard activeOperation?.isFinished == true else { return }
        cancelOperationAutoDismiss()
        activeOperation = nil
    }

    public func setOperationCardHovered(_ hovered: Bool) {
        guard enableIO else {
            cancelOperationAutoDismiss()
            return
        }
        guard let operation = activeOperation else {
            cancelOperationAutoDismiss()
            return
        }

        if !operation.isFinished {
            autoDismissTask?.cancel()
            autoDismissTask = nil
            operationAutoDismissState = hovered ? .hoveredWhileRunning : .inactive
            return
        }

        guard operation.succeeded else {
            cancelOperationAutoDismiss()
            return
        }

        if hovered {
            autoDismissTask?.cancel()
            autoDismissTask = nil
            operationAutoDismissState = .pausedByHover
        } else {
            switch operationAutoDismissState {
            case .pausedByHover, .hoveredWhileRunning:
                scheduleOperationAutoDismiss(after: .milliseconds(1600), forceStart: true)
            case .inactive, .countdown:
                break
            }
        }
    }

    public func revealRuntimeCopyInFinder() {
        guard enableIO else { return }
        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        if FileManager.default.fileExists(atPath: runtimeURL.path) {
            systemBridge.revealInFinder(runtimeURL)
        } else if FileManager.default.fileExists(atPath: paths.runtimeDirectoryURL.path) {
            systemBridge.revealInFinder(paths.runtimeDirectoryURL)
        }
    }

    public func refreshDiskState() {
        guard enableIO else { return }
        guard activityState.isIdle else { return }
        syncBuildMachineWithDisk()
        scheduleRuntimeFreshnessCheck()
    }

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
                scheduleRuntimeFreshnessCheck()
            }
            syncOriginalAppGuard()
            logApp(.info, category: .antigravity, "Rescanned source apps: count=\(apps.count), selected=\(selectedApp?.path ?? "none")")
        }
        if activityState.isIdle {
            flashConfirmation(.rescan)
        }
    }

    public func selectSourceApp(_ app: DiscoveredApp) {
        guard proxyHub.config.selectedSourceAppPath != app.path else { return }
        proxyHub.config.selectedSourceAppPath = app.path
        logApp(.info, category: .antigravity, "Selected source app: \(app.path)")
        syncOriginalAppGuard()
        if activityState.isIdle {
            scheduleRuntimeFreshnessCheck()
        }
    }

    public func openOfficialDownload() {
        guard enableIO else { return }
        logApp(.info, category: .antigravity, "Opened official Antigravity download page")
        systemBridge.openExternalURL(AntigravityInstaller.officialDownloadURL)
    }

    public func installWithHomebrew() {
        guard !isBusy else { return }
        guard enableIO else { return }
        confirmationTask?.cancel()
        activityState = .installingHomebrew
        let cfg = proxyHub.config
        logApp(.info, category: .antigravity, "Installing Antigravity via Homebrew")

        Task { [weak self] in
            guard let self else { return }
            do {
                try await AntigravityInstaller.installViaHomebrew(proxyConfig: cfg)
                self.logApp(.info, category: .antigravity, "Homebrew installation completed")
                self.activityState = .idle(feedback: nil)
                self.rescanApps()
            } catch {
                Self.logger.error("Homebrew installation failed: \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .antigravity, "Homebrew installation failed: \(error.localizedDescription)")
                self.activityState = .idle(feedback: .failed(error.localizedDescription))
            }
        }
    }

    public func cleanBuildRuntimeCopy(l10n: L10n? = nil) {
        rebuildRuntimeCopy(mode: .clean, l10n: l10n)
    }

    public func rebuildRuntimeCopy(mode: RuntimeBuildMode = .standard, l10n: L10n? = nil) {
        // Mutual exclusion: never allow rebuilding concurrently with launch/install/uninstall/another rebuild,
        // and never flash a false-positive green checkmark while already busy.
        guard !isBusy else { return }
        guard enableIO else {
            flashConfirmation(mode == .clean ? .cleanBuildCopy : .rebuildCopy)
            return
        }
        guard let source = selectedApp else { return }
        let activeL10n = resolveL10n(l10n)

        freshnessCheckTask?.cancel()
        confirmationTask?.cancel()
        let opID = beginBuildOperation(mode: mode, l10n: activeL10n)

        guard let payloads = RuntimePayloads.locateDefault() else {
            let message = activeL10n.localizedMaintenanceError(RuntimeBuilderError.missingPayloads)
            logApp(.error, category: .runtime, "Cannot rebuild isolated runtime copy (mode=\(mode.rawValue)): missing runtime payloads")
            failBuildOperation(at: activeBuildStageIndex, message: message, canEscalateToForceUninstall: false)
            activityState = .idle(feedback: .failed(message))
            return
        }

        syncBuildMachineWithDisk()
        let firstStage: RuntimeBuildStage = (mode == .clean) ? .purgingExisting : .stagingCopy
        _ = buildMachine.transition(event: mode == .clean ? .cleanRebuild : .forceRebuild)
        activityState = .rebuilding(mode: mode, stage: firstStage)
        logApp(.info, category: .runtime, "Rebuilding isolated runtime copy (mode=\(mode.rawValue)) from \(source.path)")

        let builder = RuntimeBuilder(paths: paths)
        let sourceURL = source.url
        let protectedSources = discoveredApps.map(\.path)
        let controller = processController
        let telemetryWasPaused = (mode == .clean) ? injectionMonitor.suspendTelemetryForPurge() : false

        Task { [weak self] in
            guard let self else { return }
            defer {
                if mode == .clean {
                    self.injectionMonitor.resumeTelemetryAfterPurge(wasPaused: telemetryWasPaused)
                }
            }
            do {
                _ = try await builder.buildIsolatedCopyAsync(
                    sourceAppURL: sourceURL,
                    payloads: payloads,
                    targetAppName: "Antigravity.app",
                    mode: mode,
                    protectedSourcePaths: protectedSources,
                    processController: controller
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.handleRebuildStageProgress(stage, operationID: opID, updateActivityState: true)
                    }
                }
                self.completeBuildMachineSuccess()
                self.runtimeCopyStatus = .ready
                self.finishBuildOperationSuccess()
                self.logApp(.info, category: .runtime, "Isolated runtime copy build completed (mode=\(mode.rawValue))")
                self.activityState = .idle(feedback: nil)
                self.flashConfirmation(mode == .clean ? .cleanBuildCopy : .rebuildCopy)
                self.scheduleRuntimeFreshnessCheck()
            } catch {
                Self.logger.error("Isolated runtime copy build failed (mode=\(mode.rawValue)): \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .runtime, "Isolated runtime copy build failed (mode=\(mode.rawValue)): \(error.localizedDescription)")
                _ = self.buildMachine.transition(event: .stageFailed)
                let failedIndex = self.resolveBuildFailureIndex(for: error)
                let localizedMsg = activeL10n.localizedMaintenanceError(error)
                let canEscalate = (mode == .clean) && Self.isForceUninstallRecoverable(error)
                self.failBuildOperation(
                    at: failedIndex,
                    message: localizedMsg,
                    canEscalateToForceUninstall: canEscalate
                )
                self.activityState = .idle(feedback: .failed(localizedMsg))
                // Do not falsely mark buildMachine as hotReady if clean purge failed; let freshness diagnosis inspect disk honestly.
                if mode == .standard {
                    self.syncBuildMachineWithDisk()
                }
                self.scheduleRuntimeFreshnessCheck()
            }
        }
    }

    // MARK: - Uninstall & Force Uninstall Flow

    public func requestUninstall(mode: RuntimeUninstallMode) {
        guard !isBusy else { return }
        let effects = uninstallMachine.transition(event: .requestUninstall(mode: mode))
        guard effects.contains(.scanInventory(mode: mode)) else { return }

        inventoryScanTask?.cancel()
        uninstallSelection = (mode == .force) ? .forceAll : .standardDefault
        uninstallInventory = nil

        if !enableIO {
            let emptyInventory = RuntimeMaintenanceInventory(
                runtimeAppItem: RuntimeArtifactItem(kind: .runtimeBundle, path: runtimeCopyPath, exists: runtimeCopyExists, sizeBytes: 0),
                stagingItems: [],
                stateFileItems: [],
                runningProcesses: [],
                manifest: nil
            )
            uninstallInventory = emptyInventory
            _ = uninstallMachine.transition(
                event: .inventoryReady(
                    hasRunningProcesses: false,
                    hasRemovableArtifacts: emptyInventory.hasAnyRemovableArtifacts
                )
            )
            return
        }

        let service = RuntimeMaintenanceService(paths: paths, processController: processController)
        let protectedSources = discoveredApps.map(\.path)
        inventoryScanTask = Task { [weak self] in
            let inventory = await service.scanInventory(
                appName: "Antigravity.app",
                protectedSourcePaths: protectedSources
            )
            guard !Task.isCancelled, let self else { return }
            guard self.activityState.isIdle, self.uninstallMachine.isScanning else { return }
            self.uninstallInventory = inventory
            if mode == .standard && !inventory.runtimeGroupExists && inventory.runningProcesses.isEmpty && inventory.stateGroupExists {
                self.uninstallSelection = RuntimeUninstallSelection(
                    removeRuntimeBundleAndStaging: false,
                    removeRuntimeStateFiles: true
                )
            }
            _ = self.uninstallMachine.transition(
                event: .inventoryReady(
                    hasRunningProcesses: !inventory.runningProcesses.isEmpty,
                    hasRemovableArtifacts: inventory.hasAnyRemovableArtifacts
                )
            )
        }
    }

    public func escalateToForceUninstallConfirmation() {
        uninstallSelection = .forceAll
        _ = uninstallMachine.transition(event: .escalateToForceConfirmation)
    }

    public func cancelUninstallFlow() {
        inventoryScanTask?.cancel()
        inventoryScanTask = nil
        _ = uninstallMachine.transition(event: .cancel)
        if !uninstallMachine.isExecuting {
            uninstallInventory = nil
        }
    }

    public func confirmUninstall(l10n: L10n? = nil) {
        guard activityState.isIdle else { return }
        guard case .awaitingConfirmation(let mode, _, _) = uninstallMachine.state else { return }
        let effectiveSelection: RuntimeUninstallSelection = (mode == .force) ? .forceAll : uninstallSelection
        if mode == .standard && effectiveSelection.isEmpty {
            return
        }

        let activeL10n = resolveL10n(l10n)
        freshnessCheckTask?.cancel()
        confirmationTask?.cancel()

        _ = uninstallMachine.transition(event: .confirm)

        guard enableIO else {
            while case .executing = uninstallMachine.state {
                _ = uninstallMachine.transition(event: .stageSucceeded)
            }
            if effectiveSelection.removeRuntimeBundleAndStaging || mode == .force {
                _ = buildMachine.transition(event: .invalidate)
                runtimeCopyStatus = .notBuilt
                runtimeFreshnessDiagnosis = RuntimeFreshnessDiagnosis(reason: .notBuilt)
            }
            return
        }

        let opID = beginUninstallOperation(mode: mode, selection: effectiveSelection, l10n: activeL10n)
        activityState = .uninstalling(mode: mode, stage: .terminatingProcesses)
        logApp(.info, category: .runtime, "Starting isolated runtime uninstall (mode=\(mode.rawValue), bundle=\(effectiveSelection.removeRuntimeBundleAndStaging), state=\(effectiveSelection.removeRuntimeStateFiles))")

        let willPurgeTelemetry = effectiveSelection.removeRuntimeStateFiles || mode == .force
        let telemetryWasPaused = willPurgeTelemetry ? injectionMonitor.suspendTelemetryForPurge() : false

        let service = RuntimeMaintenanceService(paths: paths, processController: processController)
        let protectedSources = discoveredApps.map(\.path)

        Task { [weak self] in
            guard let self else { return }
            defer {
                if willPurgeTelemetry {
                    self.injectionMonitor.resumeTelemetryAfterPurge(wasPaused: telemetryWasPaused)
                }
            }
            do {
                let report = try await service.executeUninstall(
                    appName: "Antigravity.app",
                    mode: mode,
                    selection: effectiveSelection,
                    protectedSourcePaths: protectedSources
                ) { [weak self] stage in
                    Task { @MainActor [weak self] in
                        self?.handleUninstallStageProgress(stage, operationID: opID)
                    }
                }
                while case .executing = self.uninstallMachine.state {
                    _ = self.uninstallMachine.transition(event: .stageSucceeded)
                }
                if effectiveSelection.removeRuntimeBundleAndStaging || mode == .force {
                    _ = self.buildMachine.transition(event: .invalidate)
                    self.runtimeCopyStatus = .notBuilt
                    self.runtimeFreshnessDiagnosis = RuntimeFreshnessDiagnosis(reason: .notBuilt)
                }
                self.finishUninstallOperationSuccess(report: report, selection: effectiveSelection, l10n: activeL10n)
                self.activityState = .idle(feedback: nil)
                self.syncBuildMachineWithDisk()
                self.scheduleRuntimeFreshnessCheck()
            } catch {
                Self.logger.error("Isolated runtime uninstall failed (mode=\(mode.rawValue)): \(error.localizedDescription, privacy: .public)")
                self.logApp(.error, category: .runtime, "Isolated runtime uninstall failed (mode=\(mode.rawValue)): \(error.localizedDescription)")
                _ = self.uninstallMachine.transition(event: .stageFailed)
                let localizedMsg = activeL10n.localizedMaintenanceError(error)
                let canEscalate = (mode == .standard) && Self.isForceUninstallRecoverable(error)
                let failedIndex = self.resolveUninstallFailureIndex(for: error)
                self.failUninstallOperation(
                    at: failedIndex,
                    message: localizedMsg,
                    canEscalateToForceUninstall: canEscalate
                )
                self.activityState = .idle(feedback: .failed(localizedMsg))
                self.syncBuildMachineWithDisk()
                self.scheduleRuntimeFreshnessCheck()
            }
        }
    }

    public func launchAntigravity(l10n: L10n? = nil) {
        guard !isBusy else { return }
        guard enableIO else { return }
        guard selectedApp != nil else { return }

        Task { [weak self] in
            await self?.launchAntigravityAsync(l10n: l10n)
        }
    }

    public func launchAntigravityAsync(l10n: L10n? = nil) async {
        guard !isBusy else { return }
        guard enableIO else { return }
        guard let source = selectedApp else { return }

        let activeL10n = resolveL10n(l10n)
        freshnessCheckTask?.cancel()
        confirmationTask?.cancel()

        let cfg = proxyHub.config
        let sourceURL = source.url
        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        let pathsCopy = paths

        logApp(.info, category: .antigravity, "Launch requested (mode=\(cfg.engineMode.rawValue), gate=\(cfg.preLaunchGateEnabled), blockUDP=\(cfg.blockUDP), proxy=\(cfg.normalizedHost):\(cfg.effectiveSocksPort))")

        let launchOpID = beginLaunchOperation(l10n: activeL10n)
        var gate = LaunchGateMachine(maxAttempts: 3)
        if cfg.preLaunchGateEnabled {
            _ = gate.transition(event: .startGate(requireInternetProbe: false))
            activityState = .gatingAndLaunching(gate: gate.state)
        } else {
            activityState = .gatingAndLaunching(gate: .readyToExec)
        }

        var currentStepIndex = 0
        do {
            // Step 0: Check Electron single-instance lock conflict against running original app
            let conflictStart = ContinuousClock.now
            if let conflictDetail = detectRunningOriginalConflict(source: source, runtimeURL: runtimeURL) {
                let conflictMessage = activeL10n.originalAppRunningConflict
                logApp(.warning, category: .antigravity, "Blocked launch due to running original Antigravity (\(conflictDetail)); Electron SingletonLock would hijack the launch")
                updateOperationStep(
                    index: 0,
                    status: .failed,
                    detail: conflictMessage,
                    durationMs: Self.elapsedMilliseconds(since: conflictStart)
                )
                finishOperation(succeeded: false, failureSummary: conflictMessage)
                activityState = .idle(feedback: .failed(conflictMessage))
                return
            }
            updateOperationStep(
                index: 0,
                status: .succeeded,
                detail: activeL10n.stepDetailNoConflict,
                durationMs: Self.elapsedMilliseconds(since: conflictStart)
            )

            // Step 1: Pre-launch fail-closed SOCKS5 gate via LaunchGateMachine
            currentStepIndex = 1
            let gateStart = ContinuousClock.now
            if cfg.preLaunchGateEnabled {
                updateOperationStep(index: 1, status: .running, detail: "\(cfg.normalizedHost):\(cfg.effectiveSocksPort)")
                var measuredLatencyMs: Int? = nil

                while case .probingSocks5 = gate.state {
                    let outcome = await ProxyHealthProbe.probeSocks5(
                        host: cfg.normalizedHost,
                        port: cfg.effectiveSocksPort,
                        timeoutMs: 1200
                    )
                    switch outcome {
                    case .reachable(let latencyMs):
                        measuredLatencyMs = latencyMs
                        _ = gate.transition(event: .socks5Succeeded(requireInternetProbe: false))
                    case .httpOnlyPort:
                        _ = gate.transition(event: .socks5HttpOnlyDetected)
                    case .authRequired:
                        _ = gate.transition(event: .socks5AuthRequired)
                    case .unreachable:
                        _ = gate.transition(event: .socks5TransientFailure)
                    }
                    activityState = .gatingAndLaunching(gate: gate.state)
                }

                if case .blocked(let reason) = gate.state {
                    let msg = activeL10n.gateBlockedReason(reason, host: cfg.normalizedHost, port: cfg.effectiveSocksPort)
                    logApp(.warning, category: .antigravity, "Pre-launch gate blocked launch: \(reason.rawValue) (\(cfg.normalizedHost):\(cfg.effectiveSocksPort))")
                    updateOperationStep(
                        index: 1,
                        status: .failed,
                        detail: msg,
                        durationMs: Self.elapsedMilliseconds(since: gateStart)
                    )
                    finishOperation(succeeded: false, failureSummary: msg)
                    activityState = .idle(feedback: .failed(msg))
                    return
                }

                let gateDetail: String
                if let latency = measuredLatencyMs {
                    gateDetail = "\(cfg.normalizedHost):\(cfg.effectiveSocksPort) · \(latency) ms"
                } else {
                    gateDetail = "\(cfg.normalizedHost):\(cfg.effectiveSocksPort)"
                }
                logApp(.info, category: .antigravity, "Pre-launch SOCKS5 gate passed for \(cfg.normalizedHost):\(cfg.effectiveSocksPort)")
                updateOperationStep(
                    index: 1,
                    status: .succeeded,
                    detail: gateDetail,
                    durationMs: Self.elapsedMilliseconds(since: gateStart)
                )
            } else {
                updateOperationStep(
                    index: 1,
                    status: .skipped,
                    detail: activeL10n.stepDetailGateDisabled,
                    durationMs: 0
                )
            }

            // Step 2: Verify isolated runtime copy freshness & signature (auto-rebuild if stale/missing)
            currentStepIndex = 2
            let runtimeStart = ContinuousClock.now
            if cfg.engineMode == .isolatedCopy {
                updateOperationStep(index: 2, status: .running)
                syncBuildMachineWithDisk()
                _ = buildMachine.transition(event: .checkRuntime)

                let builder = RuntimeBuilder(paths: pathsCopy)
                let upToDate = await builder.isRuntimeUpToDate(
                    sourceAppURL: sourceURL,
                    runtimeAppURL: runtimeURL
                )

                if upToDate {
                    _ = buildMachine.transition(event: .runtimeUpToDate)
                    runtimeCopyStatus = .ready
                    updateOperationStep(
                        index: 2,
                        status: .succeeded,
                        detail: activeL10n.stepDetailUpToDate,
                        durationMs: Self.elapsedMilliseconds(since: runtimeStart)
                    )
                } else {
                    guard let payloads = RuntimePayloads.locateDefault() else {
                        _ = buildMachine.transition(event: .invalidate)
                        throw RuntimeBuilderError.missingPayloads
                    }
                    _ = buildMachine.transition(event: .runtimeNeedsRebuild)
                    runtimeCopyStatus = .needsUpdate
                    updateOperationStep(index: 2, status: .running, detail: activeL10n.stepDetailAutoRebuilding)
                    logApp(.info, category: .runtime, "Isolated runtime copy missing or outdated; auto-rebuilding before launch")

                    do {
                        _ = try await builder.buildIsolatedCopyAsync(
                            sourceAppURL: sourceURL,
                            payloads: payloads,
                            targetAppName: "Antigravity.app",
                            protectedSourcePaths: discoveredApps.map(\.path),
                            processController: processController
                        ) { [weak self] stage in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                guard self.activeOperationID == launchOpID,
                                      self.activeOperation?.isFinished == false
                                else { return }
                                self.handleRebuildStageProgress(stage, operationID: launchOpID, updateActivityState: false)
                                self.updateOperationStep(
                                    index: 2,
                                    status: .running,
                                    detail: activeL10n.buildStageTitle(stage)
                                )
                            }
                        }
                        completeBuildMachineSuccess()
                        runtimeCopyStatus = .ready
                        logApp(.info, category: .runtime, "Pre-launch isolated runtime copy build completed")
                        updateOperationStep(
                            index: 2,
                            status: .succeeded,
                            detail: activeL10n.stepDetailRebuilt,
                            durationMs: Self.elapsedMilliseconds(since: runtimeStart)
                        )
                    } catch {
                        _ = buildMachine.transition(event: .stageFailed)
                        throw error
                    }
                }
            } else {
                updateOperationStep(
                    index: 2,
                    status: .skipped,
                    detail: activeL10n.stepDetailDirectMode,
                    durationMs: 0
                )
            }

            // Step 3: Write hot config & spawn target app
            currentStepIndex = 3
            let spawnStart = ContinuousClock.now
            updateOperationStep(index: 3, status: .running, detail: "\(cfg.normalizedHost):\(cfg.effectiveSocksPort)")

            // Flush any queued async proxy.env persistence before writing the authoritative launch env
            await proxyHub.flushPersistence()

            let strategy: any ProxyEngineStrategy = (cfg.engineMode == .isolatedCopy)
                ? IsolatedCopyEngine()
                : DirectOriginalEngine()
            let plan = try strategy.prepareLaunchPlan(
                sourceAppURL: sourceURL,
                runtimeAppURL: runtimeURL,
                config: cfg,
                paths: pathsCopy
            )

            let launchID = UUID().uuidString

            if cfg.engineMode == .isolatedCopy {
                let standardizedRuntimeURL = runtimeURL.standardizedFileURL
                let existingIsolatedApps = NSWorkspace.shared.runningApplications.filter { app in
                    !app.isTerminated && app.bundleURL?.standardizedFileURL == standardizedRuntimeURL
                }
                if !existingIsolatedApps.isEmpty {
                    let pids = existingIsolatedApps.map { String($0.processIdentifier) }.joined(separator: ",")
                    logApp(.info, category: .antigravity, "Terminating running isolated Antigravity instance(s) (pids=\(pids)) before relaunch")
                    for app in existingIsolatedApps {
                        _ = app.terminate()
                    }
                    for _ in 0..<20 {
                        if existingIsolatedApps.allSatisfy(\.isTerminated) {
                            break
                        }
                        do {
                            try await Task.sleep(for: .milliseconds(100))
                        } catch {
                            break
                        }
                    }
                }

                let openConfig = NSWorkspace.OpenConfiguration()
                openConfig.createsNewApplicationInstance = true
                openConfig.activates = true
                openConfig.arguments = plan.arguments
                var launchEnv = plan.environment
                launchEnv["HIMALAYA_ENV_FILE"] = pathsCopy.proxyEnvURL.path
                launchEnv["HIMALAYA_LAUNCH_ID"] = launchID
                openConfig.environment = launchEnv

                let runningApp = try await NSWorkspace.shared.openApplication(
                    at: runtimeURL,
                    configuration: openConfig
                )
                let launchedPID = runningApp.processIdentifier
                logApp(.info, category: .antigravity, "Opened isolated Antigravity via NSWorkspace (pid=\(launchedPID), launchId=\(launchID))")
                updateOperationStep(
                    index: 3,
                    status: .succeeded,
                    detail: "\(cfg.normalizedHost):\(cfg.effectiveSocksPort) · PID \(launchedPID)",
                    durationMs: Self.elapsedMilliseconds(since: spawnStart)
                )

                // Step 4: Monitor early exit & gate-last-error.json for up to 1.5s
                currentStepIndex = 4
                let livenessStart = ContinuousClock.now
                updateOperationStep(index: 4, status: .running, detail: "PID \(launchedPID)")

                var terminatedEarly = runningApp.isTerminated
                for _ in 0..<10 where !terminatedEarly {
                    do {
                        try await Task.sleep(for: .milliseconds(150))
                    } catch {
                        break
                    }
                    terminatedEarly = runningApp.isTerminated
                }

                if terminatedEarly {
                    let failureMessage = resolveEarlyExitError(
                        launchID: launchID,
                        paths: pathsCopy,
                        config: cfg,
                        l10n: activeL10n,
                        pid: launchedPID
                    )
                    updateOperationStep(
                        index: 4,
                        status: .failed,
                        detail: failureMessage,
                        durationMs: Self.elapsedMilliseconds(since: livenessStart)
                    )
                    finishOperation(succeeded: false, failureSummary: failureMessage)
                    activityState = .idle(feedback: .failed(failureMessage))
                    return
                }

                logApp(.info, category: .antigravity, "Isolated Antigravity liveness check passed (pid=\(launchedPID))")
                updateOperationStep(
                    index: 4,
                    status: .succeeded,
                    detail: "\(activeL10n.stepDetailAlive) · PID \(launchedPID)",
                    durationMs: Self.elapsedMilliseconds(since: livenessStart)
                )
                finishOperation(succeeded: true)
                activityState = .idle(feedback: nil)
            } else {
                let proc = Process()
                proc.executableURL = plan.executableURL
                proc.arguments = plan.arguments
                var env = ProcessInfo.processInfo.environment
                for (k, v) in plan.environment {
                    env[k] = v
                }
                env["HIMALAYA_LAUNCH_ID"] = launchID
                proc.environment = env
                try proc.run()
                let launchedPID = proc.processIdentifier
                logApp(.info, category: .antigravity, "Spawned direct original Antigravity process (\(plan.executableURL.lastPathComponent), pid=\(launchedPID))")
                updateOperationStep(
                    index: 3,
                    status: .succeeded,
                    detail: "\(cfg.normalizedHost):\(cfg.effectiveSocksPort) · PID \(launchedPID)",
                    durationMs: Self.elapsedMilliseconds(since: spawnStart)
                )

                // Step 4: Verify direct process liveness for up to 1.5s
                currentStepIndex = 4
                let livenessStart = ContinuousClock.now
                updateOperationStep(index: 4, status: .running, detail: "PID \(launchedPID)")

                var exitedEarly = !proc.isRunning
                for _ in 0..<10 where !exitedEarly {
                    do {
                        try await Task.sleep(for: .milliseconds(150))
                    } catch {
                        break
                    }
                    exitedEarly = !proc.isRunning
                }

                if exitedEarly {
                    let exitCode = proc.terminationStatus
                    logApp(.error, category: .antigravity, "Direct Antigravity exited early within 1.5s (pid=\(launchedPID), exitCode=\(exitCode))")
                    let failureMessage = activeL10n.isolatedCopyEarlyExit
                    updateOperationStep(
                        index: 4,
                        status: .failed,
                        detail: failureMessage,
                        durationMs: Self.elapsedMilliseconds(since: livenessStart)
                    )
                    finishOperation(succeeded: false, failureSummary: failureMessage)
                    activityState = .idle(feedback: .failed(failureMessage))
                    return
                }

                updateOperationStep(
                    index: 4,
                    status: .succeeded,
                    detail: "\(activeL10n.stepDetailAlive) · PID \(launchedPID)",
                    durationMs: Self.elapsedMilliseconds(since: livenessStart)
                )
                finishOperation(succeeded: true)
                activityState = .idle(feedback: nil)
            }
        } catch {
            Self.logger.error("Antigravity launch failed: \(error.localizedDescription, privacy: .public)")
            logApp(.error, category: .antigravity, "Antigravity launch failed: \(error.localizedDescription)")
            updateOperationStep(
                index: currentStepIndex,
                status: .failed,
                detail: error.localizedDescription,
                durationMs: stepStartInstant.map { Self.elapsedMilliseconds(since: $0) }
            )
            finishOperation(succeeded: false, failureSummary: error.localizedDescription)
            activityState = .idle(feedback: .failed(error.localizedDescription))
        }
    }

    public func syncOriginalAppGuard() {
        guard enableIO else { return }
        let effectiveEnabled = proxyHub.config.guardOriginalApp && proxyHub.config.engineMode == .isolatedCopy
        let pathsList = discoveredApps.map(\.path)
        logApp(.debug, category: .antigravity, "Configured original app guard (configured=\(proxyHub.config.guardOriginalApp), mode=\(proxyHub.config.engineMode.rawValue), effective=\(effectiveEnabled), targets=\(pathsList.count))")
        systemBridge.configureOriginalAppGuard(
            enabled: effectiveEnabled,
            originalAppPaths: pathsList,
            runtimeAppPath: runtimeCopyPath
        ) { [weak self] in
            await self?.launchAntigravityAsync()
        }
    }

    // MARK: - Electron Single-Instance Conflict & Early-Exit Diagnostics

    private func detectRunningOriginalConflict(source: DiscoveredApp, runtimeURL: URL) -> String? {
        let standardizedRuntimePath = runtimeURL.standardizedFileURL.path
        let standardizedSourcePath = source.url.standardizedFileURL.path
        let runningApps = NSWorkspace.shared.runningApplications

        var isolatedCopyPIDs: Set<pid_t> = []
        for app in runningApps where !app.isTerminated {
            if app.bundleURL?.standardizedFileURL.path == standardizedRuntimePath {
                isolatedCopyPIDs.insert(app.processIdentifier)
            }
        }

        // 1. Check NSWorkspace running applications for non-isolated original Antigravity
        for app in runningApps where !app.isTerminated {
            let appPath = app.bundleURL?.standardizedFileURL.path
            if appPath == standardizedRuntimePath {
                continue
            }
            let sameBundleID = source.bundleIdentifier != nil && app.bundleIdentifier == source.bundleIdentifier
            let sameSourcePath = appPath == standardizedSourcePath
            if sameBundleID || sameSourcePath {
                return "PID \(app.processIdentifier) (\(appPath ?? app.bundleIdentifier ?? source.name))"
            }
        }

        // 2. Check Electron SingletonLock symlink target (<host>-<pid>)
        let lockURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Antigravity/SingletonLock", isDirectory: false)
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lockURL.path),
           let dashIdx = target.lastIndex(of: "-") {
            let pidString = String(target[target.index(after: dashIdx)...])
            if let lockPID = pid_t(pidString), lockPID > 0, !isolatedCopyPIDs.contains(lockPID) {
                let isAlive = (kill(lockPID, 0) == 0) || (errno == EPERM)
                if isAlive {
                    let ownerBundlePath = NSRunningApplication(processIdentifier: lockPID)?
                        .bundleURL?
                        .standardizedFileURL
                        .path
                    if ownerBundlePath != standardizedRuntimePath {
                        return "SingletonLock PID \(lockPID)"
                    }
                }
            }
        }

        return nil
    }

    private func resolveEarlyExitError(
        launchID: String,
        paths: AppSupportPaths,
        config: ProxyConfig,
        l10n: L10n,
        pid: pid_t
    ) -> String {
        let errorFileURL = paths.logsDirectoryURL.appendingPathComponent("gate-last-error.json", isDirectory: false)
        if let data = try? Data(contentsOf: errorFileURL),
           let record = try? JSONDecoder().decode(GateLastErrorRecord.self, from: data),
           record.launchId == launchID {
            let reason = record.reason ?? ""
            let host = (record.host?.isEmpty == false) ? record.host! : config.normalizedHost
            let port = (record.port ?? 0) > 0 ? record.port! : config.effectiveSocksPort
            logApp(
                .error,
                category: .antigravity,
                "Isolated Antigravity exited early with gate error (pid=\(pid), launchId=\(launchID), code=\(record.code ?? -1), reason=\(reason)): \(record.message ?? "")"
            )
            return l10n.gateLastErrorLocalized(
                reason: reason,
                host: host,
                port: port,
                fallback: record.message ?? ""
            )
        }

        logApp(
            .error,
            category: .antigravity,
            "Isolated Antigravity exited early within 1.5s (pid=\(pid), launchId=\(launchID)) without matching gate-last-error.json"
        )
        return l10n.isolatedCopyEarlyExit
    }

    // MARK: - RuntimeBuildMachine, Freshness & Operation Stepper Helpers

    private func syncBuildMachineWithDisk() {
        let exists = FileManager.default.fileExists(atPath: runtimeCopyPath)
        if exists {
            if !buildMachine.hasUsableRuntime {
                _ = buildMachine.transition(event: .checkRuntime)
                _ = buildMachine.transition(event: .runtimeUpToDate)
            }
            if runtimeCopyStatus == .notBuilt {
                runtimeCopyStatus = .ready
            }
        } else {
            _ = buildMachine.transition(event: .invalidate)
            runtimeCopyStatus = .notBuilt
        }
    }

    private func scheduleRuntimeFreshnessCheck() {
        guard enableIO else { return }
        freshnessCheckTask?.cancel()

        let runtimeURL = paths.runtimeAppURL(appName: "Antigravity.app")
        guard FileManager.default.fileExists(atPath: runtimeURL.path) else {
            runtimeCopyStatus = .notBuilt
            runtimeFreshnessDiagnosis = RuntimeFreshnessDiagnosis(reason: .notBuilt)
            return
        }
        guard let sourceURL = selectedApp?.url else { return }

        let builder = RuntimeBuilder(paths: paths)
        freshnessCheckTask = Task { [weak self] in
            let diagnosis = await builder.diagnoseRuntimeFreshness(
                sourceAppURL: sourceURL,
                runtimeAppURL: runtimeURL
            )
            guard !Task.isCancelled, let self else { return }
            guard self.activityState.isIdle else { return }
            guard FileManager.default.fileExists(atPath: runtimeURL.path) else {
                self.runtimeCopyStatus = .notBuilt
                self.runtimeFreshnessDiagnosis = RuntimeFreshnessDiagnosis(reason: .notBuilt)
                return
            }
            self.runtimeFreshnessDiagnosis = diagnosis
            self.runtimeCopyStatus = diagnosis.isUpToDate ? .ready : .needsUpdate
        }
    }

    @discardableResult
    private func beginBuildOperation(mode: RuntimeBuildMode, l10n: L10n) -> UInt64 {
        prepareOperationAutoDismissForNewRun()
        activeOperationID &+= 1
        let now = ContinuousClock.now
        operationStartInstant = now
        stepStartInstant = now
        activeBuildStageIndex = 0
        let stages = RuntimeBuildStage.stages(for: mode)
        activeBuildStages = stages

        let steps = stages.enumerated().map { index, stage in
            OperationStepItem(
                id: "build-\(stage.rawValue)",
                title: l10n.buildStageTitle(stage),
                status: index == 0 ? .running : .pending
            )
        }
        let kind: OperationKind = (mode == .clean) ? .cleanBuildCopy : .buildCopy
        activeOperation = AntigravityOperationRun(kind: kind, steps: steps)
        return activeOperationID
    }

    private func advanceBuildOperation(to stage: RuntimeBuildStage) {
        guard let current = activeOperation,
              (current.kind == .buildCopy || current.kind == .cleanBuildCopy),
              !current.isFinished
        else { return }
        guard let targetIndex = activeBuildStages.firstIndex(of: stage),
              targetIndex >= 0 && targetIndex < current.steps.count
        else { return }

        let now = ContinuousClock.now
        let elapsedMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        var steps = current.steps

        if targetIndex > activeBuildStageIndex {
            for idx in activeBuildStageIndex..<targetIndex where idx < steps.count {
                let duration = (idx == activeBuildStageIndex) ? elapsedMs : steps[idx].durationMs
                steps[idx] = OperationStepItem(
                    id: steps[idx].id,
                    title: steps[idx].title,
                    status: .succeeded,
                    detail: steps[idx].detail,
                    durationMs: duration
                )
            }
            steps[targetIndex] = OperationStepItem(
                id: steps[targetIndex].id,
                title: steps[targetIndex].title,
                status: .running,
                detail: steps[targetIndex].detail,
                durationMs: nil
            )
            activeBuildStageIndex = targetIndex
            stepStartInstant = now
            activeOperation = AntigravityOperationRun(
                kind: current.kind,
                steps: steps,
                isFinished: false,
                succeeded: false
            )
        }
    }

    private func finishBuildOperationSuccess() {
        guard let current = activeOperation,
              (current.kind == .buildCopy || current.kind == .cleanBuildCopy)
        else { return }
        let now = ContinuousClock.now
        let lastStepMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        let totalMs = operationStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }

        var steps = current.steps
        for idx in steps.indices {
            if steps[idx].status == .running || steps[idx].status == .pending {
                let duration = (idx == activeBuildStageIndex) ? lastStepMs : steps[idx].durationMs
                steps[idx] = OperationStepItem(
                    id: steps[idx].id,
                    title: steps[idx].title,
                    status: .succeeded,
                    detail: steps[idx].detail,
                    durationMs: duration
                )
            }
        }
        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: steps,
            isFinished: true,
            succeeded: true,
            totalDurationMs: totalMs,
            failureSummary: nil
        )
        scheduleOperationAutoDismiss(after: .milliseconds(3200))
    }

    private func failBuildOperation(
        at index: Int,
        message: String,
        canEscalateToForceUninstall: Bool = false
    ) {
        guard let current = activeOperation,
              (current.kind == .buildCopy || current.kind == .cleanBuildCopy)
        else { return }
        let now = ContinuousClock.now
        let stepMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        let totalMs = operationStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }

        var steps = current.steps
        if index >= 0 && index < steps.count {
            steps[index] = OperationStepItem(
                id: steps[index].id,
                title: steps[index].title,
                status: .failed,
                detail: message,
                durationMs: stepMs
            )
        }
        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: steps,
            isFinished: true,
            succeeded: false,
            totalDurationMs: totalMs,
            failureSummary: message,
            canEscalateToForceUninstall: canEscalateToForceUninstall
        )
        cancelOperationAutoDismiss()
    }

    @discardableResult
    private func beginUninstallOperation(
        mode: RuntimeUninstallMode,
        selection: RuntimeUninstallSelection,
        l10n: L10n
    ) -> UInt64 {
        prepareOperationAutoDismissForNewRun()
        activeOperationID &+= 1
        let now = ContinuousClock.now
        operationStartInstant = now
        stepStartInstant = now
        activeUninstallStageIndex = 0
        let isForce = (mode == .force)

        let steps = RuntimeUninstallStage.allCases.enumerated().map { index, stage in
            let willSkip: Bool = switch stage {
            case .terminatingProcesses, .removingRuntimeBundle:
                !isForce && !selection.removeRuntimeBundleAndStaging
            case .removingRuntimeState:
                !isForce && !selection.removeRuntimeStateFiles
            case .verifyingClean:
                false
            }
            return OperationStepItem(
                id: "uninstall-\(stage.rawValue)",
                title: l10n.uninstallStageTitle(stage, force: isForce),
                status: index == 0 ? (willSkip ? .skipped : .running) : .pending,
                detail: willSkip ? l10n.stepDetailSkipped : nil
            )
        }
        let kind: OperationKind = isForce ? .forceUninstall : .uninstall
        activeOperation = AntigravityOperationRun(kind: kind, steps: steps)
        return activeOperationID
    }

    private func handleUninstallStageProgress(_ reportedStage: RuntimeUninstallStage, operationID: UInt64) {
        guard operationID == activeOperationID, activeOperation?.isFinished == false else { return }
        logApp(.debug, category: .runtime, "Runtime uninstall stage: \(reportedStage)")
        while case .executing(_, let currentStage) = uninstallMachine.state, currentStage < reportedStage {
            _ = uninstallMachine.transition(event: .stageSucceeded)
        }
        if case .uninstalling(let mode, _) = activityState {
            activityState = .uninstalling(mode: mode, stage: reportedStage)
        }
        advanceUninstallOperation(to: reportedStage)
    }

    private func advanceUninstallOperation(to stage: RuntimeUninstallStage) {
        guard let current = activeOperation,
              (current.kind == .uninstall || current.kind == .forceUninstall),
              !current.isFinished
        else { return }
        let targetIndex = stage.rawValue
        guard targetIndex >= 0 && targetIndex < current.steps.count else { return }

        let now = ContinuousClock.now
        let elapsedMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        var steps = current.steps

        if targetIndex > activeUninstallStageIndex {
            for idx in activeUninstallStageIndex..<targetIndex where idx < steps.count {
                if steps[idx].status == .skipped { continue }
                let duration = (idx == activeUninstallStageIndex) ? elapsedMs : steps[idx].durationMs
                steps[idx] = OperationStepItem(
                    id: steps[idx].id,
                    title: steps[idx].title,
                    status: .succeeded,
                    detail: steps[idx].detail,
                    durationMs: duration
                )
            }
            if steps[targetIndex].status != .skipped {
                steps[targetIndex] = OperationStepItem(
                    id: steps[targetIndex].id,
                    title: steps[targetIndex].title,
                    status: .running,
                    detail: steps[targetIndex].detail,
                    durationMs: nil
                )
            }
            activeUninstallStageIndex = targetIndex
            stepStartInstant = now
            activeOperation = AntigravityOperationRun(
                kind: current.kind,
                steps: steps,
                isFinished: false,
                succeeded: false
            )
        }
    }

    private func finishUninstallOperationSuccess(
        report: RuntimeUninstallReport,
        selection: RuntimeUninstallSelection,
        l10n: L10n
    ) {
        guard let current = activeOperation,
              (current.kind == .uninstall || current.kind == .forceUninstall)
        else { return }
        let now = ContinuousClock.now
        let lastStepMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        let totalMs = operationStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        let isForce = (report.mode == .force)

        var steps = current.steps
        for idx in steps.indices {
            guard let stage = RuntimeUninstallStage(rawValue: idx) else { continue }
            let wasSkipped: Bool = switch stage {
            case .terminatingProcesses, .removingRuntimeBundle:
                !isForce && !selection.removeRuntimeBundleAndStaging
            case .removingRuntimeState:
                !isForce && !selection.removeRuntimeStateFiles
            case .verifyingClean:
                false
            }
            let detail: String? = switch stage {
            case .terminatingProcesses:
                wasSkipped ? l10n.stepDetailSkipped : {
                    let count = report.terminatedPIDs.count + report.forceKilledPIDs.count
                    return count > 0 ? "\(count) PID" : nil
                }()
            case .removingRuntimeBundle:
                wasSkipped ? l10n.stepDetailSkipped : (report.freedBytes > 0
                    ? ByteCountFormatter.string(fromByteCount: Int64(min(report.freedBytes, UInt64(Int64.max))), countStyle: .file)
                    : nil)
            case .removingRuntimeState:
                wasSkipped ? l10n.stepDetailSkipped : nil
            case .verifyingClean:
                l10n.stepDetailClean
            }
            let duration = (idx == activeUninstallStageIndex) ? lastStepMs : steps[idx].durationMs
            steps[idx] = OperationStepItem(
                id: steps[idx].id,
                title: steps[idx].title,
                status: wasSkipped ? .skipped : .succeeded,
                detail: detail ?? steps[idx].detail,
                durationMs: duration
            )
        }

        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: steps,
            isFinished: true,
            succeeded: true,
            totalDurationMs: totalMs,
            failureSummary: nil
        )
        scheduleOperationAutoDismiss(after: .milliseconds(3200))
    }

    private func failUninstallOperation(
        at index: Int,
        message: String,
        canEscalateToForceUninstall: Bool = false
    ) {
        guard let current = activeOperation,
              (current.kind == .uninstall || current.kind == .forceUninstall)
        else { return }
        let now = ContinuousClock.now
        let stepMs = stepStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }
        let totalMs = operationStartInstant.map { Self.elapsedMilliseconds(since: $0, to: now) }

        var steps = current.steps
        if index >= 0 && index < steps.count {
            steps[index] = OperationStepItem(
                id: steps[index].id,
                title: steps[index].title,
                status: .failed,
                detail: message,
                durationMs: stepMs
            )
        }
        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: steps,
            isFinished: true,
            succeeded: false,
            totalDurationMs: totalMs,
            failureSummary: message,
            canEscalateToForceUninstall: canEscalateToForceUninstall
        )
        cancelOperationAutoDismiss()
    }

    @discardableResult
    private func beginLaunchOperation(l10n: L10n) -> UInt64 {
        prepareOperationAutoDismissForNewRun()
        activeOperationID &+= 1
        let now = ContinuousClock.now
        operationStartInstant = now
        stepStartInstant = now

        let steps = [
            OperationStepItem(id: "launch-conflict", title: l10n.stepLaunchConflictCheck, status: .running),
            OperationStepItem(id: "launch-gate", title: l10n.stepLaunchGateProbe, status: .pending),
            OperationStepItem(id: "launch-runtime", title: l10n.stepLaunchRuntimeCheck, status: .pending),
            OperationStepItem(id: "launch-spawn", title: l10n.stepLaunchSpawn, status: .pending),
            OperationStepItem(id: "launch-liveness", title: l10n.stepLaunchLiveness, status: .pending)
        ]
        activeOperation = AntigravityOperationRun(kind: .launch, steps: steps)
        return activeOperationID
    }

    private func updateOperationStep(
        index: Int,
        status: OperationStepStatus,
        detail: String? = nil,
        durationMs: Int? = nil
    ) {
        guard let current = activeOperation,
              !current.isFinished,
              index >= 0 && index < current.steps.count
        else { return }
        if status == .running && current.steps[index].status != .running {
            stepStartInstant = ContinuousClock.now
        }
        var steps = current.steps
        steps[index] = OperationStepItem(
            id: steps[index].id,
            title: steps[index].title,
            status: status,
            detail: detail ?? steps[index].detail,
            durationMs: durationMs ?? steps[index].durationMs
        )
        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: steps,
            isFinished: current.isFinished,
            succeeded: current.succeeded,
            totalDurationMs: current.totalDurationMs,
            failureSummary: current.failureSummary
        )
    }

    private func finishOperation(succeeded: Bool, failureSummary: String? = nil) {
        guard let current = activeOperation else { return }
        let totalMs = operationStartInstant.map { Self.elapsedMilliseconds(since: $0) }
        activeOperation = AntigravityOperationRun(
            kind: current.kind,
            steps: current.steps,
            isFinished: true,
            succeeded: succeeded,
            totalDurationMs: totalMs,
            failureSummary: failureSummary
        )
        if succeeded {
            scheduleOperationAutoDismiss(after: .milliseconds(3200))
        } else {
            cancelOperationAutoDismiss()
        }
    }

    private func prepareOperationAutoDismissForNewRun() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        guard enableIO else {
            operationAutoDismissState = .inactive
            return
        }
        if activeOperation != nil,
           operationAutoDismissState == .pausedByHover || operationAutoDismissState == .hoveredWhileRunning {
            operationAutoDismissState = .hoveredWhileRunning
        } else {
            operationAutoDismissState = .inactive
        }
    }

    private func scheduleOperationAutoDismiss(after delay: Duration, forceStart: Bool = false) {
        autoDismissTask?.cancel()
        autoDismissTask = nil

        guard enableIO else {
            operationAutoDismissState = .inactive
            return
        }
        guard let operation = activeOperation, operation.isFinished, operation.succeeded else {
            operationAutoDismissState = .inactive
            return
        }

        if !forceStart {
            switch operationAutoDismissState {
            case .hoveredWhileRunning, .pausedByHover:
                operationAutoDismissState = .pausedByHover
                return
            case .inactive, .countdown:
                break
            }
        }

        operationAutoDismissState = .countdown
        autoDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            guard self.operationAutoDismissState == .countdown else { return }
            guard let current = self.activeOperation, current.isFinished, current.succeeded else {
                self.cancelOperationAutoDismiss()
                return
            }
            self.autoDismissTask = nil
            self.operationAutoDismissState = .inactive
            self.activeOperation = nil
        }
    }

    private func cancelOperationAutoDismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        operationAutoDismissState = .inactive
    }

    private static func elapsedMilliseconds(
        since start: ContinuousClock.Instant,
        to end: ContinuousClock.Instant = .now
    ) -> Int {
        let duration = start.duration(to: end)
        let ms = Int64(duration.components.seconds) * 1000 + duration.components.attoseconds / 1_000_000_000_000_000
        return max(0, Int(ms))
    }

    private func handleRebuildStageProgress(
        _ reportedStage: RuntimeBuildStage,
        operationID: UInt64,
        updateActivityState: Bool
    ) {
        guard operationID == activeOperationID, activeOperation?.isFinished == false else { return }
        logApp(.debug, category: .runtime, "Runtime copy rebuild stage: \(reportedStage)")
        while case .rebuilding(_, let currentStage, _) = buildMachine.state, currentStage < reportedStage {
            _ = buildMachine.transition(event: .stageSucceeded)
        }
        if updateActivityState {
            advanceBuildOperation(to: reportedStage)
            if case .rebuilding(let mode, _) = activityState {
                activityState = .rebuilding(mode: mode, stage: reportedStage)
            }
        }
    }

    private func resolveBuildFailureIndex(for error: any Error) -> Int {
        if case RuntimeBuilderError.stageFailed(let stage, _) = error,
           let idx = activeBuildStages.firstIndex(of: stage) {
            return idx
        }
        return activeBuildStageIndex
    }

    private func resolveUninstallFailureIndex(for error: any Error) -> Int {
        if let maintenanceError = error as? RuntimeMaintenanceError {
            switch maintenanceError {
            case .processesStillRunning:
                return RuntimeUninstallStage.terminatingProcesses.rawValue
            case .verificationFailed:
                return RuntimeUninstallStage.verifyingClean.rawValue
            case .pathGuardRejected, .symlinkEscapeDetected, .removalFailed:
                return max(activeUninstallStageIndex, RuntimeUninstallStage.removingRuntimeBundle.rawValue)
            }
        }
        return activeUninstallStageIndex
    }

    private static func isForceUninstallRecoverable(_ error: any Error) -> Bool {
        if let maintenanceError = error as? RuntimeMaintenanceError {
            switch maintenanceError {
            case .processesStillRunning, .symlinkEscapeDetected, .removalFailed, .verificationFailed:
                return true
            case .pathGuardRejected:
                return false
            }
        }
        if case RuntimeBuilderError.stageFailed(.purgingExisting, _) = error {
            return true
        }
        return false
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
