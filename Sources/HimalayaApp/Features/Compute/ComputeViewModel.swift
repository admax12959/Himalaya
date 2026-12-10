import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

// MARK: - Backend Factory & Explicit View-Layer Enums

public enum ComputeBackendFactory {
    /// `customColabPath` is the persisted user-chosen CLI (see `ComputeViewModel.persistedCustomColabPath(paths:)`); `nil` means auto-discovery.
    public static func makeDefaultService(paths: AppSupportPaths, customColabPath: String? = nil, proxyConfigProvider: @escaping @Sendable () -> ProxyConfig) -> any ComputeBackendService {
        LiveComputeBackendService(proxyConfigProvider: proxyConfigProvider, logCenter: .shared, appSupportPaths: paths, customColabPath: customColabPath)
    }
}

public enum ComputeRoute: Equatable, Sendable { case stage, configCenter }

public enum ComputeSheetPresentation: Identifiable, Equatable, Sendable {
    case oauth(reauthorizingAccountID: String?), secretEditor(ComputeSecretKind), stopConfirmation, unknownVRAMConfirmation, switchAccount(ComputeAccountSummary), removeAccount(ComputeAccountSummary)
    case toolchainManager
    public var id: String {
        switch self {
        case .oauth(let id): "oauth-\(id ?? "new")"
        case .secretEditor(let k): "secret-\(k.rawValue)"
        case .stopConfirmation: "stop-confirm"
        case .unknownVRAMConfirmation: "unknown-vram-confirm"
        case .switchAccount(let a): "switch-\(a.id)"
        case .removeAccount(let a): "remove-\(a.id)"
        case .toolchainManager: "toolchain-manager"
        }
    }
}

public enum ComputeOAuthDialogPhase: Equatable, Sendable { case idle, requestingURL, awaitingCode(url: URL, sessionToken: String), submittingCode(url: URL), failed(message: String) }
public enum ComputeFooterNotice: Equatable, Sendable { case none, cancelledNoCharge, cancelledReattachDetached, errorMessage(String) }
public enum ComputeRenewalPhase: Equatable, Sendable { case idle, renewing, confirmed }
public enum ComputeSecretRemovePhase: Equatable, Sendable { case idle, confirming(ComputeSecretKind) }
public enum CodingAgentActionPhase: Equatable, Sendable { case idle, importing, cleaning, copiedCodexCommand }
public enum ComputeConfigSheetActionPhase: Equatable, Sendable { case idle, submitting, failed(summary: String, details: String?) }
public enum ComputeUsageRefreshPhase: Equatable, Sendable { case idle, refreshing }
public enum ComputeArtifactSyncPhase: Equatable, Sendable { case idle, syncing, synced(lastResult: ComputeArtifactSyncResult), failed(detail: String) }

public enum ComputeKernelHeartbeatPhase: Equatable, Sendable {
    case idle, active(lastBeatAt: Date?, beatCount: Int), degraded(lastBeatAt: Date?, beatCount: Int, detail: String)
    public var lastBeatAt: Date? { switch self { case .idle: nil; case .active(let at, _), .degraded(let at, _, _): at } }
    public var beatCount: Int { switch self { case .idle: 0; case .active(_, let c), .degraded(_, let c, _): c } }
}

public struct ComputeInlineError: Equatable, Sendable {
    public let summary: String; public let details: String?
    public init(summary: String, details: String? = nil) { self.summary = summary; self.details = details }
}

// MARK: - Isolated High-Frequency Telemetry Model (1Hz / 4Hz — P1)

@MainActor
@Observable
public final class ComputeLiveTelemetryModel {
    public internal(set) var liveElapsedSeconds: Int = 0
    public internal(set) var liveBilledCostCU: Double = 0.0
    public internal(set) var workloadProgress: ComputeWorkloadProgress?
    public internal(set) var modelSwapProgress: ComputeWorkloadProgress?
    public internal(set) var driveRemainingSeconds: Int = 0
    public internal(set) var sniperRemainingSeconds: Int = 0
    public init() {}
    public func resetForNewRun() {
        liveElapsedSeconds = 0; liveBilledCostCU = 0.0; workloadProgress = nil; modelSwapProgress = nil; driveRemainingSeconds = 0; sniperRemainingSeconds = 0
    }
}

// MARK: - Internal Concurrency Utilities (TaskBag & 4Hz ProgressThrottleGate)

@MainActor
private final class ComputeTaskBag {
    enum Slot: Hashable {
        case pipeline, meterTimer, kernelHeartbeat, artifactSyncLoop, manualArtifactSync, driveCountdown, sniperTick
        case driveRequest, sshTunnel, cloudflareExposure, diagnosticCopyHitstop, hfSearch, popoverTimer, balanceHoverTimer
        case hitstopTimer, receiptTimer, readyConfirmTimer, portDebounce, renewalConfirm, extendWatchdog, secretRemoveTimer
        case oauth, configSheetAction, proxyRefresh, manualUsageRefresh, persistDebounce, activeBootstrap, orphanBulkTimer
        case orphanSettledTimer, codingAgent, codexCopyHitstop, activeModelSwap, modelSwapHitstop
        case toolchainLaunch, toolchainPoll, toolchainActivation, toolchainFinalize, toolchainRoute, toolchainRecheck
        case toolchainPurge, toolchainPurgeTimeout, toolchainCustomPath
    }
    enum KeyedSlot: Hashable { case check(ComputeCheckItemID), orphanRowTimer(String), orphanStop(String), secretRemove(ComputeSecretKind) }

    private var single: [Slot: Task<Void, Never>] = [:]
    private var keyed: [KeyedSlot: Task<Void, Never>] = [:]

    func task(for slot: Slot) -> Task<Void, Never>? { single[slot] }
    func has(_ slot: Slot) -> Bool { single[slot] != nil }
    func set(_ slot: Slot, task: Task<Void, Never>) { single[slot]?.cancel(); single[slot] = task }
    func clearIfMatching(_ slot: Slot, task: Task<Void, Never>) { if single[slot] == task { single[slot] = nil } }
    func cancel(_ slot: Slot) { single.removeValue(forKey: slot)?.cancel() }
    func setKeyed(_ key: KeyedSlot, task: Task<Void, Never>) { keyed[key]?.cancel(); keyed[key] = task }
    func cancelKeyed(_ key: KeyedSlot) { keyed.removeValue(forKey: key)?.cancel() }
    func removeKeyedWithoutCancel(_ key: KeyedSlot) { keyed.removeValue(forKey: key) }

    func after(_ slot: Slot, ms: Int, action: @escaping @MainActor () -> Void) {
        let clamped = max(1, ms)
        set(slot, task: Task { try? await Task.sleep(for: .milliseconds(clamped)); guard !Task.isCancelled else { return }; action() })
    }

    func cancelAllChecks() { for key in Array(keyed.keys) { if case .check = key { keyed.removeValue(forKey: key)?.cancel() } } }
    func cancelAll() {
        for t in single.values { t.cancel() }; single.removeAll()
        for t in keyed.values { t.cancel() }; keyed.removeAll()
    }
}

private final class ComputeProgressThrottleGate: Sendable {
    struct State: Sendable { var stage: ComputeWorkloadStage?; var oldServerStopped: Bool; var lastEmitNs: UInt64 }
    private let lock: OSAllocatedUnfairLock<State>
    init(initialOldServerStopped: Bool = false) {
        self.lock = OSAllocatedUnfairLock(initialState: State(stage: nil, oldServerStopped: initialOldServerStopped, lastEmitNs: 0))
    }
    func evaluate(progress: ComputeWorkloadProgress, trackOldStopped: Bool = false, mappedSwapStage: ColabModelSwapMachine.Stage? = nil) -> (shouldForward: Bool, oldStopped: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds, hasVRAM = (progress.measuredVRAMGB ?? 0) > 0
        return lock.withLock { g in
            let nextOld = trackOldStopped ? (g.oldServerStopped || progress.oldServerStopped || (mappedSwapStage != nil && mappedSwapStage != .downloading)) : g.oldServerStopped
            let changed = nextOld != g.oldServerStopped || g.stage != progress.stage
            g.oldServerStopped = nextOld
            if hasVRAM || changed || progress.fractionCompleted >= 1.0 || now &- g.lastEmitNs >= 250_000_000 {
                g.stage = progress.stage; g.lastEmitNs = now; return (true, nextOld)
            }
            return (false, nextOld)
        }
    }
    func snapshot() -> State { lock.withLock { $0 } }
}

private final class ComputeWakeObserverBox: @unchecked Sendable {
    private struct TokenHolder: @unchecked Sendable { let raw: any NSObjectProtocol }
    private let lock = OSAllocatedUnfairLock<TokenHolder?>(initialState: nil)
    private let center: NotificationCenter
    init(center: NotificationCenter = NSWorkspace.shared.notificationCenter) { self.center = center }
    func install(_ token: any NSObjectProtocol) {
        let holder = TokenHolder(raw: token)
        if let prev = lock.withLock({ cur -> TokenHolder? in let old = cur; cur = holder; return old }) {
            center.removeObserver(prev.raw)
        }
    }
    func invalidate() {
        if let prev = lock.withLock({ cur -> TokenHolder? in let old = cur; cur = nil; return old }) {
            center.removeObserver(prev.raw)
        }
    }
    deinit { invalidate() }
}

// MARK: - ComputeViewModel

@MainActor
@Observable
public final class ComputeViewModel {
    // MARK: Dependencies & Authoritative FSMs
    public let proxyHub: ProxyHubViewModel
    private let backend: any ComputeBackendService
    private let codingAgentManager: any CodingAgentBindingManaging
    private let activityController: any SystemActivityAsserting
    private let paths: AppSupportPaths
    private let logCenter: AppLogCenter
    private let l10nProvider: @MainActor () -> L10n
    private let enableIO: Bool
    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "com.himalaya.compute.history")

    public private(set) var pipelineMachine = ColabPipelineMachine()
    public private(set) var tunnelMachine = ColabTunnelMachine()
    @ObservationIgnored private var _driveConsentMachine = ColabDriveConsentMachine()
    private var driveConsentPhaseRevision: UInt64 = 0
    public private(set) var preflightCheckMachine = ComputePreflightCheckMachine()
    public private(set) var orphanBannerMachine = OrphanInstancesBannerMachine()
    public private(set) var stageUXMachine = ComputeStageUXMachine()
    public private(set) var modelSwapMachine = ColabModelSwapMachine()
    @ObservationIgnored private var _sniperMachine = ComputeSniperMachine()
    private var sniperPhaseRevision: UInt64 = 0
    public private(set) var sniperWaitTotalSeconds: Int = 0
    public var sniperMachine: ComputeSniperMachine { _ = sniperPhaseRevision; return _sniperMachine }
    public var driveConsentMachine: ColabDriveConsentMachine { _ = driveConsentPhaseRevision; return _driveConsentMachine }
    public let telemetry = ComputeLiveTelemetryModel()

    // MARK: Navigation, Sheet & Draft State
    public var activeRoute: ComputeRoute = .stage
    public var selectedConfigPane: ComputeConfigPane = .account
    public var activeSheet: ComputeSheetPresentation? {
        didSet {
            guard activeSheet != oldValue else { return }
            if activeSheet == nil { pendingUnknownVRAMAction = .startRun }
            tasks.cancel(.configSheetAction); configSheetActionGeneration &+= 1
            if configSheetActionPhase != .idle { configSheetActionPhase = .idle }
            if oldValue == .toolchainManager { handleToolchainSheetDismissed() }
        }
    }
    public var oauthPhase: ComputeOAuthDialogPhase = .idle
    public var footerNotice: ComputeFooterNotice = .none
    public var renewalPhase: ComputeRenewalPhase = .idle
    public var secretRemovePhase: ComputeSecretRemovePhase = .idle
    public static let configCheckFreshnessSeconds: TimeInterval = 300
    public private(set) var configSheetActionPhase: ComputeConfigSheetActionPhase = .idle
    public private(set) var usageRefreshPhase: ComputeUsageRefreshPhase = .idle
    public private(set) var configCenterInlineError: ComputeInlineError?
    public private(set) var lastConfigCheckedAt: Date?
    public private(set) var hfSearchQuery: String = ""
    public private(set) var hfSearchResults: [ComputeHFModelSearchItem] = []
    public private(set) var isSearchingHFModels: Bool = false
    public private(set) var hfSearchError: String?

    public var draftConfig: ComputeDraftConfig = ComputeDraftConfig.defaultConfig(for: .llm) {
        didSet {
            guard draftConfig != oldValue else { return }
            if draftConfig.accelerator != oldValue.accelerator { cachedSniperBestHoursSummary = nil }
            if !isRestoringPersistedState { schedulePersistState() }
        }
    }
    public var guardsConfig: ComputeGuardsConfig = ComputeGuardsConfig() {
        didSet { if !isRestoringPersistedState && guardsConfig != oldValue { schedulePersistState() } }
    }
    public var artifactSyncConfig: ComputeArtifactSyncConfig = ComputeArtifactSyncConfig() {
        didSet {
            guard artifactSyncConfig != oldValue else { return }
            if artifactSyncConfig.localBaseDirectoryPath != oldValue.localBaseDirectoryPath { cachedArtifactBaseDisplayPath = nil }
            guard !isRestoringPersistedState else { return }
            schedulePersistState(); reconcileArtifactSyncLoopWithConfigChange()
        }
    }
    public var agentPreferences: CodingAgentBindingPreferences = CodingAgentBindingPreferences() {
        didSet { if !isRestoringPersistedState && agentPreferences != oldValue { schedulePersistState() } }
    }
    public var immediateAutoRetryEnabled: Bool = false {
        didSet { if !isRestoringPersistedState && immediateAutoRetryEnabled != oldValue { schedulePersistState() } }
    }
    public var sniperScheduleConfig: SniperScheduleConfig = SniperScheduleConfig() {
        didSet { if !isRestoringPersistedState && sniperScheduleConfig != oldValue { schedulePersistState() } }
    }
    public private(set) var sniperTelemetry: SniperTelemetryRingBuffer = SniperTelemetryRingBuffer() { didSet { cachedSniperBestHoursSummary = nil } }
    public private(set) var activeExecutionConfig: ComputeDraftConfig?
    public private(set) var activeRunMaxRunMinutesOverride: Int?
    private var activeRunInitialMaxRunMinutes: Int?
    public private(set) var wasAcquiredBySniper: Bool = false
    public var effectiveExecutionConfig: ComputeDraftConfig { activeExecutionConfig ?? draftConfig }

    public private(set) var savedCustomModels: [ComputeCustomModelEntry] = [] { didSet { rebuildSavedCustomModelsIndex() } }
    public private(set) var favoriteModelKeys: [String] = [] { didSet { favoriteModelKeySet = Set(favoriteModelKeys) } }
    public private(set) var codingAgentStatuses: [CodingAgentKind: CodingAgentBindingState] = [:]
    public private(set) var codingAgentActionPhase: CodingAgentActionPhase = .idle
    public private(set) var lastStopCleanedAgentCount: Int = 0
    public private(set) var accounts: [ComputeAccountSummary] = []
    @ObservationIgnored public private(set) var usageSnapshot: ComputeUsageSnapshot?
    public private(set) var externalSessionsByEndpoint: [String: ColabServerSession] = [:]
    @ObservationIgnored public private(set) var detachedManagedEndpoints: Set<String> = []
    public private(set) var recentRuns: [ComputeRunHistoryEntry] = []
    public private(set) var secretMetadata: [ComputeSecretKind: ComputeSecretMetadata] = [:]
    public private(set) var toolchainReport: ComputeToolchainReport?
    public private(set) var customModelsByID: [String: ComputeModelSpec] = [:]

    // MARK: Colab Toolchain Lifecycle (single canvas FSM + network route + persisted custom CLI path)
    public private(set) var toolchainMachine = ColabToolchainSetupMachine(canvas: .install(isReinstallAfterUninstall: false, uvAlreadyPresent: false))
    public private(set) var toolchainRoute: ColabToolchainPreflightRoute = .unconfigured
    /// Why the last requested toolchain mutation was refused (shown as a gentle hint; never offers a force-stop).
    public private(set) var toolchainMutationBlockReason: ComputeToolchainMutationBlockReason?
    public private(set) var isToolchainLaunching = false
    public private(set) var isToolchainRechecking = false
    public private(set) var toolchainCustomPathError: String?
    /// User-chosen `colab` executable; `nil` = automatic discovery. Persisted with the other compute preferences.
    public private(set) var customColabPath: String? {
        didSet { if !isRestoringPersistedState && customColabPath != oldValue { schedulePersistState() } }
    }

    // MARK: Active Run Telemetry & Port Input Draft
    public var portInputDraft: String = "8000"
    @ObservationIgnored public private(set) var activeSessionName: String?
    @ObservationIgnored public private(set) var pendingAllocationSessionName: String?
    public private(set) var activeMeasuredVRAMGB: Double?
    public private(set) var activeAllocationAccelerator: ColabAccelerator?
    public private(set) var activeTunnelHandle: ComputeTunnelHandle?
    public private(set) var activePublicExposure: ComputePublicExposureHandle?
    public private(set) var activeDriveChallenge: ComputeDriveMountChallenge?
    public private(set) var runStartedAt: Date?
    @ObservationIgnored public private(set) var billingStartedAt: Date?
    public private(set) var watchdogDeadlineAt: Date?
    public private(set) var lastSavedToDriveAt: Date?
    public private(set) var lastErrorDetails: String?
    public private(set) var lastSSHErrorDetails: String?
    public private(set) var lastCloudflareErrorDetails: String?
    public private(set) var modelSwapLastErrorDetails: String?
    @ObservationIgnored public private(set) var diagnosticTimeline: [ComputeDiagnosticTimelineEntry] = []
    public private(set) var isDiagnosticBundleCopied: Bool = false
    public private(set) var lastAllocationError: ComputeBackendError?
    @ObservationIgnored public private(set) var activeTakeoverOriginSession: ColabServerSession?
    public private(set) var kernelHeartbeatPhase: ComputeKernelHeartbeatPhase = .idle
    public private(set) var artifactSyncPhase: ComputeArtifactSyncPhase = .idle
    @ObservationIgnored public private(set) var activeArtifactSyncLocalDirectoryPath: String?
    public private(set) var sessionSyncedArtifactsCount: Int = 0
    public private(set) var sessionSyncedArtifactsBytes: Int64 = 0

    public var workloadProgress: ComputeWorkloadProgress? { telemetry.workloadProgress }
    public var modelSwapProgress: ComputeWorkloadProgress? { telemetry.modelSwapProgress }
    public var liveElapsedSeconds: Int { telemetry.liveElapsedSeconds }
    public var liveBilledCostCU: Double { telemetry.liveBilledCostCU }
    public var driveRemainingSeconds: Int { telemetry.driveRemainingSeconds }
    public var sniperRemainingSeconds: Int { telemetry.sniperRemainingSeconds }

    // MARK: Unobserved Internal Tasks, Generations & O(1) Caches
    @ObservationIgnored private let tasks = ComputeTaskBag()
    @ObservationIgnored private let wakeObserverBox = ComputeWakeObserverBox()
    @ObservationIgnored private var customModelLookupTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var favoriteModelKeySet: Set<String> = []
    @ObservationIgnored private var savedCustomModelsByKey: [String: ComputeCustomModelEntry] = [:]
    @ObservationIgnored private var cachedSniperBestHoursSummary: [SniperHourWinRateSummary]?
    @ObservationIgnored private var cachedArtifactBaseDisplayPath: String?
    @ObservationIgnored private var preAllocationKnownEndpoints: Set<String> = []
    @ObservationIgnored private var hasCompletedInitialSessionScan: Bool = false
    @ObservationIgnored private var preAllocationHadBaselineSessionScan: Bool = false
    @ObservationIgnored private var pendingAllocationAccelerator: ColabAccelerator?
    @ObservationIgnored private var meterTimerGeneration: UInt64 = 0
    @ObservationIgnored private var kernelHeartbeatGeneration: UInt64 = 0
    @ObservationIgnored private var kernelHeartbeatRunID: UInt64 = 0
    @ObservationIgnored private var isArtifactSyncInFlight: Bool = false
    @ObservationIgnored private var lastTimelineStageTimestamp: Date?
    @ObservationIgnored private var codingAgentGeneration: UInt64 = 0
    @ObservationIgnored private var lastPublishedCodingAgentDescriptor: CodingAgentEndpointDescriptor?
    @ObservationIgnored private var oauthGeneration: UInt64 = 0
    @ObservationIgnored private var configSheetActionGeneration: UInt64 = 0
    @ObservationIgnored private var secretMutationGeneration: [ComputeSecretKind: UInt64] = [:]
    @ObservationIgnored private var hfSearchGeneration: UInt64 = 0
    @ObservationIgnored private var usageRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var envRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var proxyRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var isActiveRunExternalTakeover: Bool = false
    @ObservationIgnored private var hasBootstrappedOnce = false
    @ObservationIgnored private var hasLoadedPersistedState = false
    @ObservationIgnored private var hasPendingPersist = false
    @ObservationIgnored private var isRestoringPersistedState = false
    @ObservationIgnored private var managedSessionCacheByEndpoint: [String: ColabServerSession] = [:]
    @ObservationIgnored private var sniperConfirmedUnknownVRAM = false
    @ObservationIgnored private var isSniperLaunchInFlight = false
    @ObservationIgnored private var activeRunOriginatesFromSniper = false
    @ObservationIgnored private var lastPreflightBlockedReason: ComputeBlockReason?
    @ObservationIgnored private var pendingUnknownVRAMAction: PendingUnknownVRAMAction = .startRun
    @ObservationIgnored internal var sniperTickDuration: Duration = .seconds(1)
    @ObservationIgnored internal var clockProvider: @Sendable () -> Date = { Date() }
    @ObservationIgnored internal var jitterUnitProvider: @Sendable () -> Double = { Double.random(in: 0.0...1.0) }
    @ObservationIgnored internal var calendar: Calendar = .current
    @ObservationIgnored internal var kernelHeartbeatInterval: Duration = .seconds(480)
    @ObservationIgnored internal var meterTickInterval: Duration = .seconds(1)
    @ObservationIgnored internal var artifactSyncIntervalOverride: Duration?
    @ObservationIgnored internal var toolchainTickInterval: Duration = .seconds(1)
    @ObservationIgnored internal var toolchainHeadProbe: ColabToolchainInstallerService.HeadProbe = ColabToolchainInstallerService.defaultHeadProbe
    @ObservationIgnored internal var toolchainTerminalOpener: TerminalScriptLauncher.TerminalOpener?
    @ObservationIgnored internal var toolchainPurgeTimeoutMs: Int = 30_000
    @ObservationIgnored private var toolchainMirrorConfirmed = false
    @ObservationIgnored private var toolchainRouteGeneration: UInt64 = 0
    @ObservationIgnored private var toolchainRecheckGeneration: UInt64 = 0
    @ObservationIgnored private var activeToolchainRun: ToolchainRunContext?
    @ObservationIgnored private var isToolchainPollInFlight = false
    @ObservationIgnored private let toolchainActivationObserverBox = ComputeWakeObserverBox(center: .default)
    private struct ToolchainRunContext { let runID: String; let operation: ColabToolchainOperationKind; var didRefreshAccounts: Bool }
    private static let sharedCalendar = Calendar.autoupdatingCurrent
    private enum PendingUnknownVRAMAction: Sendable, Equatable { case startRun, startWindowedSniper, startImmediateSniper }

    public init(
        proxyHub: ProxyHubViewModel, backend: any ComputeBackendService,
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager(),
        paths: AppSupportPaths = AppSupportPaths(), logCenter: AppLogCenter = .shared,
        enableIO: Bool = true, l10nProvider: @escaping @MainActor () -> L10n = { L10n(.system) },
        initialRecentRuns: [ComputeRunHistoryEntry] = [], activityController: (any SystemActivityAsserting)? = nil
    ) {
        self.proxyHub = proxyHub; self.backend = backend; self.codingAgentManager = codingAgentManager
        self.activityController = activityController ?? SystemActivityAssertionManager()
        self.paths = paths; self.logCenter = logCenter; self.enableIO = enableIO
        self.l10nProvider = l10nProvider; self.recentRuns = initialRecentRuns
        self.portInputDraft = String(draftConfig.localPort)
        let token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.reconcileSniperClock() }
        }
        wakeObserverBox.install(token)
    }

    deinit { wakeObserverBox.invalidate(); toolchainActivationObserverBox.invalidate() }

    private func rebuildSavedCustomModelsIndex() {
        var map: [String: ComputeCustomModelEntry] = [:]; map.reserveCapacity(savedCustomModels.count)
        for entry in savedCustomModels {
            let key = "\(entry.recipe.rawValue):\(entry.repoID)"; if map[key] == nil { map[key] = entry }
        }
        savedCustomModelsByKey = map
    }

    // MARK: - Derived Domain Projections (Pure Computed Properties)

    public var activeAccount: ComputeAccountSummary? { accounts.first(where: \.isActive) ?? accounts.first }
    public var hasHFToken: Bool { secretMetadata[.huggingFace]?.isPresent == true }
    public var hasCFToken: Bool { secretMetadata[.cloudflareTunnel]?.isPresent == true }

    private func resolveModelSpec(recipe: ComputeRecipe, modelID: String, customRepoID: String?, fallbackDisplayName: String? = nil) -> ComputeModelSpec? {
        guard let customRepo = customRepoID, !customRepo.isEmpty else { return ComputeModelCatalog.model(id: modelID) }
        let friendlyName = customModelEntry(repoID: customRepo, recipe: recipe)?.displayName
            ?? fallbackDisplayName.flatMap { $0.isEmpty ? nil : $0 } ?? ComputeCustomModelEntry.defaultDisplayName(for: customRepo)
        if let fetched = customModelsByID[customRepo] {
            return ComputeModelSpec(id: fetched.id, recipe: recipe, displayName: friendlyName, hfRepoID: fetched.hfRepoID ?? customRepo, requiresHFToken: fetched.requiresHFToken, weightsGBByQuant: fetched.weightsGBByQuant, kvCacheGB: fetched.kvCacheGB)
        }
        return ComputeModelSpec(id: customRepo, recipe: recipe, displayName: friendlyName, hfRepoID: customRepo, requiresHFToken: false, weightsGBByQuant: nil, kvCacheGB: nil)
    }

    public func modelSpec(for config: ComputeDraftConfig) -> ComputeModelSpec? { resolveModelSpec(recipe: config.recipe, modelID: config.modelID, customRepoID: config.customModelRepoID) }
    public func modelSpec(for target: ComputeModelSwapTarget) -> ComputeModelSpec? { resolveModelSpec(recipe: target.recipe, modelID: target.modelID, customRepoID: target.customModelRepoID, fallbackDisplayName: target.displayName) }
    public var currentModelSpec: ComputeModelSpec? { modelSpec(for: draftConfig) }
    public var activeExecutionModelSpec: ComputeModelSpec? { modelSpec(for: effectiveExecutionConfig) }
    public var currentVRAMEstimate: ComputeVRAMEstimate { ComputeVRAMEstimator.estimate(config: effectiveExecutionConfig, model: activeExecutionModelSpec, actualMeasuredVRAMGB: activeMeasuredVRAMGB) }
    public var canHotSwapModelInCurrentState: Bool { pipelineMachine.isRunning && effectiveExecutionConfig.recipe.supportsModelHotSwap && !pipelineMachine.isCanceling }
    public var isModelHotSwapInFlight: Bool { modelSwapMachine.isBusy }
    public var effectiveHotSwapVRAMCapacityGB: Double {
        if let m = activeMeasuredVRAMGB, m.isFinite, m > 0 { return m }
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        return effectiveExecutionConfig.effectiveRequire80GB ? gpu.nominalVRAMGB : gpu.conservativeWorstCaseVRAMGB
    }
    public var compatibleSniperLadder: [SniperCandidate] {
        SniperCandidate.buildCompatibleLadder(from: draftConfig, model: currentModelSpec, allowFallbackTiers: sniperScheduleConfig.allowFallbackTiers, allowRelaxHighMem: sniperScheduleConfig.allowRelaxHighMem)
    }
    public var sniperBestHoursSummary: [SniperHourWinRateSummary] {
        access(keyPath: \.sniperTelemetry)
        access(keyPath: \.draftConfig)
        if let cached = cachedSniperBestHoursSummary { return cached }
        let specific = sniperTelemetry.bestHours(for: draftConfig.accelerator, minSamples: 3, limit: 3)
        let result = specific.isEmpty ? sniperTelemetry.bestHours(for: nil, minSamples: 3, limit: 3) : specific
        cachedSniperBestHoursSummary = result; return result
    }
    public var requiresPySocksForProxy: Bool { proxyHub.config.routingMode == .externalProxy && proxyHub.config.portMode == .socks5Only }
    public var isNetworkOnlineForCompute: Bool {
        proxyHub.config.routingMode == .direct || (proxyHub.probeState.report?.isHealthy ?? (proxyHub.activeErrorMessage == nil))
    }
    public var portDraftValidationError: ComputePortValidationError? {
        guard let parsed = Int(portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .outOfRange }
        return ComputeDraftConfig.validatePort(parsed)
    }
    public var launchGateVerdict: ComputeLaunchGateVerdict { launchGateVerdict(for: draftConfig) }

    private func launchGateVerdict(for config: ComputeDraftConfig) -> ComputeLaunchGateVerdict {
        var evaluated = config
        if let err = portDraftValidationError { evaluated.localPort = (err == .reservedByColab8080) ? ComputeDraftConfig.forbiddenColabRuntimePort : 0 }
        return ComputeLaunchGateEvaluator.evaluate(ComputeGateInput(
            config: evaluated, model: currentModelSpec, guards: guardsConfig, activeAccount: activeAccount,
            isNetworkOnline: isNetworkOnlineForCompute, requiresPySocksForProxy: requiresPySocksForProxy,
            hasPySocks: toolchainReport?.hasPySocks ?? false, isCLIToolchainAvailable: toolchainReport?.isColabCLIReady ?? false,
            isKeyringUnlocked: toolchainReport?.isKeyringAvailable ?? false, sshKeyStatus: toolchainReport?.sshKeyStatus ?? .missing, hasHFToken: hasHFToken,
            isToolchainMutationInProgress: isToolchainMutationInProgress
        ))
    }

    public var hasConfigProblems: Bool {
        if case .hasProblems = preflightCheckMachine.readinessSummary { return true }
        guard case .blocked(let reason) = launchGateVerdict else { return false }
        switch reason {
        case .cliToolchainUnavailable: return !isFirstRunToolchainMissing
        case .socks5MissingPySocks, .keyringLocked, .noActiveAccount, .accountExpired, .sshKeyUnsupported, .missingHFToken: return true
        case .networkOffline, .toolchainBusy, .invalidPort, .balanceUnknown, .balanceBelowFloor, .insufficientVRAM: return false
        }
    }

    public var sidebarBadgeTone: StatusDotTone? {
        switch pipelineMachine.state {
        case .ready: .green
        case .recoveringTunnel, .channelUnavailable, .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling: .amber
        case .sessionLost: .red
        case .failed: sniperMachine.state.isActive ? .amber : .red
        case .idle, .receipt: (sniperMachine.state.isActive || !orphanBannerMachine.endpoints.isEmpty || orphanBannerMachine.bannerPhase == .scanFailed) ? .amber : nil
        }
    }

    public var externalSessionsOrdered: [ColabServerSession] {
        orphanBannerMachine.endpoints.map { ep in
            externalSessionsByEndpoint[ep] ?? ColabServerSession(
                endpoint: ep, sessionName: nil, accelerator: activeAllocationAccelerator,
                hardwareLabel: activeAllocationAccelerator?.cliFlagValue ?? "GPU", isHighMem: false,
                origin: .unnamedExternal, estimatedCUPerHour: (activeAllocationAccelerator ?? .t4).estimatedCUPerHour,
                ageMinutes: nil, accountID: activeAccount?.id ?? ""
            )
        }
    }
    public var externalTotalCUPerHour: Double { externalSessionsOrdered.reduce(0.0) { $0 + $1.estimatedCUPerHour } }
    public var localSSHAccessURLString: String { "http://127.0.0.1:\(activeTunnelHandle?.localPort ?? effectiveExecutionConfig.localPort)\(effectiveExecutionConfig.recipe.defaultEndpointPath)" }
    public var activeCloudflareAccessURLString: String? {
        guard let pub = activePublicExposure else { return nil }
        var base = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base.isEmpty ? nil : base + effectiveExecutionConfig.recipe.defaultEndpointPath
    }
    public var isUsingCloudflareAsPrimaryEndpoint: Bool { !tunnelMachine.isSSHConnected && tunnelMachine.isCloudflareActive && activeCloudflareAccessURLString != nil }
    public var effectiveAccessURLString: String {
        if tunnelMachine.isSSHConnected { return localSSHAccessURLString }
        if let cfURL = activeCloudflareAccessURLString, tunnelMachine.isCloudflareActive { return cfURL }
        return localSSHAccessURLString
    }
    private var effectiveActiveMaxRunMinutes: Int { activeRunMaxRunMinutesOverride ?? activeRunInitialMaxRunMinutes ?? guardsConfig.maxRunMinutes }
    public var isActiveRunMaxRunUnlimited: Bool { effectiveActiveMaxRunMinutes <= 0 }
    public var effectiveRemainingSeconds: Int? { watchdogDeadlineAt.map { max(0, Int($0.timeIntervalSinceNow)) } }
    public var currentRateCUPerHour: Double { (activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator).estimatedCUPerHour }
    public var installedCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.isInstalled == true } }
    public var importedCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .imported } }
    public var staleCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .staleNeedsCleanup } }
    public var hasStaleCodingAgentBindings: Bool { !pipelineMachine.isRunning && !staleCodingAgents.isEmpty }
    public var codexLaunchCommand: String { "codex -p \(CodingAgentEndpointDescriptor.codexProfileName)" }

    /// CE #5 + Carbon audit P0-1: NEVER fall back to `http://127.0.0.1:<port>` unless `.ready` and SSH is connected; return CF descriptor or `nil`.
    public var activeCodingAgentDescriptor: CodingAgentEndpointDescriptor? {
        let exec = effectiveExecutionConfig
        guard case .ready(_, let ep, _) = pipelineMachine.state, exec.recipe == .llm else { return nil }
        if tunnelMachine.isSSHConnected {
            return CodingAgentEndpointDescriptor.make(endpointID: ep, localPort: activeTunnelHandle?.localPort ?? exec.localPort, config: exec, modelSpec: activeExecutionModelSpec, measuredVRAMGB: activeMeasuredVRAMGB)
        }
        if tunnelMachine.isCloudflareActive, let pub = activePublicExposure {
            var root = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
            while root.hasSuffix("/") { root.removeLast() }
            guard !root.isEmpty else { return nil }
            let ctx = CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: activeMeasuredVRAMGB, accelerator: exec.accelerator)
            let name = activeExecutionModelSpec?.displayName ?? exec.customModelRepoID?.split(separator: "/").last.map(String.init) ?? exec.modelID
            return CodingAgentEndpointDescriptor(
                endpointID: ep, baseURLRoot: root, openAIBaseURL: "\(root)/v1",
                modelAlias: CodingAgentEndpointDescriptor.makeModelAlias(for: exec), modelDisplayName: name,
                contextWindow: ctx, maxTokens: CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: ctx),
                supportsReasoning: CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: exec.modelID, customModelRepoID: exec.customModelRepoID)
            )
        }
        return nil
    }

    // MARK: - Bootstrap, Persistence (Fault-Tolerant Lossy Decoding) & Refresh

    private struct PersistedArmedSniperState: Codable, Sendable, Equatable {
        var schedule: SniperWindowSchedule; var cadence: SniperCadence; var candidates: [SniperCandidate]
        var maxAttempts: Int; var keepMacAwake: Bool; var windowStartAt: Date; var windowEndAt: Date; var confirmedUnknownVRAM: Bool
    }
    private struct LossyDecodable<Element: Decodable>: Decodable {
        let value: Element?; init(from decoder: any Decoder) throws { self.value = try? Element(from: decoder) }
    }
    private struct ComputePersistedState: Codable, Sendable {
        static let currentMetadataCacheVersion = 2
        var draftConfig: ComputeDraftConfig; var guardsConfig: ComputeGuardsConfig; var artifactSyncConfig: ComputeArtifactSyncConfig
        var recentRuns: [ComputeRunHistoryEntry]; var agentPreferences: CodingAgentBindingPreferences
        var savedCustomModels: [ComputeCustomModelEntry]; var favoriteModelKeys: [String]
        var customModelMetadataCache: [String: ComputeModelSpec] = [:]
        var customModelMetadataCacheVersion: Int = currentMetadataCacheVersion
        var autoRetryOnAllocationFailure: Bool; var sniperScheduleConfig: SniperScheduleConfig
        var sniperTelemetry: SniperTelemetryRingBuffer; var armedSniperState: PersistedArmedSniperState?
        var customColabPath: String?

        private enum LegacyKeys: String, CodingKey { case autoRetryInterval }

        init(draftConfig: ComputeDraftConfig, guardsConfig: ComputeGuardsConfig, artifactSyncConfig: ComputeArtifactSyncConfig, recentRuns: [ComputeRunHistoryEntry], agentPreferences: CodingAgentBindingPreferences, savedCustomModels: [ComputeCustomModelEntry], favoriteModelKeys: [String], customModelMetadataCache: [String: ComputeModelSpec] = [:], customModelMetadataCacheVersion: Int = currentMetadataCacheVersion, autoRetryOnAllocationFailure: Bool, sniperScheduleConfig: SniperScheduleConfig, sniperTelemetry: SniperTelemetryRingBuffer, armedSniperState: PersistedArmedSniperState?, customColabPath: String? = nil) {
            self.draftConfig = draftConfig; self.guardsConfig = guardsConfig; self.artifactSyncConfig = artifactSyncConfig
            self.recentRuns = recentRuns; self.agentPreferences = agentPreferences; self.savedCustomModels = savedCustomModels
            self.favoriteModelKeys = favoriteModelKeys; self.customModelMetadataCache = customModelMetadataCache
            self.customModelMetadataCacheVersion = customModelMetadataCacheVersion
            self.autoRetryOnAllocationFailure = autoRetryOnAllocationFailure; self.sniperScheduleConfig = sniperScheduleConfig
            self.sniperTelemetry = sniperTelemetry; self.armedSniperState = armedSniperState
            self.customColabPath = customColabPath
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            draftConfig = try c.decode(ComputeDraftConfig.self, forKey: .draftConfig)
            guardsConfig = try c.decode(ComputeGuardsConfig.self, forKey: .guardsConfig)
            artifactSyncConfig = (try? c.decodeIfPresent(ComputeArtifactSyncConfig.self, forKey: .artifactSyncConfig)) ?? ComputeArtifactSyncConfig()
            recentRuns = ((try? c.decodeIfPresent([LossyDecodable<ComputeRunHistoryEntry>].self, forKey: .recentRuns)) ?? []).compactMap(\.value)
            agentPreferences = (try? c.decodeIfPresent(CodingAgentBindingPreferences.self, forKey: .agentPreferences)) ?? CodingAgentBindingPreferences()
            savedCustomModels = ((try? c.decodeIfPresent([LossyDecodable<ComputeCustomModelEntry>].self, forKey: .savedCustomModels)) ?? []).compactMap(\.value)
            favoriteModelKeys = (try? c.decodeIfPresent([String].self, forKey: .favoriteModelKeys)) ?? []
            let cacheVer = (try? c.decodeIfPresent(Int.self, forKey: .customModelMetadataCacheVersion)) ?? 0
            customModelMetadataCacheVersion = Self.currentMetadataCacheVersion
            var validCache: [String: ComputeModelSpec] = [:]
            for (k, wrapped) in (try? c.decodeIfPresent([String: LossyDecodable<ComputeModelSpec>].self, forKey: .customModelMetadataCache)) ?? [:] {
                guard let spec = wrapped.value, let norm = ComputeCustomModelEntry.normalizedRepoID(k) else { continue }
                if cacheVer < Self.currentMetadataCacheVersion, let weights = spec.weightsGBByQuant, !weights.isEmpty {
                    let vals = weights.values
                    let minW = vals.min() ?? 0
                    let maxW = vals.max() ?? 0
                    let hasTinyWeight = minW <= 3.0
                    let hasRatioAnomaly = minW > 0 && (maxW / minW) > 3.5
                    let q8 = weights[.q8_0], q6 = weights[.q6_K], q4 = weights[.q4_K_M]
                    let isInverted = (q8 != nil && q6 != nil && q8! < q6!)
                        || (q8 != nil && q4 != nil && q8! < q4!)
                        || (q6 != nil && q4 != nil && q6! < q4!)
                    if hasTinyWeight || hasRatioAnomaly || isInverted {
                        // Drop pre-v2 entries that may contain MTP/dflash/sidecar GGUF weights so they refetch cleanly.
                        continue
                    }
                }
                validCache[norm] = spec
            }
            customModelMetadataCache = validCache
            autoRetryOnAllocationFailure = (try? c.decodeIfPresent(Bool.self, forKey: .autoRetryOnAllocationFailure)) ?? false
            if let decoded = try? c.decodeIfPresent(SniperScheduleConfig.self, forKey: .sniperScheduleConfig) {
                sniperScheduleConfig = decoded
            } else if let lc = try? decoder.container(keyedBy: LegacyKeys.self), let i = try? lc.decodeIfPresent(Int.self, forKey: .autoRetryInterval) {
                sniperScheduleConfig = SniperScheduleConfig(cadence: i <= 30 ? .balanced : (i <= 60 ? .steady : .conservative))
            } else if let lc = try? decoder.container(keyedBy: LegacyKeys.self), let s = try? lc.decodeIfPresent(String.self, forKey: .autoRetryInterval) {
                sniperScheduleConfig = SniperScheduleConfig(cadence: (s == "seconds30" || s == "30") ? .balanced : ((s == "minute1" || s == "60") ? .steady : .conservative))
            } else {
                sniperScheduleConfig = SniperScheduleConfig()
            }
            sniperTelemetry = (try? c.decodeIfPresent(SniperTelemetryRingBuffer.self, forKey: .sniperTelemetry)) ?? SniperTelemetryRingBuffer()
            armedSniperState = try? c.decodeIfPresent(PersistedArmedSniperState.self, forKey: .armedSniperState)
            customColabPath = (try? c.decodeIfPresent(String.self, forKey: .customColabPath)).flatMap { $0 }
        }
    }

    /// Synchronous, read-only peek used at launch so the backend starts with the persisted CLI path (no other state is decoded).
    public static func persistedCustomColabPath(paths: AppSupportPaths) -> String? {
        struct Peek: Decodable { let customColabPath: String? }
        let url = paths.computeHistoryFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let raw = (try? AtomicFileStore.readJSON(Peek.self, from: url))?.customColabPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        return raw?.isEmpty == false ? raw : nil
    }

    public func bootstrapIfNeeded() async {
        guard !hasBootstrappedOnce else { return }
        if let existing = tasks.task(for: .activeBootstrap) {
            await withTaskCancellationHandler { await existing.value } onCancel: { existing.cancel() }; return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadPersistedStateIfEnabled(); guard !Task.isCancelled else { return }
            await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false); guard !Task.isCancelled else { return }
            await self.refreshEnvironmentSnapshot(); guard !Task.isCancelled else { return }
            if self.pipelineMachine.state == .idle { await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: true) }
            guard !Task.isCancelled else { return }
            self.hasBootstrappedOnce = true
            if self._sniperMachine.state.isActive { self.reconcileSniperClock(now: self.clockProvider()) }
        }
        tasks.set(.activeBootstrap, task: task)
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        tasks.clearIfMatching(.activeBootstrap, task: task)
    }

    public func syncAfterProxyBootstrap() async {
        if tasks.has(.activeBootstrap) { tasks.cancel(.activeBootstrap); hasBootstrappedOnce = false; await bootstrapIfNeeded(); return }
        if hasBootstrappedOnce {
            invalidateCheckItem(.proxy); invalidateCheckItem(.cliToolchain)
            await refreshEnvironmentSnapshot(); prefetchMissingCustomModelMetadata(for: effectiveExecutionConfig.recipe)
        } else { await bootstrapIfNeeded() }
    }

    public func handleProxyConfigChanged() {
        invalidateCheckItem(.proxy); invalidateCheckItem(.cliToolchain)
        if activeSheet == .toolchainManager { refreshToolchainRoute() }
        proxyRefreshGeneration &+= 1; let gen = proxyRefreshGeneration
        tasks.set(.proxyRefresh, task: Task { [weak self] in
            guard let self else { return }
            let report = await self.inspectToolchainAndSyncCustomPath(forceRefresh: false)
            guard !Task.isCancelled, self.proxyRefreshGeneration == gen else { return }
            if let report { self.toolchainReport = report; self.toolchainMachine.refresh(report: report, now: self.clockProvider()) }
            self.prefetchMissingCustomModelMetadata(for: self.effectiveExecutionConfig.recipe)
        })
    }

    private func loadPersistedStateIfEnabled() async {
        guard enableIO, !hasLoadedPersistedState else { return }
        let fileURL = paths.computeHistoryFileURL
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ComputePersistedState?, any Error> in
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return .success(nil) }
            return Result { try AtomicFileStore.readJSON(ComputePersistedState.self, from: fileURL) }
        }.value
        guard !Task.isCancelled else { return }
        hasLoadedPersistedState = true
        switch result {
        case .success(let loaded?):
            isRestoringPersistedState = true
            draftConfig = loaded.draftConfig; guardsConfig = loaded.guardsConfig; artifactSyncConfig = loaded.artifactSyncConfig
            recentRuns = Array(loaded.recentRuns.prefix(12)); agentPreferences = loaded.agentPreferences
            savedCustomModels = Self.deduplicatedCustomModels(loaded.savedCustomModels)
            favoriteModelKeys = Self.deduplicatedStrings(loaded.favoriteModelKeys)
            customModelsByID = loaded.customModelMetadataCache.filter { Self.hasUsefulCustomMetadata($0.value) }
            immediateAutoRetryEnabled = loaded.autoRetryOnAllocationFailure; sniperScheduleConfig = loaded.sniperScheduleConfig
            sniperTelemetry = loaded.sniperTelemetry; portInputDraft = String(draftConfig.localPort)
            customColabPath = loaded.customColabPath
            isRestoringPersistedState = false; prefetchMissingCustomModelMetadata(for: draftConfig.recipe)
            if let persistedPath = loaded.customColabPath, await backend.currentCustomColabPath() != persistedPath {
                await backend.updateCustomColabPath(persistedPath)
            }
            if let armed = loaded.armedSniperState, !armed.candidates.isEmpty {
                let now = clockProvider(), gen = _sniperMachine.nextGeneration
                let rem = max(1, Int(ceil(armed.windowStartAt.timeIntervalSince(now))))
                _sniperMachine = ComputeSniperMachine(
                    state: .armed(generation: gen, schedule: armed.schedule, cadence: armed.cadence, candidates: armed.candidates, maxAttempts: armed.maxAttempts, keepMacAwake: armed.keepMacAwake, windowStartAt: armed.windowStartAt, windowEndAt: armed.windowEndAt, remainingToStartSeconds: rem),
                    nextGeneration: gen &+ 1
                )
                sniperConfirmedUnknownVRAM = armed.confirmedUnknownVRAM; telemetry.sniperRemainingSeconds = _sniperMachine.state.remainingSeconds; sniperPhaseRevision &+= 1
                if now >= armed.windowEndAt || (accounts.first != nil && toolchainReport != nil) {
                    reconcileSniperClock(now: now)
                } else if now < armed.windowStartAt {
                    applySniperEffects([.updateActivityMode(armed.keepMacAwake ? .preventAppNapAndIdleSleep : .preventAppNap), .startTickTimer(generation: gen)])
                }
            }
        case .success(nil): break
        case .failure(let error): isRestoringPersistedState = false; logCompute(.warning, "Failed to load persisted compute state: \(error)")
        }
    }

    private func schedulePersistState() {
        guard enableIO else { return }; hasPendingPersist = true
        tasks.after(.persistDebounce, ms: 200) { [weak self] in self?.enqueuePersistStateNow() }
    }

    private func currentPersistedArmedSniperState() -> PersistedArmedSniperState? {
        guard case .armed(_, let schedule, let cadence, let candidates, let maxAttempts, let keepMacAwake, let windowStartAt, let windowEndAt, _) = _sniperMachine.state else { return nil }
        return PersistedArmedSniperState(schedule: schedule, cadence: cadence, candidates: candidates, maxAttempts: maxAttempts, keepMacAwake: keepMacAwake, windowStartAt: windowStartAt, windowEndAt: windowEndAt, confirmedUnknownVRAM: sniperConfirmedUnknownVRAM)
    }

    private func enqueuePersistStateNow() {
        guard enableIO, hasPendingPersist else { return }; hasPendingPersist = false
        let snapshot = ComputePersistedState(
            draftConfig: draftConfig, guardsConfig: guardsConfig, artifactSyncConfig: artifactSyncConfig,
            recentRuns: Array(recentRuns.prefix(12)), agentPreferences: agentPreferences,
            savedCustomModels: savedCustomModels, favoriteModelKeys: favoriteModelKeys,
            customModelMetadataCache: customModelsByID.filter { Self.hasUsefulCustomMetadata($0.value) },
            autoRetryOnAllocationFailure: immediateAutoRetryEnabled, sniperScheduleConfig: sniperScheduleConfig,
            sniperTelemetry: sniperTelemetry, armedSniperState: currentPersistedArmedSniperState(),
            customColabPath: customColabPath
        )
        let targetPaths = paths, historyURL = paths.computeHistoryFileURL, capturedLogCenter = logCenter
        persistenceQueue.enqueue {
            do { try targetPaths.ensureComputeDirectories(); try AtomicFileStore.writeJSON(snapshot, to: historyURL, permissions: 0o600) }
            catch { capturedLogCenter.log(.warning, category: .compute, source: "Compute", "Failed to persist compute state: \(error.localizedDescription)") }
        }
    }

    private func flushPendingPersistence() async {
        tasks.cancel(.persistDebounce); if hasPendingPersist { enqueuePersistStateNow() }; await persistenceQueue.flush()
    }
    public func flushPersistenceForTesting() async { await flushPendingPersistence() }

    public func adoptExistingKeyringAccount() {
        Task { [weak self] in
            guard let self else { return }
            do {
                if let adopted = try await self.backend.adoptActiveKeyringAccount() {
                    self.accounts = (try? await self.backend.listAccounts()) ?? [adopted]
                    self.invalidateCheckItem(.account); self.configCenterInlineError = nil; HimalayaHaptics.success()
                    await self.refreshUsageAndSessions(for: adopted.id); self.triggerConfigCheckRefreshIfIdle()
                }
            } catch {
                self.configCenterInlineError = self.makeInlineError(for: error)
                self.logCompute(.warning, "Adopt keyring account failed: \(error)")
            }
        }
    }

    public func refreshEnvironmentSnapshot() async {
        envRefreshGeneration &+= 1; let gen = envRefreshGeneration
        do {
            var loaded = try await backend.listAccounts()
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            if loaded.isEmpty, let adopted = try? await backend.adoptActiveKeyringAccount() {
                guard !Task.isCancelled, envRefreshGeneration == gen else { return }
                loaded = (try? await backend.listAccounts()) ?? [adopted]
            }
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            accounts = loaded
            if let metaList = try? await backend.loadSecretMetadata() {
                guard !Task.isCancelled, envRefreshGeneration == gen else { return }
                secretMetadata = Dictionary(uniqueKeysWithValues: metaList.map { ($0.kind, $0) })
            }
            let report = await inspectToolchainAndSyncCustomPath(forceRefresh: false)
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            toolchainReport = report; tasks.cancelAllChecks(); lastConfigCheckedAt = nil
            if let report { toolchainMachine.refresh(report: report, now: clockProvider()) }
            applyCheckEffects(preflightCheckMachine.transition(.reset(hasCloudflareToken: hasCFToken)))
            if activeRoute == .configCenter { triggerConfigCheckRefreshIfIdle() }
            if let active = activeAccount { await refreshUsageAndSessions(for: active.id) }
            else { hasCompletedInitialSessionScan = false; applyOrphanEffects(orphanBannerMachine.transition(.accountSignedOut)) }
        } catch { logCompute(.warning, "Failed to refresh compute environment: \(error)") }
    }

    public func refreshUsageAndSessions() {
        guard let accountID = activeAccount?.id else { return }
        tasks.set(.manualUsageRefresh, task: Task { [weak self] in await self?.refreshUsageAndSessions(for: accountID) })
    }

    public func refreshUsageAndSessions(for accountID: String) async {
        usageRefreshGeneration &+= 1
        let gen = usageRefreshGeneration
        usageRefreshPhase = .refreshing
        defer { if usageRefreshGeneration == gen { usageRefreshPhase = .idle } }
        var detectedOAuthRequired = false

        do {
            let usage = try await backend.fetchUsage(accountID: accountID)
            guard !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID else { return }
            usageSnapshot = usage
            if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].lastKnownBalanceCU = usage.balanceCU
                accounts[idx].lastSyncedAt = usage.fetchedAt
            }
        } catch let err as ComputeBackendError where err == .oauthAuthorizationRequired {
            detectedOAuthRequired = true
        } catch {
            logCompute(.warning, "Usage refresh failed: \(error)")
        }

        guard !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID else { return }

        do {
            let sessions = try await backend.listServerSessions(accountID: accountID)
            guard !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID else { return }
            hasCompletedInitialSessionScan = true
            for session in sessions where session.origin == .managedByHimalaya {
                managedSessionCacheByEndpoint[session.endpoint] = session
            }
            var recoveredManagedSession: ColabServerSession?
            if pipelineMachine.state == .idle {
                recoveredManagedSession = sessions.first {
                    $0.origin == .managedByHimalaya && !detachedManagedEndpoints.contains($0.endpoint)
                }
            }
            let excludedEndpoint = recoveredManagedSession?.endpoint ?? pipelineMachine.activeEndpoint
            let externals = sessions.filter { $0.endpoint != excludedEndpoint }
            let previousExternals = externalSessionsByEndpoint
            var map = Dictionary(uniqueKeysWithValues: externals.map { ($0.endpoint, $0) })
            // CE #1: preserve metadata for an actively `.attaching` external takeover endpoint so cancel/fail restores it cleanly.
            if case .reattaching(_, let ep, .externalTakeover) = pipelineMachine.state, map[ep] == nil,
               let preserved = sessions.first(where: { $0.endpoint == ep }) ?? previousExternals[ep] ?? activeTakeoverOriginSession {
                map[ep] = preserved
            }
            externalSessionsByEndpoint = map
            applyOrphanEffects(orphanBannerMachine.transition(.sessionsRefreshed(endpoints: externals.map(\.endpoint))))

            if let managed = recoveredManagedSession {
                activeSessionName = managed.sessionName
                activeAllocationAccelerator = managed.accelerator ?? draftConfig.accelerator
                applyPipelineEffects(pipelineMachine.transition(.startReattach(endpoint: managed.endpoint, origin: .appRestartRecovery)))
            }
        } catch let err as ComputeBackendError where err == .oauthAuthorizationRequired {
            detectedOAuthRequired = true
            guard !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID else { return }
            applyOrphanEffects(orphanBannerMachine.transition(.scanFailed))
            logCompute(.warning, "External session scan requires OAuth re-authorization")
        } catch {
            guard !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID else { return }
            applyOrphanEffects(orphanBannerMachine.transition(.scanFailed))
            logCompute(.warning, "External session scan failed (fail-closed): \(error)")
        }

        if detectedOAuthRequired, !Task.isCancelled, usageRefreshGeneration == gen, activeAccount?.id == accountID {
            if let refreshed = try? await backend.listAccounts(), !Task.isCancelled, usageRefreshGeneration == gen {
                accounts = refreshed
            } else if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].isExpired = true
            }
            invalidateCheckItem(.account)
        }
    }

    // MARK: - Draft Editing (Optimistic Local Preferences + CE #9 Sniper Invalidation)

    /// CE #9: Any VRAM/recipe/model/quant/account/preset mutation cancels armed/waiting sniper & clears stale unknown-VRAM confirmation.
    private func invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: Bool = true) {
        cancelSniper()
        if resetUnknownVRAMConfirmation { sniperConfirmedUnknownVRAM = false }
    }

    public var selectedRecipe: ComputeRecipe { get { draftConfig.recipe } set { if newValue != draftConfig.recipe { selectRecipe(newValue) } } }
    public var isBalancePopoverPresented: Bool {
        get { stageUXMachine.balanceHoverPhase.isVisible }
        set { if !newValue && stageUXMachine.balanceHoverPhase.isVisible { sendUXEvent(.dismissBalanceHover) } }
    }
    public var immediateAutoRetryToggle: Bool { get { immediateAutoRetryEnabled } set { setImmediateAutoRetryEnabled(newValue) } }
    public var draftRequire80GB: Bool { get { draftConfig.require80GB } set { setRequire80GB(newValue) } }
    public var draftRequestHighMem: Bool { get { draftConfig.requestHighMem } set { setRequestHighMem(newValue) } }
    public var draftQuantization: QuantizationPreset { get { draftConfig.quantization } set { selectQuantization(newValue) } }
    public var draftPortInput: String { get { portInputDraft } set { updatePortInputDraft(newValue) } }
    public var draftCloudflareEnabled: Bool { get { draftConfig.enableCloudflareTunnel } set { setCloudflareEnabled(newValue) } }
    public var draftCloudflareExposureMinutes: Int { get { draftConfig.cloudflareExposureMinutes } set { setCloudflareExposureMinutes(newValue) } }

    public func selectRecipe(_ recipe: ComputeRecipe) {
        guard !pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange()
        HimalayaHaptics.snap()
        draftConfig = ComputeDraftConfig.defaultConfig(for: recipe, guards: guardsConfig)
        portInputDraft = String(draftConfig.localPort)
        footerNotice = .none
    }

    public func selectAccelerator(_ gpu: ColabAccelerator) {
        guard !pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        draftConfig.accelerator = gpu
        if !gpu.supports80GBStrictFilter { draftConfig.require80GB = false }
        if !gpu.supportsHighMem { draftConfig.requestHighMem = false }
        footerNotice = .none
    }

    public func setRequire80GB(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        draftConfig.require80GB = draftConfig.accelerator.supports80GBStrictFilter && enabled
    }

    public func setRequestHighMem(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        draftConfig.requestHighMem = draftConfig.accelerator.effectiveHighMemFlag(requested: enabled)
    }

    public func setMountDrive(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.mountDrive = enabled
        if !enabled { draftConfig.saveBeforeShutdown = false }
    }

    public func selectBuiltInModel(_ model: ComputeModelSpec) {
        guard !pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange()
        draftConfig.modelID = model.id
        draftConfig.customModelRepoID = nil
        footerNotice = .none
    }

    public func selectCustomModelRepo(_ repoID: String) {
        guard !pipelineMachine.isBusy else { return }
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        invalidateSniperOnDraftChange()
        draftConfig.customModelRepoID = trimmed
        if draftConfig.recipe != .notebook,
           let entry = ComputeCustomModelEntry(recipe: draftConfig.recipe, repoID: trimmed),
           customModelEntry(repoID: entry.repoID, recipe: entry.recipe) == nil {
            savedCustomModels.insert(entry, at: 0)
            schedulePersistState()
        }
        footerNotice = .none
        fetchMetadataForCustomRepo(trimmed)
    }

    // MARK: - Saved Custom Models & Favorites (O(1) Indexed Lookups — P6)

    public func savedCustomModels(for recipe: ComputeRecipe) -> [ComputeCustomModelEntry] { savedCustomModels.filter { $0.recipe == recipe } }
    public func customModelEntry(repoID: String, recipe: ComputeRecipe) -> ComputeCustomModelEntry? {
        access(keyPath: \.savedCustomModels)
        return savedCustomModelsByKey["\(recipe.rawValue):\(repoID.trimmingCharacters(in: .whitespacesAndNewlines))"]
    }
    public func isFavoriteBuiltInModel(_ modelID: String) -> Bool {
        access(keyPath: \.favoriteModelKeys)
        return favoriteModelKeySet.contains(ComputeModelFavoriteKey.builtIn(modelID))
    }
    public func isFavoriteCustomModel(repoID: String, recipe: ComputeRecipe) -> Bool {
        access(keyPath: \.favoriteModelKeys)
        return favoriteModelKeySet.contains(ComputeModelFavoriteKey.custom(recipe: recipe, repoID: repoID))
    }

    @discardableResult
    public func addCustomModel(repoID: String, displayName: String? = nil, recipe: ComputeRecipe? = nil, selectImmediately: Bool = true, markFavorite: Bool = false) -> ComputeCustomModelEntry? {
        let targetRecipe = recipe ?? draftConfig.recipe
        guard let entry = ComputeCustomModelEntry(recipe: targetRecipe, repoID: repoID, displayName: displayName) else { return nil }
        if let idx = savedCustomModels.firstIndex(where: { $0.recipe == targetRecipe && $0.repoID == entry.repoID }) {
            let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { savedCustomModels[idx].displayName = trimmed }
        } else { savedCustomModels.insert(entry, at: 0) }
        if markFavorite {
            let favKey = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: entry.repoID)
            if !favoriteModelKeySet.contains(favKey) { favoriteModelKeys.insert(favKey, at: 0) }
        }
        schedulePersistState()
        if selectImmediately && !pipelineMachine.isBusy && targetRecipe == draftConfig.recipe {
            invalidateSniperOnDraftChange(); draftConfig.customModelRepoID = entry.repoID; footerNotice = .none; fetchMetadataForCustomRepo(entry.repoID)
        }
        return customModelEntry(repoID: entry.repoID, recipe: targetRecipe) ?? entry
    }

    public func removeCustomModel(repoID: String, recipe: ComputeRecipe) {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines), prevCount = savedCustomModels.count
        savedCustomModels.removeAll { $0.recipe == recipe && $0.repoID == trimmed }
        favoriteModelKeys.removeAll { $0 == ComputeModelFavoriteKey.custom(recipe: recipe, repoID: trimmed) }
        if !pipelineMachine.isBusy && draftConfig.recipe == recipe && draftConfig.customModelRepoID == trimmed {
            invalidateSniperOnDraftChange(); draftConfig.customModelRepoID = nil
        }
        if draftConfig.customModelRepoID != trimmed && activeExecutionConfig?.customModelRepoID != trimmed && !savedCustomModels.contains(where: { $0.repoID == trimmed }) {
            customModelLookupTasks.removeValue(forKey: trimmed)?.task.cancel(); customModelsByID.removeValue(forKey: trimmed)
        }
        if savedCustomModels.count != prevCount { schedulePersistState() }
    }

    public func toggleFavoriteBuiltInModel(_ modelID: String) {
        let key = ComputeModelFavoriteKey.builtIn(modelID)
        if let idx = favoriteModelKeys.firstIndex(of: key) { favoriteModelKeys.remove(at: idx) } else { favoriteModelKeys.insert(key, at: 0) }
        schedulePersistState()
    }

    public func toggleFavoriteCustomModel(repoID: String, displayName: String? = nil, recipe: ComputeRecipe? = nil) {
        let targetRecipe = recipe ?? draftConfig.recipe
        guard let normalized = ComputeCustomModelEntry.normalizedRepoID(repoID), targetRecipe != .notebook else { return }
        let key = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: normalized)
        if let idx = favoriteModelKeys.firstIndex(of: key) { favoriteModelKeys.remove(at: idx); schedulePersistState(); return }
        if customModelEntry(repoID: normalized, recipe: targetRecipe) == nil, let entry = ComputeCustomModelEntry(recipe: targetRecipe, repoID: normalized, displayName: displayName) {
            savedCustomModels.insert(entry, at: 0)
        }
        favoriteModelKeys.insert(key, at: 0); schedulePersistState()
        ensureCustomModelMetadataLoaded(repoID: normalized, recipe: targetRecipe)
    }

    public func ensureCustomModelMetadataLoaded(repoID: String, recipe: ComputeRecipe? = nil) {
        guard let norm = ComputeCustomModelEntry.normalizedRepoID(repoID) else { return }
        if let existing = customModelsByID[norm], Self.hasCompleteEnoughVRAMMetadata(existing) { return }
        fetchMetadataForCustomRepo(norm, recipe: recipe ?? effectiveExecutionConfig.recipe)
    }

    public func prefetchMissingCustomModelMetadata(for recipe: ComputeRecipe? = nil) {
        let targetRecipe = recipe ?? effectiveExecutionConfig.recipe; guard targetRecipe != .notebook else { return }
        var seen = Set<String>(), ordered: [String] = []
        let appendUnique: (String?) -> Void = { raw in
            guard let raw, let norm = ComputeCustomModelEntry.normalizedRepoID(raw), seen.insert(norm).inserted else { return }
            ordered.append(norm)
        }
        appendUnique(effectiveExecutionConfig.customModelRepoID); appendUnique(draftConfig.customModelRepoID)
        let saved = savedCustomModels(for: targetRecipe)
        for e in saved where isFavoriteCustomModel(repoID: e.repoID, recipe: targetRecipe) { appendUnique(e.repoID) }
        for e in saved { appendUnique(e.repoID) }
        for repoID in ordered.prefix(8) { ensureCustomModelMetadataLoaded(repoID: repoID, recipe: targetRecipe) }
    }

    private static func hasUsefulCustomMetadata(_ s: ComputeModelSpec) -> Bool {
        (s.weightsGBByQuant?.values.contains { $0.isFinite && $0 > 0 } ?? false) || (s.kvCacheGB.map { $0.isFinite && $0 >= 0 } ?? false) || s.requiresHFToken
    }
    private static func hasCompleteEnoughVRAMMetadata(_ s: ComputeModelSpec) -> Bool {
        (s.weightsGBByQuant?.values.contains { $0.isFinite && $0 > 0 } ?? false) && (s.kvCacheGB.map { $0.isFinite && $0 >= 0 } ?? false)
    }
    private static func sanitizedWeights(_ raw: [QuantizationPreset: Double]?) -> [QuantizationPreset: Double]? {
        guard let filtered = raw?.filter({ $0.value.isFinite && $0.value > 0 }), !filtered.isEmpty else { return nil }; return filtered
    }

    /// CE #12: Tag each custom-model lookup task with a unique `UUID` so `defer` never evicts a newer lookup.
    private func fetchMetadataForCustomRepo(_ repoID: String, recipe: ComputeRecipe? = nil) {
        guard let norm = ComputeCustomModelEntry.normalizedRepoID(repoID), customModelLookupTasks[norm] == nil else { return }
        let targetRecipe = recipe ?? draftConfig.recipe, taskID = UUID()
        let task = Task { [weak self] in
            defer { if let self, self.customModelLookupTasks[norm]?.id == taskID { self.customModelLookupTasks.removeValue(forKey: norm) } }
            guard let self, let fetched = try? await self.backend.fetchHFModelMetadata(repoID: norm), !Task.isCancelled else { return }
            let weights = Self.sanitizedWeights(fetched.weightsGBByQuant), kv = fetched.kvCacheGB.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
            guard weights != nil || kv != nil || fetched.isGated else { return }
            let existing = self.customModelsByID[norm]
            let name = self.customModelEntry(repoID: norm, recipe: targetRecipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: norm)
            let updated = ComputeModelSpec(id: norm, recipe: targetRecipe, displayName: name, hfRepoID: norm, requiresHFToken: fetched.isGated, weightsGBByQuant: weights ?? existing?.weightsGBByQuant, kvCacheGB: kv ?? existing?.kvCacheGB)
            if self.customModelsByID[norm] != updated { self.customModelsByID[norm] = updated; self.schedulePersistState() }
        }
        customModelLookupTasks[norm] = (id: taskID, task: task)
    }

    private static func deduplicatedCustomModels(_ entries: [ComputeCustomModelEntry]) -> [ComputeCustomModelEntry] {
        var seen = Set<String>(); return entries.filter { seen.insert($0.id).inserted }
    }
    private static func deduplicatedStrings(_ items: [String]) -> [String] {
        var seen = Set<String>(); return items.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
    public func selectQuantization(_ preset: QuantizationPreset) { guard !pipelineMachine.isBusy else { return }; invalidateSniperOnDraftChange(); draftConfig.quantization = preset }

    public func updateHFModelSearchQuery(_ rawQuery: String, recipe: ComputeRecipe? = nil, debounceMs: Int = 250, limit: Int = 6) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetRecipe = recipe ?? draftConfig.recipe
        hfSearchQuery = trimmed; tasks.cancel(.hfSearch); hfSearchGeneration &+= 1; let gen = hfSearchGeneration
        guard targetRecipe == .llm, trimmed.count >= 2 else { hfSearchResults = []; isSearchingHFModels = false; hfSearchError = nil; return }
        isSearchingHFModels = true; hfSearchError = nil
        tasks.set(.hfSearch, task: Task { [weak self] in
            if debounceMs > 0 { try? await Task.sleep(for: .milliseconds(debounceMs)) }
            guard !Task.isCancelled, let self, self.hfSearchGeneration == gen else { return }
            do {
                let items = try await self.backend.searchHFModels(query: trimmed, limit: limit)
                guard !Task.isCancelled, self.hfSearchGeneration == gen else { return }
                self.hfSearchResults = items; self.isSearchingHFModels = false; self.hfSearchError = nil
            } catch let err as ComputeBackendError where err == .cancelled {
                if self.hfSearchGeneration == gen { self.isSearchingHFModels = false }
            } catch is CancellationError {
                if self.hfSearchGeneration == gen { self.isSearchingHFModels = false }
            } catch {
                guard !Task.isCancelled, self.hfSearchGeneration == gen else { return }
                self.hfSearchResults = []; self.isSearchingHFModels = false
                self.hfSearchError = self.l10nProvider().computeBackendErrorMessage((error as? ComputeBackendError) ?? .backendFailure(code: "hf_search_failed"))
            }
        })
    }

    public func clearHFModelSearch() {
        tasks.cancel(.hfSearch)
        hfSearchGeneration &+= 1
        hfSearchQuery = ""; hfSearchResults = []; isSearchingHFModels = false; hfSearchError = nil
    }

    public func updatePortInputDraft(_ raw: String) {
        guard !pipelineMachine.isBusy else { return }
        portInputDraft = raw
        tasks.after(.portDebounce, ms: ComputeStageUXMachine.portInputDebounceMs) { [weak self] in self?.commitPortDraft() }
    }

    public func commitPortDraft() {
        tasks.cancel(.portDebounce)
        guard !pipelineMachine.isBusy else { return }
        if let parsed = Int(portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)),
           ComputeDraftConfig.validatePort(parsed) == nil {
            draftConfig.localPort = parsed
        }
    }

    public func setCloudflareEnabled(_ enabled: Bool) { guard !pipelineMachine.isBusy else { return }; draftConfig.enableCloudflareTunnel = enabled }
    public func setCloudflareExposureMinutes(_ minutes: Int) { guard !pipelineMachine.isBusy else { return }; draftConfig.cloudflareExposureMinutes = minutes }
    public func setIdleShutdownMinutes(_ minutes: Int) { guard !pipelineMachine.isBusy else { return }; draftConfig.idleShutdownMinutes = minutes }
    public func setSaveBeforeShutdown(_ enabled: Bool) { guard !pipelineMachine.isBusy else { return }; draftConfig.saveBeforeShutdown = draftConfig.mountDrive && enabled }

    public func loadRecentRun(_ entry: ComputeRunHistoryEntry) {
        guard !pipelineMachine.isBusy, entry.canLoadIntoComposer else { return }
        invalidateSniperOnDraftChange()
        HimalayaHaptics.tap()
        draftConfig = entry.draftSnapshot
        portInputDraft = String(entry.draftSnapshot.localPort)
        footerNotice = .none
        sendUXEvent(.triggerPresetLoadedFlash)
    }

    // MARK: - Primary Launch, Cancel, Stop & Reattach Lifecycle

    public func requestStartRun(confirmUnknownVRAM: Bool = false) {
        if confirmUnknownVRAM {
            switch pendingUnknownVRAMAction {
            case .startWindowedSniper: pendingUnknownVRAMAction = .startRun; startWindowedSniper(confirmUnknownVRAM: true); return
            case .startImmediateSniper: pendingUnknownVRAMAction = .startRun; startImmediateSniper(confirmUnknownVRAM: true); return
            case .startRun: break
            }
        }
        guard !pipelineMachine.isBusy else { return }
        commitPortDraft()
        if !isSniperLaunchInFlight && _sniperMachine.state != .idle { cancelSniper() }
        let execConfig = effectiveExecutionConfig
        let verdict = launchGateVerdict(for: execConfig)
        switch verdict {
        case .blocked(let reason):
            guard isSniperLaunchInFlight else { return }
            let isTransient: Bool = switch reason { case .balanceUnknown, .networkOffline: true; default: false }
            if !isTransient {
                lastPreflightBlockedReason = reason
                if case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                    let cand = candidates.indices.contains(idx) ? candidates[idx] : candidates.first
                    let outcome = Self.sniperOutcome(forBlockedReason: reason)
                    let now = clockProvider()
                    recordSniperTelemetry(at: now, accelerator: cand?.accelerator ?? execConfig.accelerator, outcome: Self.telemetryOutcome(for: outcome))
                    applySniperEffects(transitionSniper(.probeOutcome(generation: gen, outcome: outcome, now: now, jitterUnit: jitterUnitProvider(), calendar: calendar)))
                }
                return
            }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            if isSniperLaunchInFlight {
                if case .probing(let gen, _, _, _, _, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                    applySniperEffects(transitionSniper(.probeOutcome(generation: gen, outcome: .hardBlocked(.launchGateBlocked), now: clockProvider(), jitterUnit: jitterUnitProvider(), calendar: calendar)))
                }
            } else {
                pendingUnknownVRAMAction = .startRun
                presentSheet(.unknownVRAMConfirmation)
            }
            return
        case .ready, .requiresUnknownVRAMConfirmation:
            sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
        }

        if !isSniperLaunchInFlight {
            activeExecutionConfig = draftConfig
            activeRunMaxRunMinutesOverride = nil
            activeRunInitialMaxRunMinutes = guardsConfig.maxRunMinutes
            activeRunOriginatesFromSniper = false
            wasAcquiredBySniper = false
        }

        footerNotice = .none; lastErrorDetails = nil; lastSSHErrorDetails = nil; lastCloudflareErrorDetails = nil
        lastAllocationError = nil; lastPreflightBlockedReason = nil; activeMeasuredVRAMGB = nil; activeAllocationAccelerator = nil
        activeTunnelHandle = nil; activePublicExposure = nil; activeDriveChallenge = nil; activeTakeoverOriginSession = nil
        isActiveRunExternalTakeover = false; renewalPhase = .idle; tasks.cancel(.renewalConfirm); tasks.cancel(.extendWatchdog)
        let startedAt = clockProvider()
        runStartedAt = startedAt; diagnosticTimeline = []; lastTimelineStageTimestamp = startedAt
        recordTimelineMilestone(stage: "start_run", detail: "recipe=\(execConfig.recipe.rawValue) gpu=\(execConfig.accelerator.cliFlagValue) port=\(execConfig.localPort) cf=\(execConfig.enableCloudflareTunnel) cfMin=\(execConfig.cloudflareExposureMinutes)")
        billingStartedAt = nil; watchdogDeadlineAt = nil; lastSavedToDriveAt = nil
        kernelHeartbeatPhase = .idle; artifactSyncPhase = .idle; activeArtifactSyncLocalDirectoryPath = nil
        sessionSyncedArtifactsCount = 0; sessionSyncedArtifactsBytes = 0; lastPublishedCodingAgentDescriptor = nil
        abortModelSwapForPipelineExit()
        telemetry.resetForNewRun()
        sendUXEvent(.closePopover)
        applyPipelineEffects(pipelineMachine.transition(.startNewRun))
    }

    public func requestCancelActiveRun() {
        guard pipelineMachine.isStarting else { return }
        cancelSniper()
        HimalayaHaptics.tap()
        tasks.cancel(.pipeline); tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure); tasks.cancel(.driveCountdown)
        if _driveConsentMachine.isInFlight { applyDriveConsentEffects(transitionDriveConsent(.cancel)) }
        applyPipelineEffects(pipelineMachine.transition(.requestCancel))
    }

    public func presentStopConfirmation() { guard pipelineMachine.isRunning else { return }; presentSheet(.stopConfirmation) }

    public func confirmWindDownStop(reason: ColabWindDownReason = .manualStop) {
        dismissActiveSheet()
        guard shouldKeepBillingMaintenanceAlive else { return }
        HimalayaHaptics.tap()
        let saveToDrive = effectiveExecutionConfig.effectiveSaveBeforeShutdown && _driveConsentMachine.state == .mounted
        applyPipelineEffects(pipelineMachine.transition(.requestWindDown(reason: reason, saveToDrive: saveToDrive)))
    }

    public func resetFromTerminalState() {
        cancelSniper()
        applyPipelineEffects(pipelineMachine.transition(.resetToIdle))
        clearActiveAllocationTelemetry()
        footerNotice = .none; lastErrorDetails = nil; lastSSHErrorDetails = nil; lastCloudflareErrorDetails = nil
        lastAllocationError = nil; lastPreflightBlockedReason = nil; wasAcquiredBySniper = false
        isActiveRunExternalTakeover = false; kernelHeartbeatPhase = .idle; artifactSyncPhase = .idle
        activeArtifactSyncLocalDirectoryPath = nil; sessionSyncedArtifactsCount = 0; sessionSyncedArtifactsBytes = 0
        stopMeterTimer()
    }

    // MARK: - Unified GPU Sniper

    public func setImmediateAutoRetryEnabled(_ enabled: Bool) {
        immediateAutoRetryEnabled = enabled
        if !enabled && _sniperMachine.state.isActive { cancelSniper() }
    }

    public func updateSniperScheduleConfig(_ updated: SniperScheduleConfig) {
        var sanitized = updated
        sanitized.maxWindowAttempts = SniperScheduleConfig.clampWindowAttempts(updated.maxWindowAttempts)
        let oldConfig = sniperScheduleConfig
        sniperScheduleConfig = sanitized
        if _sniperMachine.state.isActive {
            if sanitized.cadence != oldConfig.cadence {
                applySniperEffects(transitionSniper(.updateCadence(sanitized.cadence, now: clockProvider(), jitterUnit: jitterUnitProvider())))
            }
            if sanitized.keepMacAwakeInWindow != oldConfig.keepMacAwakeInWindow {
                applySniperEffects(transitionSniper(.updateKeepMacAwake(sanitized.keepMacAwakeInWindow)))
            }
        }
    }

    public func updateSniperCadence(_ cadence: SniperCadence) {
        var next = sniperScheduleConfig; next.cadence = cadence; updateSniperScheduleConfig(next)
    }

    private func validateSniperLaunchGate(confirmUnknownVRAM: Bool, pendingAction: PendingUnknownVRAMAction) -> Bool {
        let verdict = launchGateVerdict(for: draftConfig)
        switch verdict {
        case .blocked(let reason):
            switch reason { case .balanceUnknown, .networkOffline: return true; default: return false }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            pendingUnknownVRAMAction = pendingAction
            presentSheet(.unknownVRAMConfirmation)
            return false
        case .ready, .requiresUnknownVRAMConfirmation:
            sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
            return true
        }
    }

    public func startWindowedSniper(confirmUnknownVRAM: Bool = false) {
        guard !pipelineMachine.isBusy else { return }
        commitPortDraft()
        guard validateSniperLaunchGate(confirmUnknownVRAM: confirmUnknownVRAM, pendingAction: .startWindowedSniper) else { return }
        let candidates = compatibleSniperLadder
        guard !candidates.isEmpty else { return }
        sniperScheduleConfig.enabled = true
        lastErrorDetails = nil; lastAllocationError = nil; lastPreflightBlockedReason = nil
        footerNotice = .none; wasAcquiredBySniper = false
        sendUXEvent(.closePopover)
        applySniperEffects(transitionSniper(.startWindowed(
            schedule: sniperScheduleConfig.schedule, cadence: sniperScheduleConfig.cadence, candidates: candidates,
            maxAttempts: sniperScheduleConfig.maxWindowAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
            pipelineBusy: pipelineMachine.isBusy, now: clockProvider(), calendar: calendar
        )))
        schedulePersistState()
        logCompute(.info, "Armed scheduled GPU sniper window (\(sniperScheduleConfig.schedule.startMinute)-\(sniperScheduleConfig.schedule.endMinute), recurrence=\(sniperScheduleConfig.schedule.recurrence.rawValue), cadence=\(sniperScheduleConfig.cadence.rawValue), candidates=\(candidates.map(\.accelerator.cliFlagValue).joined(separator: "->")))")
    }

    public func startImmediateSniper(confirmUnknownVRAM: Bool = false) {
        guard !pipelineMachine.isBusy else { return }
        if case .failed(let reason) = pipelineMachine.state, !reason.supportsAutoRetry { return }
        guard validateSniperLaunchGate(confirmUnknownVRAM: confirmUnknownVRAM, pendingAction: .startImmediateSniper) else { return }
        immediateAutoRetryEnabled = true
        applySniperEffects(transitionSniper(.startImmediate(
            cadence: sniperScheduleConfig.cadence, candidates: compatibleSniperLadder,
            maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
            now: clockProvider(), jitterUnit: jitterUnitProvider(), pipelineBusy: pipelineMachine.isBusy
        )))
        logCompute(.info, "Started immediate GPU sniper cadence=\(sniperScheduleConfig.cadence.rawValue) (max \(ComputeSniperMachine.defaultImmediateMaxAttempts) attempts)")
    }

    public func triggerSniperNow() {
        guard _sniperMachine.state.isWaiting, !pipelineMachine.isBusy else { return }
        logCompute(.info, "Manual sniper probe requested (attempt=\(_sniperMachine.state.currentAttempt)/\(_sniperMachine.state.maxAttempts), remaining=\(_sniperMachine.state.remainingSeconds)s)")
        applySniperEffects(transitionSniper(.triggerNow(now: clockProvider(), pipelineBusy: pipelineMachine.isBusy, calendar: calendar)))
    }

    public func cancelSniper() {
        tasks.cancel(.sniperTick)
        telemetry.sniperRemainingSeconds = 0
        if sniperWaitTotalSeconds != 0 { sniperWaitTotalSeconds = 0 }
        guard _sniperMachine.state != .idle else { return }
        let wasArmed = _sniperMachine.state.isArmed
        applySniperEffects(transitionSniper(.cancel))
        if case .stopped = _sniperMachine.state { applySniperEffects(transitionSniper(.dismissToIdle)) }
        if wasArmed { schedulePersistState() }
    }

    public func dismissStoppedSniperToIdle() {
        guard case .stopped = _sniperMachine.state else { return }
        applySniperEffects(transitionSniper(.dismissToIdle))
    }

    public func reconcileSniperClock(now: Date? = nil) {
        guard _sniperMachine.state.isActive else { return }
        applySniperEffects(transitionSniper(.reconcileClock(generation: nil, now: now ?? clockProvider(), pipelineBusy: pipelineMachine.isBusy, calendar: calendar)))
    }

    // MARK: - Error Presentation & Channel Controls

    public func resolvedFailureErrorPresentation(for reason: ColabPipelineFailureReason, l10n: L10n) -> (summary: String, details: String?) {
        if case .stopUnverified = reason {
            let raw = lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (l10n.computeStopUnverifiedSummary, (raw != nil && !raw!.isEmpty && raw != l10n.computeStopUnverifiedSummary) ? raw : nil)
        }
        guard let raw = lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (l10n.computeFailedTitle, nil)
        }
        if let split = raw.range(of: "\n\n") {
            let head = String(raw[..<split.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(raw[split.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { return (head, tail.isEmpty ? nil : tail) }
        }
        if let code = raw.range(of: " [code: ") {
            let head = String(raw[..<code.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(raw[code.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !head.isEmpty { return (head, tail) }
        }
        return (raw, nil)
    }

    public func resolvedChannelUnavailableErrorSummary(l10n: L10n) -> String {
        var headlines: [String] = []
        for raw in [lastSSHErrorDetails, lastCloudflareErrorDetails].compactMap({ $0 }) {
            let first = raw.components(separatedBy: .newlines).first?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.,，"))) ?? ""
            if !first.isEmpty && !headlines.contains(first) { headlines.append(first) }
        }
        return headlines.isEmpty ? l10n.computeChannelUnavailableErrorSummaryFallback : headlines.joined(separator: " · ")
    }

    public func activeCLIRouteCaption(l10n: L10n) -> String {
        let cfg = proxyHub.config
        guard cfg.usesExternalProxy else { return l10n.computeChannelCLIRouteDirect }
        let port = cfg.portMode == .socks5Only ? cfg.effectiveSocksPort : cfg.effectiveHttpPort
        return l10n.computeChannelCLIRouteExternal("\(cfg.normalizedHost):\(port)")
    }

    public func resolvedChannelUnavailableErrorDetails(l10n: L10n) -> String? {
        var sections: [String] = []
        if let sshErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastSSHErrorDetails) { sections.append("[\(l10n.computeChannelSSHLabel)]\n\(sshErr)") }
        if let cfErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastCloudflareErrorDetails) { sections.append("[\(l10n.computeChannelCloudflareLabel)]\n\(cfErr)") }
        if sections.isEmpty, let fallback = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastErrorDetails) { sections.append(fallback) }
        return sections.isEmpty ? nil : ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(sections.joined(separator: "\n\n"))
    }

    public func resolvedSniperReasonShort(for reason: ColabPipelineFailureReason?, backoff: ComputeSniperMachine.BackoffReason?, l10n: L10n) -> String {
        if case .allocationCapacity503 = lastAllocationError { return l10n.computeAutoRetryNoStockShort }
        if case .gatewayTimeout502_504 = lastAllocationError { return l10n.computeAutoRetryNoStockShort }
        if let backoff { return l10n.computeSniperBackoffReasonLabel(backoff) }
        if let reason {
            let summary = resolvedFailureErrorPresentation(for: reason, l10n: l10n).summary
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.,，")))
            if !summary.isEmpty && summary != l10n.computeFailedTitle { return summary }
        }
        return l10n.computeAutoRetryNoStockShort
    }

    private func clearActiveAllocationTelemetry() {
        activeAllocationAccelerator = nil; activeMeasuredVRAMGB = nil; activeExecutionConfig = nil
        activeRunMaxRunMinutesOverride = nil; activeRunInitialMaxRunMinutes = nil; activeRunOriginatesFromSniper = false
        activeTakeoverOriginSession = nil; lastPublishedCodingAgentDescriptor = nil
        // CE #8 & CE #10: always clear renewalPhase and artifactSyncPhase on telemetry teardown
        renewalPhase = .idle; tasks.cancel(.renewalConfirm); tasks.cancel(.extendWatchdog)
        artifactSyncPhase = .idle; isArtifactSyncInFlight = false
        abortModelSwapForPipelineExit()
    }

    public func rerunAfterSessionLost() { resetFromTerminalState(); requestStartRun() }

    private func openOrTransitionTunnel(endpoint: String, runID: UInt64, enableSSH: Bool, enableCF: Bool, whenActive: () -> [ColabTunnelMachine.Effect]) {
        switch tunnelMachine.state {
        case .active:
            applyTunnelEffects(whenActive(), pipelineRunID: runID)
        case .disconnected, .lockedClosed, .sessionLost:
            applyTunnelEffects(tunnelMachine.transition(.resetForNewSession), pipelineRunID: runID)
            applyTunnelEffects(tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: enableSSH, enableCloudflare: enableCF)), pipelineRunID: runID)
        }
    }

    public func retrySSHChannel() {
        guard pipelineMachine.isRunning, let endpoint = pipelineMachine.activeEndpoint else { return }
        lastSSHErrorDetails = nil; recordTimelineMilestone(stage: "user_retry_ssh", detail: "endpoint=\(endpoint)")
        openOrTransitionTunnel(endpoint: endpoint, runID: pipelineMachine.activeRunID, enableSSH: true, enableCF: false) {
            tunnelMachine.transition(.requestManualReconnect)
        }
    }

    public func retryOrEnableCloudflareChannel() {
        guard pipelineMachine.isRunning, let endpoint = pipelineMachine.activeEndpoint else { return }
        lastCloudflareErrorDetails = nil; recordTimelineMilestone(stage: "user_retry_cloudflare", detail: "endpoint=\(endpoint)")
        openOrTransitionTunnel(endpoint: endpoint, runID: pipelineMachine.activeRunID, enableSSH: false, enableCF: true) {
            var combined: [ColabTunnelMachine.Effect] = []
            if case .active(_, _, let cf) = tunnelMachine.state, cf == .active || cf == .starting {
                combined.append(contentsOf: tunnelMachine.transition(.closeCloudflare))
            }
            combined.append(contentsOf: tunnelMachine.transition(.requestCloudflareEnable))
            return combined
        }
    }

    public func retryAllChannels() {
        guard case .channelUnavailable(let runID, let endpoint) = pipelineMachine.state else { return }
        lastSSHErrorDetails = nil; lastCloudflareErrorDetails = nil; lastErrorDetails = nil
        recordTimelineMilestone(stage: "user_retry_all_channels", detail: "endpoint=\(endpoint)")
        applyPipelineEffects(pipelineMachine.transition(.retryExpose(runID: runID)))
    }

    public func simulateTunnelDropForActiveRun(manual: Bool = false) {
        let runID = pipelineMachine.activeRunID
        guard runID != 0 else { return }
        if tunnelMachine.isSSHConnected {
            let ev: ColabTunnelMachine.Event = manual ? .requestManualReconnect : .connectionDropped(generation: tunnelMachine.activeGeneration)
            applyTunnelEffects(tunnelMachine.transition(ev), pipelineRunID: runID)
        } else {
            applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: manual)))
        }
    }

    /// CE #8: guard BOTH `do` and `catch` against stale `runID` so an old renewal failure never clobbers a newer run.
    public func extendActiveSessionWatchdog() {
        guard pipelineMachine.isRunning, watchdogDeadlineAt != nil, !isActiveRunMaxRunUnlimited,
              let accountID = activeAccount?.id, let sessionName = activeSessionName, renewalPhase != .renewing else { return }
        renewalPhase = .renewing
        let expectedRunID = pipelineMachine.activeRunID
        tasks.set(.extendWatchdog, task: Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.extendWatchdogDeadline(accountID: accountID, sessionName: sessionName, additionalSeconds: 7200)
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == expectedRunID else { return }
                self.watchdogDeadlineAt = (self.watchdogDeadlineAt ?? Date()).addingTimeInterval(7200)
                self.renewalPhase = .confirmed
                HimalayaHaptics.success()
                self.tasks.after(.renewalConfirm, ms: 1600) { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == expectedRunID else { return }
                    self.renewalPhase = .idle
                }
            } catch {
                guard self.pipelineMachine.activeRunID == expectedRunID else { return }
                self.renewalPhase = .idle
            }
        })
    }

    public func closeActivePublicExposure(expired: Bool = false) {
        let accountID = activeAccount?.id, sessionName = activeSessionName
        let cfGen = tunnelMachine.activeCloudflareGeneration
        let event: ColabTunnelMachine.Event = expired ? .cloudflareExpired(generation: cfGen > 0 ? cfGen : nil) : .closeCloudflare
        recordTimelineMilestone(stage: expired ? "cloudflare_expired" : "user_close_cloudflare")
        let tunnelEffects = tunnelMachine.transition(event)
        applyTunnelEffects(tunnelEffects)
        tasks.cancel(.cloudflareExposure)
        activePublicExposure = nil
        if !tunnelEffects.contains(.closeCloudflareTunnel), let accountID, let sessionName {
            Task { [backend] in await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
        }
    }

    // MARK: - Drive Consent & External Billing Banner Actions

    public func openDriveAuthorizationURL() { guard let url = activeDriveChallenge?.authorizationURL else { return }; NSWorkspace.shared.open(url) }
    public func confirmDriveConsentAuthorized() { applyDriveConsentEffects(transitionDriveConsent(.userConfirmedConsent)) }
    public func renewDriveConsentLink() { applyDriveConsentEffects(transitionDriveConsent(.renewAuthLink)) }
    public func skipDriveConsentAndContinue() { applyDriveConsentEffects(transitionDriveConsent(.skipDrive)) }
    public func toggleExternalBannerExpanded() { applyOrphanEffects(orphanBannerMachine.transition(.toggleExpanded)) }

    public func retryExternalSessionScan() {
        guard let accountID = activeAccount?.id else { return }
        Task { [weak self] in await self?.refreshUsageAndSessions(for: accountID) }
    }

    public func handleExternalStopButton(endpoint: String) {
        switch orphanBannerMachine.rowPhase(for: endpoint) {
        case .idle: applyOrphanEffects(orphanBannerMachine.transition(.armStop(endpoint: endpoint)))
        case .confirmingStop: applyOrphanEffects(orphanBannerMachine.transition(.confirmStop(endpoint: endpoint)))
        case .unverifiedStop: applyOrphanEffects(orphanBannerMachine.transition(.retryStop(endpoint: endpoint)))
        default: break
        }
    }

    public func handleExternalStopAllButton() {
        applyOrphanEffects(orphanBannerMachine.transition(orphanBannerMachine.bulkStop.isConfirming ? .confirmStopAll : .armStopAll))
    }

    public func requestTakeoverExternalSession(endpoint: String) {
        applyOrphanEffects(orphanBannerMachine.transition(.requestAttach(endpoint: endpoint, pipelineBusy: pipelineMachine.isBusy)))
    }

    // MARK: - Config Center & Credentials Actions

    public func openConfigCenter(pane: ComputeConfigPane? = nil) {
        if let pane { selectedConfigPane = pane }
        configCenterInlineError = nil; resetSecretRemovePhase()
        sendUXEvent(.closePopover); sendUXEvent(.dismissBalanceHover)
        activeRoute = .configCenter
        let needsAutoCheck = lastConfigCheckedAt.map {
            !preflightCheckMachine.readinessSummary.isAllReady || Date().timeIntervalSince($0) >= Self.configCheckFreshnessSeconds
        } ?? true
        if needsAutoCheck && !preflightCheckMachine.isChecking { startCheckAllConfigItems() }
    }

    internal func setLastConfigCheckedAtForTesting(_ date: Date?) { lastConfigCheckedAt = date }

    public func returnToStageFromConfigCenter() { activeRoute = .stage; configCenterInlineError = nil; resetSecretRemovePhase() }
    public func resetSecretRemovePhase() { tasks.cancel(.secretRemoveTimer); secretRemovePhase = .idle }
    public func clearConfigCenterInlineError() { configCenterInlineError = nil }

    public func presentSheet(_ sheet: ComputeSheetPresentation) {
        tasks.cancel(.configSheetAction); configSheetActionGeneration &+= 1; configSheetActionPhase = .idle; activeSheet = sheet
    }

    public func dismissActiveSheet() {
        tasks.cancel(.configSheetAction); configSheetActionGeneration &+= 1; configSheetActionPhase = .idle; activeSheet = nil
    }

    public func startCheckAllConfigItems() {
        let ev: ComputePreflightCheckMachine.Event = preflightCheckMachine.isChecking ? .cancelCheckAll : .startCheckAll(hasCloudflareToken: hasCFToken)
        applyCheckEffects(preflightCheckMachine.transition(ev))
    }

    private func triggerConfigCheckRefreshIfIdle() {
        guard !preflightCheckMachine.isChecking else { return }
        applyCheckEffects(preflightCheckMachine.transition(.startCheckAll(hasCloudflareToken: hasCFToken)))
    }

    private func runConfigSheetAction<T: Sendable>(
        logLabel: String,
        operation: @escaping @Sendable () async throws -> T,
        onSuccess: @escaping @MainActor (T) async -> Void
    ) {
        configSheetActionGeneration &+= 1
        let gen = configSheetActionGeneration
        configSheetActionPhase = .submitting
        tasks.set(.configSheetAction, task: Task { [weak self] in
            guard let self else { return }
            do {
                let value = try await operation()
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                await onSuccess(value)
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.configSheetActionPhase = .idle
                self.configCenterInlineError = nil
                self.activeSheet = nil
                HimalayaHaptics.success()
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                let errInfo = self.makeInlineError(for: error)
                self.configSheetActionPhase = .failed(summary: errInfo.summary, details: errInfo.details)
                self.logCompute(.warning, "\(logLabel) failed: \(error)")
            }
        })
    }

    public func beginOAuthAccountFlow(reauthorizingAccountID: String? = nil) {
        oauthGeneration &+= 1; let gen = oauthGeneration
        configSheetActionPhase = .idle; oauthPhase = .requestingURL
        activeSheet = .oauth(reauthorizingAccountID: reauthorizingAccountID)
        tasks.set(.oauth, task: Task { [weak self] in
            guard let self else { return }
            do {
                let res = try await self.backend.beginAccountAuthorization(reauthorizingAccountID: reauthorizingAccountID)
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .awaitingCode(url: res.authorizationURL, sessionToken: res.sessionToken)
            } catch {
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .failed(message: self.localizedBackendError(error))
            }
        })
    }

    public func submitOAuthAuthorizationCode(_ code: String, reauthorizingAccountID: String?) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines); guard !trimmed.isEmpty else { return }
        let currentURL: URL = if case .awaitingCode(let url, _) = oauthPhase { url } else { URL(string: "https://accounts.google.com")! }
        oauthGeneration &+= 1; let gen = oauthGeneration; oauthPhase = .submittingCode(url: currentURL)
        tasks.set(.oauth, task: Task { [weak self] in
            guard let self else { return }
            do {
                let account = try await self.backend.completeAccountAuthorization(authorizationCode: trimmed, reauthorizingAccountID: reauthorizingAccountID)
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.accounts = (try? await self.backend.listAccounts()) ?? [account]
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .idle; self.activeSheet = nil; self.configCenterInlineError = nil
                self.invalidateCheckItem(.account); HimalayaHaptics.success()
                await self.refreshUsageAndSessions(for: account.id); self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .failed(message: self.localizedBackendError(error))
            }
        })
    }

    public func cancelOAuthFlow() {
        oauthGeneration &+= 1; tasks.cancel(.oauth); activeSheet = nil; oauthPhase = .idle
        Task { [backend] in await backend.cancelAccountAuthorization() }
    }

    public func confirmSwitchAccount(_ account: ComputeAccountSummary) {
        guard !pipelineMachine.isBusy else {
            configSheetActionPhase = .failed(summary: l10nProvider().computeAccountSwitchBusyError, details: nil)
            logCompute(.warning, "Rejected account switch while compute pipeline is busy"); return
        }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        let backendRef = backend
        runConfigSheetAction(logLabel: "Switch account", operation: {
            try await backendRef.switchActiveAccount(accountID: account.id); return try? await backendRef.listAccounts()
        }) { [weak self] refreshed in
            guard let self else { return }
            if let refreshed { self.accounts = refreshed }
            self.hasCompletedInitialSessionScan = false
            self.invalidateCheckItem(.account); await self.refreshUsageAndSessions(for: account.id)
        }
    }

    public func confirmRemoveAccount(_ account: ComputeAccountSummary) {
        guard !pipelineMachine.isBusy else {
            configSheetActionPhase = .failed(summary: l10nProvider().computeAccountRemoveBusyError, details: nil)
            logCompute(.warning, "Rejected account removal while compute pipeline is busy"); return
        }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        let backendRef = backend
        runConfigSheetAction(logLabel: "Remove account", operation: {
            try await backendRef.removeAccount(accountID: account.id); return (try? await backendRef.listAccounts()) ?? []
        }) { [weak self] refreshed in
            guard let self else { return }
            self.accounts = refreshed; self.hasCompletedInitialSessionScan = false; self.invalidateCheckItem(.account)
            if let active = self.activeAccount { await self.refreshUsageAndSessions(for: active.id) }
            else { self.usageSnapshot = nil; self.applyOrphanEffects(self.orphanBannerMachine.transition(.accountSignedOut)) }
        }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) {
        // CE #12: bump per-kind generation & cancel any pending remove for this kind so stale remove never overwrites save.
        tasks.cancelKeyed(.secretRemove(kind))
        let secretGen = (secretMutationGeneration[kind] ?? 0) &+ 1; secretMutationGeneration[kind] = secretGen
        let backendRef = backend
        runConfigSheetAction(logLabel: "Save secret", operation: { try await backendRef.saveSecret(kind: kind, value: value) }) { [weak self] meta in
            guard let self, self.secretMutationGeneration[kind] == secretGen else { return }
            self.secretMetadata[kind] = meta; self.invalidateCheckItem(kind == .huggingFace ? .hfToken : .cfToken)
        }
    }

    public func handleRemoveSecretTap(kind: ComputeSecretKind, confirmTimeoutMs: Int = 3_000) {
        guard secretRemovePhase == .confirming(kind) else {
            secretRemovePhase = .confirming(kind)
            tasks.after(.secretRemoveTimer, ms: confirmTimeoutMs) { [weak self] in
                if self?.secretRemovePhase == .confirming(kind) { self?.secretRemovePhase = .idle }
            }
            return
        }
        resetSecretRemovePhase(); configCenterInlineError = nil
        let secretGen = (secretMutationGeneration[kind] ?? 0) &+ 1; secretMutationGeneration[kind] = secretGen
        tasks.setKeyed(.secretRemove(kind), task: Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.removeSecret(kind: kind)
                guard !Task.isCancelled, self.secretMutationGeneration[kind] == secretGen else { return }
                self.secretMetadata[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
                self.invalidateCheckItem(kind == .huggingFace ? .hfToken : .cfToken); self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.secretMutationGeneration[kind] == secretGen else { return }
                self.configCenterInlineError = self.makeInlineError(for: error); self.logCompute(.warning, "Remove secret failed: \(error)")
            }
        })
    }

    public func ensureEd25519SSHKey(regenerate: Bool) {
        configCenterInlineError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.backend.ensureEd25519SSHKey(regenerate: regenerate)
                self.toolchainReport = try? await self.backend.inspectToolchain(requiresPySocks: self.requiresPySocksForProxy)
                self.invalidateCheckItem(.sshKey); HimalayaHaptics.success()
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                self.configCenterInlineError = self.makeInlineError(for: error)
                self.logCompute(.warning, "SSH key setup failed: \(error)")
            }
        }
    }

    // MARK: - Clipboard, Diagnostic Timeline & One-Click Copy Bundle

    public func copyAccessAddress() { copyToPasteboard(effectiveAccessURLString); sendUXEvent(.triggerCopiedConfirmation); HimalayaHaptics.tap() }
    public func copySSHAddress() { copyWithToast(localSSHAccessURLString, toast: l10nProvider().copiedToast, key: "compute.copy.ssh") }
    public func copyCurlCommand() {
        let model = CodingAgentEndpointDescriptor.makeModelAlias(for: effectiveExecutionConfig)
        copyWithToast("curl \(effectiveAccessURLString)/chat/completions \\\n  -H \"Content-Type: application/json\" \\\n  -d '{\"model\":\"\(model)\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}]}'", toast: l10nProvider().copiedToast, key: "compute.copy.curl")
    }
    public func copyPublicExposureURL() {
        guard let url = activePublicExposure?.publicURL else { return }
        copyWithToast(url.absoluteString, toast: l10nProvider().copiedToast, key: "compute.copy.public")
    }
    public func copyConfigurationSummary() {
        let model = currentModelSpec?.displayName ?? draftConfig.modelID
        let idleSummary = draftConfig.idleShutdownMinutes <= 0 ? "never" : "\(draftConfig.idleShutdownMinutes)m"
        copyWithToast("Recipe=\(draftConfig.recipe.rawValue) GPU=\(draftConfig.accelerator.cliFlagValue) Require80GB=\(draftConfig.effectiveRequire80GB) Drive=\(draftConfig.mountDrive) Model=\(model) Quant=\(draftConfig.quantization.rawValue) Port=\(draftConfig.localPort) Idle=\(idleSummary)", toast: l10nProvider().computeSummaryCopiedToast, key: "compute.copy.summary")
    }
    private func copyWithToast(_ text: String, toast: String, key: String) {
        copyToPasteboard(text); HimalayaToastCenter.shared.show(toast, tone: .success, deduplicationKey: key); HimalayaHaptics.tap()
    }
    private func copyToPasteboard(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }

    private func recordTimelineMilestone(stage: String, detail: String? = nil) {
        let now = clockProvider()
        diagnosticTimeline.append(ComputeDiagnosticTimelineEntry(timestamp: now, stage: stage, durationSeconds: lastTimelineStageTimestamp.map { max(0.0, now.timeIntervalSince($0)) }, detail: ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail)))
        if diagnosticTimeline.count > 80 { diagnosticTimeline.removeFirst(diagnosticTimeline.count - 80) }
        lastTimelineStageTimestamp = now
    }

    /// CE #11: Redacts live `*.trycloudflare.com` quick-tunnel URL & host via `additionalSecrets`.
    public func buildDiagnosticBundle(l10n: L10n? = nil) -> String {
        let activeL10n = l10n ?? l10nProvider(), cfg = proxyHub.config, exec = effectiveExecutionConfig
        let gpu = activeAllocationAccelerator ?? exec.accelerator
        let modelName = activeExecutionModelSpec?.displayName ?? exec.customModelRepoID ?? exec.modelID
        let vramSummary = activeMeasuredVRAMGB.map { String(format: "%.1f GB measured", $0) }
            ?? currentVRAMEstimate.breakdown.map { String(format: "%.1f / %.0f GB estimated", $0.requiredGB, $0.capacityGB) }
            ?? String(format: "unknown (capacity %.0f GB)", currentVRAMEstimate.capacityGB)
        let sshStatusText: String = switch tunnelMachine.state.sshPhase {
        case .disabled: "disabled"
        case .connecting: "connecting (port \(exec.localPort))"
        case .connected: "connected (\(localSSHAccessURLString))"
        case .reconnecting(let a): "reconnecting (attempt \(a)/\(ColabTunnelMachine.maxReconnectAttempts), port \(exec.localPort))"
        case .failed: "failed (port \(exec.localPort))"
        }
        let life = exec.isCloudflareSessionLifetime ? "session-lifetime" : "\(exec.cloudflareExposureMinutes)m"
        let cfStatusText: String = switch tunnelMachine.state.cloudflarePhase {
        case .disabled: "disabled (\(life))"; case .starting: "starting (\(life))"; case .failed: "failed (\(life))"; case .expired: "expired (\(life))"
        case .active: "active (\(activePublicExposure?.publicURL.absoluteString ?? "active"), \((activePublicExposure?.isSessionLifetime ?? true) ? "session-lifetime" : life))"
        }
        let recent = logCenter.snapshot().entries.filter { $0.category == .compute || $0.category == .proxy }.suffix(150)
        var detailParts = [resolvedChannelUnavailableErrorDetails(l10n: activeL10n) ?? ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastErrorDetails)].compactMap { $0 }
        if let swapErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(modelSwapLastErrorDetails) {
            detailParts.append("\(diagnosticModelSwapSummary().map { "[ModelHotSwap: \($0)]" } ?? "[ModelHotSwap]")\n\(swapErr)")
        }
        let errorSummary: String? = switch pipelineMachine.state {
        case .failed(let r): resolvedFailureErrorPresentation(for: r, l10n: activeL10n).summary
        case .channelUnavailable: activeL10n.computeChannelUnavailableBannerTitle
        case .sessionLost(_, let r, _): "\(activeL10n.computeSessionLostTitle) (\(r.rawValue))"
        default:
            if case .failed(_, _, let t, let r, _, _) = modelSwapMachine.state { "\(activeL10n.computeHotSwapFailureSummary(r)) (\(t.displayName))" }
            else { lastErrorDetails?.components(separatedBy: "\n\n").first.flatMap { $0.isEmpty ? nil : $0 } }
        }
        var extraSecrets: [String] = []
        if let pubURL = activePublicExposure?.publicURL {
            extraSecrets.append(pubURL.absoluteString)
            if let host = pubURL.host, !host.isEmpty { extraSecrets.append(host) }
        }
        return ComputeDiagnosticBundleFormatter.format(ComputeDiagnosticBundleInput(
            generatedAt: clockProvider(), appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            proxyMode: cfg.routingMode == .direct ? "direct" : "externalProxy (\(cfg.portMode.rawValue), host=\(cfg.normalizedHost))",
            proxyPort: cfg.routingMode == .direct ? nil : cfg.effectiveHttpPort,
            pipelineStage: Self.diagnosticStageLabel(for: pipelineMachine.state), endpoint: pipelineMachine.activeEndpoint,
            gpuSummary: "\(gpu.cliFlagValue) (strict80GB=\(exec.effectiveRequire80GB), highMem=\(exec.effectiveHighMem))",
            modelSummary: "\(exec.recipe.rawValue): \(modelName) (quant=\(exec.quantization.rawValue))\(diagnosticModelSwapSummary().map { " | hotSwap=\($0)" } ?? "")",
            vramSummary: vramSummary, localSSHStatus: sshStatusText, cloudflareStatus: cfStatusText, timeline: diagnosticTimeline,
            errorSummary: errorSummary,
            errorDetailTail: detailParts.isEmpty ? nil : ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detailParts.joined(separator: "\n\n")),
            recentComputeLogs: recent.filter { $0.category == .compute }.map { "[\($0.level.shortCode)] [\($0.source)] \($0.message)" },
            recentProxyLogs: recent.filter { $0.category == .proxy }.map { "[\($0.level.shortCode)] [\($0.source)] \($0.message)" }
        ), additionalSecrets: extraSecrets)
    }

    public func copyDiagnosticBundle(l10n: L10n? = nil) {
        let activeL10n = l10n ?? l10nProvider()
        copyToPasteboard(buildDiagnosticBundle(l10n: activeL10n))
        isDiagnosticBundleCopied = true; HimalayaHaptics.success()
        HimalayaToastCenter.shared.show(activeL10n.computeDiagnosticBundleCopiedToast, tone: .success, deduplicationKey: "compute.copy.diagnostic")
        tasks.after(.diagnosticCopyHitstop, ms: 1500) { [weak self] in self?.isDiagnosticBundleCopied = false }
    }

    private static func diagnosticStageLabel(for state: ColabPipelineMachine.State) -> String {
        switch state {
        case .idle: "idle"; case .preflight(let id): "preflight (run=\(id))"; case .allocating(let id, let a): "allocating (run=\(id), attempt=\(a))"
        case .mountingDrive(let id, _, let after): "mountingDrive (run=\(id), afterBootstrap=\(after))"
        case .bootstrapping(let id, _, let p): "bootstrapping (run=\(id), pendingDrive=\(p))"; case .exposing(let id, _): "exposing (run=\(id))"
        case .channelUnavailable(let id, _): "channelUnavailable (run=\(id), gpuPreserved=true)"; case .ready(let id, _, _): "ready (run=\(id))"
        case .recoveringTunnel(let id, _, let a): "recoveringTunnel (run=\(id), attempt=\(a))"
        case .reattaching(let id, _, let o): "reattaching (run=\(id), origin=\(o.rawValue))"
        case .windingDown(let id, _, let s): "windingDown (run=\(id), saveToDrive=\(s))"; case .canceling(let id, _): "canceling (run=\(id))"
        case .receipt(_, let dur, let cu, _): String(format: "receipt (%ds, %.2f CU)", dur, cu)
        case .sessionLost(_, let r, _): "sessionLost (\(r.rawValue))"; case .failed(let r): "failed (\(r))"
        }
    }

    // MARK: - Coding Agent Integration (Unified Generation-Guarded Sync + CE #6)

    public func toggleCodingAgentEnabled(_ agent: CodingAgentKind) {
        var next = agentPreferences; next.hasCustomizedSelection = true
        if next.enabledAgents.contains(agent) { next.enabledAgents.remove(agent) } else { next.enabledAgents.insert(agent) }
        agentPreferences = next; HimalayaHaptics.snap()
    }

    public func setCodingAgentAutoCleanup(_ enabled: Bool) { agentPreferences.autoCleanupOnStop = enabled }

    public func copyCodexLaunchCommand() {
        copyToPasteboard(codexLaunchCommand)
        codingAgentActionPhase = .copiedCodexCommand
        HimalayaHaptics.tap()
        tasks.after(.codexCopyHitstop, ms: 1200) { [weak self] in
            if self?.codingAgentActionPhase == .copiedCodexCommand { self?.codingAgentActionPhase = .idle }
        }
    }

    public func refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: Bool) async {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        let activeEndpoint = pipelineMachine.activeEndpoint
        let statuses = await codingAgentManager.currentStatuses(activeEndpointID: activeEndpoint)
        guard codingAgentGeneration == gen else { return }
        applyDetectedCodingAgentStatuses(statuses)
        if allowAutoCleanup && activeEndpoint == nil && agentPreferences.autoCleanupOnStop && statuses.values.contains(where: { $0.phase == .staleNeedsCleanup }) {
            let cleaned = await codingAgentManager.cleanupBindings(agents: nil)
            guard codingAgentGeneration == gen else { return }
            applyDetectedCodingAgentStatuses(cleaned)
        }
    }

    public func importSelectedCodingAgents() {
        guard let descriptor = activeCodingAgentDescriptor else { return }
        let selectedInstalled = agentPreferences.enabledAgents.filter { codingAgentStatuses[$0]?.isInstalled == true }
        let targets = selectedInstalled.isEmpty ? Set(installedCodingAgents) : selectedInstalled
        guard !targets.isEmpty else { return }
        runCodingAgentAction(phase: .importing) { [codingAgentManager] in
            await codingAgentManager.importBindings(agents: targets, descriptor: descriptor)
        } onApplied: { statuses in
            if statuses.values.contains(where: { $0.phase == .imported }) { HimalayaHaptics.success() }
        }
    }

    public func cleanupCodingAgents(agents: Set<CodingAgentKind>? = nil) {
        runCodingAgentAction(phase: .cleaning) { [codingAgentManager] in
            await codingAgentManager.cleanupBindings(agents: agents)
        } onApplied: { _ in HimalayaHaptics.success() }
    }

    private func runCodingAgentAction(
        phase: CodingAgentActionPhase,
        work: @escaping @Sendable () async -> [CodingAgentKind: CodingAgentBindingState],
        onApplied: @escaping @MainActor ([CodingAgentKind: CodingAgentBindingState]) -> Void
    ) {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentActionPhase = phase
        tasks.set(.codingAgent, task: Task { [weak self] in
            guard let self else { return }
            let statuses = await work()
            guard !Task.isCancelled, self.codingAgentGeneration == gen else {
                if self.codingAgentGeneration == gen && self.codingAgentActionPhase == phase { self.codingAgentActionPhase = .idle }
                return
            }
            self.applyDetectedCodingAgentStatuses(statuses)
            self.codingAgentActionPhase = .idle
            onApplied(statuses)
        })
    }

    private func applyDetectedCodingAgentStatuses(_ statuses: [CodingAgentKind: CodingAgentBindingState]) {
        codingAgentStatuses = statuses
        if !agentPreferences.hasCustomizedSelection {
            let installed = Set(statuses.values.filter(\.isInstalled).map(\.agent))
            if agentPreferences.enabledAgents != installed {
                isRestoringPersistedState = true; agentPreferences.enabledAgents = installed; isRestoringPersistedState = false
            }
        }
    }

    /// CE #6: Always rebind already-`.imported` agents whenever `activeCodingAgentDescriptor` changes
    /// (even when `autoImportOnReady == false` or `isActiveRunExternalTakeover == true`), while gating
    /// *initial* auto-import of non-imported agents behind `autoImportOnReady && !isActiveRunExternalTakeover`.
    private func syncCodingAgentsForActiveDescriptor(runID: UInt64, resetStopCount: Bool) {
        if resetStopCount { lastStopCleanedAgentCount = 0 }
        guard pipelineMachine.activeRunID == runID, pipelineMachine.isRunning,
              effectiveExecutionConfig.recipe == .llm, activeCodingAgentDescriptor != nil else { return }
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        tasks.set(.codingAgent, task: Task { [weak self] in
            guard let self else { return }
            guard self.pipelineMachine.activeRunID == runID, let liveDescriptor = self.activeCodingAgentDescriptor else { return }
            let current = await self.codingAgentManager.currentStatuses(activeEndpointID: liveDescriptor.endpointID)
            guard !Task.isCancelled, self.codingAgentGeneration == gen, self.pipelineMachine.activeRunID == runID else { return }
            self.applyDetectedCodingAgentStatuses(current)

            var targets = Set(current.values.filter { $0.phase == .imported }.map(\.agent))
            if self.agentPreferences.autoImportOnReady && !self.isActiveRunExternalTakeover {
                targets.formUnion(self.agentPreferences.enabledAgents.filter { current[$0]?.isInstalled == true })
            }
            guard !targets.isEmpty else {
                self.lastPublishedCodingAgentDescriptor = liveDescriptor
                return
            }
            self.codingAgentActionPhase = .importing
            let updated = await self.codingAgentManager.importBindings(agents: targets, descriptor: liveDescriptor)
            guard !Task.isCancelled, self.codingAgentGeneration == gen, self.pipelineMachine.activeRunID == runID else {
                if self.codingAgentGeneration == gen && self.codingAgentActionPhase == .importing { self.codingAgentActionPhase = .idle }
                return
            }
            self.lastPublishedCodingAgentDescriptor = liveDescriptor
            self.applyDetectedCodingAgentStatuses(updated)
            self.codingAgentActionPhase = .idle
        })
    }

    private func performAutomaticCodingAgentCleanup() async -> Int {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        let before = await codingAgentManager.currentStatuses(activeEndpointID: nil)
        let pendingCount = before.values.filter { $0.phase == .imported || $0.phase == .staleNeedsCleanup }.count
        guard pendingCount > 0 else {
            if codingAgentGeneration == gen { applyDetectedCodingAgentStatuses(before) }
            return 0
        }
        let after = await codingAgentManager.cleanupBindings(agents: nil)
        if codingAgentGeneration == gen { applyDetectedCodingAgentStatuses(after); codingAgentActionPhase = .idle }
        let remaining = after.values.filter { $0.phase == .failed || $0.phase == .staleNeedsCleanup }.count
        return max(0, pendingCount - remaining)
    }

    private func reconcileCodingAgentsForActiveEndpointIfReady(runID: UInt64) {
        guard case .ready(let activeID, _, _) = pipelineMachine.state, activeID == runID,
              effectiveExecutionConfig.recipe == .llm, tunnelMachine.isAnyChannelUsable,
              let descriptor = activeCodingAgentDescriptor, lastPublishedCodingAgentDescriptor != descriptor else { return }
        syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
    }

    private func handleSessionLostCodingAgents() {
        lastPublishedCodingAgentDescriptor = nil
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        tasks.set(.codingAgent, task: Task { [weak self] in
            guard let self else { return }
            if self.agentPreferences.autoCleanupOnStop {
                _ = await self.performAutomaticCodingAgentCleanup()
            } else {
                let statuses = await self.codingAgentManager.currentStatuses(activeEndpointID: nil)
                guard !Task.isCancelled, self.codingAgentGeneration == gen else { return }
                self.applyDetectedCodingAgentStatuses(statuses)
            }
        })
    }

    // MARK: - Keyboard Shortcuts & Stage UX Forwarding

    @discardableResult
    public func handleCommandReturn() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), activeRoute == .stage, activeSheet == nil, !pipelineMachine.isBusy else { return false }
        if _sniperMachine.state.isWaiting {
            HimalayaHaptics.tap()
            triggerSniperNow()
            return true
        }
        if _sniperMachine.state.isActive { return false }
        requestStartRun(); return true
    }

    @discardableResult
    public func handleEscape() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return false }
        if activeSheet != nil {
            if case .oauth = activeSheet { cancelOAuthFlow() } else { dismissActiveSheet() }
            return true
        }
        if stageUXMachine.popoverPhase.isVisible { sendUXEvent(.closePopover); return true }
        if activeRoute == .configCenter { returnToStageFromConfigCenter(); return true }
        if pipelineMachine.isStarting { requestCancelActiveRun(); return true }
        if _sniperMachine.state.isActive {
            if case .failed = pipelineMachine.state { resetFromTerminalState() } else { cancelSniper() }
            return true
        }
        if pipelineMachine.state == .idle, case .stopped = _sniperMachine.state { dismissStoppedSniperToIdle(); return true }
        return false
    }

    @discardableResult
    public func handleOpenConfigShortcut() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), activeSheet == nil, activeRoute == .stage else { return false }
        openConfigCenter(); return true
    }

    public func updateContentWidth(_ width: CGFloat) { sendUXEvent(.widthZoneChanged(ComputeWidthZone.classify(Double(width)))) }
    public func sendUXEvent(_ event: ComputeStageUXMachine.Event) { applyUXEffects(stageUXMachine.transition(event)) }

    // MARK: - Host App Termination (Red Line 5: ONLY close local tunnels, NEVER stop remote VM)

    public var requiresAsyncShutdownOnAppTerminate: Bool {
        if activeTunnelHandle != nil || pipelineMachine.activeEndpoint != nil || pipelineMachine.isBusy { return true }
        if case .active(_, let ssh, let cf) = tunnelMachine.state, ssh.isConnected || ssh.isInFlight || cf.isActive || cf.isInFlight { return true }
        if activePublicExposure != nil || tunnelMachine.state.cloudflarePhase == .starting || tunnelMachine.state.cloudflarePhase == .active { return true }
        if oauthPhase != .idle { return true }
        if case .oauth = activeSheet { return true }
        if codingAgentActionPhase != .idle || artifactSyncPhase == .syncing { return true }
        if agentPreferences.autoCleanupOnStop && codingAgentStatuses.values.contains(where: { $0.phase == .imported || $0.phase == .staleNeedsCleanup }) { return true }
        return hasPendingPersist || persistenceQueue.hasPendingWork
    }

    public func cancelLocalTasksForImmediateTermination() {
        cancelAllLocalTasks()
        _ = tunnelMachine.transition(.lockForShutdown)
    }

    public func handleApplicationWillTerminate() {
        Task { @MainActor [weak self] in await self?.shutdownLocalSubprocessesOnAppTerminate() }
    }

    public func shutdownLocalSubprocessesOnAppTerminate() async {
        cancelAllLocalTasks()
        await flushPendingPersistence()
        let endpointToClose = activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint
        let cfAccountID = activeAccount?.id, cfSessionName = activeSessionName
        let hadCF = (activePublicExposure != nil) || tunnelMachine.state.cloudflarePhase == .starting || tunnelMachine.state.cloudflarePhase == .active
        let lockEffects = tunnelMachine.transition(.lockForShutdown)
        let shouldCloseSSH = (endpointToClose != nil) || lockEffects.contains(.terminateLocalSSHForward)
        let shouldCloseCF = hadCF || lockEffects.contains(.closeCloudflareTunnel)
        tasks.cancel(.cloudflareExposure); activePublicExposure = nil
        if shouldCloseSSH, let endpointToClose { await backend.closeLocalTunnel(endpoint: endpointToClose) }
        if shouldCloseCF, let cfAccountID, let cfSessionName { await backend.closeCloudflareExposure(accountID: cfAccountID, sessionName: cfSessionName) }
        if agentPreferences.autoCleanupOnStop { _ = await performAutomaticCodingAgentCleanup() }
        await backend.shutdownLocalSubprocessesOnly()
        if hasPendingPersist || persistenceQueue.hasPendingWork { await flushPendingPersistence() }
        logCompute(.info, "Closed local compute tunnels and flushed persistence on app termination (remote VMs left untouched)")
    }

    private func invalidateCheckItem(_ item: ComputeCheckItemID) {
        tasks.cancelKeyed(.check(item))
        applyCheckEffects(preflightCheckMachine.transition(.invalidate(item: item, hasCloudflareToken: hasCFToken)))
    }

    private func cancelAllLocalTasks() {
        meterTimerGeneration &+= 1
        kernelHeartbeatGeneration &+= 1
        kernelHeartbeatRunID = 0
        isArtifactSyncInFlight = false
        tasks.cancelAll()
        for entry in customModelLookupTasks.values { entry.task.cancel() }
        customModelLookupTasks.removeAll()
        wakeObserverBox.invalidate(); toolchainActivationObserverBox.invalidate(); activeToolchainRun = nil
        activityController.updateActivity(mode: .none, reason: "app_terminate")
        if usageRefreshPhase != .idle { usageRefreshPhase = .idle }
        if renewalPhase != .idle { renewalPhase = .idle }
        if modelSwapMachine.state != .idle { _ = modelSwapMachine.transition(.abortForPipelineExit) }
        telemetry.modelSwapProgress = nil
        if codingAgentActionPhase != .idle { codingAgentActionPhase = .idle }
    }

    // MARK: - Pipeline Effect Execution

    private func applyPipelineEffects(_ effects: [ColabPipelineMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .runPreflight(let id): recordTimelineMilestone(stage: "preflight", detail: "run=\(id)"); executePreflight(runID: id)
            case .allocateSession(let id, let a): recordTimelineMilestone(stage: "allocating", detail: "run=\(id) attempt=\(a)"); executeAllocateSession(runID: id, attempt: a)
            case .releaseRejectedEndpointAndRetryAllocate(let id, let ep, let next):
                recordTimelineMilestone(stage: "release_40gb_retry", detail: "rejected=\(ep) nextAttempt=\(next)")
                executeReleaseAndRetryAllocate(runID: id, rejectedEndpoint: ep, nextAttempt: next)
            case .releaseRejectedEndpoint(let ep):
                if let accountID = activeAccount?.id { Task { [backend] in _ = try? await backend.stopAndVerifySession(accountID: accountID, endpoint: ep, sessionName: nil, saveToDrive: false) } }
            case .startDriveMount(_, let ep):
                recordTimelineMilestone(stage: "mountingDrive", detail: "endpoint=\(ep)")
                applyDriveConsentEffects(transitionDriveConsent(.reset)); applyDriveConsentEffects(transitionDriveConsent(.startConsent))
            case .startBootstrapWorkload(let id, let ep): recordTimelineMilestone(stage: "bootstrapping", detail: "endpoint=\(ep)"); executeBootstrapWorkload(runID: id, endpoint: ep)
            case .openTunnel(let id, let ep):
                recordTimelineMilestone(stage: "exposing", detail: "endpoint=\(ep) enableSSH=true enableCF=\(effectiveExecutionConfig.enableCloudflareTunnel)")
                if tunnelMachine.state == .lockedClosed || tunnelMachine.isSessionLost { applyTunnelEffects(tunnelMachine.transition(.resetForNewSession), pipelineRunID: id) }
                applyTunnelEffects(tunnelMachine.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: effectiveExecutionConfig.enableCloudflareTunnel)), pipelineRunID: id)
            case .reattachTunnel(let id, let ep, let o): recordTimelineMilestone(stage: "reattaching", detail: "endpoint=\(ep) origin=\(o.rawValue)"); executeReattachTunnel(runID: id, endpoint: ep, origin: o)
            case .reconnectTunnel(let id, let ep, let a, let m): if !tunnelMachine.isAnyChannelInFlight { executeReconnectTunnel(runID: id, endpoint: ep, attempt: a, manual: m) }
            case .lockTunnelClosed(let ep):
                tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure)
                let te = tunnelMachine.transition(.lockForShutdown); applyTunnelEffects(te, explicitCloseEndpoint: ep)
                if !te.contains(.terminateLocalSSHForward) { Task { [backend] in await backend.closeLocalTunnel(endpoint: ep) } }
            case .scheduleReadyConfirmationHitstop(let id):
                recordTimelineMilestone(stage: "ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                startMeterTimer(); startSessionMaintenanceLoops(runID: id); HimalayaHaptics.success()
                syncCodingAgentsForActiveDescriptor(runID: id, resetStopCount: true)
                tasks.after(.readyConfirmTimer, ms: 1600) { [weak self] in guard let self else { return }; self.applyPipelineEffects(self.pipelineMachine.transition(.readyConfirmationElapsed(runID: id))) }
            case .clearReadyConfirmation: tasks.cancel(.readyConfirmTimer)
            case .markExternalSessionTakenOver(let ep):
                let gen = orphanBannerMachine.attachGeneration
                applyOrphanEffects(orphanBannerMachine.transition(.attachSucceeded(endpoint: ep, generation: gen > 0 ? gen : nil)))
            case .abortPreBillingLaunch(let id):
                tasks.cancel(.pipeline); clearActiveAllocationTelemetry(); footerNotice = .cancelledNoCharge
                applyPipelineEffects(pipelineMachine.transition(.cancelVerified(runID: id, failureAfterCleanup: nil)))
            case .abortAllocationAndReconcile(let id): tasks.cancel(.pipeline); executeAbortAllocationAndReconcile(runID: id)
            case .detachReattachWithoutUnassign(let id, let ep, let o): tasks.cancel(.pipeline); executeDetachReattach(runID: id, endpoint: ep, origin: o)
            case .restoreExternalSessionAfterDetach(let ep, let origin, _):
                // CE #1: preserve external session metadata BEFORE clearing active allocation telemetry.
                if origin == .externalTakeover, externalSessionsByEndpoint[ep] == nil, let saved = activeTakeoverOriginSession, saved.endpoint == ep {
                    externalSessionsByEndpoint[ep] = saved
                }
                if pipelineMachine.state == .idle { telemetry.liveBilledCostCU = 0.0; footerNotice = .cancelledReattachDetached; clearActiveAllocationTelemetry() }
                if origin == .externalTakeover {
                    let gen = orphanBannerMachine.attachGeneration
                    applyOrphanEffects(orphanBannerMachine.transition(.attachCancelledOrFailed(endpoint: ep, generation: gen > 0 ? gen : nil)))
                } else {
                    detachedManagedEndpoints.insert(ep)
                    if let cached = managedSessionCacheByEndpoint[ep] { externalSessionsByEndpoint[ep] = cached }
                    applyOrphanEffects(orphanBannerMachine.transition(.surfaceDetachedSession(endpoint: ep)))
                }
            case .stopAndVerifySession(let id, let ep, let save, let reason):
                recordTimelineMilestone(stage: "windingDown", detail: "reason=\(reason.rawValue) saveToDrive=\(save)"); stopMeterTimer()
                executeStopAndVerify(runID: id, endpoint: ep, saveToDrive: save, reason: reason)
            case .scheduleReceiptHitstop(let ms):
                stopMeterTimer(); sendUXEvent(.triggerReceiptHold); HimalayaHaptics.success()
                tasks.after(.receiptTimer, ms: ms) { [weak self] in guard let self else { return }; self.clearActiveAllocationTelemetry(); self.applyPipelineEffects(self.pipelineMachine.transition(.receiptDismissed)) }
            case .recordSessionLost(let ep, let reason, let costCU):
                recordTimelineMilestone(stage: "sessionLost", detail: "endpoint=\(ep) reason=\(reason.rawValue)")
                stopMeterTimer(); recordHistory(outcome: .sessionLost, costCU: costCU); clearActiveAllocationTelemetry()
                lastErrorDetails = "endpoint=\(ep), reason=\(reason.rawValue)"; logCompute(.warning, "Remote session lost: reason=\(reason.rawValue)")
                handleSessionLostCodingAgents()
            }
        }
        reconcileSniperWithPipelineState(); reconcileModelSwapWithPipelineState(); reconcileActivePopoverWithState()
    }

    // MARK: - In-Place Model Hot-Swap (Preserve GPU & Dual Channels)

    public func evaluateModelSwap(
        _ target: ComputeModelSwapTarget, confirmedUnknownVRAM: Bool = false, allowReloadCurrent: Bool = false, knownGated: Bool = false
    ) -> ComputeModelSwapVRAMVerdict {
        var resolvedSpec = modelSpec(for: target)
        if knownGated {
            if let existing = resolvedSpec {
                if !existing.requiresHFToken {
                    resolvedSpec = ComputeModelSpec(
                        id: existing.id, recipe: existing.recipe, displayName: existing.displayName,
                        hfRepoID: existing.hfRepoID, requiresHFToken: true,
                        weightsGBByQuant: existing.weightsGBByQuant, kvCacheGB: existing.kvCacheGB
                    )
                }
            } else if let repo = target.customModelRepoID {
                resolvedSpec = ComputeModelSpec(
                    id: repo, recipe: target.recipe, displayName: target.displayName,
                    hfRepoID: repo, requiresHFToken: true, weightsGBByQuant: nil, kvCacheGB: nil
                )
            }
        }
        return ComputeModelSwapPlanner.evaluate(
            target: target, activeConfig: effectiveExecutionConfig, activeMeasuredVRAMGB: activeMeasuredVRAMGB,
            hasHFToken: hasHFToken, confirmedUnknownVRAM: confirmedUnknownVRAM,
            targetModelSpec: resolvedSpec, activeAccelerator: activeAllocationAccelerator,
            allowReloadCurrent: allowReloadCurrent
        )
    }

    public func startModelHotSwap(
        target: ComputeModelSwapTarget, confirmedUnknownVRAM: Bool = false, allowReloadCurrent: Bool = false, knownGated: Bool = false
    ) {
        guard canHotSwapModelInCurrentState, !modelSwapMachine.isBusy, pipelineMachine.activeRunID > 0,
              evaluateModelSwap(target, confirmedUnknownVRAM: confirmedUnknownVRAM, allowReloadCurrent: allowReloadCurrent, knownGated: knownGated).isAllowed else { return }
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel { sendUXEvent(.closePopover) }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(modelSwapMachine.transition(.startSwap(
            runID: pipelineMachine.activeRunID, target: target, previousConfig: effectiveExecutionConfig, pipelineIsRunning: pipelineMachine.isRunning
        )))
    }

    public func cancelModelHotSwap() { guard modelSwapMachine.isSwapping else { return }; HimalayaHaptics.tap(); applyModelSwapEffects(modelSwapMachine.transition(.requestCancel)) }
    public func retryFailedModelSwap() { guard case .failed(_, _, let target, let reason, _, _) = modelSwapMachine.state, reason != .sessionLost404 else { return }; startModelHotSwap(target: target, confirmedUnknownVRAM: true, allowReloadCurrent: true) }
    public func restorePreviousModelAfterSwapFailure() {
        guard canHotSwapModelInCurrentState, modelSwapMachine.canRestorePreviousModel, pipelineMachine.activeRunID > 0 else { return }
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel { sendUXEvent(.closePopover) }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(modelSwapMachine.transition(.restorePreviousModel(runID: pipelineMachine.activeRunID, pipelineIsRunning: pipelineMachine.isRunning)))
    }
    public func dismissModelSwapFailure() { applyModelSwapEffects(modelSwapMachine.transition(.dismissFailure)); telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil }
    private func reconcileModelSwapWithPipelineState() { if !pipelineMachine.isRunning { abortModelSwapForPipelineExit() } }

    private func abortModelSwapForPipelineExit() {
        reconcileActivePopoverWithState()
        if modelSwapMachine.state != .idle { applyModelSwapEffects(modelSwapMachine.transition(.abortForPipelineExit)) }
        tasks.cancel(.activeModelSwap); tasks.cancel(.modelSwapHitstop)
        if modelSwapMachine.state != .idle { _ = modelSwapMachine.transition(.abortForPipelineExit) }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil
    }

    private func reconcileActivePopoverWithState() {
        guard let token = stageUXMachine.popoverPhase.activeToken else { return }
        let pipelineIsReadyOrRecovering: Bool = switch pipelineMachine.state {
        case .ready, .recoveringTunnel: true
        default: false
        }
        switch token {
        case .connectionHealth, .codingAgents:
            if !pipelineIsReadyOrRecovering { sendUXEvent(.closePopover) }
        case .hotSwapModel:
            if !pipelineMachine.isRunning { sendUXEvent(.closePopover) }
        case .sniperSchedule:
            let sniperState = _sniperMachine.state
            if pipelineMachine.state != .idle || sniperState.isWaiting || sniperState.isProbing { sendUXEvent(.closePopover) }
        default: break
        }
    }

    private func applyModelSwapEffects(_ effects: [ColabModelSwapMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .executeModelSwap(let runID, let swapID, let target, let previousConfig):
                executeModelSwap(runID: runID, swapID: swapID, target: target, previousConfig: previousConfig)
            case .cancelSwapTask:
                tasks.cancel(.activeModelSwap)
            case .commitSwappedConfig(let runID, let target):
                guard pipelineMachine.activeRunID == runID else { continue }
                activeExecutionConfig = target.applying(to: effectiveExecutionConfig)
                if draftConfig.recipe == target.recipe { draftConfig = target.applying(to: draftConfig) } else { schedulePersistState() }
                if let customRepo = target.customModelRepoID, !customRepo.isEmpty { ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: target.recipe) }
                telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil
                recordTimelineMilestone(stage: "model_swap_succeeded", detail: "model=\(target.displayName) quant=\(target.quantization.rawValue)")
                logCompute(.info, "Model hot-swap succeeded in place: \(target.displayName) (\(target.quantization.rawValue))")
                HimalayaHaptics.success()
            case .rebindCodingAgents(let runID):
                syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
            case .scheduleSuccessHitstop(let runID, let swapID):
                tasks.after(.modelSwapHitstop, ms: ColabModelSwapMachine.successHitstopMs) { [weak self] in
                    guard let self else { return }
                    self.telemetry.modelSwapProgress = nil
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.successHitstopElapsed(runID: runID, swapID: swapID)))
                }
            }
        }
    }

    private func executeModelSwap(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig) {
        guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
            modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(localizedBackendError(ComputeBackendError.activeAccountNotAdopted))
            applyModelSwapEffects(modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: .backendError, oldServerStopped: false)))
            return
        }
        var targetConfig = target.applying(to: previousConfig)
        if let resolvedGPU = activeAllocationAccelerator {
            targetConfig.accelerator = resolvedGPU
            if !resolvedGPU.supports80GBStrictFilter { targetConfig.require80GB = false }
        }
        let maxRunOverride = activeRunMaxRunMinutesOverride ?? activeRunInitialMaxRunMinutes
        recordTimelineMilestone(stage: "model_swap_start", detail: "swap=\(swapID) target=\(target.displayName) quant=\(target.quantization.rawValue)")
        logCompute(.info, "Starting in-place model hot-swap (swap=\(swapID)): \(target.displayName)")
        let gate = ComputeProgressThrottleGate(initialOldServerStopped: !modelSwapMachine.oldModelStillServing)
        tasks.cancel(.modelSwapHitstop)
        tasks.set(.activeModelSwap, task: Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.bootstrapWorkload(
                    accountID: accountID, sessionName: sessionName, config: targetConfig,
                    maxRunMinutesOverride: maxRunOverride, preserveWatchdogDeadline: true
                ) { progress in
                    let mappedStage = Self.modelSwapStage(for: progress.stage)
                    let decision = gate.evaluate(progress: progress, trackOldStopped: true, mappedSwapStage: mappedStage)
                    guard decision.shouldForward else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID, self.modelSwapMachine.isBusy else { return }
                        if self.modelSwapMachine.isSwapping { self.telemetry.modelSwapProgress = progress }
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 { self.activeMeasuredVRAMGB = measured }
                        self.applyModelSwapEffects(self.modelSwapMachine.transition(.progressUpdated(runID: runID, swapID: swapID, stage: mappedStage, oldServerStopped: decision.oldStopped)))
                    }
                }
                guard self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.swapSucceeded(runID: runID, swapID: swapID)))
            } catch {
                guard self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                let finalState = gate.snapshot()
                let isCancelError = Task.isCancelled || (error is CancellationError) || ((error as? ComputeBackendError) == .cancelled)
                // CE #2: Emit `.cancelCompleted` when `.canceling` (or user-cancelled), and map unexpected backend `.cancelled` while `.swapping` cleanly so the FSM NEVER deadlocks.
                if self.modelSwapMachine.isCanceling || (isCancelError && (Task.isCancelled || error is CancellationError)) {
                    let stillServing = self.modelSwapMachine.oldModelStillServing && !finalState.oldServerStopped
                    self.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(stage: "model_swap_canceled", detail: "swap=\(swapID) oldModelStillServing=\(stillServing)")
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.cancelCompleted(runID: runID, swapID: swapID, oldModelStillServing: stillServing)))
                    return
                }
                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404 {
                    self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(computeErr))
                    self.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(stage: "model_swap_session_lost_404", detail: "swap=\(swapID)")
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: .sessionLost404, oldServerStopped: true)))
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                    return
                }
                let activeStage = self.modelSwapMachine.activeStage ?? Self.modelSwapStage(for: finalState.stage ?? .pullingModel)
                let reason: ColabModelSwapMachine.FailureReason = isCancelError ? .backendError : Self.classifyModelSwapFailureReason(error: error, stage: activeStage, oldServerStopped: finalState.oldServerStopped)
                self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(error))
                self.telemetry.modelSwapProgress = nil
                self.recordTimelineMilestone(stage: "model_swap_failed", detail: "swap=\(swapID) reason=\(reason.rawValue) oldStopped=\(finalState.oldServerStopped)")
                self.logCompute(.warning, "Model hot-swap failed (GPU preserved): reason=\(reason.rawValue), oldStopped=\(finalState.oldServerStopped)")
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: reason, oldServerStopped: finalState.oldServerStopped)))
            }
        })
    }

    private nonisolated static func modelSwapStage(for stage: ComputeWorkloadStage) -> ColabModelSwapMachine.Stage {
        switch stage { case .installingWatchdog, .pullingModel: .downloading; case .startingServer: .restartingServer; case .healthChecking: .healthChecking }
    }

    private static func classifyModelSwapFailureReason(error: any Error, stage: ColabModelSwapMachine.Stage, oldServerStopped: Bool) -> ColabModelSwapMachine.FailureReason {
        if case .sessionLost404 = error as? ComputeBackendError { return .sessionLost404 }
        let lower: String = if case .backendFailure(let code) = error as? ComputeBackendError { code.lowercased() } else if let ce = error as? ComputeBackendError { String(describing: ce).lowercased() } else { error.localizedDescription.lowercased() }
        if ["hf_auth_401", "hf_auth_403", "hf_token", "gated", "401", "403", "unauthorized", "forbidden"].contains(where: lower.contains) { return .missingHFToken }
        if ["warmup_timeout", "workload_healthcheck_timeout", "health_timeout", "healthcheck", "health_check"].contains(where: lower.contains) || (stage == .healthChecking && lower.contains("timeout")) { return .healthCheckTimeout }
        if ["server_start_oom", "workload_exited_early", "oom", "out of memory", "cuda", "server_start", "workload_warmup_failed"].contains(where: lower.contains) { return .serverStartOrOOMFailed }
        if stage == .downloading || ["hf_not_found_404", "disk_insufficient", "download", "hf_hub", "disk", "space"].contains(where: lower.contains) { return .downloadFailed }
        if stage == .restartingServer { return .serverStartOrOOMFailed }
        if stage == .healthChecking { return .healthCheckTimeout }
        return oldServerStopped ? .serverStartOrOOMFailed : .backendError
    }

    private func diagnosticModelSwapSummary() -> String? {
        switch modelSwapMachine.state {
        case .idle: nil
        case .swapping(_, let id, let t, let s, let old, _): "swapping(id=\(id), target=\(t.displayName), stage=\(s.rawValue), oldStillServing=\(old))"
        case .canceling(_, let id, let t, let old, _): "canceling(id=\(id), target=\(t.displayName), oldStillServing=\(old))"
        case .succeeded(_, let id, let t): "succeeded(id=\(id), target=\(t.displayName))"
        case .failed(_, let id, let t, let r, let old, _): "failed(id=\(id), target=\(t.displayName), reason=\(r.rawValue), oldStillServing=\(old))"
        }
    }

    // MARK: - Sniper FSM Execution

    private enum SniperCoarsePhase: Equatable {
        case idle
        case armed(generation: UInt64, recurrence: SniperRecurrence, cadence: SniperCadence, keepMacAwake: Bool)
        case waiting(generation: UInt64, candidateIndex: Int, attempt: Int, maxAttempts: Int, cadence: SniperCadence, backoff: ComputeSniperMachine.BackoffReason)
        case probing(generation: UInt64, candidateIndex: Int, attempt: Int, maxAttempts: Int)
        case stopped(reason: ComputeSniperMachine.StopReason)

        init(_ state: ComputeSniperMachine.State) {
            switch state {
            case .idle: self = .idle
            case .armed(let g, let s, let c, _, _, let k, _, _, _): self = .armed(generation: g, recurrence: s.recurrence, cadence: c, keepMacAwake: k)
            case .waiting(let g, _, let c, _, let idx, let a, let m, _, _, _, _, _, _, _, let b): self = .waiting(generation: g, candidateIndex: idx, attempt: a, maxAttempts: m, cadence: c, backoff: b)
            case .probing(let g, _, _, _, let idx, let a, let m, _, _, _, _, _, _): self = .probing(generation: g, candidateIndex: idx, attempt: a, maxAttempts: m)
            case .stopped(let r): self = .stopped(reason: r)
            }
        }
    }

    private func transitionSniper(_ event: ComputeSniperMachine.Event) -> [ComputeSniperMachine.Effect] {
        let beforeArmed = currentPersistedArmedSniperState()
        let oldPhase = SniperCoarsePhase(_sniperMachine.state)
        let effects = _sniperMachine.transition(event)
        let newPhase = SniperCoarsePhase(_sniperMachine.state)
        let newRemaining = _sniperMachine.state.remainingSeconds
        if telemetry.sniperRemainingSeconds != newRemaining { telemetry.sniperRemainingSeconds = newRemaining }
        if oldPhase != newPhase {
            if case .waiting(_, _, _, _, _, let attempt, _, _, _, _, _, _, _, let rem, let backoff) = _sniperMachine.state {
                let isSameWaitRound: Bool = if case .waiting(_, _, let oldAttempt, _, _, let oldBackoff) = oldPhase,
                    oldAttempt == attempt, oldBackoff == backoff, sniperWaitTotalSeconds > 0 { true } else { false }
                if isSameWaitRound && backoff != .capacity503 && backoff != .acceleratorFallback400 {
                    sniperWaitTotalSeconds = max(sniperWaitTotalSeconds, rem)
                } else {
                    sniperWaitTotalSeconds = max(1, rem)
                }
            } else if sniperWaitTotalSeconds != 0 {
                sniperWaitTotalSeconds = 0
            }
            sniperPhaseRevision &+= 1
            reconcileActivePopoverWithState()
        } else if _sniperMachine.state.isWaiting && newRemaining > sniperWaitTotalSeconds {
            sniperWaitTotalSeconds = newRemaining
        }
        if beforeArmed != currentPersistedArmedSniperState() { schedulePersistState() }
        return effects
    }

    private func applySniperEffects(_ effects: [ComputeSniperMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelTickTimer:
                tasks.cancel(.sniperTick)
            case .startTickTimer(let generation):
                let tickDuration = sniperTickDuration
                tasks.set(.sniperTick, task: Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: tickDuration)
                        guard !Task.isCancelled, let self, self._sniperMachine.state.activeGeneration == generation else { return }
                        self.applySniperEffects(self.transitionSniper(.reconcileClock(generation: generation, now: self.clockProvider(), pipelineBusy: self.pipelineMachine.isBusy, calendar: self.calendar)))
                    }
                })
            case .updateActivityMode(let mode):
                activityController.updateActivity(mode: mode, reason: "Himalaya GPU Sniper (\(mode.rawValue))")
            case .launchProbe(let generation, let candidate, let attempt):
                guard !pipelineMachine.isBusy else { continue }
                var execConfig = draftConfig
                execConfig.accelerator = candidate.accelerator
                execConfig.requestHighMem = candidate.requestHighMem
                execConfig.require80GB = candidate.require80GB
                let isWindowed: Bool = if case .probing(_, .windowed, _, _, _, _, _, _, _, _, _, _, _) = _sniperMachine.state { true } else { false }
                activeRunInitialMaxRunMinutes = guardsConfig.maxRunMinutes
                if isWindowed && sniperScheduleConfig.extendIdleGuardOnGrab {
                    if execConfig.idleShutdownMinutes > 0 { execConfig.idleShutdownMinutes = ComputeGuardsConfig.maxIdleMinutes }
                    activeRunMaxRunMinutesOverride = guardsConfig.maxRunMinutes > 0 ? ComputeGuardsConfig.maxRunMinutesLimit : nil
                } else {
                    activeRunMaxRunMinutesOverride = nil
                }
                activeExecutionConfig = execConfig
                activeRunOriginatesFromSniper = true
                wasAcquiredBySniper = false
                logCompute(.info, "Sniper launching GPU allocation attempt \(attempt)/\(_sniperMachine.state.maxAttempts) (\(candidate.accelerator.cliFlagValue), highMem=\(candidate.requestHighMem), require80GB=\(candidate.require80GB), gen=\(generation))")
                isSniperLaunchInFlight = true
                requestStartRun(confirmUnknownVRAM: sniperConfirmedUnknownVRAM)
                isSniperLaunchInFlight = false
            }
        }
    }

    private var activeSniperProbeContext: (gen: UInt64, accelerator: ColabAccelerator?)? {
        guard case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = _sniperMachine.state else { return nil }
        return (gen, (candidates.indices.contains(idx) ? candidates[idx] : candidates.first)?.accelerator)
    }

    private func recordSniperTelemetry(at date: Date, accelerator: ColabAccelerator, outcome: SniperTelemetryOutcome) {
        sniperTelemetry.record(SniperTelemetryRecord(timestamp: date, hourOfDay: calendar.component(.hour, from: date), accelerator: accelerator, outcome: outcome))
        schedulePersistState()
    }

    private static func sniperOutcome(forBlockedReason reason: ComputeBlockReason) -> SniperProbeOutcome {
        switch reason {
        case .balanceUnknown, .networkOffline: .proxyOrBalanceTransient
        case .balanceBelowFloor: .hardBlocked(.balanceBelowFloor)
        case .accountExpired, .keyringLocked, .noActiveAccount: .hardBlocked(.oauthAuthorizationRequired)
        default: .hardBlocked(.launchGateBlocked)
        }
    }

    private static func telemetryOutcome(for outcome: SniperProbeOutcome) -> SniperTelemetryOutcome {
        switch outcome {
        case .capacityMiss503: .capacityMiss; case .rateLimited429: .rateLimited429
        case .precondition412: .precondition412; case .acceleratorRejected400: .rejected400
        case .proxyOrBalanceTransient, .hardBlocked: .hardBlocked
        }
    }

    private func reconcileSniperWithPipelineState() {
        switch pipelineMachine.state {
        case .mountingDrive, .bootstrapping, .exposing, .channelUnavailable, .ready, .recoveringTunnel, .reattaching:
            if let probe = activeSniperProbeContext {
                if let gpu = activeAllocationAccelerator ?? probe.accelerator { recordSniperTelemetry(at: clockProvider(), accelerator: gpu, outcome: .acquired) }
                wasAcquiredBySniper = true; logCompute(.info, "GPU allocated; sniper acquired resource cleanly")
                applySniperEffects(transitionSniper(.probeSucceeded(generation: probe.gen)))
            } else if _sniperMachine.state.isActive { cancelSniper() }
        case .failed(let reason):
            if let probe = activeSniperProbeContext {
                let outcome: SniperProbeOutcome = (reason == .preflightRejected && lastPreflightBlockedReason != nil)
                    ? Self.sniperOutcome(forBlockedReason: lastPreflightBlockedReason!) : SniperProbeOutcome.fromPipelineFailureReason(reason)
                let now = clockProvider(), prevAttempt = _sniperMachine.state.currentAttempt
                if let gpu = probe.accelerator ?? activeExecutionConfig?.accelerator { recordSniperTelemetry(at: now, accelerator: gpu, outcome: Self.telemetryOutcome(for: outcome)) }
                applySniperEffects(transitionSniper(.probeOutcome(generation: probe.gen, outcome: outcome, now: now, jitterUnit: jitterUnitProvider(), calendar: calendar)))
                switch _sniperMachine.state {
                case .stopped(let r): logCompute(.warning, "Sniper halted after attempt \(prevAttempt): \(r)")
                case .waiting(_, _, _, _, _, let nextA, let maxA, _, _, _, _, _, _, let rem, let b): logCompute(.info, "Sniper attempt \(prevAttempt) settled (\(b)); next \(nextA)/\(maxA) in \(rem)s")
                case .armed: logCompute(.info, "Sniper window ended on attempt \(prevAttempt); rolled over to next daily window")
                case .idle, .probing: break
                }
            } else if immediateAutoRetryEnabled && _sniperMachine.state == .idle && reason.supportsAutoRetry {
                applySniperEffects(transitionSniper(.startImmediate(cadence: sniperScheduleConfig.cadence, candidates: compatibleSniperLadder, maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow, now: clockProvider(), jitterUnit: jitterUnitProvider(), pipelineBusy: pipelineMachine.isBusy)))
                logCompute(.info, "GPU capacity unavailable; immediate sniper armed (cadence=\(sniperScheduleConfig.cadence.rawValue))")
            }
        case .preflight, .allocating, .canceling: break
        case .idle, .sessionLost, .windingDown, .receipt:
            if _sniperMachine.state.isProbing { cancelSniper() }
            else if pipelineMachine.state == .idle, case .stopped(.acquired) = _sniperMachine.state { applySniperEffects(transitionSniper(.dismissToIdle)) }
        }
    }

    // MARK: - Pipeline Step Executors

    private func executePreflight(runID: UInt64) {
        lastPreflightBlockedReason = nil
        let isSniper = activeRunOriginatesFromSniper, configToValidate = effectiveExecutionConfig
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            if self.toolchainReport == nil {
                self.toolchainReport = try? await self.backend.inspectToolchain(requiresPySocks: self.requiresPySocksForProxy)
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            var verdict = self.launchGateVerdict(for: configToValidate)
            if isSniper, case .blocked(.balanceUnknown) = verdict, let accountID = self.activeAccount?.id {
                await self.refreshUsageAndSessions(for: accountID)
                guard self.pipelineMachine.activeRunID == runID else { return }
                verdict = self.launchGateVerdict(for: configToValidate)
            }
            if case .blocked(let reason) = verdict {
                self.lastPreflightBlockedReason = reason
                self.applyPipelineEffects(self.pipelineMachine.transition(.preflightFailed(runID: runID)))
                return
            }
            self.applyPipelineEffects(self.pipelineMachine.transition(.preflightPassed(runID: runID)))
        })
    }

    private func executeAllocateSession(runID: UInt64, attempt: Int) {
        guard let accountID = activeAccount?.id else {
            lastAllocationError = .activeAccountNotAdopted
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)))
            return
        }
        let execConfig = effectiveExecutionConfig
        let sessionName = "himalaya-\(execConfig.recipe.rawValue)-\(runID)"
        pendingAllocationSessionName = sessionName
        // CE #3: Snapshot known live session endpoints, baseline scan flag, and requested accelerator BEFORE allocateSession.
        preAllocationKnownEndpoints = Set(externalSessionsByEndpoint.keys)
            .union(managedSessionCacheByEndpoint.keys)
            .union(orphanBannerMachine.endpoints)
        preAllocationHadBaselineSessionScan = hasCompletedInitialSessionScan
        pendingAllocationAccelerator = execConfig.accelerator
        let request = ComputeAllocationRequest(
            accountID: accountID, sessionName: sessionName, accelerator: execConfig.accelerator,
            requestHighMem: execConfig.requestHighMem, require80GB: execConfig.effectiveRequire80GB
        )
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.backend.allocateSession(request: request)
                if self.pendingAllocationSessionName == sessionName { self.pendingAllocationSessionName = nil; self.pendingAllocationAccelerator = nil }
                if self.pipelineMachine.activeRunID != runID {
                    self.applyPipelineEffects(self.pipelineMachine.transition(.allocationSucceeded(runID: runID, endpoint: result.endpoint, requiresDriveMount: false, deferDriveMountAfterBootstrap: false)))
                    return
                }
                if execConfig.effectiveRequire80GB && result.measuredVRAMGB < 70.0 {
                    self.applyPipelineEffects(self.pipelineMachine.transition(.allocationInsufficientVRAM(runID: runID, rejectedEndpoint: result.endpoint)))
                    return
                }
                self.activeSessionName = result.sessionName
                self.activeMeasuredVRAMGB = result.measuredVRAMGB
                self.activeAllocationAccelerator = result.accelerator
                self.lastAllocationError = nil
                self.billingStartedAt = self.clockProvider()
                let effectiveMaxRun = self.effectiveActiveMaxRunMinutes
                self.watchdogDeadlineAt = effectiveMaxRun > 0 ? self.clockProvider().addingTimeInterval(TimeInterval(effectiveMaxRun * 60)) : nil
                self.logCompute(.info, "Allocated GPU \(result.accelerator.cliFlagValue) (\(Int(result.measuredVRAMGB)) GB) attempt=\(attempt)")
                self.applyPipelineEffects(self.pipelineMachine.transition(.allocationSucceeded(
                    runID: runID, endpoint: result.endpoint, requiresDriveMount: execConfig.mountDrive,
                    deferDriveMountAfterBootstrap: execConfig.recipe != .comfyui
                )))
            } catch {
                if self.pendingAllocationSessionName == sessionName { self.pendingAllocationSessionName = nil; self.pendingAllocationAccelerator = nil }
                guard self.pipelineMachine.activeRunID == runID else { return }
                let backendError = error as? ComputeBackendError
                self.lastAllocationError = backendError
                self.lastErrorDetails = self.localizedBackendError(error)
                if backendError == .oauthAuthorizationRequired { self.invalidateCheckItem(.account) }
                let reason = backendError.map(ColabPipelineFailureReason.fromAllocationError) ?? .allocationCapacity503
                self.recordTimelineMilestone(stage: "allocation_failed", detail: self.lastErrorDetails)
                self.applyPipelineEffects(self.pipelineMachine.transition(.allocationFailed(runID: runID, reason: reason)))
            }
        })
    }

    private func executeReleaseAndRetryAllocate(runID: UInt64, rejectedEndpoint: String, nextAttempt: Int) {
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)))
            return
        }
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            _ = try? await self.backend.stopAndVerifySession(accountID: accountID, endpoint: rejectedEndpoint, sessionName: nil, saveToDrive: false)
            guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
            self.executeAllocateSession(runID: runID, attempt: nextAttempt)
        })
    }

    private func executeBootstrapWorkload(runID: UInt64, endpoint: String) {
        guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.bootstrapFailed(runID: runID)))
            return
        }
        let configSnapshot = effectiveExecutionConfig, maxRunOverride = activeRunMaxRunMinutesOverride
        let gate = ComputeProgressThrottleGate()
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.bootstrapWorkload(
                    accountID: accountID, sessionName: sessionName, config: configSnapshot, maxRunMinutesOverride: maxRunOverride
                ) { progress in
                    guard gate.evaluate(progress: progress).shouldForward else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.pipelineMachine.activeRunID == runID else { return }
                        self.telemetry.workloadProgress = progress
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 { self.activeMeasuredVRAMGB = measured }
                    }
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                self.applyPipelineEffects(self.pipelineMachine.transition(.bootstrapSucceeded(runID: runID)))
            } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                self.recordTimelineMilestone(stage: "bootstrap_failed", detail: self.lastErrorDetails)
                self.applyPipelineEffects(self.pipelineMachine.transition(.bootstrapFailed(runID: runID)))
            }
        })
    }

    private func executeReattachTunnel(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
            return
        }
        activeTakeoverOriginSession = externalSessionsByEndpoint[endpoint]
        isActiveRunExternalTakeover = (origin == .externalTakeover)
        // CE #7: Preserve accelerator already resolved from live ColabServerSession during `.appRestartRecovery`.
        let resolvedAccelerator: ColabAccelerator = if origin == .appRestartRecovery {
            activeAllocationAccelerator ?? managedSessionCacheByEndpoint[endpoint]?.accelerator ?? draftConfig.accelerator
        } else {
            activeTakeoverOriginSession?.accelerator ?? draftConfig.accelerator
        }
        activeAllocationAccelerator = resolvedAccelerator
        var reattachedExec = activeExecutionConfig ?? draftConfig
        reattachedExec.accelerator = resolvedAccelerator
        if !resolvedAccelerator.supports80GBStrictFilter { reattachedExec.require80GB = false }
        activeExecutionConfig = reattachedExec
        if activeRunInitialMaxRunMinutes == nil {
            activeRunInitialMaxRunMinutes = guardsConfig.maxRunMinutes
        }
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            do {
                let adoptedName: String
                if origin == .externalTakeover {
                    adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                } else {
                    // CE #4: Unlock endpoint before opening local tunnel on `.appRestartRecovery`.
                    await self.backend.unlockEndpointForReattach(endpoint)
                    adoptedName = self.activeSessionName ?? "reattach-\(endpoint)"
                }
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.activeSessionName = adoptedName
                self.applyTunnelEffects(self.tunnelMachine.transition(.resetForNewSession), pipelineRunID: runID)
                self.applyTunnelEffects(self.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false)), pipelineRunID: runID)
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                self.applyPipelineEffects(self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: true)))
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                self.applyPipelineEffects(self.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: self.liveBilledCostCU)))
            } catch {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
            }
        })
    }

    private func executeReconnectTunnel(runID: UInt64, endpoint: String, attempt: Int, manual: Bool) {
        _ = attempt
        guard activeAccount?.id != nil else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)))
            return
        }
        openOrTransitionTunnel(endpoint: endpoint, runID: runID, enableSSH: true, enableCF: false) {
            tunnelMachine.transition((!manual && tunnelMachine.isSSHConnected) ? .connectionDropped(generation: tunnelMachine.activeGeneration) : .requestManualReconnect)
        }
    }

    /// CE #3: Fail-closed in-flight allocation cancel — NEVER swallow `listServerSessions` errors as `[]`,
    /// and detect late-landed orphans by exact name, collision-suffix prefix (`pendingName-`), or newly appeared endpoint.
    private func executeAbortAllocationAndReconcile(runID: UInt64) {
        func failCancel(_ detail: String, event: ColabPipelineMachine.Event) {
            clearActiveAllocationTelemetry(); lastErrorDetails = detail; applyPipelineEffects(pipelineMachine.transition(event))
        }
        guard let accountID = activeAccount?.id else {
            failCancel(localizedBackendError(ComputeBackendError.activeAccountNotAdopted), event: .cancelUnverified(runID: runID)); return
        }
        let pendingName = pendingAllocationSessionName, knownBefore = preAllocationKnownEndpoints
        let hadBaselineScan = preAllocationHadBaselineSessionScan, expectedAccelerator = pendingAllocationAccelerator
        pendingAllocationSessionName = nil; pendingAllocationAccelerator = nil; preAllocationHadBaselineSessionScan = false
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            let liveSessions: [ColabServerSession]
            do { liveSessions = try await self.backend.listServerSessions(accountID: accountID) } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                failCancel(self.localizedBackendError(error), event: .cancelUnverified(runID: runID)); return
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            let isPrefixMatch: (ColabServerSession) -> Bool = { s in
                guard let pendingName else { return false }
                return s.sessionName == pendingName || (s.sessionName?.hasPrefix("\(pendingName)-") == true)
            }
            let prefixOrphans = liveSessions.filter(isPrefixMatch)
            let nonPrefixSessions = liveSessions.filter { !isPrefixMatch($0) }
            let orphans: [ColabServerSession]
            let unexplainedWithoutBaseline: [ColabServerSession]
            if hadBaselineScan {
                let extraOrphans = nonPrefixSessions.filter { s in
                    !knownBefore.contains(s.endpoint) && (s.accelerator == nil || expectedAccelerator == nil || s.accelerator == expectedAccelerator)
                }
                orphans = prefixOrphans + extraOrphans
                unexplainedWithoutBaseline = []
            } else {
                orphans = prefixOrphans
                unexplainedWithoutBaseline = nonPrefixSessions.filter { !knownBefore.contains($0.endpoint) }
            }
            for orphan in orphans {
                do {
                    let res = try await self.backend.stopAndVerifySession(accountID: accountID, endpoint: orphan.endpoint, sessionName: orphan.sessionName, saveToDrive: false)
                    guard self.pipelineMachine.activeRunID == runID else { return }
                    if !res.verifiedStopped {
                        failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                    }
                } catch {
                    guard self.pipelineMachine.activeRunID == runID else { return }
                    failCancel(self.localizedBackendError(error), event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                }
            }
            if !unexplainedWithoutBaseline.isEmpty {
                self.hasCompletedInitialSessionScan = true
                for s in nonPrefixSessions { self.externalSessionsByEndpoint[s.endpoint] = s }
                self.applyOrphanEffects(self.orphanBannerMachine.transition(.sessionsRefreshed(endpoints: nonPrefixSessions.map(\.endpoint))))
                failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelUnverified(runID: runID))
                return
            }
            await self.refreshUsageAndSessions(for: accountID)
            guard self.pipelineMachine.activeRunID == runID else { return }
            self.clearActiveAllocationTelemetry(); self.footerNotice = .cancelledNoCharge
            self.applyPipelineEffects(self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)))
        })
    }

    private func executeDetachReattach(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        let accountID = activeAccount?.id
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            await self.backend.closeLocalTunnel(endpoint: endpoint)
            if origin == .externalTakeover, let accountID {
                await self.backend.releaseAdoptedExternalBinding (accountID: accountID, endpoint: endpoint)
            }
            self.isActiveRunExternalTakeover = false
            if self.agentPreferences.autoCleanupOnStop {
                _ = await self.performAutomaticCodingAgentCleanup()
            } else {
                await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            self.applyPipelineEffects(self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)))
        })
    }

    private func executeStopAndVerify(runID: UInt64, endpoint: String, saveToDrive: Bool, reason: ColabWindDownReason) {
        let isCanceling: Bool = if case .canceling = pipelineMachine.state { true } else { false }
        let unverifiedEvent: ColabPipelineMachine.Event = isCanceling ? .cancelUnverified(runID: runID) : .windDownUnverified(runID: runID)
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(unverifiedEvent))
            return
        }
        let sessionName = activeSessionName, duration = liveElapsedSeconds, cost = liveBilledCostCU
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            let cleanedAgentCount = self.agentPreferences.autoCleanupOnStop ? await self.performAutomaticCodingAgentCleanup() : 0
            if !isCanceling {
                await self.performFinalBestEffortArtifactSyncBeforeStop(accountID: accountID, endpoint: endpoint, sessionName: sessionName)
            }
            do {
                let result = try await self.backend.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
                guard self.pipelineMachine.activeRunID == runID else { return }
                if !self.agentPreferences.autoCleanupOnStop {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
                guard result.verifiedStopped else {
                    self.lastErrorDetails = self.l10nProvider().computeStopUnverifiedSummary
                    self.applyPipelineEffects(self.pipelineMachine.transition(unverifiedEvent))
                    return
                }
                self.lastStopCleanedAgentCount = cleanedAgentCount
                if saveToDrive { self.lastSavedToDriveAt = Date() }
                if isCanceling {
                    self.recordHistory(outcome: .cancelled, costCU: cost)
                    self.clearActiveAllocationTelemetry()
                    self.footerNotice = .none
                    self.applyPipelineEffects(self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)))
                } else {
                    let outcome: ComputeRunOutcome = switch reason {
                    case .manualStop: saveToDrive ? .stoppedAndSaved : .stoppedWithoutSaving
                    case .idleTimeout: saveToDrive ? .idleAutoStoppedAndSaved : .idleAutoStoppedWithoutSaving
                    case .balanceFloorReached: .balanceFloorStopped
                    case .maxRunLimitReached: .maxRunLimitStopped
                    case .errorCleanup: .cancelled
                    }
                    self.recordHistory(outcome: outcome, costCU: cost)
                    self.clearActiveAllocationTelemetry()
                    self.applyPipelineEffects(self.pipelineMachine.transition(.windDownVerified(runID: runID, durationSeconds: duration, costCU: cost)))
                }
                await self.refreshUsageAndSessions(for: accountID)
            } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                if !self.agentPreferences.autoCleanupOnStop { await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false) }
                self.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(self.pipelineMachine.transition(unverifiedEvent))
            }
        })
    }

    // MARK: - Tunnel Effect Execution (Unified SSH/CF Error Handler + CE #5)

    private func handleTunnelChannelError(_ error: any Error, channel: ColabTunnelChannel, runID: UInt64, generation: UInt64, attempt: Int) {
        let genMatches = (channel == .ssh) ? (tunnelMachine.activeGeneration == generation) : (tunnelMachine.activeCloudflareGeneration == generation)
        guard !Task.isCancelled, pipelineMachine.activeRunID == runID, genMatches else { return }
        let msg = localizedBackendError(error)
        let prefix = (channel == .ssh) ? "ssh" : "cloudflare"
        if channel == .ssh { lastSSHErrorDetails = msg } else { lastCloudflareErrorDetails = msg }

        if let err = error as? ComputeBackendError {
            switch err {
            case .sessionLost404:
                lastErrorDetails = msg
                recordTimelineMilestone(stage: "\(prefix)_error_404", detail: msg)
                applyTunnelEffects(tunnelMachine.transition(.remoteNotFound404(generation: generation, channel: channel)), pipelineRunID: runID)
                return
            case .proxyGuardBlockedAssign:
                lastErrorDetails = msg
                recordTimelineMilestone(stage: "\(prefix)_proxy_guard_blocked", detail: msg)
                applyTunnelEffects(tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation, channel: channel)), pipelineRunID: runID)
                return
            case .localPortInUse where channel == .ssh:
                lastErrorDetails = msg
                recordTimelineMilestone(stage: "ssh_port_in_use", detail: msg)
                applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID)
                return
            default: break
            }
        }
        let otherUsable = (channel == .ssh) ? tunnelMachine.isCloudflareActive : tunnelMachine.isSSHConnected
        if !otherUsable { lastErrorDetails = msg }
        if channel == .ssh {
            recordTimelineMilestone(stage: "ssh_attempt_failed", detail: "attempt=\(attempt) \(msg)")
            let ev: ColabTunnelMachine.Event = if case .reattaching = pipelineMachine.state { .sshFailed(generation: generation) } else { .reconnectAttemptFailed(generation: generation, isHTTP404: false) }
            applyTunnelEffects(tunnelMachine.transition(ev), pipelineRunID: runID)
        } else {
            recordTimelineMilestone(stage: "cloudflare_failed", detail: msg)
            applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID)
        }
    }

    private func applyTunnelEffects(
        _ effects: [ColabTunnelMachine.Effect],
        pipelineRunID: UInt64? = nil,
        explicitCloseEndpoint: String? = nil,
        suppressReconnectSpawn: Bool = false,
        deferLocalTunnelClose: Bool = false
    ) {
        let runID = pipelineRunID ?? pipelineMachine.activeRunID
        let hasPendingSSHSpawn = !suppressReconnectSpawn && effects.contains { if case .spawnLocalSSHForward = $0 { return true }; return false }
        let hasPendingCFStart = effects.contains { if case .startCloudflareTunnel = $0 { return true }; return false }

        for effect in effects {
            switch effect {
            case .spawnLocalSSHForward(let generation, let endpoint, let attempt):
                guard !suppressReconnectSpawn else { continue }
                guard let accountID = activeAccount?.id else {
                    let msg = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    lastSSHErrorDetails = msg; lastErrorDetails = msg
                    applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort, sessionName = activeSessionName
                tasks.set(.sshTunnel, task: Task { [weak self] in
                    guard let self else { return }
                    if attempt > 0 {
                        await self.backend.closeLocalTunnel(endpoint: endpoint)
                        guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                        if self.enableIO {
                            try? await Task.sleep(for: .seconds(min(8, attempt * 2)))
                            guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                        }
                    }
                    do {
                        let handle = try await self.backend.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: port, remotePort: port)
                        guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else {
                            await self.backend.closeLocalTunnel(endpoint: endpoint); return
                        }
                        self.activeTunnelHandle = handle
                        self.lastSSHErrorDetails = nil
                        if case .reattaching = self.pipelineMachine.state {
                            let now = self.clockProvider()
                            self.billingStartedAt = now
                            let effectiveMaxRun = self.effectiveActiveMaxRunMinutes
                            self.watchdogDeadlineAt = effectiveMaxRun > 0 ? now.addingTimeInterval(TimeInterval(effectiveMaxRun * 60)) : nil
                        }
                        self.recordTimelineMilestone(stage: "ssh_connected", detail: "port=\(handle.localPort) attempt=\(attempt)")
                        self.applyTunnelEffects(self.tunnelMachine.transition(.connectionEstablished(generation: generation)), pipelineRunID: runID)
                    } catch {
                        self.handleTunnelChannelError(error, channel: .ssh, runID: runID, generation: generation, attempt: attempt)
                    }
                })

            case .terminateLocalSSHForward:
                tasks.cancel(.sshTunnel)
                if !tunnelMachine.isSSHConnected { activeTunnelHandle = nil }
                guard !deferLocalTunnelClose && !hasPendingSSHSpawn else { continue }
                if let ep = explicitCloseEndpoint ?? activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint {
                    Task { [backend] in await backend.closeLocalTunnel(endpoint: ep) }
                }

            case .startCloudflareTunnel(let generation, _):
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    lastCloudflareErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort, minutes = effectiveExecutionConfig.cloudflareExposureMinutes
                tasks.set(.cloudflareExposure, task: Task { [weak self] in
                    guard let self else { return }
                    do {
                        let pub = try await self.backend.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: port, exposureMinutes: minutes)
                        guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeCloudflareGeneration == generation else { return }
                        self.activePublicExposure = pub; self.lastCloudflareErrorDetails = nil
                        self.recordTimelineMilestone(stage: "cloudflare_active", detail: "sessionLifetime=\(pub.isSessionLifetime) port=\(port)")
                        self.applyTunnelEffects(self.tunnelMachine.transition(.cloudflareReady(generation: generation)), pipelineRunID: runID)
                    } catch {
                        self.handleTunnelChannelError(error, channel: .cloudflare, runID: runID, generation: generation, attempt: 0)
                    }
                })

            case .closeCloudflareTunnel:
                tasks.cancel(.cloudflareExposure)
                activePublicExposure = nil
                guard !hasPendingCFStart else { continue }
                if let accountID = activeAccount?.id, let sessionName = activeSessionName {
                    Task { [backend] in await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
                }

            case .notifyTunnelReady:
                recordTimelineMilestone(stage: "channel_ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                switch pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID, .channelUnavailable(let activeID, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.exposeSucceeded(runID: runID)))
                case .recoveringTunnel(let activeID, let endpoint, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.tunnelRecovered(runID: runID)))
                    if !tasks.has(.meterTimer) { startMeterTimer() }
                    ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
                    syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.reattachSucceeded(runID: runID)))
                default: break
                }

            case .notifyAllChannelsRecovering:
                recordTimelineMilestone(stage: "channels_recovering")
                if case .ready(let activeID, _, _) = pipelineMachine.state, activeID == runID {
                    applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)))
                }

            case .notifyAllChannelsUnavailable(let endpoint):
                // CE #5: NEVER suppress `.notifyAllChannelsUnavailable` when `!tunnelMachine.isAnyChannelUsable`
                // (e.g. restarting CF while SSH is `.failed`); preserve GPU in `.channelUnavailable` until usable again!
                guard !tunnelMachine.isAnyChannelUsable else { continue }
                recordTimelineMilestone(stage: "channelUnavailable", detail: "gpuPreserved=true ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                switch pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID,
                     .ready(let activeID, _, _) where activeID == runID,
                     .recoveringTunnel(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.exposeFailed(runID: runID)))
                    if pipelineMachine.isChannelUnavailable {
                        if !tasks.has(.meterTimer) { startMeterTimer() }
                        ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
                    }
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
                default: break
                }

            case .notifySessionLost(_, let reason):
                let ev: ColabPipelineMachine.Event = switch reason {
                case .http404NotFound: .remoteSessionLost404(runID: runID, costCU: liveBilledCostCU)
                case .proxyGuardBlockedAssign: .proxyGuardBlockedAssign(runID: runID, costCU: liveBilledCostCU)
                case .reconnectAttemptsExhausted: .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)
                }
                applyPipelineEffects(pipelineMachine.transition(ev))
            }
        }
        reconcileCodingAgentsForActiveEndpointIfReady(runID: runID)
    }

    // MARK: - Drive Consent Effect Execution

    private static func driveConsentCoarseKey(_ state: ColabDriveConsentMachine.State) -> (Int, UInt64) {
        let tag: Int = switch state {
        case .idle: 0; case .waitingForAuthLink: 1; case .awaitingUserConsent: 2; case .linkExpired: 3
        case .verifyingMount: 4; case .mounted: 5; case .skipped: 6; case .timedOut: 7; case .cancelled: 8
        }
        return (tag, state.activeGeneration)
    }

    private func transitionDriveConsent(_ event: ColabDriveConsentMachine.Event) -> [ColabDriveConsentMachine.Effect] {
        let before = Self.driveConsentCoarseKey(_driveConsentMachine.state)
        let effects = _driveConsentMachine.transition(event)
        let nextRem = _driveConsentMachine.remainingSeconds
        if telemetry.driveRemainingSeconds != nextRem { telemetry.driveRemainingSeconds = nextRem }
        if before != Self.driveConsentCoarseKey(_driveConsentMachine.state) { driveConsentPhaseRevision &+= 1 }
        return effects
    }

    private func cancelDriveTasks(abortRemote: Bool = false) {
        tasks.cancel(.driveCountdown); tasks.cancel(.driveRequest)
        if abortRemote, let accountID = activeAccount?.id, let sessionName = activeSessionName {
            Task { [backend] in await backend.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName) }
        }
    }

    private func applyDriveConsentEffects(_ effects: [ColabDriveConsentMachine.Effect]) {
        let runID = pipelineMachine.activeRunID
        for effect in effects {
            switch effect {
            case .requestDriveAuthLink(let generation):
                tasks.set(.driveCountdown, task: Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.tickSecondForGeneration(generation: generation)))
                    }
                })
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyDriveConsentEffects(transitionDriveConsent(.authLinkExpired(generation: generation))); return
                }
                tasks.set(.driveRequest, task: Task { [weak self] in
                    guard let self else { return }
                    do {
                        let challenge = try await self.backend.requestDriveMount(accountID: accountID, sessionName: sessionName)
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.activeDriveChallenge = challenge
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.authLinkReceived(generation: generation)))
                    } catch {
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.lastErrorDetails = self.localizedBackendError(error)
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.authLinkExpired(generation: generation)))
                    }
                })
            case .verifyProcMountsFuseDrive(let generation):
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyDriveConsentEffects(transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false))); return
                }
                tasks.set(.driveRequest, task: Task { [weak self] in
                    guard let self else { return }
                    do {
                        let r = try await self.backend.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName)
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: r.verifiedViaProcMounts, hasMyDriveDirectory: r.hasMyDriveDirectory)))
                    } catch {
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.lastErrorDetails = self.localizedBackendError(error)
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false)))
                    }
                })
            case .notifyDriveMounted:
                cancelDriveTasks(); applyPipelineEffects(pipelineMachine.transition(.driveMountVerified(runID: runID)))
            case .abortDriveMountProcess:
                cancelDriveTasks(abortRemote: true)
            case .continuePipelineWithoutDrive:
                cancelDriveTasks(); applyPipelineEffects(pipelineMachine.transition(.driveMountSkipped(runID: runID)))
            case .abortDriveMountAndCancelPipeline:
                cancelDriveTasks(abortRemote: true); applyPipelineEffects(pipelineMachine.transition(.driveMountTimedOut(runID: runID)))
            }
        }
    }

    // MARK: - Config Center Check, Orphan Banner & Stage UX Effects

    private func applyCheckEffects(_ effects: [ComputePreflightCheckMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelAllCheckTasks:
                tasks.cancelAllChecks()
            case .runCheckItem(let generation, let item, let timeoutSeconds):
                let accountID = activeAccount?.id, needsPySocks = requiresPySocksForProxy
                tasks.setKeyed(.check(item), task: Task { [weak self] in
                    guard let self else { return }
                    let timeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeoutSeconds))
                        guard !Task.isCancelled, let self, self.preflightCheckMachine.probeGeneration == generation else { return }
                        self.tasks.cancelKeyed(.check(item))
                        let next = self.preflightCheckMachine.transition(.itemTimedOut(generation: generation, item: item))
                        if !self.preflightCheckMachine.isChecking { self.lastConfigCheckedAt = Date() }
                        self.applyCheckEffects(next)
                    }
                    let status = await withTaskCancellationHandler {
                        await self.backend.runCheckItem(item, accountID: accountID, requiresPySocks: needsPySocks)
                    } onCancel: { timeoutTask.cancel() }
                    timeoutTask.cancel()
                    guard !Task.isCancelled, self.preflightCheckMachine.probeGeneration == generation else { return }
                    self.tasks.removeKeyedWithoutCancel(.check(item))
                    let next = self.preflightCheckMachine.transition(.itemCompleted(generation: generation, item: item, status: status))
                    if !self.preflightCheckMachine.isChecking { self.lastConfigCheckedAt = Date() }
                    self.applyCheckEffects(next)
                })
            }
        }
    }

    private func applyOrphanEffects(_ effects: [OrphanInstancesBannerMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .scheduleRowConfirmExpiry(let endpoint, let generation, let delayMs):
                tasks.setKeyed(.orphanRowTimer(endpoint), task: Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(.confirmStopExpired(endpoint: endpoint, generation: generation)))
                })
            case .cancelRowConfirmExpiry(let endpoint): tasks.cancelKeyed(.orphanRowTimer(endpoint))
            case .scheduleBulkConfirmExpiry(let generation, let delayMs):
                tasks.after(.orphanBulkTimer, ms: delayMs) { [weak self] in
                    guard let self else { return }
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(.bulkStopExpired(generation: generation)))
                }
            case .stopExternalSession(let endpoint):
                let stopGen = orphanBannerMachine.activeStopGeneration(for: endpoint)
                guard let accountID = activeAccount?.id else {
                    applyOrphanEffects(orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen))); return
                }
                let sessionName = externalSessionsByEndpoint[endpoint]?.sessionName
                tasks.setKeyed(.orphanStop(endpoint), task: Task { [weak self] in
                    guard let self else { return }
                    let verified = (try? await self.backend.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: false).verifiedStopped) ?? false
                    guard !Task.isCancelled else { return }
                    if verified {
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.stopVerified(endpoint: endpoint, generation: stopGen)))
                        try? await Task.sleep(for: .milliseconds(900))
                        guard !Task.isCancelled else { return }
                        if stopGen == nil || self.orphanBannerMachine.activeStopGeneration(for: endpoint) == stopGen {
                            self.externalSessionsByEndpoint.removeValue(forKey: endpoint)
                        }
                        self.tasks.removeKeyedWithoutCancel(.orphanStop(endpoint))
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.removeStoppedRow(endpoint: endpoint, generation: stopGen)))
                    } else {
                        self.tasks.removeKeyedWithoutCancel(.orphanStop(endpoint))
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen)))
                    }
                })
            case .startPipelineExternalTakeover(let endpoint):
                applyPipelineEffects(pipelineMachine.transition(.startReattach(endpoint: endpoint, origin: .externalTakeover)))
            case .scheduleSettledDismiss(let delayMs):
                let gen = orphanBannerMachine.settledGeneration
                tasks.after(.orphanSettledTimer, ms: delayMs) { [weak self] in
                    guard let self else { return }
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(gen > 0 ? .settledHoldExpiredForGeneration(generation: gen) : .settledHoldExpired))
                }
            }
        }
    }

    private func applyUXEffects(_ effects: [ComputeStageUXMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .schedulePopoverClose(let g, let ms): tasks.after(.popoverTimer, ms: ms) { [weak self] in self?.sendUXEvent(.popoverLingerExpired(generation: g)) }
            case .cancelPopoverTimer: tasks.cancel(.popoverTimer)
            case .scheduleBalanceHoverOpen(let g, let ms): tasks.after(.balanceHoverTimer, ms: ms) { [weak self] in self?.sendUXEvent(.balanceHoverDelayExpired(generation: g)) }
            case .scheduleBalanceHoverClose(let g, let ms): tasks.after(.balanceHoverTimer, ms: ms) { [weak self] in self?.sendUXEvent(.balanceLeaveLingerExpired(generation: g)) }
            case .cancelBalanceHoverTimer: tasks.cancel(.balanceHoverTimer)
            case .scheduleHitstopExpiry(let g, let ms): tasks.after(.hitstopTimer, ms: ms) { [weak self] in self?.sendUXEvent(.hitstopExpired(generation: g)) }
            case .cancelHitstopTimer: tasks.cancel(.hitstopTimer)
            }
        }
    }

    // MARK: - 1Hz Running Meter, Cost Guards & Testing Hooks

    private var shouldKeepBillingMaintenanceAlive: Bool {
        pipelineMachine.isRunning || (billingStartedAt != nil && { if case .exposing = pipelineMachine.state { true } else { false } }())
    }

    private func startMeterTimer() {
        meterTimerGeneration &+= 1
        let gen = meterTimerGeneration, tickInterval = meterTickInterval
        tasks.set(.meterTimer, task: Task { [weak self] in
            defer { if let self, self.meterTimerGeneration == gen { self.tasks.cancel(.meterTimer) } }
            var patrolTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self, self.meterTimerGeneration == gen, self.shouldKeepBillingMaintenanceAlive else { return }
                let now = self.clockProvider()
                let elapsed = max(0, Int(now.timeIntervalSince(self.billingStartedAt ?? self.runStartedAt ?? now)))
                self.telemetry.liveElapsedSeconds = elapsed
                self.telemetry.liveBilledCostCU = (Double(elapsed) / 3600.0) * self.currentRateCUPerHour
                if let pub = self.activePublicExposure, let expiresAt = pub.expiresAt, now >= expiresAt { self.closeActivePublicExposure(expired: true) }
                if self.evaluateRunningCostGuards(now: now) { return }
                patrolTicks += 1
                if patrolTicks % 2 == 0, self.tunnelMachine.isSSHConnected, case .ready(let runID, let endpoint, _) = self.pipelineMachine.state {
                    let expectedSSHGen = self.tunnelMachine.activeGeneration
                    let alive = await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                    guard !Task.isCancelled, self.meterTimerGeneration == gen else { return }
                    if !alive, self.tunnelMachine.isSSHConnected, self.tunnelMachine.activeGeneration == expectedSSHGen,
                       case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint {
                        self.logCompute(.warning, "Local SSH tunnel process exited; entering automatic SSH reconnect")
                        self.recordTimelineMilestone(stage: "ssh_patrol_drop", detail: "endpoint=\(endpoint)")
                        self.applyTunnelEffects(self.tunnelMachine.transition(.connectionDropped(generation: expectedSSHGen)), pipelineRunID: runID)
                    }
                }
            }
        })
    }

    internal func setActivePublicExposureForTesting(_ exposure: ComputePublicExposureHandle?) { activePublicExposure = exposure }

    @discardableResult
    public func evaluateRunningCostGuards(now: Date = Date()) -> Bool {
        guard shouldKeepBillingMaintenanceAlive else { return false }
        if let deadline = watchdogDeadlineAt {
            if now >= deadline {
                logCompute(.warning, "Max run duration guard reached; winding down automatically")
                confirmWindDownStop(reason: .maxRunLimitReached); return true
            }
        } else {
            let effectiveMaxRunMinutes = effectiveActiveMaxRunMinutes
            if effectiveMaxRunMinutes > 0, liveElapsedSeconds >= effectiveMaxRunMinutes * 60 {
                logCompute(.warning, "Max run minutes (\(effectiveMaxRunMinutes)m) reached; winding down automatically")
                confirmWindDownStop(reason: .maxRunLimitReached); return true
            }
        }
        if let base = usageSnapshot?.balanceCU ?? activeAccount?.lastKnownBalanceCU,
           guardsConfig.balanceFloorCU > 0, (base - liveBilledCostCU) <= guardsConfig.balanceFloorCU {
            logCompute(.warning, "Balance floor guard (\(guardsConfig.balanceFloorCU) CU) reached; winding down automatically")
            confirmWindDownStop(reason: .balanceFloorReached); return true
        }
        return false
    }

    internal func setMeterTelemetryForTesting(elapsedSeconds: Int, billedCostCU: Double, deadline: Date? = nil) {
        telemetry.liveElapsedSeconds = elapsedSeconds; telemetry.liveBilledCostCU = billedCostCU
        if let deadline { watchdogDeadlineAt = deadline }
    }

    internal func setWorkloadProgressForTesting(_ progress: ComputeWorkloadProgress?) {
        telemetry.workloadProgress = progress
        if let m = progress?.measuredVRAMGB, m.isFinite, m > 0 { activeMeasuredVRAMGB = m }
    }

    internal func backfillMeasuredVRAM(fromProgressLine line: String) {
        guard let range = line.range(of: "HIMALAYA_VRAM_MIB:"),
              let mib = Double(String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)),
              mib.isFinite, mib > 0 else { return }
        let gib = (mib / 1024.0 * 10.0).rounded() / 10.0
        if gib > 0 { activeMeasuredVRAMGB = gib }
    }

    internal func applyDriveConsentEventForTesting(_ event: ColabDriveConsentMachine.Event) {
        applyDriveConsentEffects(transitionDriveConsent(event))
    }

    private func stopMeterTimer() {
        meterTimerGeneration &+= 1; tasks.cancel(.meterTimer); stopSessionMaintenanceLoops()
    }

    // MARK: - Guarded 8-Minute Kernel Heartbeat & Continuous Local Artifact Sync

    public var activeArtifactSyncRemoteDirectory: String? {
        ComputeArtifactSyncConfig.defaultRemoteDirectory(for: effectiveExecutionConfig.recipe, driveMounted: _driveConsentMachine.state == .mounted)
    }

    public var supportsArtifactSyncForActiveRecipe: Bool { activeArtifactSyncRemoteDirectory != nil }
    public var resolvedArtifactSyncBaseDirectoryURL: URL { artifactSyncConfig.resolvedBaseDirectoryURL() }

    /// P11: Cached abbreviated display path for UI rendering.
    public var resolvedArtifactSyncBaseDirectoryDisplayPath: String {
        access(keyPath: \.artifactSyncConfig)
        if let cached = cachedArtifactBaseDisplayPath { return cached }
        let value = (resolvedArtifactSyncBaseDirectoryURL.path as NSString).abbreviatingWithTildeInPath
        cachedArtifactBaseDisplayPath = value
        return value
    }

    public var activeArtifactSyncLocalDirectoryURL: URL {
        if let activePath = activeArtifactSyncLocalDirectoryPath, !activePath.isEmpty {
            return URL(fileURLWithPath: activePath, isDirectory: true)
        }
        return resolvedArtifactSyncBaseDirectoryURL
    }

    /// P12: Non-blocking `NSOpenPanel.begin` instead of blocking `runModal()`.
    public func chooseArtifactSyncBaseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.directoryURL = resolvedArtifactSyncBaseDirectoryURL
        panel.begin { [weak self] response in
            guard response == .OK, let selected = panel.url else { return }
            Task { @MainActor [weak self] in self?.artifactSyncConfig.localBaseDirectoryPath = selected.path }
        }
    }

    public func resetArtifactSyncBaseDirectoryToDefault() { artifactSyncConfig.localBaseDirectoryPath = nil }

    public func openLocalArtifactDirectory() {
        let targetURL = activeArtifactSyncLocalDirectoryURL
        if enableIO {
            try? FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(targetURL)
        }
    }

    public func triggerManualArtifactSync() {
        guard case .ready(let runID, let endpoint, _) = pipelineMachine.state,
              let accountID = activeAccount?.id, let remoteDir = activeArtifactSyncRemoteDirectory, !isArtifactSyncInFlight else { return }
        let request = makeArtifactSyncRequest(accountID: accountID, endpoint: endpoint, remoteDir: remoteDir)
        tasks.set(.manualArtifactSync, task: Task { [weak self] in
            guard let self else { return }
            await self.runSingleArtifactSyncPass(runID: runID, request: request, isManual: true)
            self.tasks.cancel(.manualArtifactSync)
        })
    }

    private func makeArtifactSyncRequest(accountID: String, endpoint: String, remoteDir: String, minFileAgeSeconds: Double = 2.0, timeoutSeconds: Int = 45) -> ComputeArtifactSyncRequest {
        ComputeArtifactSyncRequest(
            accountID: accountID, sessionName: activeSessionName, endpoint: endpoint, remoteDirectory: remoteDir,
            localDirectoryPath: ensureActiveArtifactSyncLocalDirectoryPath(endpoint: endpoint, sessionName: activeSessionName),
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: effectiveExecutionConfig.recipe),
            minFileAgeSeconds: minFileAgeSeconds, timeoutSeconds: timeoutSeconds
        )
    }

    private func ensureActiveArtifactSyncLocalDirectoryPath(endpoint: String, sessionName: String?) -> String {
        if let existing = activeArtifactSyncLocalDirectoryPath, !existing.isEmpty { return existing }
        let folder = ComputeArtifactSyncConfig.sessionFolderName(recipe: effectiveExecutionConfig.recipe, sessionName: sessionName, endpoint: endpoint)
        let path = resolvedArtifactSyncBaseDirectoryURL.appendingPathComponent(folder, isDirectory: true).path
        activeArtifactSyncLocalDirectoryPath = path
        return path
    }

    private func startSessionMaintenanceLoops(runID: UInt64) {
        guard pipelineMachine.isRunning, pipelineMachine.activeRunID == runID, let endpoint = pipelineMachine.activeEndpoint else { return }
        ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
        if case .ready = pipelineMachine.state { startArtifactSyncLoopIfEligible(runID: runID, endpoint: endpoint) }
    }

    private func ensureKernelHeartbeatRunning(runID: UInt64, endpoint: String) {
        if tasks.has(.kernelHeartbeat), kernelHeartbeatRunID == runID, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint { return }
        startKernelHeartbeatLoop(runID: runID, endpoint: endpoint)
    }

    private func stopSessionMaintenanceLoops() {
        kernelHeartbeatGeneration &+= 1; kernelHeartbeatRunID = 0; isArtifactSyncInFlight = false
        tasks.cancel(.kernelHeartbeat); tasks.cancel(.artifactSyncLoop); tasks.cancel(.manualArtifactSync)
    }

    private func reconcileArtifactSyncLoopWithConfigChange() {
        guard case .ready(let runID, let endpoint, _) = pipelineMachine.state else { return }
        if artifactSyncConfig.enabled { startArtifactSyncLoopIfEligible(runID: runID, endpoint: endpoint) } else { tasks.cancel(.artifactSyncLoop) }
    }

    private func handleMaintenanceBackendError(
        _ error: any Error, runID: UInt64, endpoint: String, logPrefix: String,
        onCancelled: () -> Void = {}, onTerminal: (String) -> Void = { _ in }, onTransient: (String) -> Void
    ) -> Bool {
        guard !Task.isCancelled, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint else {
            onCancelled(); return false
        }
        if let err = error as? ComputeBackendError {
            switch err {
            case .cancelled:
                onCancelled(); return false
            case .proxyGuardBlockedAssign:
                logCompute(.error, "\(logPrefix) blocked forbidden Client.assign; marking session lost")
                onTerminal(localizedBackendError(err))
                applyPipelineEffects(pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: liveBilledCostCU)))
                return false
            case .sessionLost404:
                logCompute(.warning, "\(logPrefix) detected reclaimed remote runtime (404)")
                onTerminal(localizedBackendError(err))
                applyPipelineEffects(pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: liveBilledCostCU)))
                return false
            default:
                let detail = localizedBackendError(err)
                onTransient(detail)
                logCompute(.warning, "\(logPrefix) transient failure: \(detail)")
                return true
            }
        }
        let detail = error.localizedDescription
        onTransient(detail)
        logCompute(.warning, "\(logPrefix) transient error: \(detail)")
        return true
    }

    private func startKernelHeartbeatLoop(runID: UInt64, endpoint: String) {
        kernelHeartbeatGeneration &+= 1
        let gen = kernelHeartbeatGeneration
        tasks.cancel(.kernelHeartbeat); kernelHeartbeatRunID = 0
        guard let sessionName = activeSessionName, !sessionName.isEmpty else { kernelHeartbeatPhase = .idle; return }
        kernelHeartbeatRunID = runID
        if case .idle = kernelHeartbeatPhase { kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0) }
        let interval = kernelHeartbeatInterval
        tasks.set(.kernelHeartbeat, task: Task { [weak self] in
            defer { if let self, self.kernelHeartbeatGeneration == gen { self.tasks.cancel(.kernelHeartbeat); self.kernelHeartbeatRunID = 0 } }
            guard let self, self.kernelHeartbeatGeneration == gen else { return }
            guard await self.performSingleKernelHeartbeat(runID: runID, endpoint: endpoint, interval: interval) else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.kernelHeartbeatGeneration == gen else { return }
                if !(await self.performSingleKernelHeartbeat(runID: runID, endpoint: endpoint, interval: interval)) { return }
            }
        })
    }

    private func performSingleKernelHeartbeat(runID: UInt64, endpoint: String, interval: Duration) async -> Bool {
        guard shouldKeepBillingMaintenanceAlive, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint,
              let accountID = activeAccount?.id, let currentSession = activeSessionName, !currentSession.isEmpty else {
            return shouldKeepBillingMaintenanceAlive && pipelineMachine.activeRunID == runID
        }
        do {
            let result = try await backend.sendKernelHeartbeat(accountID: accountID, sessionName: currentSession, endpoint: endpoint)
            guard !Task.isCancelled, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint else { return false }
            let nextCount = kernelHeartbeatPhase.beatCount + 1
            kernelHeartbeatPhase = .active(lastBeatAt: result.timestamp, beatCount: nextCount)
            if nextCount == 1 { logCompute(.info, "Guarded Colab kernel heartbeat verified (interval \(interval))") }
            return true
        } catch {
            return handleMaintenanceBackendError(error, runID: runID, endpoint: endpoint, logPrefix: "Kernel heartbeat") { detail in
                self.kernelHeartbeatPhase = .degraded(lastBeatAt: self.kernelHeartbeatPhase.lastBeatAt, beatCount: self.kernelHeartbeatPhase.beatCount, detail: detail)
            }
        }
    }

    private func startArtifactSyncLoopIfEligible(runID: UInt64, endpoint: String) {
        tasks.cancel(.artifactSyncLoop)
        guard artifactSyncConfig.enabled, activeArtifactSyncRemoteDirectory != nil else { return }
        _ = ensureActiveArtifactSyncLocalDirectoryPath(endpoint: endpoint, sessionName: activeSessionName)
        let interval = artifactSyncIntervalOverride ?? .seconds(artifactSyncConfig.intervalSeconds)
        tasks.set(.artifactSyncLoop, task: Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, self.artifactSyncConfig.enabled else { return }
                guard case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint,
                      let accountID = self.activeAccount?.id, let remoteDir = self.activeArtifactSyncRemoteDirectory else {
                    if !self.pipelineMachine.isRunning || self.pipelineMachine.activeRunID != runID { return }
                    continue
                }
                let req = self.makeArtifactSyncRequest(accountID: accountID, endpoint: endpoint, remoteDir: remoteDir)
                if !(await self.runSingleArtifactSyncPass(runID: runID, request: req, isManual: false)) { return }
            }
        })
    }

    private func recordSyncedArtifacts(_ result: ComputeArtifactSyncResult, logMessage: (Int, Int64) -> String) {
        if result.downloadedFiles > 0 {
            sessionSyncedArtifactsCount += result.downloadedFiles
            sessionSyncedArtifactsBytes += result.downloadedBytes
            logCompute(.info, logMessage(result.downloadedFiles, result.downloadedBytes))
        }
    }

    @discardableResult
    private func runSingleArtifactSyncPass(runID: UInt64, request: ComputeArtifactSyncRequest, isManual: Bool) async -> Bool {
        guard !isArtifactSyncInFlight else { return true }
        isArtifactSyncInFlight = true; let previousPhase = artifactSyncPhase; artifactSyncPhase = .syncing
        defer { isArtifactSyncInFlight = false }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            guard !Task.isCancelled, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == request.endpoint else {
                artifactSyncPhase = previousPhase; return false
            }
            recordSyncedArtifacts(result) { "Synced \($0) artifact(s) (\(Self.formatByteCount($1))) to local directory" }
            if result.downloadedFiles == 0 && isManual {
                logCompute(.info, "Manual artifact sync complete (all \(result.skippedUpToDateFiles) files up to date)")
            }
            artifactSyncPhase = .synced(lastResult: result); return true
        } catch {
            return handleMaintenanceBackendError(error, runID: runID, endpoint: request.endpoint, logPrefix: "Artifact sync", onCancelled: { self.artifactSyncPhase = previousPhase }, onTerminal: { self.artifactSyncPhase = .failed(detail: $0) }, onTransient: { self.artifactSyncPhase = .failed(detail: $0) })
        }
    }

    /// CE #10: Always reset `artifactSyncPhase` in `catch` so teardown never leaves `.syncing` stuck.
    private func performFinalBestEffortArtifactSyncBeforeStop(accountID: String, endpoint: String, sessionName: String?) async {
        guard artifactSyncConfig.enabled, let remoteDir = activeArtifactSyncRemoteDirectory, !isArtifactSyncInFlight else { return }
        let request = makeArtifactSyncRequest(accountID: accountID, endpoint: endpoint, remoteDir: remoteDir, minFileAgeSeconds: 0.5, timeoutSeconds: 12)
        isArtifactSyncInFlight = true; artifactSyncPhase = .syncing; defer { isArtifactSyncInFlight = false }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            recordSyncedArtifacts(result) { count, _ in "Final pre-stop artifact sync pulled \(count) file(s) before VM teardown" }
            artifactSyncPhase = .synced(lastResult: result)
        } catch {
            artifactSyncPhase = .failed(detail: localizedBackendError(error))
            logCompute(.warning, "Final pre-stop artifact sync skipped/failed (proceeding with teardown): \(error)")
        }
    }

    private func recordHistory(outcome: ComputeRunOutcome, costCU: Double) {
        let execConfig = effectiveExecutionConfig
        let modelName = activeExecutionModelSpec?.displayName ?? execConfig.customModelRepoID ?? execConfig.modelID
        let entry = ComputeRunHistoryEntry(
            title: "\((activeAllocationAccelerator ?? execConfig.accelerator).cliFlagValue) · \(modelName)",
            startedAt: runStartedAt ?? Date(), durationSeconds: liveElapsedSeconds, estimatedCostCU: costCU,
            outcome: outcome, recipe: execConfig.recipe, draftSnapshot: execConfig,
            wasExternalTakeover: activeTakeoverOriginSession != nil, externalEndpoint: activeTakeoverOriginSession?.endpoint
        )
        recentRuns.insert(entry, at: 0)
        if recentRuns.count > 12 { recentRuns.removeLast(recentRuns.count - 12) }
        schedulePersistState()
    }

    private func logCompute(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        logCenter.log(level, category: .compute, source: "Compute", message)
    }

    private func parseBackendError(_ error: any Error) -> (summary: String, detail: String?, bracketCode: String?) {
        guard let computeErr = error as? ComputeBackendError else { return (error.localizedDescription, nil, nil) }
        let summary = l10nProvider().computeBackendErrorMessage(computeErr)
        switch computeErr {
        case .backendFailure(let code):
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? (summary, nil, nil) : (summary, "code=\(trimmed)", trimmed)
        case .tunnelStartupTimedOut(_, let detail), .sshTunnelFailed(_, let detail), .cloudflareTunnelFailed(let detail):
            return (summary, ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail), nil)
        default:
            return (summary, nil, nil)
        }
    }

    public func localizedBackendError(_ error: any Error) -> String {
        let parsed = parseBackendError(error)
        if let code = parsed.bracketCode { return "\(parsed.summary) [code: \(code)]" }
        if let detail = parsed.detail { return "\(parsed.summary)\n\n\(detail)" }
        return parsed.summary
    }

    private func makeInlineError(for error: any Error) -> ComputeInlineError {
        let parsed = parseBackendError(error)
        return ComputeInlineError(summary: parsed.summary, details: parsed.detail)
    }

    // MARK: - Formatting Helpers (Zero ICU DateFormatter / NumberFormatter / ByteCountFormatter)

    public static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let h = clamped / 3600, m = (clamped % 3600) / 60, s = clamped % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    public static func formatRunnableHoursMinutes(_ seconds: Int, l10n: L10n) -> String {
        let clamped = max(0, seconds)
        return l10n.computeFormatRunnableDuration(hours: clamped / 3600, minutes: (clamped % 3600) / 60)
    }

    public static func formatClockHHMM(_ date: Date) -> String {
        String(format: "%02d:%02d", sharedCalendar.component(.hour, from: date), sharedCalendar.component(.minute, from: date))
    }

    /// P9: Zero-ICU byte count formatter replacing `ByteCountFormatter.string(...)` in SwiftUI bodies.
    public static func formatByteCount(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        if value < 1_000 { return "\(value) B" }
        if value < 1_000_000 { return String(format: "%.1f KB", Double(value) / 1_000.0) }
        if value < 1_000_000_000 { return String(format: "%.1f MB", Double(value) / 1_000_000.0) }
        return String(format: "%.2f GB", Double(value) / 1_000_000_000.0)
    }
}

// MARK: - Colab Toolchain Lifecycle (install / upgrade / repair / uninstall through an interactive terminal script)
//
// Single source of truth: `toolchainMachine` (pure FSM). Every run is stamped with a `runID`; stale callbacks are dropped by
// the machine, and every `.running` canvas exits via snapshot/probe completion, failure, user Cancel or the 15-minute tick.

extension ComputeViewModel {
    // MARK: Derived state

    /// True while a toolchain mutation (terminal run, launch hand-off or L2 account purge) is in flight; feeds the launch gate.
    public var isToolchainMutationInProgress: Bool {
        if isToolchainLaunching { return true }
        switch toolchainMachine.canvas {
        case .running: return true
        case .confirmUninstall(_, _, let purging, _, _): return purging
        default: return false
        }
    }

    /// The running canvas whose sheet was closed: the stage footer shows a one-line progress row instead.
    public var isToolchainDegradedToStageFooter: Bool {
        if case .running(_, _, _, _, _, true, _, _) = toolchainMachine.canvas { return true }
        return false
    }

    /// First-run "CLI not installed yet": a neutral guided state, never a red error.
    public var isFirstRunToolchainMissing: Bool {
        toolchainReport?.compatibility == .notInstalled && !isToolchainMutationInProgress
    }

    /// Canvases that download something show the `NetworkRouteStrip`.
    public var toolchainCanvasShowsRoute: Bool {
        switch toolchainMachine.canvas {
        case .install, .needsAction: true
        case .failed(let op, _, _): op.requiresNetwork
        default: false
        }
    }

    public var toolchainUsesMirror: Bool { if case .directBlocked(true) = toolchainRoute { true } else { false } }

    /// Single-line command for "Install it yourself" (credential-free; honours an explicitly saved proxy only).
    public var toolchainManualInstallCommand: String? {
        try? ColabToolchainInstallerService.buildManualCopyCommand(
            operation: .install, proxyConfig: proxyHub.config, hasExplicitProxyConfig: proxyHub.hasExplicitConfig, useChinaMirror: toolchainUsesMirror
        )
    }

    // MARK: Sheet entry / exit

    public func openToolchainManager() {
        toolchainMutationBlockReason = nil; toolchainCustomPathError = nil
        if case .running = toolchainMachine.canvas {
            _ = toolchainMachine.setStageFooterDegraded(false)
        } else if let report = toolchainReport {
            toolchainMachine.refresh(report: report, now: clockProvider())
        }
        sendUXEvent(.closePopover)
        presentSheet(.toolchainManager)
        if toolchainCanvasShowsRoute { refreshToolchainRoute() }
        if !isToolchainMutationInProgress { recheckToolchain() }
    }

    /// Called for every way the toolchain sheet goes away (close button, Esc, replaced by another sheet).
    private func handleToolchainSheetDismissed() {
        toolchainMutationBlockReason = nil; toolchainCustomPathError = nil
        tasks.cancel(.toolchainRoute)
        switch toolchainMachine.canvas {
        case .running: _ = toolchainMachine.setStageFooterDegraded(true)
        case .confirmUninstall(_, _, true, _, _): _ = toolchainMachine.cancel()
        case .completed, .failed, .confirmUninstall: returnToolchainToOverview()
        case .install, .ready, .needsAction: break
        }
    }

    /// Back to the inspection-derived canvas (also "Reinstall…" after an uninstall, and "Back" from failed / confirm pages).
    public func returnToolchainToOverview() {
        toolchainMutationBlockReason = nil
        guard let report = toolchainReport else { return }
        let showedRoute = toolchainCanvasShowsRoute
        toolchainMachine.returnToOverview(report: report, now: clockProvider())
        if activeSheet == .toolchainManager, toolchainCanvasShowsRoute, !showedRoute { refreshToolchainRoute() }
    }

    /// "Next: sign in to Google" on the completed page.
    public func finishToolchainAndBeginSignIn() {
        returnToolchainToOverview()
        beginOAuthAccountFlow(reauthorizingAccountID: nil)
    }

    // MARK: Inspection

    /// Forced re-inspection (refresh icon / "Check again"). `returnToOverview` also leaves a completed page.
    public func recheckToolchain(returnToOverview: Bool = false) {
        toolchainRecheckGeneration &+= 1; let gen = toolchainRecheckGeneration
        isToolchainRechecking = true
        tasks.set(.toolchainRecheck, task: Task { [weak self] in
            guard let self else { return }
            let report = await self.inspectToolchainAndSyncCustomPath(forceRefresh: true)
            guard !Task.isCancelled, self.toolchainRecheckGeneration == gen else { return }
            self.isToolchainRechecking = false
            guard let report else { return }
            self.toolchainReport = report
            let showedRoute = self.toolchainCanvasShowsRoute
            if returnToOverview { self.toolchainMachine.returnToOverview(report: report, now: self.clockProvider()) }
            else { self.toolchainMachine.refresh(report: report, now: self.clockProvider()) }
            if self.activeSheet == .toolchainManager, self.toolchainCanvasShowsRoute, !showedRoute { self.refreshToolchainRoute() }
        })
    }

    /// Every inspection is followed by a custom-path sync so a backend self-healed (vanished) path is cleared and persisted.
    private func inspectToolchainAndSyncCustomPath(forceRefresh: Bool) async -> ComputeToolchainReport? {
        let report = try? await backend.inspectToolchain(requiresPySocks: requiresPySocksForProxy, forceRefresh: forceRefresh)
        let effective = await backend.currentCustomColabPath()
        if effective != customColabPath { customColabPath = effective }
        return report
    }

    // MARK: Network route (real HEAD pre-flight; never trusts an unconfirmed default proxy)

    public func refreshToolchainRoute() {
        toolchainRouteGeneration &+= 1; let gen = toolchainRouteGeneration
        tasks.cancel(.toolchainRoute)
        let explicit = proxyHub.hasExplicitConfig
        guard explicit else { toolchainRoute = .unconfigured; return }
        toolchainRoute = .checking
        let config = proxyHub.config, mirror = toolchainMirrorConfirmed, probe = toolchainHeadProbe
        tasks.set(.toolchainRoute, task: Task { [weak self] in
            let route = await ColabToolchainInstallerService.preflightNetworkRoute(proxyConfig: config, hasExplicitConfig: explicit, mirrorConfirmed: mirror, headProbe: probe)
            guard let self, !Task.isCancelled, self.toolchainRouteGeneration == gen else { return }
            self.toolchainRoute = route
        })
    }

    /// `.openSettings` is handled by the view (it needs the shell navigation callback).
    public func handleToolchainRouteAction(_ action: NetworkRouteStripAction, l10n: L10n) {
        switch action {
        case .autoDetect: proxyHub.runAutoScan(l10n: l10n)
        case .importSystem: proxyHub.importFromSystemProxy(l10n: l10n)
        case .tryDirect: proxyHub.setRoutingMode(.direct); refreshToolchainRoute()
        case .recheck: refreshToolchainRoute()
        case .setMirrorConfirmed(let confirmed):
            toolchainMirrorConfirmed = confirmed
            if case .directBlocked = toolchainRoute { toolchainRoute = .directBlocked(mirrorConfirmed: confirmed) }
        case .openSettings: break
        }
    }

    // MARK: Mutation gate

    private func toolchainBlockReason(for operation: ColabToolchainOperationKind) -> ComputeToolchainMutationBlockReason? {
        let drive = _driveConsentMachine.state
        return ComputeToolchainMutationGate.blockReason(
            pipelineState: pipelineMachine.state, isSniperActive: _sniperMachine.state.isActive, isModelSwapBusy: modelSwapMachine.isBusy,
            isOAuthActive: oauthPhase != .idle, isDriveConsentActive: drive != .idle && !drive.isTerminal, operation: operation
        )
    }

    // MARK: Run lifecycle

    /// Install / reinstall / upgrade / switch / repair / uninstall. Gate-checked before and after quiescing the backend.
    public func startToolchainOperation(_ operation: ColabToolchainOperationKind) {
        guard !isToolchainLaunching, activeToolchainRun == nil else { return }
        if let reason = toolchainBlockReason(for: operation) { toolchainMutationBlockReason = reason; return }
        if operation.requiresNetwork && !toolchainRoute.canLaunchNetworkMutation { return }
        toolchainMutationBlockReason = nil
        let source: ColabToolchainInstallSource = operation.isUninstall ? toolchainMachine.previousSource : .uvManaged
        isToolchainLaunching = true
        tasks.set(.toolchainLaunch, task: Task { [weak self] in
            guard let self else { return }
            defer { self.isToolchainLaunching = false }
            // A Himalaya-guided install must not stay pinned to an old/stale user-chosen executable.
            if operation.requiresNetwork, self.customColabPath != nil {
                await self.backend.updateCustomColabPath(nil); self.customColabPath = nil
            }
            await self.backend.prepareToolchainMutation()
            guard !Task.isCancelled else { return }
            if let reason = self.toolchainBlockReason(for: operation) { self.toolchainMutationBlockReason = reason; return }
            let runID = UUID().uuidString.lowercased()
            let plan: ColabToolchainScriptPlan
            do {
                plan = try ColabToolchainInstallerService.buildTerminalScript(
                    operation: operation, runID: runID, proxyConfig: self.proxyHub.config,
                    hasExplicitProxyConfig: self.proxyHub.hasExplicitConfig, useChinaMirror: self.toolchainUsesMirror,
                    installSource: source, paths: self.paths
                )
            } catch {
                self.logCompute(.warning, "Toolchain script build failed for \(operation.tag): \(error)")
                if self.toolchainMachine.begin(operation, runID: runID, now: self.clockProvider()) {
                    _ = self.toolchainMachine.reportFailure(runID: runID, code: .terminalLaunchFailed)
                }
                return
            }
            guard self.toolchainMachine.begin(operation, runID: runID, now: self.clockProvider(), logPath: plan.logPath) else { return }
            self.logCompute(.info, "Toolchain \(operation.tag) started (run \(runID))")
            self.startToolchainObservation(runID: runID, operation: operation)
            do {
                let pref = self.proxyHub.config.launchOverrides.agyTerminalApp
                let terminalPref: AgyTerminalPreference = TerminalScriptLauncher.resolveTerminalAppURL(for: pref) != nil ? pref : .systemDefault
                try await ColabToolchainInstallerService.launchScript(plan: plan, paths: self.paths, terminalPreference: terminalPref, terminalOpener: self.toolchainTerminalOpener)
            } catch {
                self.logCompute(.warning, "Toolchain terminal launch failed: \(error)")
                if self.toolchainMachine.reportFailure(runID: runID, code: .terminalLaunchFailed) { self.settleToolchainRunIfEnded() }
            }
        })
    }

    /// "Stop waiting": exits a running canvas (or an in-flight L2 purge) immediately; the terminal itself is left alone.
    public func cancelToolchainWait() {
        guard toolchainMachine.cancel() else { return }
        settleToolchainRunIfEnded()
    }

    private func startToolchainObservation(runID: String, operation: ColabToolchainOperationKind) {
        activeToolchainRun = ToolchainRunContext(runID: runID, operation: operation, didRefreshAccounts: false)
        let token = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleToolchainAppDidBecomeActive() }
        }
        toolchainActivationObserverBox.install(token)
        let tick = toolchainTickInterval
        tasks.set(.toolchainPoll, task: Task { [weak self] in
            var iteration = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tick)
                guard !Task.isCancelled, let self, self.activeToolchainRun?.runID == runID else { return }
                // 1s tick drives the 15-minute deadlock guard; every 2nd tick reads progress + re-inspects.
                if self.toolchainMachine.tick(now: self.clockProvider()) { self.settleToolchainRunIfEnded(); return }
                iteration &+= 1
                if iteration % 2 == 0 { await self.pollToolchainRun(runID: runID) }
            }
        })
    }

    /// Returning from Terminal usually means the script just finished: poll once after a 300ms debounce.
    private func handleToolchainAppDidBecomeActive() {
        guard let runID = activeToolchainRun?.runID else { return }
        tasks.after(.toolchainActivation, ms: 300) { [weak self] in
            Task { @MainActor [weak self] in await self?.pollToolchainRun(runID: runID) }
        }
    }

    private func pollToolchainRun(runID: String) async {
        guard !isToolchainPollInFlight, activeToolchainRun?.runID == runID else { return }
        isToolchainPollInFlight = true
        defer { isToolchainPollInFlight = false }
        let paths = self.paths
        let snapshot = await Task.detached(priority: .utility) { ColabToolchainInstallerService.readProgressSnapshot(paths: paths) }.value
        guard activeToolchainRun?.runID == runID else { return }
        if let snapshot { _ = toolchainMachine.apply(snapshot) }
        if settleToolchainRunIfEnded() { return }

        guard let report = await inspectToolchainAndSyncCustomPath(forceRefresh: true), let run = activeToolchainRun, run.runID == runID else { return }
        toolchainReport = report
        // Refresh accounts once the CLI looks healthy so "recovered sign-in" / "Next: sign in" reflect the real keyring.
        if !run.operation.isUninstall, !run.didRefreshAccounts, report.isColabCLIReady, report.compatibility.isHealthy {
            activeToolchainRun?.didRefreshAccounts = true
            await refreshAccountsAfterToolchainChange()
            guard activeToolchainRun?.runID == runID else { return }
        }
        let provenance = await Task.detached(priority: .utility) { ColabToolchainInstallerService.readInstallProvenance(paths: paths) }.value
        guard activeToolchainRun?.runID == runID else { return }
        let uvIsHomebrew = report.uvExecutablePath.map { ColabToolchainResolver.isHomebrewManagedPath(URL(fileURLWithPath: $0)) } ?? false
        _ = toolchainMachine.reportProbe(
            runID: runID, report: report, activeAccountEmail: activeAccount?.email,
            uvInstalledByHimalaya: provenance?.uvInstalledByHimalaya ?? false, uvIsHomebrewManaged: uvIsHomebrew
        )
        settleToolchainRunIfEnded()
    }

    /// Exactly-once teardown when the machine has left `.running` for the active run; returns whether the run is over.
    @discardableResult
    private func settleToolchainRunIfEnded() -> Bool {
        guard let run = activeToolchainRun else { return true }
        if case .running(let id, _, _, _, _, _, _, _) = toolchainMachine.canvas, id == run.runID { return false }
        activeToolchainRun = nil
        tasks.cancel(.toolchainActivation); toolchainActivationObserverBox.invalidate()
        let operation = run.operation
        tasks.set(.toolchainFinalize, task: Task { [weak self] in await self?.finishToolchainRun(operation: operation) })
        tasks.cancel(.toolchainPoll)
        return true
    }

    private func finishToolchainRun(operation: ColabToolchainOperationKind) async {
        logCompute(.info, "Toolchain \(operation.tag) ended")
        await invalidateAndRefreshToolchainAndAccounts(didPurgeAccounts: operation == .uninstall(purgeAccounts: true))
        guard !Task.isCancelled, activeSheet != .toolchainManager else { return }
        switch toolchainMachine.canvas {
        case .completed(let op, _, _, _, _, _):
            HimalayaToastCenter.shared.show(l10nProvider().toolchainCompletedToast(op), tone: .success)
            returnToolchainToOverview()
        case .failed(_, .cancelled, _):
            returnToolchainToOverview()
        case .failed:
            // A background run failed while the sheet was closed: surface it (never silently swallow), unless another sheet is up.
            if activeSheet == nil { presentSheet(.toolchainManager) }
        default: break
        }
    }

    /// Unified post-mutation refresh: drops caches, refreshes (or clears) accounts, re-inspects, invalidates dependent checks.
    public func invalidateAndRefreshToolchainAndAccounts(didPurgeAccounts: Bool) async {
        await backend.invalidateToolchainCache()
        if didPurgeAccounts { clearAccountStateAfterPurge() } else { await refreshAccountsAfterToolchainChange() }
        if let report = await inspectToolchainAndSyncCustomPath(forceRefresh: true) {
            toolchainReport = report
            // Keep `.failed` intact so the error card stays visible (and `finishToolchainRun` handles background `.cancelled` exit).
            if case .failed = toolchainMachine.canvas {
                // Intentionally keep failure canvas until user dismisses, retries, or background cancellation exits it.
            } else {
                toolchainMachine.refresh(report: report, now: clockProvider())
            }
        }
        invalidateCheckItem(.cliToolchain); invalidateCheckItem(.keyring); invalidateCheckItem(.account)
        if let active = activeAccount { await refreshUsageAndSessions(for: active.id) }
    }

    private func refreshAccountsAfterToolchainChange() async {
        guard var loaded = try? await backend.listAccounts() else { return }
        if loaded.isEmpty, let adopted = try? await backend.adoptActiveKeyringAccount() {
            loaded = (try? await backend.listAccounts()) ?? [adopted]
        }
        accounts = loaded
    }

    private func clearAccountStateAfterPurge() {
        accounts = []; usageSnapshot = nil; externalSessionsByEndpoint = [:]; managedSessionCacheByEndpoint = [:]
        hasCompletedInitialSessionScan = false
        applyOrphanEffects(orphanBannerMachine.transition(.accountSignedOut))
    }

    // MARK: Uninstall (L1 keeps Google sign-in; L2 purges it in-app first, pessimistically)

    public func requestToolchainUninstall() {
        if let reason = toolchainBlockReason(for: .uninstall(purgeAccounts: false)) { toolchainMutationBlockReason = reason; return }
        toolchainMutationBlockReason = nil
        toolchainMachine.openUninstall(accountEmails: accounts.map(\.email))
    }

    public func setToolchainPurgeAccounts(_ purge: Bool) { toolchainMachine.setPurgeAccounts(purge) }

    public func confirmToolchainUninstall() {
        guard case .confirmUninstall(let purge, _, false, _, let purged) = toolchainMachine.canvas else { return }
        let operation = ColabToolchainOperationKind.uninstall(purgeAccounts: purge)
        if let reason = toolchainBlockReason(for: operation) { toolchainMutationBlockReason = reason; return }
        toolchainMutationBlockReason = nil
        guard purge, !purged else { startToolchainOperation(operation); return }
        let runID = UUID().uuidString.lowercased()
        guard toolchainMachine.beginPurge(runID: runID) else { return }
        let backendRef = backend
        tasks.set(.toolchainPurge, task: Task { [weak self] in
            var code: ColabToolchainFailureCode?
            do { try await backendRef.purgeAllAccountsAndKeychain() } catch { code = .accountPurgeFailed }
            guard let self else { return }
            // Reality wins even if the UI already timed out / was cancelled: a successful purge always clears local state.
            if code == nil { self.clearAccountStateAfterPurge(); self.invalidateCheckItem(.account) }
            self.tasks.cancel(.toolchainPurgeTimeout)
            guard self.toolchainMachine.finishPurge(runID: runID, error: code) else { return }
            if let code { self.logCompute(.warning, "Account purge before uninstall failed: \(code.rawValue)"); return }
            self.startToolchainOperation(operation)
        })
        tasks.after(.toolchainPurgeTimeout, ms: toolchainPurgeTimeoutMs) { [weak self] in
            guard let self, self.toolchainMachine.finishPurge(runID: runID, error: .timedOut) else { return }
            self.logCompute(.warning, "Account purge before uninstall timed out")
        }
    }

    // MARK: Custom CLI path

    public func chooseCustomColabPath(_ path: String) {
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue, FileManager.default.isExecutableFile(atPath: expanded) else {
            toolchainCustomPathError = l10nProvider().toolchainCustomPathInvalid; return
        }
        applyCustomColabPath(expanded)
    }

    public func clearCustomColabPath() { applyCustomColabPath(nil) }

    private func applyCustomColabPath(_ path: String?) {
        if let reason = toolchainBlockReason(for: .repair) { toolchainMutationBlockReason = reason; return }
        toolchainMutationBlockReason = nil; toolchainCustomPathError = nil
        tasks.set(.toolchainCustomPath, task: Task { [weak self] in
            guard let self else { return }
            await self.backend.updateCustomColabPath(path)
            guard !Task.isCancelled else { return }
            self.customColabPath = path
            self.invalidateCheckItem(.cliToolchain)
            self.recheckToolchain(returnToOverview: true)
        })
    }
}
