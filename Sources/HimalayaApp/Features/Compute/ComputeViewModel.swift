import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import Network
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
    case modelBrowser(isHotSwap: Bool)
    public var id: String {
        switch self {
        case .oauth(let id): "oauth-\(id ?? "new")"
        case .secretEditor(let k): "secret-\(k.rawValue)"
        case .stopConfirmation: "stop-confirm"
        case .unknownVRAMConfirmation: "unknown-vram-confirm"
        case .switchAccount(let a): "switch-\(a.id)"
        case .removeAccount(let a): "remove-\(a.id)"
        case .toolchainManager: "toolchain-manager"
        case .modelBrowser(let isHotSwap): "model-browser-\(isHotSwap ? "hotswap" : "draft")"
        }
    }
}

public struct ComputeModelBrowserRequestKey: Equatable, Hashable, Sendable {
    public let recipe: ComputeRecipe
    public let category: HFModelCatalogCategory
    public let sort: HFModelCatalogSort
    public let query: String
    public let limit: Int
    public let proxyGeneration: UInt64
    public let hfSecretGeneration: UInt64

    public init(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int = 24,
        proxyGeneration: UInt64 = 0,
        hfSecretGeneration: UInt64 = 0
    ) {
        self.recipe = recipe
        self.category = category
        self.sort = sort
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.limit = min(max(1, limit), 24)
        self.proxyGeneration = proxyGeneration
        self.hfSecretGeneration = hfSecretGeneration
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
        case driveRequest, sshTunnel, cloudflareExposure, diagnosticCopyHitstop, hfSearch, modelBrowser, popoverTimer, balanceHoverTimer
        case hitstopTimer, receiptTimer, readyConfirmTimer, portDebounce, renewalConfirm, extendWatchdog, secretRemoveTimer
        case oauth, configSheetAction, proxyRefresh, manualUsageRefresh, persistDebounce, activeBootstrap, orphanBulkTimer
        case orphanSettledTimer, codingAgent, codingAgentAutoSync, codexCopyHitstop, activeModelSwap, modelSwapHitstop
        case modelSwapCancelTimeout, modelSwapReconcile, backgroundTunnelReconnect, networkPathDebounce, wakeGraceDebounce
        case leaseRecovery, reattachReconcile, metadataLaunchAwait
        case guardShutdownFence, shuttleAction, wakeOwnerInspect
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

private final class ComputeNetworkPathObserverBox: @unchecked Sendable {
    private struct State {
        var monitor: NWPathMonitor?
        var lastSignature: String?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let queue = DispatchQueue(label: "com.himalaya.compute.netpath", qos: .utility)

    func start(onChange: @escaping @Sendable (_ isSatisfied: Bool) -> Void) {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let interfaces = path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            let sig = "\(path.status)|\(path.isExpensive)|\(path.isConstrained)|\(interfaces)"
            let shouldFire: Bool = self.lock.withLock { st in
                if st.lastSignature == nil {
                    st.lastSignature = sig
                    return false
                }
                guard st.lastSignature != sig else { return false }
                st.lastSignature = sig
                return true
            }
            if shouldFire {
                onChange(path.status == .satisfied)
            }
        }
        let previous = lock.withLock { st -> NWPathMonitor? in
            let old = st.monitor
            st.monitor = monitor
            st.lastSignature = nil
            return old
        }
        previous?.cancel()
        monitor.start(queue: queue)
    }

    func invalidate() {
        let previous = lock.withLock { st -> NWPathMonitor? in
            let old = st.monitor
            st.monitor = nil
            st.lastSignature = nil
            return old
        }
        previous?.cancel()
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
            if case .modelBrowser = oldValue { clearModelBrowserState() }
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
    public private(set) var modelBrowserItems: [ComputeHFModelSearchItem] = []
    public private(set) var isLoadingModelBrowser: Bool = false
    public private(set) var modelBrowserError: String?
    public private(set) var modelBrowserRequestKey: ComputeModelBrowserRequestKey?

    public var draftConfig: ComputeDraftConfig = ComputeDraftConfig.defaultConfig(for: .llm) {
        didSet {
            guard draftConfig != oldValue else { return }
            if draftConfig.isExtraLlamaArgsValid { lastValidExtraLlamaArgs = draftConfig.extraLlamaArgs }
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
    public private(set) var activeMetadataFetchKeys: Set<String> = []
    public private(set) var isAwaitingMetadataBeforeLaunch: Bool = false
    public private(set) var isTerminating: Bool = false
    public private(set) var activeRunLease: ActiveRunLease?
    public private(set) var activeRunAccountID: String?
    public private(set) var isBalanceFloorWarningActive: Bool = false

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
    @ObservationIgnored public private(set) var pendingAllocationNotebookHash: String?
    public private(set) var activeMeasuredVRAMGB: Double?
    public private(set) var activeAllocationAccelerator: ColabAccelerator?
    public private(set) var activeRuntimeRegion: ColabRuntimeRegion?
    public private(set) var activeMeasuredTokPerSec: Double?
    public private(set) var activeActualContextWindow: Int?
    public private(set) var activeMMProjFile: String?
    public private(set) var activeRemoteAuth: RemoteAuthSnapshot?
    public private(set) var activeRemoteDisplayName: String?
    public private(set) var localOwnedLeaseEpoch: Int?
    public private(set) var measuredBurnRateSnapshot: MeasuredBurnRateSnapshot?
    public private(set) var isShuttleActionInFlight: Bool = false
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
    @ObservationIgnored private let networkPathObserverBox = ComputeNetworkPathObserverBox()
    @ObservationIgnored private var customModelLookupTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pendingTerminationLocalCloseEndpoint: String?
    @ObservationIgnored private var pendingTerminationHadAsyncWork: Bool = false
    @ObservationIgnored private var pendingReleaseToken: UserReleaseToken?
    @ObservationIgnored private var usageSnapshotBilledBaselineCU: Double = 0.0
    @ObservationIgnored private var localPortInUseRetryCount: Int = 0
    @ObservationIgnored private var consecutiveSSH429Count: Int = 0
    @ObservationIgnored private var needsRemoteSSHReapBeforeNextOpen: Bool = false
    @ObservationIgnored private var lastRemoteSSHReapAt: Date?
    @ObservationIgnored internal var ssh429ReapCooldownSeconds: TimeInterval = 30.0
    @ObservationIgnored private var codingAgentAutoSyncGeneration: UInt64 = 0
    @ObservationIgnored private var sniperRequestedActivityMode: SystemActivityAssertionMode = .none
    @ObservationIgnored private var activeSystemActivityMode: SystemActivityAssertionMode = .none
    @ObservationIgnored internal var wakeGraceDelayMs: Int = 3_000
    @ObservationIgnored internal var networkPathDebounceMs: Int = 1_500
    @ObservationIgnored internal var metadataAwaitBeforeLaunchTimeout: Duration = .milliseconds(2_500)
    @ObservationIgnored internal var modelSwapCancelTimeoutOverride: Duration?
    @ObservationIgnored internal var fastReconnectDelayOverride: Duration?
    @ObservationIgnored internal var backgroundReconnectDelayOverride: Duration?
    @ObservationIgnored internal var leaseRecoveryRetryDelayOverride: Duration?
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
    @ObservationIgnored private var inFlightCodingAgentDescriptor: CodingAgentEndpointDescriptor?
    @ObservationIgnored private var oauthGeneration: UInt64 = 0
    @ObservationIgnored private var configSheetActionGeneration: UInt64 = 0
    @ObservationIgnored private var secretMutationGeneration: [ComputeSecretKind: UInt64] = [:]
    @ObservationIgnored private var hfSearchGeneration: UInt64 = 0
    @ObservationIgnored private var modelBrowserGeneration: UInt64 = 0
    @ObservationIgnored private var modelBrowserSessionCache: [ComputeModelBrowserRequestKey: [ComputeHFModelSearchItem]] = [:]
    @ObservationIgnored private var modelBrowserCacheOrder: [ComputeModelBrowserRequestKey] = []
    @ObservationIgnored private var usageRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var envRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var proxyRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var isActiveRunExternalTakeover: Bool = false
    @ObservationIgnored private var isActiveRunHimalayaManagedShuttle: Bool = false
    @ObservationIgnored private var pendingAttachRemoteSwapdAlive: Bool = false
    @ObservationIgnored private var pendingAttachRemoteSwapTarget: ComputeModelSwapTarget?
    @ObservationIgnored private var pendingReattachForceClaim: Bool = false
    @ObservationIgnored private var lastValidExtraLlamaArgs: String = ""
    @ObservationIgnored private var burnRateCalibrationBaseline: (accountID: String, accelerator: ColabAccelerator, snapshot: ComputeUsageSnapshot)?
    @ObservationIgnored private var shuttleOperationGeneration: UInt64 = 0
    @ObservationIgnored private var guardFenceGeneration: UInt64 = 0
    @ObservationIgnored private var wakeInspectGeneration: UInt64 = 0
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
            Task { @MainActor [weak self] in self?.handleSystemDidWake() }
        }
        wakeObserverBox.install(token)
        if enableIO {
            networkPathObserverBox.start { [weak self] isSatisfied in
                Task { @MainActor [weak self] in
                    self?.handleNetworkPathChanged(isSatisfied: isSatisfied)
                }
            }
        }
    }

    deinit { wakeObserverBox.invalidate(); networkPathObserverBox.invalidate(); toolchainActivationObserverBox.invalidate() }

    private func rebuildSavedCustomModelsIndex() {
        var map: [String: ComputeCustomModelEntry] = [:]; map.reserveCapacity(savedCustomModels.count)
        for entry in savedCustomModels {
            let normKey = CanonicalHFRepoID.cacheKey(entry.repoID) ?? entry.repoID.lowercased()
            let key = "\(entry.recipe.rawValue):\(normKey)"
            if map[key] == nil { map[key] = entry }
        }
        savedCustomModelsByKey = map
    }

    // MARK: - Derived Domain Projections (Pure Computed Properties)

    public var localDeviceIdentity: ColabDeviceIdentity { backend.localDeviceIdentity() }
    public var activeAccount: ComputeAccountSummary? { accounts.first(where: \.isActive) ?? accounts.first }
    public var extraLlamaArgsValidationError: ColabLlamaArgsValidationError? { draftConfig.extraLlamaArgsValidationError }
    public var isExtraLlamaArgsValid: Bool { draftConfig.isExtraLlamaArgsValid }
    public var hasHFToken: Bool { secretMetadata[.huggingFace]?.isPresent == true }
    public var hasCFToken: Bool { secretMetadata[.cloudflareTunnel]?.isPresent == true }

    private var effectiveRunAccountID: String? { activeRunAccountID ?? activeRunLease?.accountID ?? activeAccount?.id }

    public var isFetchingCurrentModelMetadata: Bool {
        let repo = (pipelineMachine.state == .idle) ? draftConfig.customModelRepoID : effectiveExecutionConfig.customModelRepoID
        guard let repo, let key = CanonicalHFRepoID.cacheKey(repo) else { return false }
        return activeMetadataFetchKeys.contains(key)
    }

    public func isFetchingModelMetadata(for repoID: String) -> Bool {
        guard let key = CanonicalHFRepoID.cacheKey(repoID) else { return false }
        return activeMetadataFetchKeys.contains(key)
    }

    /// True ONLY for states that can be cancelled non-destructively without releasing a billed GPU.
    public var canCancelWithoutStopConfirmation: Bool {
        switch pipelineMachine.state {
        case .preflight, .allocating, .reattaching: true
        default: false
        }
    }

    private func resolveModelSpec(recipe: ComputeRecipe, modelID: String, customRepoID: String?, fallbackDisplayName: String? = nil) -> ComputeModelSpec? {
        guard let customRepo = customRepoID, !customRepo.isEmpty else { return ComputeModelCatalog.model(id: modelID) }
        let canonical = CanonicalHFRepoID(customRepo)
        let canonicalValue = canonical?.value ?? customRepo.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = canonical?.normalizedKey ?? canonicalValue.lowercased()
        let friendlyName = customModelEntry(repoID: canonicalValue, recipe: recipe)?.displayName
            ?? fallbackDisplayName.flatMap { $0.isEmpty ? nil : $0 } ?? ComputeCustomModelEntry.defaultDisplayName(for: canonicalValue)
        if let fetched = customModelsByID[cacheKey] ?? customModelsByID[canonicalValue] {
            return ComputeModelSpec(
                id: fetched.id,
                recipe: recipe,
                displayName: friendlyName,
                hfRepoID: fetched.hfRepoID ?? canonicalValue,
                requiresHFToken: fetched.requiresHFToken,
                weightsGBByQuant: fetched.weightsGBByQuant,
                kvCacheGB: fetched.kvCacheGB,
                hasGGUFFiles: fetched.hasGGUFFiles,
                kvBytesPerToken: fetched.kvBytesPerToken,
                maxContextTokens: fetched.maxContextTokens,
                autoWeightCandidatesGB: fetched.autoWeightCandidatesGB,
                mmprojWeightGB: fetched.mmprojWeightGB
            )
        }
        return ComputeModelSpec(id: canonicalValue, recipe: recipe, displayName: friendlyName, hfRepoID: canonicalValue, requiresHFToken: false, weightsGBByQuant: nil, kvCacheGB: nil)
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
        return effectiveExecutionConfig.effectiveRequire80GB ? gpu.usableVRAMGiB : gpu.conservativeUsableVRAMGiB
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
        case .networkOffline, .toolchainBusy, .invalidPort, .balanceUnknown, .balanceBelowFloor, .insufficientVRAM, .incompatibleModelFormat: return false
        }
    }

    public var sidebarBadgeTone: StatusDotTone? {
        switch pipelineMachine.state {
        case .ready: .green
        case .recoveringTunnel, .channelUnavailable, .workloadFailed, .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling: .amber
        case .parkedForShuttle(_, let keepaliveActive, _): keepaliveActive ? .neutral : nil
        case .handedOff: nil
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
    public var currentRateCUPerHour: Double {
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        return MeasuredBurnRateSnapshot.effectiveRateCUPerHour(for: gpu, measured: measuredBurnRateSnapshot)
    }
    public var isCurrentRateCalibrated: Bool {
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        guard let measured = measuredBurnRateSnapshot, measured.accelerator == gpu, measured.measuredCUPerHour.isFinite, measured.measuredCUPerHour > 0 else {
            return false
        }
        return true
    }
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
        static let currentMetadataCacheVersion = 3
        var draftConfig: ComputeDraftConfig; var guardsConfig: ComputeGuardsConfig; var artifactSyncConfig: ComputeArtifactSyncConfig
        var recentRuns: [ComputeRunHistoryEntry]; var agentPreferences: CodingAgentBindingPreferences
        var savedCustomModels: [ComputeCustomModelEntry]; var favoriteModelKeys: [String]
        var customModelMetadataCache: [String: ComputeModelSpec] = [:]
        var customModelMetadataCacheVersion: Int = currentMetadataCacheVersion
        var autoRetryOnAllocationFailure: Bool; var sniperScheduleConfig: SniperScheduleConfig
        var sniperTelemetry: SniperTelemetryRingBuffer; var armedSniperState: PersistedArmedSniperState?
        var customColabPath: String?
        var activeRunLease: ActiveRunLease? = nil

        private enum LegacyKeys: String, CodingKey { case autoRetryInterval }

        init(draftConfig: ComputeDraftConfig, guardsConfig: ComputeGuardsConfig, artifactSyncConfig: ComputeArtifactSyncConfig, recentRuns: [ComputeRunHistoryEntry], agentPreferences: CodingAgentBindingPreferences, savedCustomModels: [ComputeCustomModelEntry], favoriteModelKeys: [String], customModelMetadataCache: [String: ComputeModelSpec] = [:], customModelMetadataCacheVersion: Int = currentMetadataCacheVersion, autoRetryOnAllocationFailure: Bool, sniperScheduleConfig: SniperScheduleConfig, sniperTelemetry: SniperTelemetryRingBuffer, armedSniperState: PersistedArmedSniperState?, customColabPath: String? = nil, activeRunLease: ActiveRunLease? = nil) {
            self.draftConfig = draftConfig; self.guardsConfig = guardsConfig; self.artifactSyncConfig = artifactSyncConfig
            self.recentRuns = recentRuns; self.agentPreferences = agentPreferences; self.savedCustomModels = savedCustomModels
            self.favoriteModelKeys = favoriteModelKeys; self.customModelMetadataCache = customModelMetadataCache
            self.customModelMetadataCacheVersion = customModelMetadataCacheVersion
            self.autoRetryOnAllocationFailure = autoRetryOnAllocationFailure; self.sniperScheduleConfig = sniperScheduleConfig
            self.sniperTelemetry = sniperTelemetry; self.armedSniperState = armedSniperState
            self.customColabPath = customColabPath; self.activeRunLease = activeRunLease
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
                guard let spec = wrapped.value, let canonical = CanonicalHFRepoID(k) else { continue }
                if cacheVer < 2, let weights = spec.weightsGBByQuant, !weights.isEmpty {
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
                validCache[canonical.normalizedKey] = spec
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
            activeRunLease = (try? c.decodeIfPresent(ActiveRunLease.self, forKey: .activeRunLease)).flatMap { $0.isValid ? $0 : nil }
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
            await self.backend.setActiveLeaseChecker { [weak self] accountID in
                await MainActor.run {
                    guard let self else { return false }
                    if self.activeRunLease?.accountID == accountID && self.activeRunLease?.isValid == true { return true }
                    if self.pipelineMachine.isBilling && self.effectiveRunAccountID == accountID { return true }
                    return false
                }
            }
            await self.loadPersistedStateIfEnabled(); guard !Task.isCancelled else { return }
            await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false); guard !Task.isCancelled else { return }
            await self.refreshEnvironmentSnapshot(); guard !Task.isCancelled else { return }
            if self.pipelineMachine.state == .idle && self.activeRunLease == nil {
                await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: true)
            }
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
        invalidateModelBrowserCache()
        tasks.set(.proxyRefresh, task: Task { [weak self] in
            guard let self else { return }
            let report = await self.inspectToolchainAndSyncCustomPath(forceRefresh: false)
            guard !Task.isCancelled, self.proxyRefreshGeneration == gen else { return }
            if let report { self.toolchainReport = report; self.toolchainMachine.refresh(report: report, now: self.clockProvider()) }
            self.prefetchMissingCustomModelMetadata(for: self.effectiveExecutionConfig.recipe)
        })
        handleConnectivityTopologyChange(source: "proxy_changed", isNetworkAvailable: isNetworkOnlineForCompute, forceTunnelRebuildIfReady: true)
    }

    public func handleNetworkPathChanged(isSatisfied: Bool) {
        guard !isTerminating else { return }
        tasks.after(.networkPathDebounce, ms: networkPathDebounceMs) { [weak self] in
            guard let self, !self.isTerminating else { return }
            self.handleConnectivityTopologyChange(source: "nw_path_\(isSatisfied ? "satisfied" : "unsatisfied")", isNetworkAvailable: isSatisfied, forceTunnelRebuildIfReady: false)
        }
    }

    public func handleSystemDidWake() {
        reconcileSniperClock()
        guard !isTerminating else { return }
        tasks.after(.wakeGraceDebounce, ms: wakeGraceDelayMs) { [weak self] in
            guard let self, !self.isTerminating else { return }
            self.handleConnectivityTopologyChange(source: "system_wake", isNetworkAvailable: true, forceTunnelRebuildIfReady: false)
        }
    }

    private func handleConnectivityTopologyChange(source: String, isNetworkAvailable: Bool, forceTunnelRebuildIfReady: Bool) {
        guard !isTerminating else { return }
        recordTimelineMilestone(stage: "connectivity_change", detail: "source=\(source) online=\(isNetworkAvailable)")
        // Carbon P0-2: Strictly skip auto SSH reconnect when parked for shuttle or handed off to another Mac.
        if pipelineMachine.isParkedForShuttle || pipelineMachine.isHandedOff {
            return
        }
        if isNetworkAvailable {
            Task { [backend] in await backend.resetAssignWorkerPool() }
        }
        if pipelineMachine.state == .idle, let lease = activeRunLease, lease.isValid, isNetworkAvailable, !tasks.has(.leaseRecovery) {
            scheduleLeaseRecovery(lease: lease)
            return
        }
        guard pipelineMachine.state.allowsAutoTunnelReconnect || pipelineMachine.isWorkloadFailed || { if case .reattaching = pipelineMachine.state { true } else { false } }() else {
            return
        }
        switch pipelineMachine.state {
        case .ready(let runID, let endpoint, _):
            if forceTunnelRebuildIfReady {
                logCompute(.info, "Proxy configuration changed while ready; inspecting remote owner before rebuilding tunnel")
                inspectRemoteOwnerBeforeReconnect(source: source, runID: runID, endpoint: endpoint) { [weak self] in
                    self?.forceReconnectNow()
                }
            } else if isNetworkAvailable {
                inspectRemoteOwnerBeforeReconnect(source: source, runID: runID, endpoint: endpoint) { [weak self] in
                    guard let self, !self.isTerminating, case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                    Task { @MainActor [weak self] in
                        guard let self, !self.isTerminating, case .ready(let checkRun, let checkEP, _) = self.pipelineMachine.state, checkRun == runID, checkEP == endpoint else { return }
                        let invalidated = await self.backend.consumeTunnelInvalidationSignal(endpoint: endpoint)
                        let alive = invalidated ? false : await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                        guard !self.isTerminating, case .ready(let latestRun, let latestEP, _) = self.pipelineMachine.state, latestRun == runID, latestEP == endpoint else { return }
                        if !alive {
                            self.logCompute(.warning, "Tunnel liveness probe failed after \(source); forcing immediate reconnect")
                            self.forceReconnectNow()
                        }
                    }
                }
            }
        case .channelUnavailable(let runID, let endpoint):
            guard isNetworkAvailable else { return }
            inspectRemoteOwnerBeforeReconnect(source: source, runID: runID, endpoint: endpoint) { [weak self] in
                guard let self, !self.isTerminating, case .channelUnavailable(let curRun, let curEP) = self.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                if self.tunnelMachine.isAnyChannelUsable {
                    self.logCompute(.info, "Connectivity changed (\(source)) while channelUnavailable with usable channel; reconciling pipeline to ready")
                    _ = self.reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
                    if self.tunnelMachine.isSSHConnected && !forceTunnelRebuildIfReady {
                        return
                    }
                }
                guard !self.tunnelMachine.isSSHConnected || forceTunnelRebuildIfReady else { return }
                self.logCompute(.info, "Network/proxy became available (\(source)); resetting backoff and reconnecting \(endpoint)")
                self.tasks.cancel(.backgroundTunnelReconnect)
                self.localPortInUseRetryCount = 0
                self.applyTunnelEffects(self.tunnelMachine.transition(.networkBecameAvailable), pipelineRunID: runID)
                if case .channelUnavailable(let latestRun, _) = self.pipelineMachine.state, latestRun == runID {
                    self.applyPipelineEffects(self.pipelineMachine.transition(.forceReconnectNow(runID: runID)))
                }
            }
        case .recoveringTunnel(let runID, let endpoint, _):
            guard isNetworkAvailable else { return }
            inspectRemoteOwnerBeforeReconnect(source: source, runID: runID, endpoint: endpoint) { [weak self] in
                guard let self, !self.isTerminating, case .recoveringTunnel(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                if self.tunnelMachine.isAnyChannelUsable {
                    self.logCompute(.info, "Connectivity changed (\(source)) while recovering tunnel with usable channel; reconciling pipeline to ready")
                    _ = self.reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
                    if self.tunnelMachine.isSSHConnected && !forceTunnelRebuildIfReady {
                        return
                    }
                }
                guard !self.tunnelMachine.isSSHConnected || forceTunnelRebuildIfReady else { return }
                self.logCompute(.info, "Connectivity changed (\(source)) while recovering tunnel; resetting backoff immediately")
                self.tasks.cancel(.backgroundTunnelReconnect)
                self.localPortInUseRetryCount = 0
                self.applyTunnelEffects(self.tunnelMachine.transition(.networkBecameAvailable), pipelineRunID: runID)
            }
        case .exposing(let runID, let endpoint):
            guard isNetworkAvailable, forceTunnelRebuildIfReady || tunnelMachine.state.sshPhase == .failed else { return }
            inspectRemoteOwnerBeforeReconnect(source: source, runID: runID, endpoint: endpoint) { [weak self] in
                guard let self, !self.isTerminating, case .exposing(let curRun, let curEP) = self.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                self.tasks.cancel(.backgroundTunnelReconnect)
                self.applyPipelineEffects(self.pipelineMachine.transition(.forceReconnectNow(runID: runID)))
            }
        case .reattaching(let runID, _, _):
            guard isNetworkAvailable, forceTunnelRebuildIfReady || tunnelMachine.state.sshPhase == .failed else { return }
            tasks.cancel(.backgroundTunnelReconnect)
            applyPipelineEffects(pipelineMachine.transition(.forceReconnectNow(runID: runID)))
        case .workloadFailed:
            // Reset worker pool above so a follow-up Retry Deployment uses fresh proxy/socket connections.
            break
        default:
            break
        }
    }

    /// Carbon P0-2: Lightweight `inspectOnly` owner fence before auto-reconnecting SSH after wake, network switch, or drop.
    /// If another Mac now owns the VM (or lease epoch advanced), silently yields to `.handedOff` without opening SSH.
    private func inspectRemoteOwnerBeforeReconnect(
        source: String,
        runID: UInt64,
        endpoint: String,
        onStillOwned: @escaping @MainActor () -> Void
    ) {
        guard !isTerminating, pipelineMachine.state.allowsAutoTunnelReconnect,
              pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint else { return }
        guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName, !sessionName.isEmpty else {
            onStillOwned()
            return
        }
        wakeInspectGeneration &+= 1
        let gen = wakeInspectGeneration
        let localDev = localDeviceIdentity
        let expectedEpoch = localOwnedLeaseEpoch
        tasks.set(.wakeOwnerInspect, task: Task { [weak self] in
            guard let self else { return }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .inspectOnly,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
                guard !Task.isCancelled, !self.isTerminating, self.wakeInspectGeneration == gen,
                      self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint,
                      self.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                if let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                    self.logCompute(.info, "Shuttle owner fence triggered on \(source): VM now owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); yielding silently")
                    await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                    return
                }
                onStillOwned()
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.wakeInspectGeneration == gen,
                      self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint else { return }
                self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "wake_inspect_\(source)") { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                } onStillPresentOrInconclusive: { [weak self] _ in
                    guard let self, self.pipelineMachine.activeRunID == runID, self.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                    onStillOwned()
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.wakeInspectGeneration == gen,
                      self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint,
                      self.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                self.logCompute(.warning, "Remote owner inspect before reconnect (\(source)) failed transiently: \(error)")
                onStillOwned()
            }
        })
    }

    private func isFencedOutByRemoteOwner(_ owner: RemoteOwnerLease, localDevice: ColabDeviceIdentity, expectedEpoch: Int?) -> Bool {
        if !owner.isOwned(by: localDevice.deviceID) {
            return true
        }
        if let expectedEpoch, owner.leaseEpoch != expectedEpoch {
            return true
        }
        return false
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
            lastValidExtraLlamaArgs = loaded.draftConfig.isExtraLlamaArgsValid ? loaded.draftConfig.extraLlamaArgs : ""
            recentRuns = Array(loaded.recentRuns.prefix(12)); agentPreferences = loaded.agentPreferences
            savedCustomModels = Self.deduplicatedCustomModels(loaded.savedCustomModels)
            favoriteModelKeys = Self.deduplicatedStrings(loaded.favoriteModelKeys)
            customModelsByID = loaded.customModelMetadataCache.filter { Self.hasUsefulCustomMetadata($0.value) }
            immediateAutoRetryEnabled = loaded.autoRetryOnAllocationFailure; sniperScheduleConfig = loaded.sniperScheduleConfig
            sniperTelemetry = loaded.sniperTelemetry; portInputDraft = String(draftConfig.localPort)
            customColabPath = loaded.customColabPath
            activeRunLease = loaded.activeRunLease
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

    private func persistActiveRunLease(_ lease: ActiveRunLease) {
        guard lease.isValid else { return }
        activeRunLease = lease
        activeRunAccountID = lease.accountID
        if enableIO {
            hasPendingPersist = true
            tasks.cancel(.persistDebounce)
            enqueuePersistStateNow()
        }
    }

    private func clearActiveRunLease() {
        guard activeRunLease != nil else { return }
        activeRunLease = nil
        if enableIO {
            hasPendingPersist = true
            tasks.cancel(.persistDebounce)
            enqueuePersistStateNow()
        }
    }

    private func enqueuePersistStateNow() {
        guard enableIO, hasPendingPersist else { return }; hasPendingPersist = false
        var persistedDraft = draftConfig
        if !persistedDraft.isExtraLlamaArgsValid {
            persistedDraft.extraLlamaArgs = lastValidExtraLlamaArgs
        }
        let snapshot = ComputePersistedState(
            draftConfig: persistedDraft, guardsConfig: guardsConfig, artifactSyncConfig: artifactSyncConfig,
            recentRuns: Array(recentRuns.prefix(12)), agentPreferences: agentPreferences,
            savedCustomModels: savedCustomModels, favoriteModelKeys: favoriteModelKeys,
            customModelMetadataCache: customModelsByID.filter { Self.hasUsefulCustomMetadata($0.value) },
            autoRetryOnAllocationFailure: immediateAutoRetryEnabled, sniperScheduleConfig: sniperScheduleConfig,
            sniperTelemetry: sniperTelemetry, armedSniperState: currentPersistedArmedSniperState(),
            customColabPath: customColabPath, activeRunLease: activeRunLease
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
            if pipelineMachine.state == .idle, let lease = activeRunLease, lease.isValid {
                await attemptLeaseRecovery(lease: lease)
            }
            if let active = activeAccount { await refreshUsageAndSessions(for: active.id) }
            else { hasCompletedInitialSessionScan = false; applyOrphanEffects(orphanBannerMachine.transition(.accountSignedOut)) }
        } catch { logCompute(.warning, "Failed to refresh compute environment: \(error)") }
    }

    private func scheduleLeaseRecovery(lease: ActiveRunLease) {
        tasks.set(.leaseRecovery, task: Task { [weak self] in
            await self?.attemptLeaseRecovery(lease: lease)
        })
    }

    /// Cold-start cross-account recovery using the persisted `ActiveRunLease`.
    /// Bounded retries with cancellation support; NEVER discards `activeRunLease` unless `verifyEndpointAbsentTwice == .confirmedGone`.
    public func attemptLeaseRecovery(lease: ActiveRunLease) async {
        guard !isTerminating, lease.isValid, pipelineMachine.state == .idle else { return }
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            guard !Task.isCancelled, !isTerminating, pipelineMachine.state == .idle, activeRunLease?.endpoint == lease.endpoint else { return }
            do {
                if let recovered = try await backend.recoverManagedSession(for: lease) {
                    guard !Task.isCancelled, !isTerminating, pipelineMachine.state == .idle else { return }
                    managedSessionCacheByEndpoint[recovered.endpoint] = recovered
                    activeRunAccountID = lease.accountID
                    activeSessionName = recovered.sessionName ?? lease.sessionName
                    activeAllocationAccelerator = recovered.accelerator ?? lease.accelerator
                    activeRuntimeRegion = recovered.runtimeRegion
                    billingStartedAt = lease.acquiredAt
                    runStartedAt = lease.acquiredAt
                    var exec = activeExecutionConfig ?? ComputeDraftConfig.defaultConfig(for: lease.recipe, guards: guardsConfig)
                    exec.recipe = lease.recipe
                    exec.accelerator = recovered.accelerator ?? lease.accelerator
                    exec.localPort = lease.localPort
                    exec.enableCloudflareTunnel = lease.enableCloudflare
                    if !exec.accelerator.supports80GBStrictFilter { exec.require80GB = false }
                    activeExecutionConfig = exec
                    pendingReattachForceClaim = false
                    logCompute(.info, "Recovered persisted lease endpoint=\(recovered.endpoint) on account=\(lease.accountID) (attempt=\(attempt))")
                    applyPipelineEffects(pipelineMachine.transition(.startReattach(endpoint: recovered.endpoint, origin: .appRestartRecovery)))
                    return
                }
                // `recoverManagedSession` returned nil cleanly; require authoritative double verification before clearing lease.
                let presence = await backend.verifyEndpointAbsentTwice(accountID: lease.accountID, endpoint: lease.endpoint)
                guard !Task.isCancelled, !isTerminating, pipelineMachine.state == .idle else { return }
                switch presence {
                case .confirmedGone:
                    logCompute(.info, "Persisted lease endpoint=\(lease.endpoint) confirmed absent twice; clearing lease")
                    clearActiveRunLease()
                    return
                case .present:
                    logCompute(.info, "Persisted lease endpoint=\(lease.endpoint) still present on control plane; attaching directly")
                    activeRunAccountID = lease.accountID
                    activeSessionName = lease.sessionName
                    activeAllocationAccelerator = lease.accelerator
                    billingStartedAt = lease.acquiredAt
                    runStartedAt = lease.acquiredAt
                    var exec = activeExecutionConfig ?? ComputeDraftConfig.defaultConfig(for: lease.recipe, guards: guardsConfig)
                    exec.recipe = lease.recipe
                    exec.accelerator = lease.accelerator
                    exec.localPort = lease.localPort
                    exec.enableCloudflareTunnel = lease.enableCloudflare
                    activeExecutionConfig = exec
                    pendingReattachForceClaim = false
                    applyPipelineEffects(pipelineMachine.transition(.startReattach(endpoint: lease.endpoint, origin: .appRestartRecovery)))
                    return
                case .inconclusive(let reason):
                    logCompute(.warning, "Lease recovery absence check inconclusive (\(reason)); preserving activeRunLease")
                }
            } catch {
                logCompute(.warning, "Lease recovery attempt \(attempt)/\(maxAttempts) failed (preserving activeRunLease): \(error)")
            }
            if attempt < maxAttempts {
                let delay = leaseRecoveryRetryDelayOverride ?? (enableIO ? .seconds(attempt * 2) : .milliseconds(10))
                try? await Task.sleep(for: delay)
            }
        }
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
            usageSnapshotBilledBaselineCU = shouldKeepBillingMaintenanceAlive ? liveBilledCostCU : 0.0
            recordUsageSampleForBurnRateCalibration(usage, accountID: accountID)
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
            let isRecoverableManaged: (ColabServerSession) -> Bool = { session in
                session.origin == .managedByHimalaya
                    || (session.sessionName?.hasPrefix("himalaya-adopt-") == true)
                    || (self.activeRunLease?.endpoint == session.endpoint)
            }
            for session in sessions where isRecoverableManaged(session) {
                managedSessionCacheByEndpoint[session.endpoint] = session
            }
            var recoveredManagedSession: ColabServerSession?
            if pipelineMachine.state == .idle {
                recoveredManagedSession = sessions.first {
                    isRecoverableManaged($0) && !detachedManagedEndpoints.contains($0.endpoint)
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
                activeRunAccountID = managed.accountID.isEmpty ? accountID : managed.accountID
                activeSessionName = managed.sessionName
                activeAllocationAccelerator = managed.accelerator ?? draftConfig.accelerator
                activeRuntimeRegion = managed.runtimeRegion
                pendingReattachForceClaim = false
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

    /// Calibrates the displayed CU/h burn rate using strictly single-card (`activeAssignments == 1`) usage samples.
    public func recordUsageSampleForBurnRateCalibration(_ usage: ComputeUsageSnapshot, accountID: String) {
        guard pipelineMachine.isBilling || pipelineMachine.isRunning else {
            burnRateCalibrationBaseline = nil
            return
        }
        guard usage.activeAssignments == 1 else {
            burnRateCalibrationBaseline = nil
            return
        }
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        if let baseline = burnRateCalibrationBaseline, baseline.accountID == accountID, baseline.accelerator == gpu {
            if let calibrated = MeasuredBurnRateSnapshot.calibrate(accelerator: gpu, baseline: baseline.snapshot, current: usage) {
                measuredBurnRateSnapshot = calibrated
            }
            let elapsed = usage.fetchedAt.timeIntervalSince(baseline.snapshot.fetchedAt)
            if usage.balanceCU > baseline.snapshot.balanceCU || !elapsed.isFinite || elapsed > MeasuredBurnRateSnapshot.maximumSampleIntervalSeconds {
                burnRateCalibrationBaseline = (accountID, gpu, usage)
            }
        } else {
            burnRateCalibrationBaseline = (accountID, gpu, usage)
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
        prefetchMissingCustomModelMetadata(for: recipe)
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
        let normalized = CanonicalHFRepoID(trimmed)?.value ?? trimmed
        invalidateSniperOnDraftChange()
        draftConfig.customModelRepoID = normalized
        if draftConfig.recipe != .notebook,
           let entry = ComputeCustomModelEntry(recipe: draftConfig.recipe, repoID: normalized),
           customModelEntry(repoID: entry.repoID, recipe: entry.recipe) == nil {
            savedCustomModels.insert(entry, at: 0)
            schedulePersistState()
        }
        footerNotice = .none
        fetchMetadataForCustomRepo(normalized)
    }

    // MARK: - Saved Custom Models & Favorites (O(1) Indexed Lookups — P6)

    public func savedCustomModels(for recipe: ComputeRecipe) -> [ComputeCustomModelEntry] { savedCustomModels.filter { $0.recipe == recipe } }
    public func customModelEntry(repoID: String, recipe: ComputeRecipe) -> ComputeCustomModelEntry? {
        access(keyPath: \.savedCustomModels)
        let normKey = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return savedCustomModelsByKey["\(recipe.rawValue):\(normKey)"]
    }
    public func isFavoriteBuiltInModel(_ modelID: String) -> Bool {
        access(keyPath: \.favoriteModelKeys)
        return favoriteModelKeySet.contains(ComputeModelFavoriteKey.builtIn(modelID))
    }
    public func isFavoriteCustomModel(repoID: String, recipe: ComputeRecipe) -> Bool {
        access(keyPath: \.favoriteModelKeys)
        let canonical = CanonicalHFRepoID(repoID)
        let exact = ComputeModelFavoriteKey.custom(recipe: recipe, repoID: canonical?.value ?? repoID.trimmingCharacters(in: .whitespacesAndNewlines))
        if favoriteModelKeySet.contains(exact) { return true }
        let lowerKey = ComputeModelFavoriteKey.custom(recipe: recipe, repoID: canonical?.normalizedKey ?? repoID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        return favoriteModelKeys.contains { $0.lowercased() == lowerKey }
    }

    @discardableResult
    public func addCustomModel(repoID: String, displayName: String? = nil, recipe: ComputeRecipe? = nil, selectImmediately: Bool = true, markFavorite: Bool = false) -> ComputeCustomModelEntry? {
        let targetRecipe = recipe ?? draftConfig.recipe
        guard let entry = ComputeCustomModelEntry(recipe: targetRecipe, repoID: repoID, displayName: displayName) else { return nil }
        let entryKey = CanonicalHFRepoID.cacheKey(entry.repoID) ?? entry.repoID.lowercased()
        if let idx = savedCustomModels.firstIndex(where: { $0.recipe == targetRecipe && (CanonicalHFRepoID.cacheKey($0.repoID) ?? $0.repoID.lowercased()) == entryKey }) {
            let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { savedCustomModels[idx].displayName = trimmed }
        } else { savedCustomModels.insert(entry, at: 0) }
        if markFavorite {
            let favKey = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: entry.repoID)
            if !isFavoriteCustomModel(repoID: entry.repoID, recipe: targetRecipe) { favoriteModelKeys.insert(favKey, at: 0) }
        }
        schedulePersistState()
        if selectImmediately && !pipelineMachine.isBusy && targetRecipe == draftConfig.recipe {
            invalidateSniperOnDraftChange(); draftConfig.customModelRepoID = entry.repoID; footerNotice = .none
        }
        fetchMetadataForCustomRepo(entry.repoID, recipe: targetRecipe)
        return customModelEntry(repoID: entry.repoID, recipe: targetRecipe) ?? entry
    }

    public func removeCustomModel(repoID: String, recipe: ComputeRecipe) {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines), prevCount = savedCustomModels.count
        let normKey = CanonicalHFRepoID.cacheKey(trimmed) ?? trimmed.lowercased()
        savedCustomModels.removeAll { $0.recipe == recipe && (CanonicalHFRepoID.cacheKey($0.repoID) ?? $0.repoID.lowercased()) == normKey }
        let lowerFav = ComputeModelFavoriteKey.custom(recipe: recipe, repoID: normKey)
        favoriteModelKeys.removeAll { $0.lowercased() == lowerFav }
        if !pipelineMachine.isBusy && draftConfig.recipe == recipe,
           let draftRepo = draftConfig.customModelRepoID,
           (CanonicalHFRepoID.cacheKey(draftRepo) ?? draftRepo.lowercased()) == normKey {
            invalidateSniperOnDraftChange(); draftConfig.customModelRepoID = nil
        }
        let stillDraft = draftConfig.customModelRepoID.map { (CanonicalHFRepoID.cacheKey($0) ?? $0.lowercased()) == normKey } ?? false
        let stillExec = activeExecutionConfig?.customModelRepoID.map { (CanonicalHFRepoID.cacheKey($0) ?? $0.lowercased()) == normKey } ?? false
        let stillSaved = savedCustomModels.contains { (CanonicalHFRepoID.cacheKey($0.repoID) ?? $0.repoID.lowercased()) == normKey }
        if !stillDraft && !stillExec && !stillSaved {
            customModelLookupTasks.removeValue(forKey: normKey)?.task.cancel()
            activeMetadataFetchKeys.remove(normKey)
            customModelsByID.removeValue(forKey: normKey)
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
        guard let canonical = CanonicalHFRepoID(repoID), targetRecipe != .notebook else { return }
        let lowerFav = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: canonical.normalizedKey)
        if let idx = favoriteModelKeys.firstIndex(where: { $0.lowercased() == lowerFav }) {
            favoriteModelKeys.remove(at: idx); schedulePersistState(); return
        }
        if customModelEntry(repoID: canonical.value, recipe: targetRecipe) == nil,
           let entry = ComputeCustomModelEntry(recipe: targetRecipe, repoID: canonical.value, displayName: displayName) {
            savedCustomModels.insert(entry, at: 0)
        }
        favoriteModelKeys.insert(ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: canonical.value), at: 0)
        schedulePersistState()
        ensureCustomModelMetadataLoaded(repoID: canonical.value, recipe: targetRecipe)
    }

    public func ensureCustomModelMetadataLoaded(repoID: String, recipe: ComputeRecipe? = nil) {
        guard let canonical = CanonicalHFRepoID(repoID) else { return }
        if let existing = customModelsByID[canonical.normalizedKey], Self.hasCompleteEnoughVRAMMetadata(existing) { return }
        fetchMetadataForCustomRepo(canonical.value, recipe: recipe ?? effectiveExecutionConfig.recipe)
    }

    public func prefetchMissingCustomModelMetadata(for recipe: ComputeRecipe? = nil) {
        let targetRecipe = recipe ?? effectiveExecutionConfig.recipe; guard targetRecipe != .notebook else { return }
        var seen = Set<String>(), ordered: [String] = []
        let appendUnique: (String?) -> Void = { raw in
            guard let raw, let canonical = CanonicalHFRepoID(raw), seen.insert(canonical.normalizedKey).inserted else { return }
            ordered.append(canonical.value)
        }
        appendUnique(effectiveExecutionConfig.customModelRepoID); appendUnique(draftConfig.customModelRepoID)
        let saved = savedCustomModels(for: targetRecipe)
        let favoriteEntries = saved.filter { isFavoriteCustomModel(repoID: $0.repoID, recipe: targetRecipe) }
        for e in favoriteEntries { appendUnique(e.repoID) }
        for e in saved { appendUnique(e.repoID) }
        // Never truncate active/draft + all favorites behind an 8-item cap; prefetch all favorites plus up to 8 additional saved repos.
        let budget = max(16, favoriteEntries.count + 4)
        for repoID in ordered.prefix(budget) { ensureCustomModelMetadataLoaded(repoID: repoID, recipe: targetRecipe) }
    }

    private static func hasUsefulCustomMetadata(_ s: ComputeModelSpec) -> Bool {
        (s.weightsGBByQuant?.values.contains { $0.isFinite && $0 > 0 } ?? false)
            || (s.kvCacheGB.map { $0.isFinite && $0 >= 0 } ?? false)
            || s.requiresHFToken
            || s.hasGGUFFiles != nil
            || s.kvBytesPerToken != nil
    }
    private static func hasCompleteEnoughVRAMMetadata(_ s: ComputeModelSpec) -> Bool {
        if s.hasGGUFFiles == false { return true }
        return s.weightsGBByQuant?.values.contains { $0.isFinite && $0 > 0 } ?? false
    }
    private static func sanitizedWeights(_ raw: [QuantizationPreset: Double]?) -> [QuantizationPreset: Double]? {
        guard let filtered = raw?.filter({ $0.value.isFinite && $0.value > 0 }), !filtered.isEmpty else { return nil }; return filtered
    }

    /// CE #12 + Phase 3: Keyed strictly by `CanonicalHFRepoID.normalizedKey` with observable loading state (`activeMetadataFetchKeys`).
    private func fetchMetadataForCustomRepo(_ repoID: String, recipe: ComputeRecipe? = nil) {
        guard let canonical = CanonicalHFRepoID(repoID) else { return }
        let cacheKey = canonical.normalizedKey
        guard customModelLookupTasks[cacheKey] == nil else { return }
        let targetRecipe = recipe ?? draftConfig.recipe, taskID = UUID()
        activeMetadataFetchKeys.insert(cacheKey)
        let task = Task { [weak self] in
            defer {
                if let self, self.customModelLookupTasks[cacheKey]?.id == taskID {
                    self.customModelLookupTasks.removeValue(forKey: cacheKey)
                    self.activeMetadataFetchKeys.remove(cacheKey)
                }
            }
            guard let self, let fetched = try? await self.backend.fetchHFModelMetadata(repoID: canonical.value), !Task.isCancelled else { return }
            let weights = Self.sanitizedWeights(fetched.weightsGBByQuant)
            let kv = fetched.kvCacheGB.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
            let hasUseful = (weights != nil) || (kv != nil) || fetched.isGated || (fetched.hasGGUFFiles != nil) || (fetched.kvBytesPerToken != nil)
            guard hasUseful else { return }
            let existing = self.customModelsByID[cacheKey]
            let name = self.customModelEntry(repoID: canonical.value, recipe: targetRecipe)?.displayName ?? ComputeCustomModelEntry.defaultDisplayName(for: canonical.value)
            let merged = ComputeModelSpec(
                id: canonical.value,
                recipe: targetRecipe,
                displayName: name,
                hfRepoID: canonical.value,
                requiresHFToken: fetched.isGated,
                weightsGBByQuant: weights ?? existing?.weightsGBByQuant,
                kvCacheGB: kv ?? existing?.kvCacheGB,
                hasGGUFFiles: fetched.hasGGUFFiles ?? existing?.hasGGUFFiles,
                kvBytesPerToken: fetched.kvBytesPerToken ?? existing?.kvBytesPerToken,
                maxContextTokens: fetched.maxContextTokens ?? existing?.maxContextTokens,
                autoWeightCandidatesGB: fetched.autoWeightCandidatesGB ?? existing?.autoWeightCandidatesGB,
                mmprojWeightGB: fetched.mmprojWeightGB ?? existing?.mmprojWeightGB
            )
            if self.customModelsByID[cacheKey] != merged {
                self.customModelsByID[cacheKey] = merged
                self.schedulePersistState()
            }
        }
        customModelLookupTasks[cacheKey] = (id: taskID, task: task)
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

    public func openModelBrowser(isHotSwap: Bool) {
        if isHotSwap {
            guard canHotSwapModelInCurrentState, !isModelHotSwapInFlight else { return }
        } else if draftConfig.recipe == .notebook {
            sendUXEvent(.openPopover(.model))
            return
        }
        if stageUXMachine.popoverPhase.isVisible {
            sendUXEvent(.closePopover)
        }
        let targetRecipe = isHotSwap ? effectiveExecutionConfig.recipe : draftConfig.recipe
        prefetchMissingCustomModelMetadata(for: targetRecipe)
        presentSheet(.modelBrowser(isHotSwap: isHotSwap))
    }

    public func loadModelBrowserCatalog(
        recipe: ComputeRecipe? = nil,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort = .trending,
        query: String = "",
        debounceMs: Int = 250,
        limit: Int = 24,
        forceRefresh: Bool = false
    ) {
        let targetRecipe = recipe ?? draftConfig.recipe
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ComputeModelBrowserRequestKey(
            recipe: targetRecipe,
            category: category,
            sort: sort,
            query: trimmedQuery,
            limit: limit,
            proxyGeneration: proxyRefreshGeneration,
            hfSecretGeneration: secretMutationGeneration[.huggingFace] ?? 0
        )
        let previousKey = modelBrowserRequestKey
        tasks.cancel(.modelBrowser)
        modelBrowserGeneration &+= 1
        let gen = modelBrowserGeneration
        modelBrowserRequestKey = key

        guard targetRecipe != .notebook, !category.isLocalOnly else {
            modelBrowserItems = []
            isLoadingModelBrowser = false
            modelBrowserError = nil
            return
        }

        if !forceRefresh, let cached = modelBrowserSessionCache[key] {
            modelBrowserItems = cached
            isLoadingModelBrowser = false
            modelBrowserError = nil
            return
        }

        if previousKey?.recipe != key.recipe || previousKey?.category != key.category {
            modelBrowserItems = []
        }
        isLoadingModelBrowser = true
        modelBrowserError = nil

        let effectiveDebounce = max(0, debounceMs)
        tasks.set(.modelBrowser, task: Task { [weak self] in
            if effectiveDebounce > 0 {
                try? await Task.sleep(for: .milliseconds(effectiveDebounce))
            }
            guard !Task.isCancelled, let self, self.modelBrowserGeneration == gen else { return }
            do {
                let items = try await self.backend.browseHFModels(
                    recipe: key.recipe,
                    category: key.category,
                    sort: key.sort,
                    query: trimmedQuery,
                    limit: key.limit
                )
                guard !Task.isCancelled, self.modelBrowserGeneration == gen else { return }
                self.storeModelBrowserCache(items, for: key)
                self.modelBrowserItems = items
                self.isLoadingModelBrowser = false
                self.modelBrowserError = nil
            } catch let err as ComputeBackendError where err == .cancelled {
                if self.modelBrowserGeneration == gen { self.isLoadingModelBrowser = false }
            } catch is CancellationError {
                if self.modelBrowserGeneration == gen { self.isLoadingModelBrowser = false }
            } catch {
                guard !Task.isCancelled, self.modelBrowserGeneration == gen else { return }
                self.modelBrowserItems = []
                self.isLoadingModelBrowser = false
                let backendErr = (error as? ComputeBackendError) ?? .backendFailure(code: "hf_search_failed")
                if backendErr == .backendFailure(code: "hf_rate_limited_429") {
                    self.modelBrowserError = self.l10nProvider().computeModelBrowserRateLimitError
                } else {
                    self.modelBrowserError = self.l10nProvider().computeBackendErrorMessage(backendErr)
                }
            }
        })
    }

    public func clearModelBrowserState() {
        tasks.cancel(.modelBrowser)
        modelBrowserGeneration &+= 1
        modelBrowserItems = []
        isLoadingModelBrowser = false
        modelBrowserError = nil
        modelBrowserRequestKey = nil
        invalidateModelBrowserCache()
    }

    private func invalidateModelBrowserCache() {
        modelBrowserSessionCache.removeAll()
        modelBrowserCacheOrder.removeAll()
    }

    private func storeModelBrowserCache(_ items: [ComputeHFModelSearchItem], for key: ComputeModelBrowserRequestKey) {
        modelBrowserSessionCache[key] = items
        if let idx = modelBrowserCacheOrder.firstIndex(of: key) {
            modelBrowserCacheOrder.remove(at: idx)
        }
        modelBrowserCacheOrder.append(key)
        while modelBrowserCacheOrder.count > 24 {
            let oldest = modelBrowserCacheOrder.removeFirst()
            modelBrowserSessionCache.removeValue(forKey: oldest)
        }
    }

    public func evaluateDraftModelCandidate(
        recipe: ComputeRecipe,
        modelID: String,
        customRepoID: String?,
        quantization: QuantizationPreset,
        knownGated: Bool = false
    ) -> (spec: ComputeModelSpec?, estimate: ComputeVRAMEstimate, missingHFToken: Bool) {
        var candidate = draftConfig
        candidate.recipe = recipe
        candidate.modelID = modelID
        candidate.customModelRepoID = customRepoID
        if recipe == .llm { candidate.quantization = quantization }
        var resolvedSpec = modelSpec(for: candidate)
        if knownGated {
            if let existing = resolvedSpec {
                if !existing.requiresHFToken {
                    resolvedSpec = ComputeModelSpec(
                        id: existing.id, recipe: existing.recipe, displayName: existing.displayName,
                        hfRepoID: existing.hfRepoID, requiresHFToken: true,
                        weightsGBByQuant: existing.weightsGBByQuant, kvCacheGB: existing.kvCacheGB,
                        hasGGUFFiles: existing.hasGGUFFiles, kvBytesPerToken: existing.kvBytesPerToken,
                        maxContextTokens: existing.maxContextTokens,
                        autoWeightCandidatesGB: existing.autoWeightCandidatesGB,
                        mmprojWeightGB: existing.mmprojWeightGB
                    )
                }
            } else if let repo = customRepoID, !repo.isEmpty {
                resolvedSpec = ComputeModelSpec(
                    id: repo, recipe: recipe, displayName: ComputeCustomModelEntry.defaultDisplayName(for: repo),
                    hfRepoID: repo, requiresHFToken: true, weightsGBByQuant: nil, kvCacheGB: nil
                )
            }
        }
        let estimate = ComputeVRAMEstimator.estimate(config: candidate, model: resolvedSpec, actualMeasuredVRAMGB: nil)
        let missingToken = (resolvedSpec?.requiresHFToken ?? knownGated) && !hasHFToken
        return (resolvedSpec, estimate, missingToken)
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
        if let customRepo = entry.draftSnapshot.customModelRepoID, !customRepo.isEmpty {
            ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: entry.draftSnapshot.recipe)
        }
        sendUXEvent(.triggerPresetLoadedFlash)
    }

    // MARK: - Primary Launch, Cancel, Stop & Reattach Lifecycle

    public func requestStartRun(confirmUnknownVRAM: Bool = false) {
        requestStartRunInternal(confirmUnknownVRAM: confirmUnknownVRAM, allowMetadataWait: true)
    }

    private func requestStartRunInternal(confirmUnknownVRAM: Bool, allowMetadataWait: Bool) {
        if confirmUnknownVRAM {
            switch pendingUnknownVRAMAction {
            case .startWindowedSniper: pendingUnknownVRAMAction = .startRun; startWindowedSniper(confirmUnknownVRAM: true); return
            case .startImmediateSniper: pendingUnknownVRAMAction = .startRun; startImmediateSniper(confirmUnknownVRAM: true); return
            case .startRun: break
            }
        }
        guard !isTerminating, !pipelineMachine.isBusy else { return }
        commitPortDraft()
        if !isSniperLaunchInFlight && _sniperMachine.state != .idle { cancelSniper() }
        let execConfig = effectiveExecutionConfig
        guard execConfig.isExtraLlamaArgsValid else {
            logCompute(.warning, "Blocked launch: invalid extra llama-server args")
            return
        }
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
                return
            }
            if allowMetadataWait, let customRepo = execConfig.customModelRepoID, let key = CanonicalHFRepoID.cacheKey(customRepo),
               let lookupTask = customModelLookupTasks[key]?.task {
                guard !isAwaitingMetadataBeforeLaunch else { return }
                isAwaitingMetadataBeforeLaunch = true
                let timeout = metadataAwaitBeforeLaunchTimeout
                tasks.set(.metadataLaunchAwait, task: Task { [weak self] in
                    guard let self else { return }
                    defer { self.isAwaitingMetadataBeforeLaunch = false }
                    let waitTask = Task { await lookupTask.value }
                    let timeoutTask = Task { try? await Task.sleep(for: timeout); waitTask.cancel() }
                    await waitTask.value
                    timeoutTask.cancel()
                    guard !Task.isCancelled, !self.isTerminating, !self.pipelineMachine.isBusy else { return }
                    self.requestStartRunInternal(confirmUnknownVRAM: false, allowMetadataWait: false)
                })
                return
            }
            pendingUnknownVRAMAction = .startRun
            presentSheet(.unknownVRAMConfirmation)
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
        activeRunAccountID = activeAccount?.id
        usageSnapshotBilledBaselineCU = 0.0
        isBalanceFloorWarningActive = false
        localPortInUseRetryCount = 0
        consecutiveSSH429Count = 0
        needsRemoteSSHReapBeforeNextOpen = false
        lastRemoteSSHReapAt = nil

        footerNotice = .none; lastErrorDetails = nil; lastSSHErrorDetails = nil; lastCloudflareErrorDetails = nil
        lastAllocationError = nil; lastPreflightBlockedReason = nil; activeMeasuredVRAMGB = nil; activeAllocationAccelerator = nil
        activeRuntimeRegion = nil; activeMeasuredTokPerSec = nil; activeActualContextWindow = nil; activeMMProjFile = nil
        activeRemoteAuth = nil; activeRemoteDisplayName = nil; localOwnedLeaseEpoch = nil
        burnRateCalibrationBaseline = nil; pendingAllocationNotebookHash = nil
        isActiveRunHimalayaManagedShuttle = false; pendingAttachRemoteSwapdAlive = false; pendingAttachRemoteSwapTarget = nil; pendingReattachForceClaim = false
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
        // Phase 0 Preserve-GPU-First: plain cancel ONLY operates on pre-billing / allocating / non-destructive reattach.
        // Billed states (mountingDrive, bootstrapping, exposing, workloadFailed, ready, etc.) require explicit Stop Confirmation Sheet.
        guard canCancelWithoutStopConfirmation else { return }
        cancelSniper()
        HimalayaHaptics.tap()
        tasks.cancel(.pipeline); tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure); tasks.cancel(.driveCountdown); tasks.cancel(.backgroundTunnelReconnect)
        if _driveConsentMachine.isInFlight { applyDriveConsentEffects(transitionDriveConsent(.cancel)) }
        applyPipelineEffects(pipelineMachine.transition(.requestCancel))
    }

    public func presentStopConfirmation() {
        guard !pipelineMachine.isHandedOff, pipelineMachine.isBilling else { return }
        presentSheet(.stopConfirmation)
    }

    /// The SOLE authorized GPU release entry point for active billed sessions. Requires an explicit `UserReleaseToken`.
    public func requestExplicitStop(token: UserReleaseToken, reason: ColabWindDownReason = .manualStop, saveToDrive: Bool? = nil) {
        dismissActiveSheet()
        let isGuardShutdown = (token.source == .explicitGuardShutdown)
            || reason == .idleTimeout || reason == .balanceFloorReached || reason == .maxRunLimitReached
        guard !isTerminating, !pipelineMachine.isHandedOff, let endpoint = pipelineMachine.activeEndpoint,
              token.authorizes(endpoint: endpoint) else { return }
        if isGuardShutdown {
            guard pipelineMachine.state.allowsGuardShutdown else { return }
        } else {
            guard pipelineMachine.isBilling || (pipelineMachine.isParkedForShuttle && reason == .manualStop) else { return }
        }
        HimalayaHaptics.tap()
        pendingReleaseToken = token
        let resolvedSave = saveToDrive ?? (effectiveExecutionConfig.effectiveSaveBeforeShutdown && _driveConsentMachine.state == .mounted)
        if _driveConsentMachine.isInFlight { applyDriveConsentEffects(transitionDriveConsent(.cancel)) }
        tasks.cancel(.pipeline); tasks.cancel(.backgroundTunnelReconnect); tasks.cancel(.guardShutdownFence); tasks.cancel(.wakeOwnerInspect); tasks.cancel(.shuttleAction)
        applyPipelineEffects(pipelineMachine.transition(.requestExplicitStop(token: token, reason: reason, saveToDrive: resolvedSave)))
    }

    // MARK: - Mode A Cross-Machine GPU Shuttle (Non-Destructive Park / Handoff / Pull-Back)

    /// Suspends local SSH & cost guards without releasing the remote GPU or deleting `colab-state.json` (`kernel_id` preserved).
    public func parkForShuttle(mode: ColabShuttleParkMode) {
        guard !isTerminating else { return }
        let canPark: Bool = switch pipelineMachine.state {
        case .ready, .channelUnavailable, .recoveringTunnel, .parkedForShuttle: true
        default: false
        }
        guard canPark, let endpoint = pipelineMachine.activeEndpoint,
              let accountID = effectiveRunAccountID,
              let sessionName = activeSessionName, !sessionName.isEmpty else { return }
        HimalayaHaptics.tap()
        shuttleOperationGeneration &+= 1
        let gen = shuttleOperationGeneration
        isShuttleActionInFlight = true
        tasks.cancel(.guardShutdownFence)
        tasks.cancel(.wakeOwnerInspect)
        tasks.cancel(.backgroundTunnelReconnect)
        let localDev = localDeviceIdentity
        let expectedEpoch = localOwnedLeaseEpoch
        let claimMode: ColabShuttleClaimMode = (mode == .keepalive) ? .parkKeepalive : .parkOffline
        let graceSeconds: Int? = (mode == .offline) ? 7200 : nil

        tasks.set(.shuttleAction, task: Task { [weak self] in
            guard let self else { return }
            defer { if self.shuttleOperationGeneration == gen { self.isShuttleActionInFlight = false } }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: claimMode,
                    device: localDev,
                    expectedEpoch: expectedEpoch,
                    handoffGraceSeconds: graceSeconds
                )
                guard !Task.isCancelled, !self.isTerminating, self.shuttleOperationGeneration == gen,
                      self.pipelineMachine.activeEndpoint == endpoint else { return }
                if truth.fencedOut || (truth.owner.map { !$0.isOwned(by: localDev.deviceID) } ?? false) {
                    self.logCompute(.info, "Shuttle park fenced out by remote owner; yielding cleanly to .handedOff")
                    await self.handleFencedOutByRemoteOwner(owner: truth.owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                    return
                }
                let nextEpoch = truth.owner?.leaseEpoch ?? max(1, (expectedEpoch ?? 0) + 1)
                self.localOwnedLeaseEpoch = nextEpoch
                self.persistShuttleLeaseDisposition(
                    accountID: accountID,
                    endpoint: endpoint,
                    sessionName: sessionName,
                    shuttleState: (mode == .keepalive) ? .parkedKeepalive : .detachedOffline,
                    lastKnownLeaseEpoch: nextEpoch,
                    handedOffToDeviceName: nil
                )
                self.recordTimelineMilestone(stage: "shuttle_park", detail: "mode=\(mode.rawValue) epoch=\(nextEpoch)")
                self.consecutiveSSH429Count = 0
                self.needsRemoteSSHReapBeforeNextOpen = false
                self.lastRemoteSSHReapAt = nil
                self.applyPipelineEffects(
                    self.pipelineMachine.transition(.parkForShuttle(keepaliveActive: mode == .keepalive, leaseEpoch: nextEpoch)),
                    deferShuttleRetainToCaller: true
                )
                await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint)
                await self.backend.closeLocalTunnel(endpoint: endpoint)
                guard !Task.isCancelled, !self.isTerminating, self.shuttleOperationGeneration == gen else { return }
                if case .parkedForShuttle(let parkedEP, let keepaliveActive, let parkedEpoch) = self.pipelineMachine.state, parkedEP == endpoint {
                    if keepaliveActive {
                        self.startShuttleKeepaliveHeartbeatLoop(endpoint: parkedEP, expectedEpoch: parkedEpoch)
                    } else {
                        self.stopSessionMaintenanceLoops()
                        self.kernelHeartbeatPhase = .idle
                    }
                }
                self.reconcileSystemActivityAssertion()
                HimalayaHaptics.success()
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.shuttleOperationGeneration == gen,
                      self.pipelineMachine.activeEndpoint == endpoint else { return }
                let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
                guard !Task.isCancelled, !self.isTerminating, self.shuttleOperationGeneration == gen,
                      self.pipelineMachine.activeEndpoint == endpoint else { return }
                if case .confirmedGone = presence {
                    let runID = self.pipelineMachine.activeRunID
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                } else {
                    self.lastErrorDetails = self.localizedBackendError(err)
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.shuttleOperationGeneration == gen else { return }
                self.lastErrorDetails = self.localizedBackendError(error)
                self.logCompute(.warning, "Shuttle park failed (GPU preserved): \(error)")
            }
        })
    }

    /// Pulls a parked or handed-off remote GPU back to this Mac via the 4-step atomic shuttle takeover flow.
    public func resumeOrTakeoverFromShuttle() {
        guard !isTerminating else { return }
        switch pipelineMachine.state {
        case .parkedForShuttle(let ep, _, _):
            HimalayaHaptics.tap()
            shuttleOperationGeneration &+= 1
            tasks.cancel(.shuttleAction)
            stopSessionMaintenanceLoops()
            kernelHeartbeatPhase = .idle
            consecutiveSSH429Count = 0; needsRemoteSSHReapBeforeNextOpen = false; lastRemoteSSHReapAt = nil
            pendingReattachForceClaim = true
            isActiveRunHimalayaManagedShuttle = true
            applyPipelineEffects(pipelineMachine.transition(.resumeFromShuttle(endpoint: ep)))
        case .handedOff(let ep, _, _):
            HimalayaHaptics.tap()
            shuttleOperationGeneration &+= 1
            tasks.cancel(.shuttleAction)
            stopSessionMaintenanceLoops()
            kernelHeartbeatPhase = .idle
            consecutiveSSH429Count = 0; needsRemoteSSHReapBeforeNextOpen = false; lastRemoteSSHReapAt = nil
            pendingReattachForceClaim = true
            isActiveRunHimalayaManagedShuttle = true
            applyPipelineEffects(pipelineMachine.transition(.takeoverFromShuttle(endpoint: ep)))
        default:
            break
        }
    }

    /// Non-destructively yields local control when another Mac owns the remote VM:
    /// transitions to `.handedOff`, retains `colab-state.json` binding, closes local SSH only, stops heartbeat, and releases sleep assertion.
    private func handleFencedOutByRemoteOwner(
        owner: RemoteOwnerLease?,
        endpoint: String,
        accountID: String?,
        sessionName: String?
    ) async {
        guard !isTerminating else { return }
        let rawName = owner?.ownerDeviceName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceName = rawName.isEmpty ? (owner?.ownerDeviceID ?? "") : rawName
        let remoteEpoch = owner?.leaseEpoch ?? max(1, (localOwnedLeaseEpoch ?? 0) + 1)
        localOwnedLeaseEpoch = nil
        consecutiveSSH429Count = 0; needsRemoteSSHReapBeforeNextOpen = false; lastRemoteSSHReapAt = nil
        tasks.cancel(.guardShutdownFence)
        tasks.cancel(.wakeOwnerInspect)
        tasks.cancel(.backgroundTunnelReconnect)
        tasks.cancel(.sshTunnel)
        tasks.cancel(.cloudflareExposure)
        tasks.cancel(.reattachReconcile)
        stopMeterTimer()
        kernelHeartbeatPhase = .idle
        recordTimelineMilestone(stage: "shuttle_yield_handed_off", detail: "owner=\(deviceName) epoch=\(remoteEpoch)")
        if let accountID, !accountID.isEmpty {
            persistShuttleLeaseDisposition(
                accountID: accountID,
                endpoint: endpoint,
                sessionName: sessionName,
                shuttleState: owner?.state,
                lastKnownLeaseEpoch: remoteEpoch,
                handedOffToDeviceName: deviceName.isEmpty ? "another Mac" : deviceName
            )
        }
        applyPipelineEffects(
            pipelineMachine.transition(.yieldToRemoteOwner(toDeviceName: deviceName, leaseEpoch: remoteEpoch)),
            deferShuttleRetainToCaller: true
        )
        // Carbon P1-2: isolate binding retention & local tunnel close from caller-task self-cancellation
        // (e.g. when invoked from `.sshTunnel` / `.wakeOwnerInspect` / `.backgroundTunnelReconnect`).
        await Task.detached(priority: .userInitiated) { [backend] in
            if let accountID, let sessionName, !sessionName.isEmpty {
                await backend.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint)
            }
            await backend.closeLocalTunnel(endpoint: endpoint)
        }.value
        reconcileSystemActivityAssertion()
    }

    /// Starts the 8-minute keepalive kernel heartbeat loop while in `.parkedForShuttle(keepaliveActive: true)`.
    /// Immediately yields to `.handedOff`, stops heartbeat, and releases sleep assertion as soon as another Mac claims the VM.
    private func startShuttleKeepaliveHeartbeatLoop(endpoint: String, expectedEpoch: Int?) {
        kernelHeartbeatGeneration &+= 1
        let gen = kernelHeartbeatGeneration
        tasks.cancel(.kernelHeartbeat)
        kernelHeartbeatRunID = 0
        guard let sessionName = activeSessionName, !sessionName.isEmpty else {
            kernelHeartbeatPhase = .idle
            return
        }
        if case .idle = kernelHeartbeatPhase {
            kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0)
        }
        let interval = kernelHeartbeatInterval
        tasks.set(.kernelHeartbeat, task: Task { [weak self] in
            defer { if let self, self.kernelHeartbeatGeneration == gen { self.tasks.cancel(.kernelHeartbeat) } }
            guard let self, self.kernelHeartbeatGeneration == gen else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, !self.isTerminating, self.kernelHeartbeatGeneration == gen,
                      case .parkedForShuttle(let curEP, true, let curEpoch) = self.pipelineMachine.state,
                      curEP == endpoint else { return }
                guard let accountID = self.effectiveRunAccountID,
                      let currentSession = self.activeSessionName, !currentSession.isEmpty else { return }
                let localDev = self.localDeviceIdentity
                let checkedEpoch = expectedEpoch ?? curEpoch
                do {
                    let owner = try await self.backend.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: currentSession)
                    guard !Task.isCancelled, !self.isTerminating, self.kernelHeartbeatGeneration == gen,
                          case .parkedForShuttle(let latestEP, true, _) = self.pipelineMachine.state,
                          latestEP == endpoint else { return }
                    if let owner, !owner.isOwned(by: localDev.deviceID) || owner.leaseEpoch > checkedEpoch {
                        self.logCompute(.info, "Shuttle keepalive heartbeat detected takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); auto-yielding to .handedOff")
                        await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: currentSession)
                        return
                    }
                    let nextCount = self.kernelHeartbeatPhase.beatCount + 1
                    self.kernelHeartbeatPhase = .active(lastBeatAt: self.clockProvider(), beatCount: nextCount)
                } catch let err as ComputeBackendError where err == .sessionLost404 {
                    guard !Task.isCancelled, !self.isTerminating, self.kernelHeartbeatGeneration == gen else { return }
                    let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
                    guard !Task.isCancelled, !self.isTerminating, self.kernelHeartbeatGeneration == gen,
                          case .parkedForShuttle(let latestEP, true, _) = self.pipelineMachine.state,
                          latestEP == endpoint else { return }
                    if case .confirmedGone = presence {
                        self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: 0, costCU: self.liveBilledCostCU)))
                        return
                    }
                    self.kernelHeartbeatPhase = .degraded(lastBeatAt: self.kernelHeartbeatPhase.lastBeatAt, beatCount: self.kernelHeartbeatPhase.beatCount, detail: self.localizedBackendError(err))
                } catch {
                    guard !Task.isCancelled, !self.isTerminating, self.kernelHeartbeatGeneration == gen else { return }
                    self.kernelHeartbeatPhase = .degraded(lastBeatAt: self.kernelHeartbeatPhase.lastBeatAt, beatCount: self.kernelHeartbeatPhase.beatCount, detail: self.localizedBackendError(error))
                }
            }
        })
    }

    public func confirmWindDownStop(reason: ColabWindDownReason = .manualStop) {
        let source: UserReleaseToken.Source = (reason == .manualStop) ? .stopConfirmationSheet : .explicitGuardShutdown
        let token = UserReleaseToken(source: source, endpoint: pipelineMachine.activeEndpoint)
        requestExplicitStop(token: token, reason: reason)
    }

    /// Retry workload deployment or Drive mount in place from `.workloadFailed` while keeping the live GPU intact.
    public func retryFailedWorkload() {
        guard case .workloadFailed(let runID, _, let reason) = pipelineMachine.state else { return }
        lastErrorDetails = nil
        HimalayaHaptics.tap()
        if reason == .driveMountTimedOut {
            applyPipelineEffects(pipelineMachine.transition(.retryDriveMount(runID: runID)))
        } else {
            applyPipelineEffects(pipelineMachine.transition(.retryBootstrap(runID: runID)))
        }
    }

    /// Skip Google Drive mount from `.workloadFailed(.driveMountTimedOut)` and deploy the workload directly on the preserved GPU.
    public func skipDriveAndRetryBootstrap() {
        guard case .workloadFailed(let runID, _, _) = pipelineMachine.state else { return }
        lastErrorDetails = nil
        HimalayaHaptics.tap()
        applyPipelineEffects(pipelineMachine.transition(.retryBootstrap(runID: runID)))
    }

    public func resetFromTerminalState() {
        cancelSniper()
        if case .handedOff(let ep, _, _) = pipelineMachine.state {
            if activeRunLease?.endpoint == ep { clearActiveRunLease() }
            detachedManagedEndpoints.insert(ep)
        }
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
        guard draftConfig.isExtraLlamaArgsValid else { return false }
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
        activeRuntimeRegion = nil; activeMeasuredTokPerSec = nil; activeActualContextWindow = nil; activeMMProjFile = nil
        activeRemoteAuth = nil; activeRemoteDisplayName = nil; localOwnedLeaseEpoch = nil
        burnRateCalibrationBaseline = nil; pendingAllocationNotebookHash = nil
        isActiveRunHimalayaManagedShuttle = false; pendingAttachRemoteSwapdAlive = false; pendingAttachRemoteSwapTarget = nil; pendingReattachForceClaim = false
        isShuttleActionInFlight = false
        activeRunAccountID = nil; pendingReleaseToken = nil; usageSnapshotBilledBaselineCU = 0.0
        isBalanceFloorWarningActive = false; localPortInUseRetryCount = 0
        consecutiveSSH429Count = 0; needsRemoteSSHReapBeforeNextOpen = false; lastRemoteSSHReapAt = nil
        activeRunMaxRunMinutesOverride = nil; activeRunInitialMaxRunMinutes = nil; activeRunOriginatesFromSniper = false
        activeTakeoverOriginSession = nil; lastPublishedCodingAgentDescriptor = nil; inFlightCodingAgentDescriptor = nil
        tasks.cancel(.backgroundTunnelReconnect); tasks.cancel(.reattachReconcile)
        tasks.cancel(.guardShutdownFence); tasks.cancel(.shuttleAction); tasks.cancel(.wakeOwnerInspect)
        // CE #8 & CE #10: always clear renewalPhase and artifactSyncPhase on telemetry teardown
        renewalPhase = .idle; tasks.cancel(.renewalConfirm); tasks.cancel(.extendWatchdog)
        artifactSyncPhase = .idle; isArtifactSyncInFlight = false
        abortModelSwapForPipelineExit()
    }

    public func rerunAfterSessionLost() { resetFromTerminalState(); requestStartRun() }

    /// From `.sessionLost`, allow the user to re-scan the control plane and reattach if the runtime is actually still alive.
    public func scanAndReattachAfterSessionLost() {
        guard case .sessionLost = pipelineMachine.state else { return }
        resetFromTerminalState()
        if let lease = activeRunLease, lease.isValid {
            scheduleLeaseRecovery(lease: lease)
        } else {
            refreshUsageAndSessions()
        }
    }

    private func openOrTransitionTunnel(endpoint: String, runID: UInt64, enableSSH: Bool, enableCF: Bool, whenActive: () -> [ColabTunnelMachine.Effect]) {
        switch tunnelMachine.state {
        case .active:
            applyTunnelEffects(whenActive(), pipelineRunID: runID)
        case .disconnected, .lockedClosed, .sessionLost:
            applyTunnelEffects(tunnelMachine.transition(.resetForNewSession), pipelineRunID: runID)
            applyTunnelEffects(tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: enableSSH, enableCloudflare: enableCF)), pipelineRunID: runID)
        }
    }

    /// Unified manual recovery entry point that advances both `pipelineMachine` and `tunnelMachine` in lockstep,
    /// eliminating dual-FSM desynchronization across `.ready`, `.recoveringTunnel`, `.channelUnavailable`, `.exposing`, and `.reattaching`.
    public func forceReconnectNow() {
        guard !isTerminating, pipelineMachine.activeRunID > 0, let endpoint = pipelineMachine.activeEndpoint else { return }
        let runID = pipelineMachine.activeRunID
        lastSSHErrorDetails = nil; lastErrorDetails = nil
        localPortInUseRetryCount = 0
        if consecutiveSSH429Count >= 1 || needsRemoteSSHReapBeforeNextOpen {
            needsRemoteSSHReapBeforeNextOpen = true
            lastRemoteSSHReapAt = nil
        } else {
            needsRemoteSSHReapBeforeNextOpen = false
        }
        consecutiveSSH429Count = 0
        tasks.cancel(.backgroundTunnelReconnect)
        recordTimelineMilestone(stage: "user_force_reconnect", detail: "endpoint=\(endpoint)")
        Task { [backend] in await backend.resetAssignWorkerPool() }
        // Defensive Dual-FSM convergence before dispatching reconnect (aligns with handleConnectivityTopologyChange).
        _ = reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
        // If Cloudflare is currently serving live, reconnect SSH in place without dropping `.ready`
        // (even if SSH is still half-open `.connected`, never downgrade a live Cloudflare-backed pipeline to `.recoveringTunnel`).
        if case .ready = pipelineMachine.state, tunnelMachine.isCloudflareActive {
            openOrTransitionTunnel(endpoint: endpoint, runID: runID, enableSSH: true, enableCF: false) {
                tunnelMachine.transition(.forceReconnectNow)
            }
            return
        }
        switch pipelineMachine.state {
        case .channelUnavailable, .recoveringTunnel, .ready, .exposing, .reattaching:
            applyPipelineEffects(pipelineMachine.transition(.forceReconnectNow(runID: runID)))
        default:
            break
        }
    }

    public func retrySSHChannel() {
        forceReconnectNow()
    }

    public func retryOrEnableCloudflareChannel() {
        guard !isTerminating, pipelineMachine.isRunning, let endpoint = pipelineMachine.activeEndpoint else { return }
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
        guard case .channelUnavailable = pipelineMachine.state else { return }
        lastCloudflareErrorDetails = nil
        forceReconnectNow()
    }

    public func simulateTunnelDropForActiveRun(manual: Bool = false) {
        let runID = pipelineMachine.activeRunID
        guard runID != 0 else { return }
        if tunnelMachine.isSSHConnected {
            let ev: ColabTunnelMachine.Event = manual ? .requestManualReconnect : .connectionDropped(generation: tunnelMachine.activeGeneration)
            applyTunnelEffects(tunnelMachine.transition(ev), pipelineRunID: runID)
        } else if !tunnelMachine.isCloudflareActive {
            applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: manual)))
        }
    }

    /// CE #8: guard BOTH `do` and `catch` against stale `runID` so an old renewal failure never clobbers a newer run.
    public func extendActiveSessionWatchdog() {
        guard pipelineMachine.isRunning, watchdogDeadlineAt != nil, !isActiveRunMaxRunUnlimited,
              let accountID = effectiveRunAccountID, let sessionName = activeSessionName, renewalPhase != .renewing else { return }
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
        let accountID = effectiveRunAccountID, sessionName = activeSessionName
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
        let hasLeaseForAccount = (activeRunLease?.accountID == account.id && activeRunLease?.isValid == true)
        guard !pipelineMachine.isBusy, !hasLeaseForAccount else {
            configSheetActionPhase = .failed(summary: l10nProvider().computeAccountRemoveBusyError, details: nil)
            logCompute(.warning, "Rejected account removal while compute pipeline is busy or active lease exists for account \(account.id)"); return
        }
        invalidateSniperOnDraftChange(resetUnknownVRAMConfirmation: false)
        let backendRef = backend
        let leaseSnapshot = activeRunLease
        runConfigSheetAction(logLabel: "Remove account", operation: {
            try await backendRef.removeAccount(accountID: account.id, activeLease: leaseSnapshot); return (try? await backendRef.listAccounts()) ?? []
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
        if kind == .huggingFace { invalidateModelBrowserCache() }
        let backendRef = backend
        runConfigSheetAction(logLabel: "Save secret", operation: { try await backendRef.saveSecret(kind: kind, value: value) }) { [weak self] meta in
            guard let self, self.secretMutationGeneration[kind] == secretGen else { return }
            self.secretMetadata[kind] = meta; self.invalidateCheckItem(kind == .huggingFace ? .hfToken : .cfToken)
            if kind == .huggingFace { self.invalidateModelBrowserCache() }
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
        if kind == .huggingFace { invalidateModelBrowserCache() }
        tasks.setKeyed(.secretRemove(kind), task: Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.removeSecret(kind: kind)
                guard !Task.isCancelled, self.secretMutationGeneration[kind] == secretGen else { return }
                self.secretMetadata[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
                if kind == .huggingFace { self.invalidateModelBrowserCache() }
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
        case .workloadFailed(_, _, let r): resolvedFailureErrorPresentation(for: r, l10n: activeL10n).summary
        case .channelUnavailable: activeL10n.computeChannelUnavailableBannerTitle
        case .sessionLost(_, let r, _): "\(activeL10n.computeSessionLostTitle) (\(r.rawValue))"
        default:
            if case .failed(_, _, let t, let r, _, _, _) = modelSwapMachine.state { "\(activeL10n.computeHotSwapFailureSummary(r)) (\(t.displayName))" }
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
        case .bootstrapping(let id, _, let p): "bootstrapping (run=\(id), pendingDrive=\(p))"
        case .workloadFailed(let id, _, let r): "workloadFailed (run=\(id), gpuPreserved=true, reason=\(r))"
        case .exposing(let id, _): "exposing (run=\(id))"
        case .channelUnavailable(let id, _): "channelUnavailable (run=\(id), gpuPreserved=true)"; case .ready(let id, _, _): "ready (run=\(id))"
        case .recoveringTunnel(let id, _, let a): "recoveringTunnel (run=\(id), attempt=\(a))"
        case .reattaching(let id, _, let o): "reattaching (run=\(id), origin=\(o.rawValue))"
        case .parkedForShuttle(_, let keepalive, let epoch): "parkedForShuttle (keepalive=\(keepalive), epoch=\(epoch))"
        case .handedOff(_, let dev, let epoch): "handedOff (to=\(dev), epoch=\(epoch))"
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

    /// CE #6 + Phase 2: Dedicated `.codingAgentAutoSync` task slot (never clobbered by manual import/cleanup)
    /// with idempotent self-healing whenever `lastPublishedCodingAgentDescriptor != live` after swap reconciliation settles.
    private func syncCodingAgentsForActiveDescriptor(runID: UInt64, resetStopCount: Bool) {
        if resetStopCount { lastStopCleanedAgentCount = 0 }
        guard !isTerminating, pipelineMachine.activeRunID == runID, pipelineMachine.isRunning,
              !modelSwapMachine.isBusy,
              effectiveExecutionConfig.recipe == .llm,
              let requestedDescriptor = activeCodingAgentDescriptor else { return }
        codingAgentAutoSyncGeneration &+= 1
        let gen = codingAgentAutoSyncGeneration
        inFlightCodingAgentDescriptor = requestedDescriptor
        tasks.set(.codingAgentAutoSync, task: Task { [weak self] in
            guard let self else { return }
            defer {
                if self.codingAgentAutoSyncGeneration == gen {
                    self.inFlightCodingAgentDescriptor = nil
                }
            }
            guard !self.isTerminating, self.pipelineMachine.activeRunID == runID, !self.modelSwapMachine.isBusy,
                  let initialDescriptor = self.activeCodingAgentDescriptor else { return }
            let current = await self.codingAgentManager.currentStatuses(activeEndpointID: initialDescriptor.endpointID)
            guard !Task.isCancelled, !self.isTerminating, self.codingAgentAutoSyncGeneration == gen,
                  self.pipelineMachine.activeRunID == runID, !self.modelSwapMachine.isBusy,
                  let liveDescriptor = self.activeCodingAgentDescriptor else { return }
            self.inFlightCodingAgentDescriptor = liveDescriptor
            self.applyDetectedCodingAgentStatuses(current)

            var targets = Set(current.values.filter { $0.phase == .imported }.map(\.agent))
            if self.agentPreferences.autoImportOnReady && (!self.isActiveRunExternalTakeover || self.isActiveRunHimalayaManagedShuttle) {
                targets.formUnion(self.agentPreferences.enabledAgents.filter { current[$0]?.isInstalled == true })
            }
            guard !targets.isEmpty else {
                self.lastPublishedCodingAgentDescriptor = liveDescriptor
                return
            }
            let updated = await self.codingAgentManager.importBindings(agents: targets, descriptor: liveDescriptor)
            guard !Task.isCancelled, !self.isTerminating, self.codingAgentAutoSyncGeneration == gen,
                  self.pipelineMachine.activeRunID == runID else { return }
            self.lastPublishedCodingAgentDescriptor = liveDescriptor
            self.applyDetectedCodingAgentStatuses(updated)
            if let latest = self.activeCodingAgentDescriptor, latest != liveDescriptor {
                self.syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
            }
        })
    }

    private func performAutomaticCodingAgentCleanup() async -> Int {
        codingAgentGeneration &+= 1
        codingAgentAutoSyncGeneration &+= 1
        tasks.cancel(.codingAgentAutoSync)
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
        guard !isTerminating, case .ready(let activeID, _, _) = pipelineMachine.state, activeID == runID,
              !modelSwapMachine.isBusy,
              effectiveExecutionConfig.recipe == .llm, tunnelMachine.isAnyChannelUsable,
              let descriptor = activeCodingAgentDescriptor else { return }
        let alreadyPublishedAndNotInFlight = (lastPublishedCodingAgentDescriptor == descriptor && inFlightCodingAgentDescriptor == nil)
        let alreadyInFlightForSame = (inFlightCodingAgentDescriptor == descriptor)
        guard !alreadyPublishedAndNotInFlight, !alreadyInFlightForSame else { return }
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
        // Phase 0 Preserve-GPU-First: Esc NEVER cancels/unassigns a billed GPU; only pre-billing / allocating / non-destructive reattach.
        if canCancelWithoutStopConfirmation { requestCancelActiveRun(); return true }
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

    // MARK: - Host App Termination (Red Line 5 + Phase 0: ONLY close local processes, NEVER stop remote VM or Cloudflare)

    /// Synchronous, idempotent termination gate called on line 1 of `applicationShouldTerminate` and `shutdownLocalSubprocessesOnAppTerminate`.
    /// Immediately stops all local tasks, marks the backend terminating, and dispatches `.prepareForAppTermination` so zero remote destructive calls can fire.
    public func markAppTerminating() {
        let hadAsyncWork = computeCurrentRequiresAsyncShutdown()
        if let ep = activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint {
            pendingTerminationLocalCloseEndpoint = ep
        }
        if hadAsyncWork {
            pendingTerminationHadAsyncWork = true
        }
        guard !isTerminating else { return }
        isTerminating = true
        backend.markAppTerminating()
        cancelAllLocalTasks()
        applyPipelineEffects(pipelineMachine.transition(.prepareForAppTermination))
    }

    private func computeCurrentRequiresAsyncShutdown() -> Bool {
        if activeTunnelHandle != nil || pipelineMachine.activeEndpoint != nil || pipelineMachine.isBusy { return true }
        if case .active(_, let ssh, let cf) = tunnelMachine.state, ssh.isConnected || ssh.isInFlight || cf.isActive || cf.isInFlight { return true }
        if activePublicExposure != nil || tunnelMachine.state.cloudflarePhase == .starting || tunnelMachine.state.cloudflarePhase == .active { return true }
        if oauthPhase != .idle { return true }
        if case .oauth = activeSheet { return true }
        if codingAgentActionPhase != .idle || artifactSyncPhase == .syncing { return true }
        if agentPreferences.autoCleanupOnStop && codingAgentStatuses.values.contains(where: { $0.phase == .imported || $0.phase == .staleNeedsCleanup }) { return true }
        return hasPendingPersist || persistenceQueue.hasPendingWork
    }

    public var requiresAsyncShutdownOnAppTerminate: Bool {
        if pendingTerminationHadAsyncWork || pendingTerminationLocalCloseEndpoint != nil { return true }
        return computeCurrentRequiresAsyncShutdown()
    }

    public func cancelLocalTasksForImmediateTermination() {
        markAppTerminating()
        _ = tunnelMachine.transition(.detachLocalOnly)
    }

    public func handleApplicationWillTerminate() {
        markAppTerminating()
        Task { @MainActor [weak self] in await self?.shutdownLocalSubprocessesOnAppTerminate() }
    }

    public func shutdownLocalSubprocessesOnAppTerminate() async {
        markAppTerminating()
        cancelAllLocalTasks()
        await flushPendingPersistence()
        let endpointToClose = pendingTerminationLocalCloseEndpoint ?? activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint
        pendingTerminationLocalCloseEndpoint = nil
        pendingTerminationHadAsyncWork = false
        // Phase 0: detach locally ONLY — close local SSH forward, NEVER call remote `closeCloudflareExposure` or `stopAndVerifySession`, and NEVER clear `activeRunLease`.
        let detachEffects = tunnelMachine.transition(.detachLocalOnly)
        let shouldCloseSSH = (endpointToClose != nil) || detachEffects.contains(.terminateLocalSSHForward)
        tasks.cancel(.cloudflareExposure); tasks.cancel(.backgroundTunnelReconnect); activePublicExposure = nil
        if shouldCloseSSH, let endpointToClose { await backend.closeLocalTunnel(endpoint: endpointToClose) }
        if agentPreferences.autoCleanupOnStop { _ = await performAutomaticCodingAgentCleanup() }
        await backend.shutdownLocalSubprocessesOnly()
        if hasPendingPersist || persistenceQueue.hasPendingWork { await flushPendingPersistence() }
        logCompute(.info, "Closed local compute processes and flushed persistence on app termination (remote VMs, Cloudflare & activeRunLease preserved)")
    }

    private func invalidateCheckItem(_ item: ComputeCheckItemID) {
        tasks.cancelKeyed(.check(item))
        applyCheckEffects(preflightCheckMachine.transition(.invalidate(item: item, hasCloudflareToken: hasCFToken)))
    }

    private func cancelAllLocalTasks() {
        meterTimerGeneration &+= 1
        kernelHeartbeatGeneration &+= 1
        kernelHeartbeatRunID = 0
        codingAgentAutoSyncGeneration &+= 1
        isArtifactSyncInFlight = false
        isAwaitingMetadataBeforeLaunch = false
        tasks.cancelAll()
        for entry in customModelLookupTasks.values { entry.task.cancel() }
        customModelLookupTasks.removeAll()
        activeMetadataFetchKeys.removeAll()
        wakeObserverBox.invalidate(); networkPathObserverBox.invalidate(); toolchainActivationObserverBox.invalidate(); activeToolchainRun = nil
        sniperRequestedActivityMode = .none
        activeSystemActivityMode = .none
        activityController.updateActivity(mode: .none, reason: "app_terminate")
        if usageRefreshPhase != .idle { usageRefreshPhase = .idle }
        if renewalPhase != .idle { renewalPhase = .idle }
        if modelSwapMachine.state != .idle { _ = modelSwapMachine.transition(.abortForPipelineExit) }
        telemetry.modelSwapProgress = nil
        if codingAgentActionPhase != .idle { codingAgentActionPhase = .idle }
    }

    // MARK: - Unified System Activity Assertion (Phase 1: Prevent App Nap During Billing)

    private func reconcileSystemActivityAssertion() {
        guard !isTerminating else {
            if activeSystemActivityMode != .none {
                activeSystemActivityMode = .none
                activityController.updateActivity(mode: .none, reason: "app_terminate")
            }
            return
        }
        let desired: SystemActivityAssertionMode
        let reason: String
        if sniperRequestedActivityMode == .preventAppNapAndIdleSleep {
            desired = .preventAppNapAndIdleSleep
            reason = "Himalaya GPU Sniper (preventAppNapAndIdleSleep)"
        } else if pipelineMachine.isBilling {
            desired = .preventAppNap
            reason = "Himalaya Active Colab Session (preventAppNap)"
        } else if case .parkedForShuttle(_, let keepaliveActive, _) = pipelineMachine.state, keepaliveActive {
            desired = .preventAppNap
            reason = "Himalaya Colab Shuttle Keepalive (preventAppNap)"
        } else if sniperRequestedActivityMode == .preventAppNap {
            desired = .preventAppNap
            reason = "Himalaya GPU Sniper (preventAppNap)"
        } else {
            desired = .none
            reason = "Himalaya Compute Idle"
        }
        if desired != activeSystemActivityMode {
            activeSystemActivityMode = desired
            activityController.updateActivity(mode: desired, reason: reason)
        }
    }

    // MARK: - Pipeline Effect Execution

    private func applyPipelineEffects(_ effects: [ColabPipelineMachine.Effect], deferShuttleRetainToCaller: Bool = false) {
        for effect in effects {
            switch effect {
            case .detachLocalOnlyForTermination(let ep):
                if let ep, !ep.isEmpty { pendingTerminationLocalCloseEndpoint = ep }
                tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure); tasks.cancel(.backgroundTunnelReconnect)
                _ = tunnelMachine.transition(.detachLocalOnly)
                activePublicExposure = nil
            case .clearReadyConfirmation:
                tasks.cancel(.readyConfirmTimer)
            case .runPreflight(let id):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "preflight", detail: "run=\(id)"); executePreflight(runID: id)
            case .allocateSession(let id, let a):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "allocating", detail: "run=\(id) attempt=\(a)"); executeAllocateSession(runID: id, attempt: a)
            case .releaseRejectedEndpointAndRetryAllocate(let id, let ep, let next):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "release_40gb_retry", detail: "rejected=\(ep) nextAttempt=\(next)")
                executeReleaseAndRetryAllocate(runID: id, rejectedEndpoint: ep, nextAttempt: next)
            case .releaseRejectedEndpoint(let ep):
                guard !isTerminating else { continue }
                if let accountID = effectiveRunAccountID {
                    let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: ep)
                    Task { [backend] in _ = try? await backend.stopAndVerifySession(accountID: accountID, endpoint: ep, sessionName: nil, saveToDrive: false, releaseToken: token) }
                }
            case .startDriveMount(_, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "mountingDrive", detail: "endpoint=\(ep)")
                applyDriveConsentEffects(transitionDriveConsent(.reset)); applyDriveConsentEffects(transitionDriveConsent(.startConsent))
            case .startBootstrapWorkload(let id, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "bootstrapping", detail: "endpoint=\(ep)"); executeBootstrapWorkload(runID: id, endpoint: ep)
            case .openTunnel(let id, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "exposing", detail: "endpoint=\(ep) enableSSH=true enableCF=\(effectiveExecutionConfig.enableCloudflareTunnel)")
                if tunnelMachine.state == .lockedClosed || tunnelMachine.isSessionLost { applyTunnelEffects(tunnelMachine.transition(.resetForNewSession), pipelineRunID: id) }
                applyTunnelEffects(tunnelMachine.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: effectiveExecutionConfig.enableCloudflareTunnel)), pipelineRunID: id)
            case .reattachTunnel(let id, let ep, let o):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "reattaching", detail: "endpoint=\(ep) origin=\(o.rawValue)"); executeReattachTunnel(runID: id, endpoint: ep, origin: o)
            case .reconnectTunnel(let id, let ep, let a, let m):
                guard !isTerminating else { continue }
                // Phase 1 fix: guard on `!sshPhase.isInFlight || manual` (never let Cloudflare `.starting` block SSH reconnect!).
                if !tunnelMachine.state.sshPhase.isInFlight || m { executeReconnectTunnel(runID: id, endpoint: ep, attempt: a, manual: m) }
            case .lockTunnelClosed(let ep):
                tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure); tasks.cancel(.backgroundTunnelReconnect)
                let te = tunnelMachine.transition(.lockForShutdown); applyTunnelEffects(te, explicitCloseEndpoint: ep)
                if !te.contains(.terminateLocalSSHForward) { Task { [backend] in await backend.closeLocalTunnel(endpoint: ep) } }
            case .detachLocalTunnelForShuttle(let ep):
                tasks.cancel(.sshTunnel); tasks.cancel(.cloudflareExposure); tasks.cancel(.backgroundTunnelReconnect)
                tasks.cancel(.guardShutdownFence); tasks.cancel(.wakeOwnerInspect); tasks.cancel(.reattachReconcile)
                tasks.cancel(.codingAgentAutoSync)
                codingAgentAutoSyncGeneration &+= 1
                lastPublishedCodingAgentDescriptor = nil
                inFlightCodingAgentDescriptor = nil
                _ = tunnelMachine.transition(.suspendForShuttle)
                activeTunnelHandle = nil
                activePublicExposure = nil
                meterTimerGeneration &+= 1
                tasks.cancel(.meterTimer)
                tasks.cancel(.artifactSyncLoop)
                tasks.cancel(.manualArtifactSync)
                isArtifactSyncInFlight = false
                let keepHeartbeat: Bool = if case .parkedForShuttle(_, true, _) = pipelineMachine.state { true } else { false }
                if !keepHeartbeat {
                    kernelHeartbeatGeneration &+= 1
                    kernelHeartbeatRunID = 0
                    tasks.cancel(.kernelHeartbeat)
                    kernelHeartbeatPhase = .idle
                }
                if !deferShuttleRetainToCaller {
                    let acctID = effectiveRunAccountID
                    let sessName = activeSessionName
                    Task { [backend] in
                        if let acctID, let sessName, !sessName.isEmpty {
                            await backend.retainLocalSessionBinding(accountID: acctID, sessionName: sessName, endpoint: ep)
                        }
                        await backend.closeLocalTunnel(endpoint: ep)
                    }
                }
            case .scheduleReadyConfirmationHitstop(let id):
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                startMeterTimer(); startSessionMaintenanceLoops(runID: id); HimalayaHaptics.success()
                syncCodingAgentsForActiveDescriptor(runID: id, resetStopCount: true)
                tasks.after(.readyConfirmTimer, ms: 1600) { [weak self] in guard let self else { return }; self.applyPipelineEffects(self.pipelineMachine.transition(.readyConfirmationElapsed(runID: id))) }
            case .markExternalSessionTakenOver(let ep):
                let gen = orphanBannerMachine.attachGeneration
                applyOrphanEffects(orphanBannerMachine.transition(.attachSucceeded(endpoint: ep, generation: gen > 0 ? gen : nil)))
            case .abortPreBillingLaunch(let id):
                tasks.cancel(.pipeline); clearActiveAllocationTelemetry(); footerNotice = .cancelledNoCharge
                applyPipelineEffects(pipelineMachine.transition(.cancelVerified(runID: id, failureAfterCleanup: nil)))
            case .abortAllocationAndReconcile(let id):
                guard !isTerminating else { continue }
                tasks.cancel(.pipeline); executeAbortAllocationAndReconcile(runID: id)
            case .detachReattachWithoutUnassign(let id, let ep, let o):
                tasks.cancel(.pipeline); executeDetachReattach(runID: id, endpoint: ep, origin: o)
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
                guard !isTerminating else { continue }
                recordTimelineMilestone(stage: "windingDown", detail: "reason=\(reason.rawValue) saveToDrive=\(save)"); stopMeterTimer()
                executeStopAndVerify(runID: id, endpoint: ep, saveToDrive: save, reason: reason)
            case .scheduleReceiptHitstop(let ms):
                stopMeterTimer(); sendUXEvent(.triggerReceiptHold); HimalayaHaptics.success()
                tasks.after(.receiptTimer, ms: ms) { [weak self] in guard let self else { return }; self.clearActiveAllocationTelemetry(); self.applyPipelineEffects(self.pipelineMachine.transition(.receiptDismissed)) }
            case .recordSessionLost(let ep, let reason, let costCU):
                recordTimelineMilestone(stage: "sessionLost", detail: "endpoint=\(ep) reason=\(reason.rawValue)")
                if reason == .remoteNotFound404, activeRunLease?.endpoint == ep {
                    clearActiveRunLease()
                }
                stopMeterTimer(); recordHistory(outcome: .sessionLost, costCU: costCU); clearActiveAllocationTelemetry()
                lastErrorDetails = "endpoint=\(ep), reason=\(reason.rawValue)"; logCompute(.warning, "Remote session lost: reason=\(reason.rawValue)")
                handleSessionLostCodingAgents()
            }
        }
        // Keep billing maintenance alive in `.workloadFailed` as well so user sees live cost & duration while GPU is preserved.
        if case .workloadFailed(let runID, let endpoint, _) = pipelineMachine.state, !isTerminating {
            if !tasks.has(.meterTimer) { startMeterTimer() }
            ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
        }
        reconcileSystemActivityAssertion()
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
                        weightsGBByQuant: existing.weightsGBByQuant, kvCacheGB: existing.kvCacheGB,
                        hasGGUFFiles: existing.hasGGUFFiles, kvBytesPerToken: existing.kvBytesPerToken, maxContextTokens: existing.maxContextTokens,
                        autoWeightCandidatesGB: existing.autoWeightCandidatesGB, mmprojWeightGB: existing.mmprojWeightGB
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

    @discardableResult
    public func startModelHotSwap(
        target: ComputeModelSwapTarget, confirmedUnknownVRAM: Bool = false, allowReloadCurrent: Bool = false, knownGated: Bool = false
    ) -> Bool {
        guard !isTerminating, canHotSwapModelInCurrentState, !modelSwapMachine.isBusy, pipelineMachine.activeRunID > 0,
              evaluateModelSwap(target, confirmedUnknownVRAM: confirmedUnknownVRAM, allowReloadCurrent: allowReloadCurrent, knownGated: knownGated).isAllowed else { return false }
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel { sendUXEvent(.closePopover) }
        if activeSheet == .modelBrowser(isHotSwap: true) { activeSheet = nil }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(modelSwapMachine.transition(.startSwap(
            runID: pipelineMachine.activeRunID, target: target, previousConfig: effectiveExecutionConfig, pipelineIsRunning: pipelineMachine.isRunning
        )))
        return modelSwapMachine.isBusy
    }

    public func cancelModelHotSwap() { guard modelSwapMachine.isSwapping else { return }; HimalayaHaptics.tap(); applyModelSwapEffects(modelSwapMachine.transition(.requestCancel)) }

    public func retryFailedModelSwap(confirmUnknownVRAM: Bool = false) {
        guard case .failed(_, _, let target, let reason, _, _, _) = modelSwapMachine.state, reason != .sessionLost404 else { return }
        let verdict = evaluateModelSwap(target, confirmedUnknownVRAM: confirmUnknownVRAM, allowReloadCurrent: true)
        if case .requiresUnknownVRAMConfirmation = verdict, !confirmUnknownVRAM {
            sendUXEvent(.openPopover(.hotSwapModel))
            return
        }
        startModelHotSwap(target: target, confirmedUnknownVRAM: confirmUnknownVRAM, allowReloadCurrent: true)
    }

    public func restorePreviousModelAfterSwapFailure() {
        guard canHotSwapModelInCurrentState, modelSwapMachine.canRestorePreviousModel, pipelineMachine.activeRunID > 0 else { return }
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel { sendUXEvent(.closePopover) }
        if activeSheet == .modelBrowser(isHotSwap: true) { activeSheet = nil }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(modelSwapMachine.transition(.restorePreviousModel(runID: pipelineMachine.activeRunID, pipelineIsRunning: pipelineMachine.isRunning)))
    }
    public func dismissModelSwapFailure() { applyModelSwapEffects(modelSwapMachine.transition(.dismissFailure)); telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil }
    private func reconcileModelSwapWithPipelineState() { if !pipelineMachine.isRunning { abortModelSwapForPipelineExit() } }

    private func abortModelSwapForPipelineExit() {
        reconcileActivePopoverWithState()
        if modelSwapMachine.state != .idle { applyModelSwapEffects(modelSwapMachine.transition(.abortForPipelineExit)) }
        tasks.cancel(.activeModelSwap); tasks.cancel(.modelSwapHitstop); tasks.cancel(.modelSwapCancelTimeout); tasks.cancel(.modelSwapReconcile)
        if modelSwapMachine.state != .idle { _ = modelSwapMachine.transition(.abortForPipelineExit) }
        telemetry.modelSwapProgress = nil; modelSwapLastErrorDetails = nil
    }

    private func reconcileActivePopoverWithState() {
        if !pipelineMachine.isRunning, activeSheet == .modelBrowser(isHotSwap: true) {
            activeSheet = nil
        }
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
                guard !isTerminating else { continue }
                executeModelSwap(runID: runID, swapID: swapID, target: target, previousConfig: previousConfig)
            case .cancelSwapTask(let runID, let swapID):
                tasks.cancel(.activeModelSwap)
                if !isTerminating, let accountID = effectiveRunAccountID, let endpoint = pipelineMachine.activeEndpoint, let sessionName = activeSessionName {
                    recordTimelineMilestone(stage: "model_swap_remote_cancel", detail: "run=\(runID) swap=\(swapID)")
                    Task { [backend] in try? await backend.requestCancelRemoteSwap(accountID: accountID, endpoint: endpoint, sessionName: sessionName) }
                }
            case .scheduleCancelTimeout(let runID, let swapID, let timeoutSeconds):
                guard !isTerminating else { continue }
                let delay = modelSwapCancelTimeoutOverride ?? .seconds(timeoutSeconds)
                tasks.set(.modelSwapCancelTimeout, task: Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, !self.isTerminating,
                          self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                    self.recordTimelineMilestone(stage: "model_swap_cancel_timeout", detail: "swap=\(swapID)")
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.cancelTimedOut(runID: runID, swapID: swapID)))
                })
            case .reconcileRemoteWorkload(let runID, let swapID):
                guard !isTerminating else { continue }
                tasks.cancel(.modelSwapCancelTimeout)
                executeReconcileModelSwap(runID: runID, swapID: swapID)
            case .commitSwappedConfig(let runID, let target):
                guard pipelineMachine.activeRunID == runID else { continue }
                tasks.cancel(.modelSwapCancelTimeout); tasks.cancel(.modelSwapReconcile)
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
        // After swap settles (e.g. reconciled back to idle or rolled back), idempotently self-heal Coding Agent bindings if descriptor drifted.
        if !modelSwapMachine.isBusy, pipelineMachine.activeRunID > 0 {
            reconcileCodingAgentsForActiveEndpointIfReady(runID: pipelineMachine.activeRunID)
        }
    }

    private func executeModelSwap(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig) {
        guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName else {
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
        tasks.cancel(.modelSwapHitstop); tasks.cancel(.modelSwapCancelTimeout); tasks.cancel(.modelSwapReconcile)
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
                guard !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                self.tasks.cancel(.modelSwapCancelTimeout)
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.swapSucceeded(runID: runID, swapID: swapID)))
            } catch {
                guard !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                let finalState = gate.snapshot()
                let isCancelError = Task.isCancelled || (error is CancellationError) || ((error as? ComputeBackendError) == .cancelled)
                // Phase 2: Never swallow 404 even while `.canceling`; always double-verify authoritatively before declaring sessionLost!
                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404,
                   let endpoint = self.pipelineMachine.activeEndpoint {
                    self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "model_swap") { [weak self] in
                        guard let self, self.pipelineMachine.activeRunID == runID else { return }
                        self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(computeErr))
                        self.telemetry.modelSwapProgress = nil
                        self.recordTimelineMilestone(stage: "model_swap_session_lost_404", detail: "swap=\(swapID)")
                        self.applyModelSwapEffects(self.modelSwapMachine.transition(.sessionLost404(runID: runID)))
                        self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                    } onStillPresentOrInconclusive: { [weak self] _ in
                        guard let self, self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                        self.telemetry.modelSwapProgress = nil
                        self.applyModelSwapEffects(self.modelSwapMachine.transition(.connectionLostOrTimedOut(runID: runID, swapID: swapID)))
                    }
                    return
                }
                if self.modelSwapMachine.isCanceling || (isCancelError && (Task.isCancelled || error is CancellationError)) {
                    let stillServing = self.modelSwapMachine.oldModelStillServing && !finalState.oldServerStopped
                    self.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(stage: "model_swap_canceled_reconciling", detail: "swap=\(swapID)")
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.cancelCompleted(runID: runID, swapID: swapID, oldModelStillServing: stillServing)))
                    return
                }
                if Self.isTransientSwapTransportError(error) {
                    self.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(stage: "model_swap_transport_reconciling", detail: "swap=\(swapID) err=\(self.localizedBackendError(error))")
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.connectionLostOrTimedOut(runID: runID, swapID: swapID)))
                    return
                }
                let rolledBack = Self.errorIndicatesAutomaticRollback(error)
                let activeStage = self.modelSwapMachine.activeStage ?? Self.modelSwapStage(for: finalState.stage ?? .pullingModel)
                let reason: ColabModelSwapMachine.FailureReason = isCancelError ? .backendError : Self.classifyModelSwapFailureReason(error: error, stage: activeStage, oldServerStopped: finalState.oldServerStopped)
                self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(error))
                self.telemetry.modelSwapProgress = nil
                self.recordTimelineMilestone(stage: "model_swap_failed", detail: "swap=\(swapID) reason=\(reason.rawValue) oldStopped=\(finalState.oldServerStopped) rolledBack=\(rolledBack)")
                let swapErrDetail = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.modelSwapLastErrorDetails, maxCharacters: 600)
                    .map { $0.replacingOccurrences(of: "\n", with: " ") }
                    .map { ", detail=\($0)" } ?? ""
                self.logCompute(.warning, "Model hot-swap failed (GPU preserved): reason=\(reason.rawValue), oldStopped=\(finalState.oldServerStopped), rolledBack=\(rolledBack)\(swapErrDetail)")
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: reason, oldServerStopped: rolledBack ? false : finalState.oldServerStopped, rolledBack: rolledBack)))
            }
        })
    }

    private func executeReconcileModelSwap(runID: UInt64, swapID: UInt64) {
        guard case .reconciling(let activeRun, let activeSwap, let target, let previousConfig, _) = modelSwapMachine.state,
              activeRun == runID, activeSwap == swapID else { return }
        guard let accountID = effectiveRunAccountID, let endpoint = pipelineMachine.activeEndpoint, let sessionName = activeSessionName else {
            applyModelSwapEffects(modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)))
            return
        }
        recordTimelineMilestone(stage: "model_swap_reconcile_start", detail: "swap=\(swapID) endpoint=\(endpoint)")
        tasks.set(.modelSwapReconcile, task: Task { [weak self] in
            guard let self else { return }
            let inFlightPhases: Set<String> = ["downloading", "switching", "starting", "restarting", "swapping", "installing_llama", "warming_up"]
            let maxPolls = 180
            do {
                for pollIndex in 0..<maxPolls {
                    let snapshot = try await self.backend.reconcileRemoteWorkload(accountID: accountID, endpoint: endpoint, sessionName: sessionName)
                    guard !Task.isCancelled, !self.isTerminating,
                          self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                    if let snapshot {
                        if let measured = snapshot.measuredVRAMGB ?? snapshot.serving?.measuredVRAMGB, measured.isFinite, measured > 0 {
                            self.activeMeasuredVRAMGB = measured
                        }
                        self.applyWorkloadSnapshotTelemetry(snapshot)
                        if inFlightPhases.contains(snapshot.phase.lowercased()), !snapshot.rolledBack, pollIndex + 1 < maxPolls {
                            let mappedStage: ComputeWorkloadStage = switch snapshot.stage?.lowercased() {
                            case "starting_server", "restarting": .startingServer
                            case "health_checking", "warming_up": .healthChecking
                            default: .pullingModel
                            }
                            self.telemetry.modelSwapProgress = ComputeWorkloadProgress(
                                stage: mappedStage,
                                fractionCompleted: snapshot.progress,
                                downloadedGB: snapshot.downloadedGB,
                                totalGB: snapshot.totalGB,
                                measuredVRAMGB: snapshot.measuredVRAMGB,
                                oldServerStopped: snapshot.oldServerStopped
                            )
                            let pollDelay: Duration = self.enableIO ? .seconds(2) : .milliseconds(25)
                            try? await Task.sleep(for: pollDelay)
                            guard !Task.isCancelled, !self.isTerminating,
                                  self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                            continue
                        }
                        let outcome = snapshot.toModelSwapReconcileOutcome(target: target, previousConfig: previousConfig)
                        if case .previousModelLive = outcome {
                            if let serving = snapshot.serving {
                                self.applyRemoteServingInfoToActiveConfig(serving)
                            } else {
                                self.activeExecutionConfig = previousConfig
                            }
                        } else if case .targetLive = outcome, let serving = snapshot.serving {
                            self.applyRemoteServingInfoToActiveConfig(serving)
                        }
                        if let err = snapshot.error, !err.isEmpty {
                            self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(err)
                        }
                        self.recordTimelineMilestone(stage: "model_swap_reconcile_done", detail: "phase=\(snapshot.phase) rolledBack=\(snapshot.rolledBack)")
                        self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: outcome)))
                        return
                    }
                    // Fallback: if workload.json is unavailable but local SSH tunnel is live, probe `/v1/models` to read serving alias.
                    if let fallbackOutcome = await self.probeLocalTunnelModelsForReconcile(target: target, previousConfig: previousConfig) {
                        guard !Task.isCancelled, !self.isTerminating,
                              self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                        self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: fallbackOutcome)))
                        return
                    }
                    guard !Task.isCancelled, !self.isTerminating,
                          self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)))
                    return
                }
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating,
                      self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "model_swap_reconcile") { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: .sessionLost404)))
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                } onStillPresentOrInconclusive: { [weak self] _ in
                    guard let self, self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                    self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)))
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating,
                      self.pipelineMachine.activeRunID == runID, self.modelSwapMachine.activeSwapID == swapID else { return }
                self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(error))
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)))
            }
        })
    }

    private func probeLocalTunnelModelsForReconcile(target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig) async -> ColabModelSwapMachine.ReconcileOutcome? {
        guard enableIO, tunnelMachine.isSSHConnected, effectiveExecutionConfig.recipe == .llm else { return nil }
        let port = activeTunnelHandle?.localPort ?? effectiveExecutionConfig.localPort
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/models") else { return nil }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 1.5
        cfg.timeoutIntervalForResource = 2.0
        cfg.connectionProxyDictionary = [:]
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = json["data"] as? [[String: Any]] else { return nil }
        let ids = Set(list.compactMap { $0["id"] as? String })
        let targetAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: target.applying(to: previousConfig))
        let prevAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: previousConfig)
        guard targetAlias != prevAlias else { return nil }
        if ids.contains(targetAlias) { return .targetLive(target) }
        if ids.contains(prevAlias) { return .previousModelLive(rolledBack: false) }
        return nil
    }

    private static func matchBuiltInModel(
        recipe: ComputeRecipe,
        alias: String?,
        repo: String?,
        modelID: String?
    ) -> ComputeModelSpec? {
        let catalog = ComputeModelCatalog.models(for: recipe)
        if let rawAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAlias.isEmpty {
            if let byAlias = catalog.first(where: { spec in
                CodingAgentEndpointDescriptor.makeModelAlias(modelID: spec.id, customModelRepoID: nil) == rawAlias
            }) {
                return byAlias
            }
        }
        if let repo, let canonical = CanonicalHFRepoID(repo) {
            if let byRepo = catalog.first(where: { spec in
                guard let hf = spec.hfRepoID, let builtKey = CanonicalHFRepoID.cacheKey(hf) else { return false }
                return builtKey == canonical.normalizedKey
            }) {
                return byRepo
            }
        }
        if let modelID = modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !modelID.isEmpty,
           let byID = catalog.first(where: { $0.id == modelID }) {
            // Only treat top-level modelID as built-in when repo/alias doesn't contradict it with a custom repo alias.
            if let rawAlias = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAlias.isEmpty {
                let expected = CodingAgentEndpointDescriptor.makeModelAlias(modelID: byID.id, customModelRepoID: nil)
                if rawAlias == expected { return byID }
            } else if repo == nil {
                return byID
            }
        }
        return nil
    }

    private static func parseQuantizationPreset(_ raw: String?) -> QuantizationPreset? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        if let exact = QuantizationPreset(rawValue: trimmed) { return exact }
        return QuantizationPreset.allCases.first { $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame }
    }

    private func applyRemoteServingInfoToActiveConfig(_ serving: RemoteWorkloadServingInfo) {
        if let measured = serving.measuredVRAMGB, measured.isFinite, measured > 0 {
            activeMeasuredVRAMGB = measured
        }
        var cfg = effectiveExecutionConfig
        if let recipeRaw = serving.recipe, let r = ComputeRecipe(rawValue: recipeRaw) { cfg.recipe = r }
        if let q = Self.parseQuantizationPreset(serving.quant) { cfg.quantization = q }
        if let port = serving.port, ComputeDraftConfig.validatePort(port) == nil { cfg.localPort = port }
        if let builtIn = Self.matchBuiltInModel(recipe: cfg.recipe, alias: serving.alias, repo: serving.repo, modelID: nil) {
            cfg.modelID = builtIn.id
            cfg.customModelRepoID = nil
        } else if let repo = serving.repo, let canonical = CanonicalHFRepoID(repo) {
            cfg.customModelRepoID = canonical.value
            ensureCustomModelMetadataLoaded(repoID: canonical.value, recipe: cfg.recipe)
        }
        activeExecutionConfig = cfg
    }

    private func applyWorkloadSnapshotTelemetry(_ snapshot: RemoteWorkloadSnapshot) {
        if let measured = snapshot.measuredVRAMGB ?? snapshot.serving?.measuredVRAMGB, measured.isFinite, measured > 0 {
            activeMeasuredVRAMGB = measured
        }
        if let tok = snapshot.measuredTokPerSec, tok.isFinite, tok > 0 {
            activeMeasuredTokPerSec = tok
        }
        if let ctx = snapshot.actualContextWindow ?? snapshot.serving?.contextWindow, ctx > 0 {
            activeActualContextWindow = ctx
        }
        if let mmproj = snapshot.mmprojFile, !mmproj.isEmpty {
            activeMMProjFile = mmproj
        }
        if let display = snapshot.displayName, !display.isEmpty {
            activeRemoteDisplayName = display
        } else {
            activeRemoteDisplayName = nil
        }
    }

    private static let remoteSwapInFlightPhases: Set<String> = [
        "downloading", "switching", "starting", "restarting", "swapping", "installing_llama", "warming_up"
    ]

    private func buildRemoteSwapTarget(from wl: RemoteWorkloadSnapshot, fallbackBase: ComputeDraftConfig) -> ComputeModelSwapTarget {
        let recipe = wl.candidate?.recipe.flatMap(ComputeRecipe.init(rawValue:)) ?? fallbackBase.recipe
        let quant = Self.parseQuantizationPreset(wl.candidate?.quant)
            ?? Self.parseQuantizationPreset(wl.quantPref)
            ?? fallbackBase.quantization
        var resolvedModelID = fallbackBase.modelID
        var resolvedCustomRepo: String? = nil

        if let builtIn = Self.matchBuiltInModel(
            recipe: recipe,
            alias: wl.candidate?.alias,
            repo: wl.candidate?.repo,
            modelID: wl.modelID
        ) {
            resolvedModelID = builtIn.id
            resolvedCustomRepo = nil
        } else if let candRepo = wl.candidate?.repo, let canonical = CanonicalHFRepoID(candRepo) {
            resolvedCustomRepo = canonical.value
            if let topID = wl.modelID, let builtIn = ComputeModelCatalog.model(id: topID) {
                resolvedModelID = builtIn.id
            }
        } else if let topID = wl.modelID, !topID.isEmpty {
            if let builtIn = ComputeModelCatalog.model(id: topID) {
                resolvedModelID = builtIn.id
                resolvedCustomRepo = nil
            } else if topID.contains("/") {
                resolvedCustomRepo = CanonicalHFRepoID.normalize(topID) ?? topID
            }
        }

        return ComputeModelSwapTarget(
            recipe: recipe,
            modelID: resolvedModelID,
            customModelRepoID: resolvedCustomRepo,
            quantization: quant,
            displayName: wl.displayName ?? ""
        )
    }

    private func persistShuttleLeaseDisposition(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        shuttleState: RemoteOwnerLeaseState?,
        lastKnownLeaseEpoch: Int?,
        handedOffToDeviceName: String?
    ) {
        let resolvedExec = effectiveExecutionConfig
        let accelerator = activeAllocationAccelerator ?? activeRunLease?.accelerator ?? resolvedExec.accelerator
        let acquiredAt = billingStartedAt
            ?? (activeRunLease?.endpoint == endpoint ? (activeRunLease?.acquiredAt ?? clockProvider()) : clockProvider())
        persistActiveRunLease(ActiveRunLease(
            accountID: accountID,
            endpoint: endpoint,
            sessionName: sessionName ?? activeSessionName ?? activeRunLease?.sessionName,
            accelerator: accelerator,
            localPort: resolvedExec.localPort,
            recipe: resolvedExec.recipe,
            enableCloudflare: resolvedExec.enableCloudflareTunnel,
            acquiredAt: acquiredAt,
            shuttleState: shuttleState,
            lastKnownLeaseEpoch: lastKnownLeaseEpoch,
            handedOffToDeviceName: handedOffToDeviceName
        ))
    }

    private func reconcileRemoteWorkloadAfterReattach(runID: UInt64, endpoint: String) {
        guard !isTerminating, let accountID = effectiveRunAccountID, let sessionName = activeSessionName else { return }
        let hadRemoteSwapdAlive = pendingAttachRemoteSwapdAlive
        let attachSwapTarget = pendingAttachRemoteSwapTarget
        pendingAttachRemoteSwapdAlive = false
        pendingAttachRemoteSwapTarget = nil
        if hadRemoteSwapdAlive, modelSwapMachine.state == .idle, effectiveExecutionConfig.recipe.supportsModelHotSwap {
            let target = attachSwapTarget ?? ComputeModelSwapTarget.fromConfig(effectiveExecutionConfig)
            applyModelSwapEffects(modelSwapMachine.transition(.startReconcileAfterRestart(
                runID: runID, target: target, previousConfig: effectiveExecutionConfig, pipelineIsRunning: pipelineMachine.isRunning
            )))
            return
        }
        tasks.set(.reattachReconcile, task: Task { [weak self] in
            guard let self else { return }
            guard let snapshot = try? await self.backend.reconcileRemoteWorkload(accountID: accountID, endpoint: endpoint, sessionName: sessionName) else { return }
            guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint else { return }
            self.applyWorkloadSnapshotTelemetry(snapshot)
            if let serving = snapshot.serving {
                self.applyRemoteServingInfoToActiveConfig(serving)
            }
            if Self.remoteSwapInFlightPhases.contains(snapshot.phase.lowercased()), self.modelSwapMachine.state == .idle,
               self.effectiveExecutionConfig.recipe.supportsModelHotSwap {
                let target = self.buildRemoteSwapTarget(from: snapshot, fallbackBase: self.effectiveExecutionConfig)
                self.applyModelSwapEffects(self.modelSwapMachine.transition(.startReconcileAfterRestart(
                    runID: runID, target: target, previousConfig: self.effectiveExecutionConfig, pipelineIsRunning: self.pipelineMachine.isRunning
                )))
            } else {
                self.reconcileCodingAgentsForActiveEndpointIfReady(runID: runID)
            }
        })
    }

    private nonisolated static func errorIndicatesAutomaticRollback(_ error: any Error) -> Bool {
        if case .backendFailure(let code) = error as? ComputeBackendError {
            return code.lowercased().contains("rolled_back=true")
        }
        return error.localizedDescription.lowercased().contains("rolled_back=true")
    }

    private nonisolated static func isTransientSwapTransportError(_ error: any Error) -> Bool {
        if let ce = error as? ComputeBackendError {
            switch ce {
            case .proxyOffline, .sshTunnelFailed, .tunnelStartupTimedOut, .gatewayTimeout502_504:
                return true
            case .backendFailure(let code):
                let lower = code.lowercased()
                if lower.contains("rolled_back=true") || lower.contains("oom") || lower.contains("exited_early") || lower.contains("disk_insufficient") || lower.contains("hf_auth") {
                    return false
                }
                return ["connection", "broken_pipe", "eof", "network", "transport", "poll_timeout"].contains(where: lower.contains)
            default:
                return false
            }
        }
        return false
    }

    private nonisolated static func modelSwapStage(for stage: ComputeWorkloadStage) -> ColabModelSwapMachine.Stage {
        switch stage { case .installingWatchdog, .pullingModel: .downloading; case .startingServer: .restartingServer; case .healthChecking: .healthChecking }
    }

    private static func classifyModelSwapFailureReason(error: any Error, stage: ColabModelSwapMachine.Stage, oldServerStopped: Bool) -> ColabModelSwapMachine.FailureReason {
        if case .sessionLost404 = error as? ComputeBackendError { return .sessionLost404 }
        let lower: String = if case .backendFailure(let code) = error as? ComputeBackendError { code.lowercased() } else if let ce = error as? ComputeBackendError { String(describing: ce).lowercased() } else { error.localizedDescription.lowercased() }
        if ["hf_auth_401", "hf_auth_403", "hf_token", "gated", "401", "403", "unauthorized", "forbidden"].contains(where: lower.contains) { return .missingHFToken }
        if ["warmup_timeout", "workload_healthcheck_timeout", "health_timeout", "healthcheck", "health_check"].contains(where: lower.contains) || (stage == .healthChecking && lower.contains("timeout")) { return .healthCheckTimeout }
        if ["server_start_oom", "workload_exited_early", "stuck_old_server", "oom", "out of memory", "cuda", "server_start", "workload_warmup_failed"].contains(where: lower.contains) { return .serverStartOrOOMFailed }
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
        case .reconciling(_, let id, let t, _, let trigger): "reconciling(id=\(id), target=\(t.displayName), trigger=\(trigger.rawValue))"
        case .succeeded(_, let id, let t): "succeeded(id=\(id), target=\(t.displayName))"
        case .failed(_, let id, let t, let r, let old, let rolledBack, _): "failed(id=\(id), target=\(t.displayName), reason=\(r.rawValue), oldStillServing=\(old), rolledBack=\(rolledBack))"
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
                sniperRequestedActivityMode = mode
                reconcileSystemActivityAssertion()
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
        case .mountingDrive, .bootstrapping, .workloadFailed, .exposing, .channelUnavailable, .ready, .recoveringTunnel, .reattaching:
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
        case .parkedForShuttle, .handedOff:
            if _sniperMachine.state.isActive { cancelSniper() }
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
            if !configToValidate.isExtraLlamaArgsValid {
                self.applyPipelineEffects(self.pipelineMachine.transition(.preflightFailed(runID: runID)))
                return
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
        let deviceTag = Self.shortDeviceTag(from: localDeviceIdentity.deviceID)
        let sessionName = "himalaya-\(execConfig.recipe.rawValue)-\(deviceTag)-\(runID)"
        pendingAllocationSessionName = sessionName
        pendingAllocationNotebookHash = nil
        // Snapshot known live session endpoints and baseline scan flag BEFORE allocateSession.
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
                guard !self.isTerminating else {
                    // Phase 0: App is terminating while allocation landed — persist lease for restart recovery, NEVER unassign!
                    let lease = ActiveRunLease(
                        accountID: accountID, endpoint: result.endpoint, sessionName: result.sessionName,
                        accelerator: result.accelerator, localPort: execConfig.localPort, recipe: execConfig.recipe,
                        enableCloudflare: execConfig.enableCloudflareTunnel, acquiredAt: self.clockProvider()
                    )
                    self.persistActiveRunLease(lease)
                    return
                }
                if self.pipelineMachine.activeRunID != runID {
                    self.applyPipelineEffects(self.pipelineMachine.transition(.allocationSucceeded(runID: runID, endpoint: result.endpoint, requiresDriveMount: false, deferDriveMountAfterBootstrap: false)))
                    return
                }
                if execConfig.effectiveRequire80GB && result.measuredVRAMGB > 0 && result.measuredVRAMGB < 70.0 {
                    if attempt >= ColabPipelineMachine.maxAllocationAttempts {
                        self.activeRunAccountID = accountID
                        self.activeSessionName = result.sessionName
                        self.pendingReleaseToken = UserReleaseToken(source: .explicitGuardShutdown, endpoint: result.endpoint)
                    }
                    self.applyPipelineEffects(self.pipelineMachine.transition(.allocationInsufficientVRAM(runID: runID, rejectedEndpoint: result.endpoint)))
                    return
                }
                let acquiredAt = self.clockProvider()
                self.activeRunAccountID = accountID
                self.activeSessionName = result.sessionName
                self.activeMeasuredVRAMGB = result.measuredVRAMGB
                self.activeAllocationAccelerator = result.accelerator
                self.activeRuntimeRegion = result.runtimeRegion
                self.lastAllocationError = nil
                self.billingStartedAt = acquiredAt
                let effectiveMaxRun = self.effectiveActiveMaxRunMinutes
                self.watchdogDeadlineAt = effectiveMaxRun > 0 ? acquiredAt.addingTimeInterval(TimeInterval(effectiveMaxRun * 60)) : nil
                // Phase 0: Persist ActiveRunLease atomically the instant endpoint is obtained (LeaseBeforeBootstrap).
                self.persistActiveRunLease(ActiveRunLease(
                    accountID: accountID, endpoint: result.endpoint, sessionName: result.sessionName,
                    accelerator: result.accelerator, localPort: execConfig.localPort, recipe: execConfig.recipe,
                    enableCloudflare: execConfig.enableCloudflareTunnel, acquiredAt: acquiredAt
                ))
                self.logCompute(.info, "Allocated GPU \(result.accelerator.cliFlagValue) (\(Int(result.measuredVRAMGB)) GB) attempt=\(attempt)")
                self.applyPipelineEffects(self.pipelineMachine.transition(.allocationSucceeded(
                    runID: runID, endpoint: result.endpoint, requiresDriveMount: execConfig.mountDrive,
                    deferDriveMountAfterBootstrap: execConfig.recipe != .comfyui
                )))
            } catch {
                if self.pendingAllocationSessionName == sessionName { self.pendingAllocationSessionName = nil; self.pendingAllocationAccelerator = nil }
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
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
        guard !isTerminating else { return }
        guard let accountID = effectiveRunAccountID else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)))
            return
        }
        let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: rejectedEndpoint)
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self, !self.isTerminating else { return }
            _ = try? await self.backend.stopAndVerifySession(accountID: accountID, endpoint: rejectedEndpoint, sessionName: nil, saveToDrive: false, releaseToken: token)
            guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
            self.executeAllocateSession(runID: runID, attempt: nextAttempt)
        })
    }

    private func executeBootstrapWorkload(runID: UInt64, endpoint: String) {
        guard !isTerminating else { return }
        guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName else {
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
                        guard let self, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                        self.telemetry.workloadProgress = progress
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 { self.activeMeasuredVRAMGB = measured }
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                // Stamp initial Mode A owner lease on the newly booted VM and harvest warmup tok/s, actual context window & mmproj truth.
                let localDev = self.localDeviceIdentity
                if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .claimActive,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                ) {
                    guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                    if let owner = truth.owner, owner.isOwned(by: localDev.deviceID) {
                        self.localOwnedLeaseEpoch = owner.leaseEpoch
                        self.persistShuttleLeaseDisposition(
                            accountID: accountID,
                            endpoint: endpoint,
                            sessionName: sessionName,
                            shuttleState: .active,
                            lastKnownLeaseEpoch: owner.leaseEpoch,
                            handedOffToDeviceName: nil
                        )
                    }
                    if let wl = truth.workload {
                        self.applyWorkloadSnapshotTelemetry(wl)
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                self.applyPipelineEffects(self.pipelineMachine.transition(.bootstrapSucceeded(runID: runID)))
            } catch {
                // Phase 0 Red Line (RG-P0-3): NEVER emit `.bootstrapFailed` when cancelled or terminating!
                if Task.isCancelled || self.isTerminating || (error is CancellationError) || ((error as? ComputeBackendError) == .cancelled) {
                    return
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404 {
                    self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "bootstrap") { [weak self] in
                        guard let self, self.pipelineMachine.activeRunID == runID else { return }
                        self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(computeErr))"
                        self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                    } onStillPresentOrInconclusive: { [weak self] _ in
                        guard let self, self.pipelineMachine.activeRunID == runID else { return }
                        self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                        self.recordTimelineMilestone(stage: "bootstrap_failed", detail: self.lastErrorDetails)
                        self.applyPipelineEffects(self.pipelineMachine.transition(.bootstrapFailed(runID: runID)))
                    }
                    return
                }
                self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                self.recordTimelineMilestone(stage: "bootstrap_failed", detail: self.lastErrorDetails)
                self.applyPipelineEffects(self.pipelineMachine.transition(.bootstrapFailed(runID: runID)))
            }
        })
    }

    private nonisolated static func shortDeviceTag(from deviceID: String) -> String {
        let trimmed = deviceID.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed.hasPrefix("dev-") ? String(trimmed.dropFirst(4)) : trimmed
        let clean = stripped.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.lowercased()
        if clean.isEmpty { return "local" }
        return String(clean.suffix(6))
    }

    /// Applies the 5-in-1 remote shuttle truth snapshot to ViewModel and `activeExecutionConfig` BEFORE opening SSH.
    /// Carbon P0-1 & P1-1: Never applies local `guardsConfig.maxRunMinutes`; remote `truth.watchdog` is the sole watchdog truth.
    private func applyRemoteShuttleTruth(
        _ truth: RemoteShuttleTruthSnapshot,
        endpoint: String,
        origin: ColabReattachOrigin
    ) -> Bool {
        let localDev = localDeviceIdentity
        if let owner = truth.owner, owner.isOwned(by: localDev.deviceID) {
            localOwnedLeaseEpoch = owner.leaseEpoch
            isActiveRunHimalayaManagedShuttle = true
        }
        if let session = activeTakeoverOriginSession ?? managedSessionCacheByEndpoint[endpoint] ?? externalSessionsByEndpoint[endpoint] {
            if let region = session.runtimeRegion { activeRuntimeRegion = region }
            if session.origin == .managedByHimalaya || (session.sessionName?.hasPrefix("himalaya-") == true) {
                isActiveRunHimalayaManagedShuttle = true
            }
        }
        if origin == .appRestartRecovery {
            isActiveRunHimalayaManagedShuttle = true
        }

        let now = clockProvider()
        let serverNow = truth.owner?.serverNowEpoch ?? now.timeIntervalSince1970

        let isSwapInFlight = (truth.swapd?.isAlive == true)
            || (truth.workload.map { Self.remoteSwapInFlightPhases.contains($0.phase.lowercased()) } ?? false)
        if let wl = truth.workload {
            isActiveRunHimalayaManagedShuttle = true
            applyWorkloadSnapshotTelemetry(wl)
            if let serving = wl.serving {
                applyRemoteServingInfoToActiveConfig(serving)
            }
            if isSwapInFlight {
                // Carbon P1-2: While a remote hot-swap is in flight, keep `activeExecutionConfig` aligned to `wl.serving` (old M1)
                // and derive the exact incoming hot-swap target (new M2) from `wl.candidate` + top-level fields.
                pendingAttachRemoteSwapTarget = buildRemoteSwapTarget(from: wl, fallbackBase: effectiveExecutionConfig)
                pendingAttachRemoteSwapdAlive = true
            } else {
                var cfg = effectiveExecutionConfig
                if let builtIn = Self.matchBuiltInModel(
                    recipe: cfg.recipe,
                    alias: wl.serving?.alias,
                    repo: wl.serving?.repo,
                    modelID: wl.modelID
                ) {
                    cfg.modelID = builtIn.id
                    cfg.customModelRepoID = nil
                } else if let modelID = wl.modelID, !modelID.isEmpty {
                    if let builtIn = ComputeModelCatalog.model(id: modelID), wl.serving?.repo == nil {
                        cfg.modelID = builtIn.id
                        cfg.customModelRepoID = nil
                    } else if modelID.contains("/") {
                        cfg.customModelRepoID = modelID
                        ensureCustomModelMetadataLoaded(repoID: modelID, recipe: cfg.recipe)
                    }
                }
                if wl.serving?.quant == nil, let q = Self.parseQuantizationPreset(wl.quantPref) {
                    cfg.quantization = q
                }
                activeExecutionConfig = cfg
            }
        } else if truth.swapd?.isAlive == true {
            pendingAttachRemoteSwapdAlive = true
        }

        // Carbon P0-1: Remote watchdog truth is authoritative; NEVER impose local guardsConfig.maxRunMinutes!
        activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
        if let wd = truth.watchdog {
            if wd.unlimited {
                watchdogDeadlineAt = nil
                activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
            } else if let remoteDeadline = wd.deadlineEpoch {
                let remaining = remoteDeadline - serverNow
                watchdogDeadlineAt = now.addingTimeInterval(remaining)
                activeRunMaxRunMinutesOverride = nil
            } else {
                watchdogDeadlineAt = nil
                activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
            }
        } else {
            watchdogDeadlineAt = nil
            activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
        }

        if let drive = truth.drive, drive.isVerifiedMounted {
            var cfg = effectiveExecutionConfig
            cfg.mountDrive = true
            activeExecutionConfig = cfg
            if _driveConsentMachine.state != .mounted {
                _driveConsentMachine = ColabDriveConsentMachine(state: .mounted, nextGeneration: _driveConsentMachine.nextGeneration)
                driveConsentPhaseRevision &+= 1
            }
        }

        if let auth = truth.auth {
            activeRemoteAuth = auth
        }

        if let billingEpoch = truth.billingStartedAtEpoch ?? truth.workload?.billingStartedAtEpoch ?? truth.vmBootAtEpoch ?? truth.workload?.vmBootAtEpoch {
            let ageSeconds = max(0, serverNow - billingEpoch)
            let remoteStartedAt = now.addingTimeInterval(-ageSeconds)
            billingStartedAt = remoteStartedAt
            runStartedAt = remoteStartedAt
        }

        var hasLiveRemoteCloudflare = false
        if let cf = truth.cloudflare, cf.active, let urlStr = cf.publicURL, let url = URL(string: urlStr) {
            let expiresAt: Date? = cf.expiresAtEpoch.map { now.addingTimeInterval($0 - serverNow) }
            activePublicExposure = ComputePublicExposureHandle(
                publicURL: url,
                expiresAt: expiresAt,
                hasQuickAccessKey: !cf.isNamed
            )
            var cfg = effectiveExecutionConfig
            cfg.enableCloudflareTunnel = true
            activeExecutionConfig = cfg
            hasLiveRemoteCloudflare = true
        }
        return hasLiveRemoteCloudflare
    }

    private func executeReattachTunnel(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        guard !isTerminating else { return }
        guard let accountID = effectiveRunAccountID else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
            return
        }
        activeRunAccountID = accountID
        activeTakeoverOriginSession = externalSessionsByEndpoint[endpoint]
        isActiveRunExternalTakeover = (origin == .externalTakeover)
        lastPublishedCodingAgentDescriptor = nil
        inFlightCodingAgentDescriptor = nil
        let forceClaim = pendingReattachForceClaim || (origin == .externalTakeover)
        let persistedLease = (activeRunLease?.endpoint == endpoint) ? activeRunLease : nil
        pendingReattachForceClaim = false
        pendingAttachRemoteSwapdAlive = false
        pendingAttachRemoteSwapTarget = nil
        if origin == .appRestartRecovery {
            isActiveRunHimalayaManagedShuttle = true
        } else {
            let extOrigin = activeTakeoverOriginSession?.origin
            let extName = activeTakeoverOriginSession?.sessionName
            isActiveRunHimalayaManagedShuttle = (extOrigin == .managedByHimalaya) || (extName?.hasPrefix("himalaya-") == true)
        }
        // CE #7: Preserve accelerator & runtimeRegion already resolved from live ColabServerSession / ActiveRunLease.
        let resolvedAccelerator: ColabAccelerator = if origin == .appRestartRecovery {
            activeAllocationAccelerator ?? activeRunLease?.accelerator ?? managedSessionCacheByEndpoint[endpoint]?.accelerator ?? draftConfig.accelerator
        } else {
            activeTakeoverOriginSession?.accelerator ?? draftConfig.accelerator
        }
        activeAllocationAccelerator = resolvedAccelerator
        if let resolvedRegion = activeTakeoverOriginSession?.runtimeRegion ?? managedSessionCacheByEndpoint[endpoint]?.runtimeRegion ?? externalSessionsByEndpoint[endpoint]?.runtimeRegion {
            activeRuntimeRegion = resolvedRegion
        }
        var reattachedExec = activeExecutionConfig ?? draftConfig
        reattachedExec.accelerator = resolvedAccelerator
        if !resolvedAccelerator.supports80GBStrictFilter { reattachedExec.require80GB = false }
        activeExecutionConfig = reattachedExec
        // Carbon P0-1: NEVER apply local guardsConfig.maxRunMinutes to a reattached/taken-over remote VM!
        activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
        activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
        watchdogDeadlineAt = nil
        localPortInUseRetryCount = 0
        let localDev = localDeviceIdentity
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self else { return }
            do {
                let adoptedName: String
                if origin == .externalTakeover {
                    adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                } else {
                    // CE #4 + Phase 0/1: Unlock endpoint and use real persisted/managed session name (NEVER fabricate "reattach-\(endpoint)").
                    await self.backend.unlockEndpointForReattach(endpoint)
                    let knownName = self.activeSessionName
                        ?? self.activeRunLease?.sessionName
                        ?? self.managedSessionCacheByEndpoint[endpoint]?.sessionName
                    if let knownName, !knownName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        adoptedName = knownName
                    } else {
                        adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                self.activeSessionName = adoptedName

                // Step 1 (P1-1 + Carbon P0-1): Atomic remote shuttle inspect/claim & 5-in-1 truth read BEFORE opening SSH.
                // On passive app-restart recovery (forceClaim == false):
                //   a. Any remote owner != localDeviceID (whether .active, .parkedKeepalive, or .detachedOffline) -> yield .handedOff (0 claimActive, 0 SSH).
                //   b. Remote owner == localDeviceID && state != .active -> restore .parkedForShuttle (0 claimActive, 0 SSH).
                //   c. Transient inspectOnly error -> NEVER fall through to blind claimActive; restore persisted shuttle state or fail closed.
                //   d. Unowned VM (owner == nil) -> CAS claimActive(expectedEpoch: 0) to prevent concurrent hijack.
                var remoteTruth: RemoteShuttleTruthSnapshot?
                var passiveClaimExpectedEpoch: Int? = nil
                if !forceClaim {
                    do {
                        let inspected = try await self.backend.claimOrInspectRemoteShuttle(
                            accountID: accountID,
                            sessionName: adoptedName,
                            mode: .inspectOnly,
                            device: localDev,
                            expectedEpoch: nil,
                            handoffGraceSeconds: nil
                        )
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                        if let owner = inspected.owner {
                            if !owner.isOwned(by: localDev.deviceID) {
                                self.logCompute(.info, "Cold-start recovery detected VM \(endpoint) owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (state=\(owner.state.rawValue)); yielding to .handedOff without claimActive/SSH")
                                _ = self.applyRemoteShuttleTruth(inspected, endpoint: endpoint, origin: origin)
                                await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                                return
                            }
                            if owner.state != .active {
                                let keepaliveActive = (owner.state == .parkedKeepalive)
                                self.logCompute(.info, "Cold-start recovery faithfully restoring local parked state (\(owner.state.rawValue), epoch=\(owner.leaseEpoch)) for \(endpoint) with 0 claimActive and 0 SSH")
                                _ = self.applyRemoteShuttleTruth(inspected, endpoint: endpoint, origin: origin)
                                self.localOwnedLeaseEpoch = owner.leaseEpoch
                                self.persistShuttleLeaseDisposition(
                                    accountID: accountID,
                                    endpoint: endpoint,
                                    sessionName: adoptedName,
                                    shuttleState: owner.state,
                                    lastKnownLeaseEpoch: owner.leaseEpoch,
                                    handedOffToDeviceName: nil
                                )
                                self.applyPipelineEffects(
                                    self.pipelineMachine.transition(.parkForShuttle(keepaliveActive: keepaliveActive, leaseEpoch: owner.leaseEpoch)),
                                    deferShuttleRetainToCaller: true
                                )
                                await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: adoptedName, endpoint: endpoint)
                                await self.backend.closeLocalTunnel(endpoint: endpoint)
                                guard !Task.isCancelled, !self.isTerminating else { return }
                                if case .parkedForShuttle(let parkedEP, true, let parkedEpoch) = self.pipelineMachine.state, parkedEP == endpoint {
                                    self.startShuttleKeepaliveHeartbeatLoop(endpoint: parkedEP, expectedEpoch: parkedEpoch)
                                } else {
                                    self.stopSessionMaintenanceLoops()
                                    self.kernelHeartbeatPhase = .idle
                                }
                                self.reconcileSystemActivityAssertion()
                                return
                            }
                            passiveClaimExpectedEpoch = owner.leaseEpoch
                        } else {
                            passiveClaimExpectedEpoch = 0
                        }
                    } catch let err as ComputeBackendError where err == .sessionLost404 || err == .proxyGuardBlockedAssign {
                        throw err
                    } catch {
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                        if let handedOffTo = persistedLease?.handedOffToDeviceName, !handedOffTo.isEmpty {
                            self.logCompute(.warning, "Cold-start inspect failed transiently (\(error)); restoring persisted .handedOff(\(handedOffTo)) with 0 claimActive and 0 SSH")
                            let persistedOwner = RemoteOwnerLease(
                                ownerDeviceID: "remote-persisted",
                                ownerDeviceName: handedOffTo,
                                leaseEpoch: persistedLease?.lastKnownLeaseEpoch ?? 1,
                                state: .active,
                                updatedAtEpoch: 0,
                                serverNowEpoch: 0
                            )
                            await self.handleFencedOutByRemoteOwner(owner: persistedOwner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                            return
                        }
                        if let persistedState = persistedLease?.shuttleState, persistedState != .active {
                            let keepaliveActive = (persistedState == .parkedKeepalive)
                            let restoredEpoch = persistedLease?.lastKnownLeaseEpoch ?? 1
                            self.logCompute(.warning, "Cold-start inspect failed transiently (\(error)); restoring persisted .parkedForShuttle(\(persistedState.rawValue)) with 0 claimActive and 0 SSH")
                            self.localOwnedLeaseEpoch = restoredEpoch
                            self.applyPipelineEffects(
                                self.pipelineMachine.transition(.parkForShuttle(keepaliveActive: keepaliveActive, leaseEpoch: restoredEpoch)),
                                deferShuttleRetainToCaller: true
                            )
                            await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: adoptedName, endpoint: endpoint)
                            await self.backend.closeLocalTunnel(endpoint: endpoint)
                            guard !Task.isCancelled, !self.isTerminating else { return }
                            if case .parkedForShuttle(let parkedEP, true, let parkedEpoch) = self.pipelineMachine.state, parkedEP == endpoint {
                                self.startShuttleKeepaliveHeartbeatLoop(endpoint: parkedEP, expectedEpoch: parkedEpoch)
                            } else {
                                self.stopSessionMaintenanceLoops()
                                self.kernelHeartbeatPhase = .idle
                            }
                            self.reconcileSystemActivityAssertion()
                            return
                        }
                        self.logCompute(.warning, "Cold-start shuttle inspect failed transiently (fail-closed: refusing blind claimActive): \(error)")
                        throw error
                    }
                }

                do {
                    let claimed = try await self.backend.claimOrInspectRemoteShuttle(
                        accountID: accountID,
                        sessionName: adoptedName,
                        mode: .claimActive,
                        device: localDev,
                        expectedEpoch: forceClaim ? nil : passiveClaimExpectedEpoch,
                        handoffGraceSeconds: nil
                    )
                    guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                    if claimed.fencedOut, let owner = claimed.owner, !owner.isOwned(by: localDev.deviceID) {
                        await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                        return
                    }
                    if claimed.fencedOut {
                        throw ComputeBackendError.backendFailure(code: "shuttle_claim_fenced_out")
                    }
                    remoteTruth = claimed
                } catch let err as ComputeBackendError where err == .sessionLost404 || err == .proxyGuardBlockedAssign {
                    throw err
                } catch {
                    if !forceClaim {
                        self.logCompute(.warning, "Cold-start shuttle claimActive failed (fail-closed): \(error)")
                        throw error
                    }
                    self.logCompute(.warning, "Remote shuttle claimActive failed transiently (continuing with tunnel open): \(error)")
                }

                // Step 2 (P1-1): Backfill ViewModel & activeExecutionConfig (including real remote serving.port & watchdog truth).
                let hasLiveRemoteCF: Bool
                if let remoteTruth {
                    hasLiveRemoteCF = self.applyRemoteShuttleTruth(remoteTruth, endpoint: endpoint, origin: origin)
                } else {
                    hasLiveRemoteCF = false
                }

                let resolvedExecAfterTruth = self.effectiveExecutionConfig
                let leaseAcquiredAt = self.billingStartedAt
                    ?? (self.activeRunLease?.endpoint == endpoint ? (self.activeRunLease?.acquiredAt ?? self.clockProvider()) : self.clockProvider())
                self.persistActiveRunLease(ActiveRunLease(
                    accountID: accountID, endpoint: endpoint, sessionName: adoptedName,
                    accelerator: resolvedAccelerator, localPort: resolvedExecAfterTruth.localPort,
                    recipe: resolvedExecAfterTruth.recipe, enableCloudflare: resolvedExecAfterTruth.enableCloudflareTunnel,
                    acquiredAt: leaseAcquiredAt,
                    shuttleState: .active,
                    lastKnownLeaseEpoch: self.localOwnedLeaseEpoch,
                    handedOffToDeviceName: nil
                ))

                // Step 3 (P1-1): Open local SSH tunnel on the remote real serving.port, preserving active Cloudflare continuity.
                let restoredPublicExposure = hasLiveRemoteCF ? self.activePublicExposure : nil
                let resetEffects = self.tunnelMachine.transition(.resetForNewSession).filter { effect in
                    if hasLiveRemoteCF, case .closeCloudflareTunnel = effect { return false }
                    return true
                }
                self.applyTunnelEffects(resetEffects, pipelineRunID: runID)
                if let restoredPublicExposure {
                    self.activePublicExposure = restoredPublicExposure
                }
                if hasLiveRemoteCF {
                    let openEffects = self.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: true))
                    let filteredOpenEffects = openEffects.filter { effect in
                        if case .startCloudflareTunnel = effect { return false }
                        return true
                    }
                    self.applyTunnelEffects(filteredOpenEffects, pipelineRunID: runID)
                    let cfGen = self.tunnelMachine.activeCloudflareGeneration
                    if cfGen != 0 {
                        self.applyTunnelEffects(self.tunnelMachine.transition(.cloudflareReady(generation: cfGen)), pipelineRunID: runID)
                        _ = self.reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
                    }
                } else {
                    self.applyTunnelEffects(self.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false)), pipelineRunID: runID)
                }
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "reattach") { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.lastErrorDetails = self.localizedBackendError(err)
                    self.applyPipelineEffects(self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: true)))
                } onStillPresentOrInconclusive: { [weak self] _ in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.lastErrorDetails = self.localizedBackendError(err)
                    self.applyPipelineEffects(self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
                }
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                self.applyPipelineEffects(self.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: self.liveBilledCostCU)))
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
            }
        })
    }

    private func executeReconnectTunnel(runID: UInt64, endpoint: String, attempt: Int, manual: Bool) {
        _ = attempt
        guard !isTerminating else { return }
        guard effectiveRunAccountID != nil else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)))
            return
        }
        openOrTransitionTunnel(endpoint: endpoint, runID: runID, enableSSH: true, enableCF: false) {
            if manual {
                return tunnelMachine.transition(.forceReconnectNow)
            }
            if tunnelMachine.isSSHConnected {
                return tunnelMachine.transition(.connectionDropped(generation: tunnelMachine.activeGeneration))
            }
            if tunnelMachine.state.sshPhase == .failed {
                return tunnelMachine.transition(.backgroundReconnectTick)
            }
            return tunnelMachine.transition(.forceReconnectNow)
        }
    }

    /// Carbon P0-4 & CE #3: Fail-closed in-flight allocation cancel — NEVER swallow `listServerSessions` errors as `[]`,
    /// and ONLY stop orphans strictly matching this Mac's `pendingAllocationSessionName` prefix or `pendingAllocationNotebookHash`.
    /// NEVER match broadly by `accelerator == expectedAccelerator` (prevents killing another Mac's concurrent allocation!).
    private func executeAbortAllocationAndReconcile(runID: UInt64) {
        guard !isTerminating else { return }
        func failCancel(_ detail: String, event: ColabPipelineMachine.Event) {
            clearActiveAllocationTelemetry(); lastErrorDetails = detail; applyPipelineEffects(pipelineMachine.transition(event))
        }
        guard let accountID = effectiveRunAccountID else {
            failCancel(localizedBackendError(ComputeBackendError.activeAccountNotAdopted), event: .cancelUnverified(runID: runID)); return
        }
        let pendingName = pendingAllocationSessionName, pendingHash = pendingAllocationNotebookHash, knownBefore = preAllocationKnownEndpoints
        let hadBaselineScan = preAllocationHadBaselineSessionScan
        pendingAllocationSessionName = nil; pendingAllocationNotebookHash = nil; pendingAllocationAccelerator = nil; preAllocationHadBaselineSessionScan = false
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self, !self.isTerminating else { return }
            let liveSessions: [ColabServerSession]
            do { liveSessions = try await self.backend.listServerSessions(accountID: accountID) } catch {
                guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                failCancel(self.localizedBackendError(error), event: .cancelUnverified(runID: runID)); return
            }
            guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
            let isOwnedAllocationMatch: (ColabServerSession) -> Bool = { s in
                if let pendingName, !pendingName.isEmpty {
                    if s.sessionName == pendingName || (s.sessionName?.hasPrefix("\(pendingName)-") == true) {
                        return true
                    }
                }
                if let pendingHash, !pendingHash.isEmpty {
                    if s.sessionName == pendingHash || s.endpoint == pendingHash || (s.sessionName?.contains(pendingHash) == true) {
                        return true
                    }
                }
                return false
            }
            let orphans = liveSessions.filter(isOwnedAllocationMatch)
            let nonOwnedSessions = liveSessions.filter { !isOwnedAllocationMatch($0) }
            let unexplainedWithoutBaseline: [ColabServerSession] = hadBaselineScan
                ? []
                : nonOwnedSessions.filter { !knownBefore.contains($0.endpoint) }
            for orphan in orphans {
                guard !self.isTerminating else { return }
                do {
                    let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: orphan.endpoint)
                    let res = try await self.backend.stopAndVerifySession(accountID: accountID, endpoint: orphan.endpoint, sessionName: orphan.sessionName, saveToDrive: false, releaseToken: token)
                    guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                    if !res.verifiedStopped {
                        failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                    }
                } catch {
                    guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                    failCancel(self.localizedBackendError(error), event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                }
            }
            if !unexplainedWithoutBaseline.isEmpty {
                self.hasCompletedInitialSessionScan = true
                for s in nonOwnedSessions { self.externalSessionsByEndpoint[s.endpoint] = s }
                self.applyOrphanEffects(self.orphanBannerMachine.transition(.sessionsRefreshed(endpoints: nonOwnedSessions.map(\.endpoint))))
                failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelUnverified(runID: runID))
                return
            }
            await self.refreshUsageAndSessions(for: accountID)
            guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
            self.clearActiveAllocationTelemetry(); self.footerNotice = .cancelledNoCharge
            self.applyPipelineEffects(self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)))
        })
    }

    private func executeDetachReattach(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        let accountID = effectiveRunAccountID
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
            guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
            self.applyPipelineEffects(self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)))
        })
    }

    private func executeStopAndVerify(runID: UInt64, endpoint: String, saveToDrive: Bool, reason: ColabWindDownReason) {
        guard !isTerminating else { return }
        let isCanceling: Bool = if case .canceling = pipelineMachine.state { true } else { false }
        let unverifiedEvent: ColabPipelineMachine.Event = isCanceling ? .cancelUnverified(runID: runID) : .windDownUnverified(runID: runID)
        guard let accountID = effectiveRunAccountID else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(unverifiedEvent))
            return
        }
        guard let releaseToken = pendingReleaseToken else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.backendFailure(code: "missing_user_release_token"))
            applyPipelineEffects(pipelineMachine.transition(unverifiedEvent))
            return
        }
        pendingReleaseToken = nil
        guard releaseToken.authorizes(endpoint: endpoint) else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch"))
            applyPipelineEffects(pipelineMachine.transition(unverifiedEvent))
            return
        }
        let sessionName = activeSessionName, duration = liveElapsedSeconds, cost = liveBilledCostCU
        tasks.set(.pipeline, task: Task { [weak self] in
            guard let self, !self.isTerminating else { return }
            let cleanedAgentCount = self.agentPreferences.autoCleanupOnStop ? await self.performAutomaticCodingAgentCleanup() : 0
            if !isCanceling {
                await self.performFinalBestEffortArtifactSyncBeforeStop(accountID: accountID, endpoint: endpoint, sessionName: sessionName)
            }
            guard !self.isTerminating else { return }
            do {
                let result = try await self.backend.stopAndVerifySession(
                    accountID: accountID, endpoint: endpoint, sessionName: sessionName,
                    saveToDrive: saveToDrive, releaseToken: releaseToken
                )
                guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                if !self.agentPreferences.autoCleanupOnStop {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
                guard result.verifiedStopped else {
                    self.lastErrorDetails = self.l10nProvider().computeStopUnverifiedSummary
                    self.applyPipelineEffects(self.pipelineMachine.transition(unverifiedEvent))
                    return
                }
                if self.activeRunLease?.endpoint == endpoint {
                    self.clearActiveRunLease()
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
                guard !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                if !self.agentPreferences.autoCleanupOnStop { await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false) }
                self.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(self.pipelineMachine.transition(unverifiedEvent))
            }
        })
    }

    // MARK: - Authoritative 404 Double Verification (Phase 1: NoFalseSessionLost)

    private func verifySessionLost404Authoritatively(
        runID: UInt64,
        endpoint: String,
        source: String,
        onConfirmedGone: @escaping @MainActor () -> Void,
        onStillPresentOrInconclusive: @escaping @MainActor (ComputeEndpointPresenceResult) -> Void
    ) {
        guard !isTerminating, let accountID = effectiveRunAccountID else {
            onStillPresentOrInconclusive(.inconclusive(reason: "no_account_or_terminating"))
            return
        }
        Task { [weak self] in
            guard let self else { return }
            let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
            guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID,
                  self.pipelineMachine.activeEndpoint == endpoint else { return }
            switch presence {
            case .confirmedGone:
                self.logCompute(.warning, "Authoritative double-check confirmed endpoint \(endpoint) gone (source=\(source))")
                onConfirmedGone()
            case .present, .inconclusive:
                self.logCompute(.info, "Suppressed unconfirmed 404 from \(source) for \(endpoint): \(presence); preserving GPU & retrying")
                self.recordTimelineMilestone(stage: "suppressed_false_404", detail: "source=\(source) presence=\(presence)")
                onStillPresentOrInconclusive(presence)
            }
        }
    }

    // MARK: - Tunnel Effect Execution (Unified SSH/CF Error Handler + Phase 1 Self-Healing)

    private func handleTunnelChannelError(_ error: any Error, channel: ColabTunnelChannel, runID: UInt64, generation: UInt64, attempt: Int) {
        let genMatches = (channel == .ssh) ? (tunnelMachine.activeGeneration == generation) : (tunnelMachine.activeCloudflareGeneration == generation)
        guard !Task.isCancelled, !isTerminating, pipelineMachine.activeRunID == runID, genMatches else { return }
        let msg = localizedBackendError(error)
        let prefix = (channel == .ssh) ? "ssh" : "cloudflare"
        if channel == .ssh { lastSSHErrorDetails = msg } else { lastCloudflareErrorDetails = msg }
        if channel == .ssh, (error as? ComputeBackendError) != .sshConcurrencyLimit429 {
            consecutiveSSH429Count = 0
            needsRemoteSSHReapBeforeNextOpen = false
        }

        if let err = error as? ComputeBackendError {
            switch err {
            case .sessionLost404:
                guard let endpoint = pipelineMachine.activeEndpoint else { return }
                verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "\(prefix)_tunnel") { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    let stillMatches = (channel == .ssh) ? (self.tunnelMachine.activeGeneration == generation) : (self.tunnelMachine.activeCloudflareGeneration == generation)
                    guard stillMatches else { return }
                    self.lastErrorDetails = msg
                    self.recordTimelineMilestone(stage: "\(prefix)_error_404_confirmed", detail: msg)
                    self.applyTunnelEffects(self.tunnelMachine.transition(.remoteNotFound404(generation: generation, channel: channel)), pipelineRunID: runID)
                } onStillPresentOrInconclusive: { [weak self] _ in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    let stillMatches = (channel == .ssh) ? (self.tunnelMachine.activeGeneration == generation) : (self.tunnelMachine.activeCloudflareGeneration == generation)
                    guard stillMatches else { return }
                    let otherUsable = (channel == .ssh) ? self.tunnelMachine.isCloudflareActive : self.tunnelMachine.isSSHConnected
                    if !otherUsable { self.lastErrorDetails = msg }
                    if channel == .ssh {
                        self.applyTunnelEffects(self.tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), pipelineRunID: runID)
                    } else {
                        self.applyTunnelEffects(self.tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID)
                    }
                }
                return
            case .proxyGuardBlockedAssign:
                lastErrorDetails = msg
                recordTimelineMilestone(stage: "\(prefix)_proxy_guard_blocked", detail: msg)
                applyTunnelEffects(tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation, channel: channel)), pipelineRunID: runID)
                return
            case .oauthAuthorizationRequired:
                lastErrorDetails = msg
                invalidateCheckItem(.account)
                recordTimelineMilestone(stage: "\(prefix)_oauth_required", detail: msg)
                if channel == .ssh {
                    applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID)
                } else {
                    applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID)
                }
                return
            case .keyringUnavailable:
                lastErrorDetails = msg
                invalidateCheckItem(.keyring)
                recordTimelineMilestone(stage: "\(prefix)_keyring_unavailable", detail: msg)
                if channel == .ssh {
                    applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID)
                } else {
                    applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID)
                }
                return
            case .localPortInUse where channel == .ssh:
                localPortInUseRetryCount += 1
                lastErrorDetails = msg
                recordTimelineMilestone(stage: "ssh_port_in_use", detail: "retry=\(localPortInUseRetryCount) \(msg)")
                // Phase 1: allow up to 2 short-backoff retries for lingering local ssh process to exit before surfacing port conflict.
                if localPortInUseRetryCount <= 2 {
                    applyTunnelEffects(tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), pipelineRunID: runID)
                } else {
                    applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID)
                }
                return
            case .sshConcurrencyLimit429 where channel == .ssh:
                consecutiveSSH429Count += 1
                if consecutiveSSH429Count >= 2 || tunnelMachine.backgroundReconnectAttempt > 0 {
                    needsRemoteSSHReapBeforeNextOpen = true
                }
            default: break
            }
        }
        let otherUsable = (channel == .ssh) ? tunnelMachine.isCloudflareActive : tunnelMachine.isSSHConnected
        if !otherUsable { lastErrorDetails = msg }
        if channel == .ssh {
            recordTimelineMilestone(stage: "ssh_attempt_failed", detail: "attempt=\(attempt) \(msg)")
            // Phase 1: `.reattaching` shares the full self-healing reconnect path instead of zero-retry `.sshFailed`!
            applyTunnelEffects(tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), pipelineRunID: runID)
        } else {
            recordTimelineMilestone(stage: "cloudflare_failed", detail: msg)
            applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID)
        }
    }

    /// Dual-FSM convergence safeguard: whenever `tunnelMachine.isAnyChannelUsable` is true for `endpoint`
    /// and `pipelineMachine` is still in `.exposing`, `.channelUnavailable`, `.recoveringTunnel`, or `.reattaching`,
    /// force-converge `pipelineMachine` to `.ready`, cancel `.backgroundTunnelReconnect`, ensure meter/heartbeat
    /// loops are running, and synchronize Coding Agents — even when another channel (e.g. Cloudflare) was already
    /// `.active` so `ColabTunnelMachine` did not emit a fresh `.notifyTunnelReady` edge.
    @discardableResult
    private func reconcilePipelineWhenChannelUsable(runID: UInt64, endpoint: String) -> Bool {
        guard !isTerminating, tunnelMachine.isAnyChannelUsable else { return false }
        if let tunnelEP = tunnelMachine.state.endpoint, tunnelEP != endpoint { return false }
        switch pipelineMachine.state {
        case .exposing(let activeID, _) where activeID == runID,
             .channelUnavailable(let activeID, _) where activeID == runID:
            tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(stage: "channel_ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(pipelineMachine.transition(.exposeSucceeded(runID: runID)))
            return true
        case .recoveringTunnel(let activeID, let ep, _) where activeID == runID:
            tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(stage: "channel_ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(pipelineMachine.transition(.tunnelRecovered(runID: runID)))
            if !tasks.has(.meterTimer) { startMeterTimer() }
            ensureKernelHeartbeatRunning(runID: runID, endpoint: ep)
            syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
            return true
        case .reattaching(let activeID, _, _) where activeID == runID:
            tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(stage: "channel_ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(pipelineMachine.transition(.reattachSucceeded(runID: runID)))
            reconcileRemoteWorkloadAfterReattach(runID: runID, endpoint: endpoint)
            return true
        default:
            return false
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
                guard !suppressReconnectSpawn, !isTerminating else { continue }
                guard let accountID = effectiveRunAccountID else {
                    let msg = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    lastSSHErrorDetails = msg; lastErrorDetails = msg
                    applyTunnelEffects(tunnelMachine.transition(.sshFailed(generation: generation)), pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort, sessionName = activeSessionName
                tasks.set(.sshTunnel, task: Task { [weak self] in
                    guard let self, !self.isTerminating else { return }
                    if attempt > 0 {
                        await self.backend.closeLocalTunnel(endpoint: endpoint)
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                        if let overrideDelay = self.fastReconnectDelayOverride {
                            try? await Task.sleep(for: overrideDelay)
                        } else if self.enableIO {
                            let delaySec = ColabTunnelMachine.fastReconnectDelaySeconds(forAttempt: attempt)
                            try? await Task.sleep(for: .milliseconds(Int(delaySec * 1_000)))
                        }
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                    }
                    if self.needsRemoteSSHReapBeforeNextOpen,
                       let activeSession = sessionName, !activeSession.isEmpty {
                        let now = self.clockProvider()
                        let cooldownElapsed = self.lastRemoteSSHReapAt.map { now.timeIntervalSince($0) >= self.ssh429ReapCooldownSeconds } ?? true
                        if cooldownElapsed {
                            if attempt == 0 {
                                await self.backend.closeLocalTunnel(endpoint: endpoint)
                                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                            }
                            do {
                                let reap = try await self.backend.reapStaleRemoteSSHSessions(
                                    accountID: accountID,
                                    sessionName: activeSession,
                                    endpoint: endpoint,
                                    device: self.localDeviceIdentity,
                                    expectedEpoch: self.localOwnedLeaseEpoch
                                )
                                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                                self.needsRemoteSSHReapBeforeNextOpen = false
                                self.lastRemoteSSHReapAt = self.clockProvider()
                                switch reap.outcome {
                                case .fencedOut:
                                    if let owner = reap.remoteOwner {
                                        self.logCompute(.warning, "Remote SSH 429 zombie reap fenced out by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); yielding without interrupting active SSH")
                                    } else {
                                        self.logCompute(.warning, "Remote SSH 429 zombie reap fenced out without owner metadata; yielding to .handedOff fail-closed")
                                    }
                                    await self.handleFencedOutByRemoteOwner(owner: reap.remoteOwner, endpoint: endpoint, accountID: accountID, sessionName: activeSession)
                                    return
                                case .reaped:
                                    self.consecutiveSSH429Count = 0
                                    let pidList = reap.reapedPIDs.map(String.init).joined(separator: ",")
                                    self.logCompute(.info, "Reaped stale remote sshd session(s) on \(endpoint) (pids=[\(pidList)], listenerAlive=\(reap.listenerAlive)) before SSH reconnect")
                                    self.recordTimelineMilestone(stage: "ssh_zombie_reaped", detail: "pids=\(pidList) listenerAlive=\(reap.listenerAlive)")
                                case .noZombieFound:
                                    self.logCompute(.info, "Remote SSH 429 zombie scan found no orphaned sshd session on \(endpoint) (listenerAlive=\(reap.listenerAlive))")
                                case .unsupported:
                                    break
                                }
                            } catch is CancellationError {
                                return
                            } catch ComputeBackendError.cancelled {
                                return
                            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign || err == .oauthAuthorizationRequired || err == .keyringUnavailable || err == .sessionLost404 {
                                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                                self.needsRemoteSSHReapBeforeNextOpen = false
                                self.lastRemoteSSHReapAt = self.clockProvider()
                                self.handleTunnelChannelError(err, channel: .ssh, runID: runID, generation: generation, attempt: attempt)
                                return
                            } catch {
                                guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else { return }
                                self.needsRemoteSSHReapBeforeNextOpen = false
                                self.lastRemoteSSHReapAt = self.clockProvider()
                                self.logCompute(.warning, "Remote SSH 429 zombie reap failed transiently (continuing SSH reconnect): \(error)")
                            }
                        }
                    }
                    do {
                        let handle = try await self.backend.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: port, remotePort: port)
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeGeneration == generation else {
                            await self.backend.closeLocalTunnel(endpoint: endpoint); return
                        }
                        self.activeTunnelHandle = handle
                        self.lastSSHErrorDetails = nil
                        self.localPortInUseRetryCount = 0
                        self.consecutiveSSH429Count = 0
                        self.needsRemoteSSHReapBeforeNextOpen = false
                        if case .reattaching = self.pipelineMachine.state {
                            let now = self.clockProvider()
                            if self.billingStartedAt == nil {
                                self.billingStartedAt = self.activeRunLease?.endpoint == endpoint ? (self.activeRunLease?.acquiredAt ?? now) : now
                            }
                            // Carbon P0-1: NEVER clobber remote watchdogDeadlineAt with local guardsConfig.maxRunMinutes!
                        }
                        self.recordTimelineMilestone(stage: "ssh_connected", detail: "port=\(handle.localPort) attempt=\(attempt)")
                        let wasAlreadyReady: Bool = if case .ready(let activeID, _, _) = self.pipelineMachine.state, activeID == runID { true } else { false }
                        self.applyTunnelEffects(self.tunnelMachine.transition(.connectionEstablished(generation: generation)), pipelineRunID: runID)
                        let reconciled = self.reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
                        if !reconciled, wasAlreadyReady, case .ready(let activeID, _, _) = self.pipelineMachine.state, activeID == runID, self.tunnelMachine.isSSHConnected {
                            self.syncCodingAgentsForActiveDescriptor(runID: runID, resetStopCount: false)
                        }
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

            case .startCloudflareTunnel(let generation, let endpoint):
                guard !isTerminating else { continue }
                guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName else {
                    lastCloudflareErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyTunnelEffects(tunnelMachine.transition(.cloudflareFailed(generation: generation)), pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort, minutes = effectiveExecutionConfig.cloudflareExposureMinutes
                tasks.set(.cloudflareExposure, task: Task { [weak self] in
                    guard let self, !self.isTerminating else { return }
                    do {
                        let pub = try await self.backend.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: port, exposureMinutes: minutes)
                        guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.tunnelMachine.activeCloudflareGeneration == generation else { return }
                        self.activePublicExposure = pub; self.lastCloudflareErrorDetails = nil
                        self.recordTimelineMilestone(stage: "cloudflare_active", detail: "sessionLifetime=\(pub.isSessionLifetime) port=\(port)")
                        self.applyTunnelEffects(self.tunnelMachine.transition(.cloudflareReady(generation: generation)), pipelineRunID: runID)
                        _ = self.reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint)
                    } catch {
                        self.handleTunnelChannelError(error, channel: .cloudflare, runID: runID, generation: generation, attempt: 0)
                    }
                })

            case .closeCloudflareTunnel:
                tasks.cancel(.cloudflareExposure)
                activePublicExposure = nil
                guard !hasPendingCFStart, !isTerminating else { continue }
                if let accountID = effectiveRunAccountID, let sessionName = activeSessionName {
                    Task { [backend] in await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
                }

            case .scheduleBackgroundReconnect(let endpoint, let attempt, let delaySeconds):
                guard !isTerminating else { continue }
                let jitterFactor = 0.85 + 0.30 * min(1.0, max(0.0, jitterUnitProvider()))
                let delay: Duration = backgroundReconnectDelayOverride ?? .milliseconds(max(100, Int(delaySeconds * jitterFactor * 1_000)))
                recordTimelineMilestone(stage: "background_reconnect_scheduled", detail: "attempt=\(attempt) delay=\(Int(delaySeconds))s")
                tasks.set(.backgroundTunnelReconnect, task: Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, !self.isTerminating,
                          self.pipelineMachine.state.allowsAutoTunnelReconnect,
                          self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint else { return }
                    if let accountID = self.effectiveRunAccountID, let sessionName = self.activeSessionName, !sessionName.isEmpty {
                        let localDev = self.localDeviceIdentity
                        let expectedEpoch = self.localOwnedLeaseEpoch
                        if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                            accountID: accountID,
                            sessionName: sessionName,
                            mode: .inspectOnly,
                            device: localDev,
                            expectedEpoch: nil,
                            handoffGraceSeconds: nil
                        ), let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                            guard !Task.isCancelled, !self.isTerminating, self.pipelineMachine.activeRunID == runID else { return }
                            await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                            return
                        }
                        guard !Task.isCancelled, !self.isTerminating,
                              self.pipelineMachine.state.allowsAutoTunnelReconnect,
                              self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint else { return }
                    }
                    self.recordTimelineMilestone(stage: "background_reconnect_tick", detail: "attempt=\(attempt) endpoint=\(endpoint)")
                    self.applyTunnelEffects(self.tunnelMachine.transition(.backgroundReconnectTick), pipelineRunID: runID)
                    if case .channelUnavailable(let curRun, _) = self.pipelineMachine.state, curRun == runID {
                        self.applyPipelineEffects(self.pipelineMachine.transition(.backgroundReconnectTick(runID: runID)))
                    }
                })

            case .cancelBackgroundReconnect:
                tasks.cancel(.backgroundTunnelReconnect)

            case .notifyTunnelReady(let endpoint):
                tasks.cancel(.backgroundTunnelReconnect)
                if !reconcilePipelineWhenChannelUsable(runID: runID, endpoint: endpoint) {
                    recordTimelineMilestone(stage: "channel_ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                }

            case .notifyAllChannelsRecovering:
                recordTimelineMilestone(stage: "channels_recovering")
                switch pipelineMachine.state {
                case .ready(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)))
                case .channelUnavailable(let activeID, _) where activeID == runID:
                    // Only promote `.channelUnavailable` -> `.recoveringTunnel` when SSH is actively reconnecting;
                    // restarting Cloudflare while SSH is `.failed` MUST remain `.channelUnavailable` (CE #5) until a channel is usable.
                    if tunnelMachine.state.sshPhase.isInFlight {
                        applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)))
                    }
                default:
                    break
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
                    if pipelineMachine.isChannelUnavailable {
                        if !tasks.has(.meterTimer) { startMeterTimer() }
                        ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
                    }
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
        if abortRemote, !isTerminating, let accountID = effectiveRunAccountID, let sessionName = activeSessionName {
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
                guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName else {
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
                guard let accountID = effectiveRunAccountID, let sessionName = activeSessionName else {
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
                guard !isTerminating else { continue }
                let stopGen = orphanBannerMachine.activeStopGeneration(for: endpoint)
                let externalAcctID = externalSessionsByEndpoint[endpoint]?.accountID
                guard let accountID = (externalAcctID?.isEmpty == false ? externalAcctID : nil) ?? activeAccount?.id else {
                    applyOrphanEffects(orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen))); return
                }
                let sessionName = externalSessionsByEndpoint[endpoint]?.sessionName
                let releaseToken = UserReleaseToken(source: .orphanRowConfirmation, endpoint: endpoint)
                tasks.setKeyed(.orphanStop(endpoint), task: Task { [weak self] in
                    guard let self, !self.isTerminating else { return }
                    let verified = (try? await self.backend.stopAndVerifySession(
                        accountID: accountID, endpoint: endpoint, sessionName: sessionName,
                        saveToDrive: false, releaseToken: releaseToken
                    ).verifiedStopped) ?? false
                    guard !Task.isCancelled, !self.isTerminating else { return }
                    if verified {
                        if self.activeRunLease?.endpoint == endpoint { self.clearActiveRunLease() }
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
        pipelineMachine.isRunning || pipelineMachine.isWorkloadFailed || (billingStartedAt != nil && { if case .exposing = pipelineMachine.state { true } else { false } }())
    }

    private func startMeterTimer() {
        meterTimerGeneration &+= 1
        let gen = meterTimerGeneration, tickInterval = meterTickInterval
        tasks.set(.meterTimer, task: Task { [weak self] in
            defer { if let self, self.meterTimerGeneration == gen { self.tasks.cancel(.meterTimer) } }
            var patrolTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self, !self.isTerminating, self.meterTimerGeneration == gen, self.shouldKeepBillingMaintenanceAlive else { return }
                let now = self.clockProvider()
                let elapsed = max(0, Int(now.timeIntervalSince(self.billingStartedAt ?? self.runStartedAt ?? now)))
                self.telemetry.liveElapsedSeconds = elapsed
                self.telemetry.liveBilledCostCU = (Double(elapsed) / 3600.0) * self.currentRateCUPerHour
                if let pub = self.activePublicExposure, let expiresAt = pub.expiresAt, now >= expiresAt { self.closeActivePublicExposure(expired: true) }
                _ = self.evaluateRunningCostGuards(now: now)
                guard !Task.isCancelled, !self.isTerminating, self.meterTimerGeneration == gen, self.shouldKeepBillingMaintenanceAlive else { return }
                patrolTicks += 1
                if patrolTicks % 2 == 0, self.pipelineMachine.state.allowsAutoTunnelReconnect, self.tunnelMachine.isSSHConnected, case .ready(let runID, let endpoint, _) = self.pipelineMachine.state {
                    let expectedSSHGen = self.tunnelMachine.activeGeneration
                    let invalidated = await self.backend.consumeTunnelInvalidationSignal(endpoint: endpoint)
                    let alive = invalidated ? false : await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                    guard !Task.isCancelled, !self.isTerminating, self.meterTimerGeneration == gen, self.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                    if !alive, self.tunnelMachine.isSSHConnected, self.tunnelMachine.activeGeneration == expectedSSHGen,
                       case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint {
                        // Carbon P0-2: Before auto-reconnecting SSH, verify remote owner has not shifted to another Mac.
                        if let accountID = self.effectiveRunAccountID, let sessionName = self.activeSessionName, !sessionName.isEmpty {
                            let localDev = self.localDeviceIdentity
                            let expectedEpoch = self.localOwnedLeaseEpoch
                            if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                                accountID: accountID,
                                sessionName: sessionName,
                                mode: .inspectOnly,
                                device: localDev,
                                expectedEpoch: nil,
                                handoffGraceSeconds: nil
                            ), let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                                guard !Task.isCancelled, !self.isTerminating, self.meterTimerGeneration == gen else { return }
                                self.logCompute(.info, "SSH liveness patrol detected takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName); yielding to .handedOff without reconnecting")
                                await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                                return
                            }
                            guard !Task.isCancelled, !self.isTerminating, self.meterTimerGeneration == gen,
                                  self.pipelineMachine.state.allowsAutoTunnelReconnect,
                                  self.tunnelMachine.isSSHConnected, self.tunnelMachine.activeGeneration == expectedSSHGen,
                                  case .ready(let latestRun, let latestEP, _) = self.pipelineMachine.state, latestRun == runID, latestEP == endpoint else { return }
                        }
                        self.logCompute(.warning, invalidated ? "ControlMaster tunnel invalidation signal received; rebuilding SSH tunnel" : "Local SSH tunnel liveness check failed; entering automatic SSH reconnect")
                        self.recordTimelineMilestone(stage: invalidated ? "ssh_mux_invalidated" : "ssh_patrol_drop", detail: "endpoint=\(endpoint)")
                        self.applyTunnelEffects(self.tunnelMachine.transition(.connectionDropped(generation: expectedSSHGen)), pipelineRunID: runID)
                    }
                }
            }
        })
    }

    internal func setActivePublicExposureForTesting(_ exposure: ComputePublicExposureHandle?) { activePublicExposure = exposure }

    @discardableResult
    public func evaluateRunningCostGuards(now: Date = Date()) -> Bool {
        // Carbon P0-1: Strictly refuse guard evaluation outside active owner states (`.parkedForShuttle`, `.handedOff`, `.reattaching`, etc.).
        guard !isTerminating, pipelineMachine.state.allowsGuardShutdown, shouldKeepBillingMaintenanceAlive else { return false }
        var deadlineReached = false
        if let deadline = watchdogDeadlineAt {
            if now >= deadline {
                deadlineReached = true
            }
        } else {
            let effectiveMaxRunMinutes = effectiveActiveMaxRunMinutes
            if effectiveMaxRunMinutes > 0, liveElapsedSeconds >= effectiveMaxRunMinutes * 60 {
                deadlineReached = true
            }
        }
        if deadlineReached {
            if !tasks.has(.guardShutdownFence) {
                initiateFencedGuardShutdown(reason: .maxRunLimitReached)
            }
            return true
        }
        // Phase 0: Delta-based remaining balance calculation prevents double-deduction after mid-run usage snapshots,
        // and alerts the user instead of silently terminating their GPU!
        if let base = usageSnapshot?.balanceCU ?? activeAccount?.lastKnownBalanceCU,
           guardsConfig.balanceFloorCU > 0 {
            let incrementalCost = max(0.0, liveBilledCostCU - usageSnapshotBilledBaselineCU)
            if (base - incrementalCost) <= guardsConfig.balanceFloorCU {
                if !isBalanceFloorWarningActive {
                    isBalanceFloorWarningActive = true
                    logCompute(.warning, "Estimated remaining balance reached guard floor (\(guardsConfig.balanceFloorCU) CU); alerting user without auto-stopping GPU")
                    HimalayaToastCenter.shared.show(
                        l10nProvider().computeBalanceFloorAlertToast(floor: guardsConfig.balanceFloorCU),
                        tone: .warning,
                        deduplicationKey: "compute.balance.floor"
                    )
                }
            } else if isBalanceFloorWarningActive {
                isBalanceFloorWarningActive = false
            }
        }
        return false
    }

    /// Carbon P0-1 & P0-2: Mandatory fail-closed positive-authorization remote `inspectOnly` fence BEFORE issuing any `.explicitGuardShutdown` / `stopAndVerifySession`.
    /// Aborts shutdown unless `accountID`/`sessionName` are present, ownership is intact, AND the remote VM explicitly reports an expired finite watchdog deadline.
    private func initiateFencedGuardShutdown(reason: ColabWindDownReason) {
        guard !isTerminating, pipelineMachine.state.allowsGuardShutdown,
              let endpoint = pipelineMachine.activeEndpoint else { return }
        let runID = pipelineMachine.activeRunID
        guard let accountID = effectiveRunAccountID,
              let sessionName = activeSessionName, !sessionName.isEmpty else {
            logCompute(.warning, "Carbon P0-2 guard fence aborted: missing accountID or sessionName; preserving live GPU \(endpoint)")
            return
        }
        let localDev = localDeviceIdentity
        let expectedEpoch = localOwnedLeaseEpoch
        guardFenceGeneration &+= 1
        let gen = guardFenceGeneration

        tasks.set(.guardShutdownFence, task: Task { [weak self] in
            guard let self else { return }
            defer { if self.guardFenceGeneration == gen { self.tasks.cancel(.guardShutdownFence) } }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .inspectOnly,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
                guard !Task.isCancelled, !self.isTerminating, self.guardFenceGeneration == gen,
                      self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint,
                      self.pipelineMachine.state.allowsGuardShutdown else { return }

                // 1. Owner lease check (fail-closed if fenced out OR expected lease unexpectedly vanished).
                if let owner = truth.owner {
                    if self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                        self.logCompute(.warning, "Carbon P0-1/P0-2 guard fence blocked remote shutdown: VM \(endpoint) now owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch))")
                        await self.handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                        return
                    }
                } else if let expectedEpoch {
                    self.logCompute(.warning, "Carbon P0-2 guard fence aborted: expected lease epoch \(expectedEpoch) but remote owner.json is missing; preserving live GPU \(endpoint)")
                    return
                }

                // 2. Strict positive authorization on remote watchdog truth (fail-closed when missing, unlimited, or future).
                guard let wd = truth.watchdog else {
                    self.logCompute(.warning, "Carbon P0-2 guard fence aborted: remote watchdog snapshot unavailable (nil); preserving live GPU \(endpoint)")
                    return
                }
                if wd.unlimited || wd.deadlineEpoch == nil {
                    self.watchdogDeadlineAt = nil
                    self.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
                    self.activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
                    self.logCompute(.info, "Carbon P0-2 guard fence blocked shutdown: remote watchdog has no finite deadline (unlimited=\(wd.unlimited)); synced local deadline to nil")
                    return
                }
                let serverNow = truth.owner?.serverNowEpoch ?? self.clockProvider().timeIntervalSince1970
                guard let remoteDeadline = wd.deadlineEpoch, remoteDeadline <= serverNow else {
                    if let remoteDeadline = wd.deadlineEpoch {
                        let synced = self.clockProvider().addingTimeInterval(remoteDeadline - serverNow)
                        self.watchdogDeadlineAt = synced
                        self.logCompute(.info, "Carbon P0-2 guard fence blocked shutdown: remote watchdog deadline is in the future (+\(Int(remoteDeadline - serverNow))s); synced local deadline")
                    }
                    return
                }

                // 3. Positively authorized: still owned by this Mac AND remote finite watchdog deadline <= serverNow.
                self.logCompute(.warning, "Explicit max run duration guard positively verified by remote fence; winding down with guard token")
                let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: endpoint)
                self.requestExplicitStop(token: token, reason: reason)
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.guardFenceGeneration == gen,
                      self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == endpoint else { return }
                self.verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: "guard_fence") { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                } onStillPresentOrInconclusive: { _ in }
            } catch {
                // Fail-closed against false cross-machine GPU kills on transient network/inspect errors!
                self.logCompute(.warning, "Carbon P0-2 guard fence inspect failed transiently (aborting automated stop to protect live GPU): \(error)")
            }
        })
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

    internal func applyPipelineEventForTesting(_ event: ColabPipelineMachine.Event, applyEffects: Bool = false) {
        let effects = pipelineMachine.transition(event)
        if applyEffects {
            applyPipelineEffects(effects)
        }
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
              let accountID = effectiveRunAccountID, let remoteDir = activeArtifactSyncRemoteDirectory, !isArtifactSyncInFlight else { return }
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
        onCancelled: () -> Void = {}, onTerminal: @escaping @MainActor (String) -> Void = { _ in }, onTransient: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard !Task.isCancelled, !isTerminating, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint else {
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
                let detail = localizedBackendError(err)
                verifySessionLost404Authoritatively(runID: runID, endpoint: endpoint, source: logPrefix) { [weak self] in
                    guard let self, self.pipelineMachine.activeRunID == runID else { return }
                    self.logCompute(.warning, "\(logPrefix) confirmed reclaimed remote runtime (404)")
                    onTerminal(detail)
                    self.applyPipelineEffects(self.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)))
                } onStillPresentOrInconclusive: { _ in
                    onTransient(detail)
                }
                return true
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
        guard !isTerminating, shouldKeepBillingMaintenanceAlive, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint,
              let accountID = effectiveRunAccountID, let currentSession = activeSessionName, !currentSession.isEmpty else {
            return !isTerminating && shouldKeepBillingMaintenanceAlive && pipelineMachine.activeRunID == runID
        }
        let localDev = localDeviceIdentity
        let expectedEpoch = localOwnedLeaseEpoch
        do {
            let owner = try await backend.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: currentSession)
            guard !Task.isCancelled, !isTerminating, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == endpoint else { return false }
            if let owner, isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                logCompute(.info, "Active kernel heartbeat detected remote takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName); yielding to .handedOff")
                await handleFencedOutByRemoteOwner(owner: owner, endpoint: endpoint, accountID: accountID, sessionName: currentSession)
                return false
            }
            let nextCount = kernelHeartbeatPhase.beatCount + 1
            kernelHeartbeatPhase = .active(lastBeatAt: clockProvider(), beatCount: nextCount)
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
                guard !Task.isCancelled, let self, !self.isTerminating, self.artifactSyncConfig.enabled else { return }
                guard case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == endpoint,
                      let accountID = self.effectiveRunAccountID, let remoteDir = self.activeArtifactSyncRemoteDirectory else {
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
        let checkInvalidation: @MainActor () async -> Void = {
            guard !self.isTerminating, self.pipelineMachine.activeRunID == runID, self.pipelineMachine.activeEndpoint == request.endpoint else { return }
            if await self.backend.consumeTunnelInvalidationSignal(endpoint: request.endpoint),
               self.tunnelMachine.isSSHConnected,
               case .ready(let curRun, let curEP, _) = self.pipelineMachine.state, curRun == runID, curEP == request.endpoint {
                self.logCompute(.warning, "Artifact sync detected dead ControlMaster socket; triggering primary SSH tunnel rebuild")
                self.recordTimelineMilestone(stage: "artifact_sync_mux_invalidated", detail: "endpoint=\(request.endpoint)")
                self.applyTunnelEffects(self.tunnelMachine.transition(.connectionDropped(generation: self.tunnelMachine.activeGeneration)), pipelineRunID: runID)
            }
        }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            guard !Task.isCancelled, !isTerminating, pipelineMachine.activeRunID == runID, pipelineMachine.activeEndpoint == request.endpoint else {
                artifactSyncPhase = previousPhase; return false
            }
            recordSyncedArtifacts(result) { "Synced \($0) artifact(s) (\(Self.formatByteCount($1))) to local directory" }
            if result.downloadedFiles == 0 && isManual {
                logCompute(.info, "Manual artifact sync complete (all \(result.skippedUpToDateFiles) files up to date)")
            }
            artifactSyncPhase = .synced(lastResult: result)
            await checkInvalidation()
            return true
        } catch {
            let keepGoing = handleMaintenanceBackendError(error, runID: runID, endpoint: request.endpoint, logPrefix: "Artifact sync", onCancelled: { self.artifactSyncPhase = previousPhase }, onTerminal: { self.artifactSyncPhase = .failed(detail: $0) }, onTransient: { self.artifactSyncPhase = .failed(detail: $0) })
            await checkInvalidation()
            return keepGoing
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
