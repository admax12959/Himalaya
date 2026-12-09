import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

// MARK: - Backend Factory Injection Point (Live Production Wiring)

public enum ComputeBackendFactory {
    /// Production wiring point for `HimalayaApp.swift`.
    /// Uses a synchronous lock-mirrored `proxyConfigProvider` so background actors never block on `@MainActor`.
    public static func makeDefaultService(
        paths: AppSupportPaths,
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig
    ) -> any ComputeBackendService {
        LiveComputeBackendService(
            proxyConfigProvider: proxyConfigProvider,
            logCenter: .shared,
            appSupportPaths: paths
        )
    }
}

// MARK: - Explicit View-Layer Auxiliary Enums (Zero Loose Booleans)

public enum ComputeRoute: Equatable, Sendable {
    case stage
    case configCenter
}

public enum ComputeSheetPresentation: Identifiable, Equatable, Sendable {
    case oauth(reauthorizingAccountID: String?)
    case secretEditor(ComputeSecretKind)
    case stopConfirmation
    case unknownVRAMConfirmation
    case switchAccount(ComputeAccountSummary)
    case removeAccount(ComputeAccountSummary)

    public var id: String {
        switch self {
        case .oauth(let acctID): return "oauth-\(acctID ?? "new")"
        case .secretEditor(let kind): return "secret-\(kind.rawValue)"
        case .stopConfirmation: return "stop-confirm"
        case .unknownVRAMConfirmation: return "unknown-vram-confirm"
        case .switchAccount(let acct): return "switch-\(acct.id)"
        case .removeAccount(let acct): return "remove-\(acct.id)"
        }
    }
}

public enum ComputeOAuthDialogPhase: Equatable, Sendable {
    case idle
    case requestingURL
    case awaitingCode(url: URL, sessionToken: String)
    case submittingCode(url: URL)
    case failed(message: String)
}

public enum ComputeFooterNotice: Equatable, Sendable {
    case none
    case cancelledNoCharge
    case cancelledReattachDetached
    case errorMessage(String)
}

public enum ComputeRenewalPhase: Equatable, Sendable {
    case idle
    case renewing
    case confirmed
}

public enum ComputeSecretRemovePhase: Equatable, Sendable {
    case idle
    case confirming(ComputeSecretKind)
}

public enum CodingAgentActionPhase: Equatable, Sendable {
    case idle
    case importing
    case cleaning
    case copiedCodexCommand
}

public enum ComputeConfigSheetActionPhase: Equatable, Sendable {
    case idle
    case submitting
    case failed(summary: String, details: String?)
}

public enum ComputeUsageRefreshPhase: Equatable, Sendable {
    case idle
    case refreshing
}

public enum ComputeKernelHeartbeatPhase: Equatable, Sendable {
    case idle
    case active(lastBeatAt: Date?, beatCount: Int)
    case degraded(lastBeatAt: Date?, beatCount: Int, detail: String)

    public var lastBeatAt: Date? {
        switch self {
        case .idle: return nil
        case .active(let at, _), .degraded(let at, _, _): return at
        }
    }

    public var beatCount: Int {
        switch self {
        case .idle: return 0
        case .active(_, let count), .degraded(_, let count, _): return count
        }
    }
}

public enum ComputeArtifactSyncPhase: Equatable, Sendable {
    case idle
    case syncing
    case synced(lastResult: ComputeArtifactSyncResult)
    case failed(detail: String)
}

public struct ComputeInlineError: Equatable, Sendable {
    public let summary: String
    public let details: String?

    public init(summary: String, details: String? = nil) {
        self.summary = summary
        self.details = details
    }
}

// MARK: - Isolated High-Frequency Telemetry Model (1Hz / 4Hz)

/// Lightweight `@Observable` sub-model holding high-frequency (1Hz / 4Hz) live run telemetry.
/// Observed directly by leaf views (`ComputeRunningMeterStripView`, `ComputeStartingProgressBlockView`,
/// `ComputeDriveCountdownBadgeView`, `ComputePublicExposureCountdownText`) so 1Hz timers and 4Hz
/// download progress ticks never invalidate `ComputeStageCardView` or `SentenceFlowLayout`.
@MainActor
@Observable
public final class ComputeLiveTelemetryModel {
    public internal(set) var liveElapsedSeconds: Int = 0
    public internal(set) var liveBilledCostCU: Double = 0.0
    public internal(set) var workloadProgress: ComputeWorkloadProgress?
    public internal(set) var driveRemainingSeconds: Int = 0
    public internal(set) var sniperRemainingSeconds: Int = 0

    public var autoRetryRemainingSeconds: Int {
        get { sniperRemainingSeconds }
        set { sniperRemainingSeconds = newValue }
    }

    public init() {}

    public func resetForNewRun() {
        liveElapsedSeconds = 0
        liveBilledCostCU = 0.0
        workloadProgress = nil
        driveRemainingSeconds = 0
        sniperRemainingSeconds = 0
    }
}

// MARK: - ComputeViewModel

@MainActor
@Observable
public final class ComputeViewModel {
    // MARK: Dependencies
    public let proxyHub: ProxyHubViewModel
    private let backend: any ComputeBackendService
    private let codingAgentManager: any CodingAgentBindingManaging
    private let activityController: any SystemActivityAsserting
    private let paths: AppSupportPaths
    private let logCenter: AppLogCenter
    private let l10nProvider: @MainActor () -> L10n
    private let enableIO: Bool
    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "com.himalaya.compute.history")

    // MARK: Authoritative Phase 1 FSMs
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

    /// Coarse-phase-tracked projection of `ComputeSniperMachine`.
    /// Pure 1Hz countdown ticks update `telemetry.sniperRemainingSeconds` without bumping
    /// `sniperPhaseRevision`, preventing 1Hz redraws of the full Stage Card.
    public var sniperMachine: ComputeSniperMachine {
        _ = sniperPhaseRevision
        return _sniperMachine
    }

    /// Read-only compatibility projection for consumers referencing `autoRetryMachine.state`.
    public var autoRetryMachine: ComputeSniperMachine {
        sniperMachine
    }

    /// Coarse-phase-tracked projection of `ColabDriveConsentMachine`.
    /// Pure 1Hz `remainingSeconds` decrements update `telemetry.driveRemainingSeconds` without bumping
    /// `driveConsentPhaseRevision`, preventing 1Hz invalidation of `SentenceFlowLayout` and the main card.
    public var driveConsentMachine: ColabDriveConsentMachine {
        _ = driveConsentPhaseRevision
        return _driveConsentMachine
    }

    // MARK: Isolated High-Frequency Telemetry Sub-Model
    public let telemetry = ComputeLiveTelemetryModel()

    // MARK: Navigation & Sheet FSMs
    public var activeRoute: ComputeRoute = .stage
    public var selectedConfigPane: ComputeConfigPane = .account
    public var activeSheet: ComputeSheetPresentation? {
        didSet {
            guard activeSheet != oldValue else { return }
            if activeSheet == nil {
                pendingUnknownVRAMAction = .startRun
            }
            configSheetActionTask?.cancel()
            configSheetActionTask = nil
            configSheetActionGeneration &+= 1
            if configSheetActionPhase != .idle {
                configSheetActionPhase = .idle
            }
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
    public private(set) var lastConfigCheckedAt: Date? = nil

    // MARK: Live Hugging Face GGUF Search State
    public private(set) var hfSearchQuery: String = ""
    public private(set) var hfSearchResults: [ComputeHFModelSearchItem] = []
    public private(set) var isSearchingHFModels: Bool = false
    public private(set) var hfSearchError: String?

    // MARK: Draft & Persisted Domain State
    public var draftConfig: ComputeDraftConfig = ComputeDraftConfig.defaultConfig(for: .llm) {
        didSet {
            guard !isRestoringPersistedState, draftConfig != oldValue else { return }
            schedulePersistState()
        }
    }
    public var guardsConfig: ComputeGuardsConfig = ComputeGuardsConfig() {
        didSet {
            guard !isRestoringPersistedState, guardsConfig != oldValue else { return }
            schedulePersistState()
        }
    }
    public var artifactSyncConfig: ComputeArtifactSyncConfig = ComputeArtifactSyncConfig() {
        didSet {
            guard !isRestoringPersistedState, artifactSyncConfig != oldValue else { return }
            schedulePersistState()
            reconcileArtifactSyncLoopWithConfigChange()
        }
    }
    public var agentPreferences: CodingAgentBindingPreferences = CodingAgentBindingPreferences() {
        didSet {
            guard !isRestoringPersistedState, agentPreferences != oldValue else { return }
            schedulePersistState()
        }
    }
    public var immediateAutoRetryEnabled: Bool = false {
        didSet {
            guard !isRestoringPersistedState, immediateAutoRetryEnabled != oldValue else { return }
            schedulePersistState()
        }
    }
    public var autoRetryOnAllocationFailure: Bool {
        get { immediateAutoRetryEnabled }
        set { immediateAutoRetryEnabled = newValue }
    }
    public var sniperScheduleConfig: SniperScheduleConfig = SniperScheduleConfig() {
        didSet {
            guard !isRestoringPersistedState, sniperScheduleConfig != oldValue else { return }
            schedulePersistState()
        }
    }
    public private(set) var sniperTelemetry: SniperTelemetryRingBuffer = SniperTelemetryRingBuffer()
    public private(set) var activeExecutionConfig: ComputeDraftConfig?
    public private(set) var activeRunMaxRunMinutesOverride: Int?
    public private(set) var wasAcquiredBySniper: Bool = false

    public var effectiveExecutionConfig: ComputeDraftConfig {
        activeExecutionConfig ?? draftConfig
    }
    public private(set) var savedCustomModels: [ComputeCustomModelEntry] = []
    public private(set) var favoriteModelKeys: [String] = []
    public private(set) var codingAgentStatuses: [CodingAgentKind: CodingAgentBindingState] = [:]
    public private(set) var codingAgentActionPhase: CodingAgentActionPhase = .idle
    public private(set) var lastStopCleanedAgentCount: Int = 0
    public private(set) var accounts: [ComputeAccountSummary] = []
    public private(set) var usageSnapshot: ComputeUsageSnapshot?
    public private(set) var externalSessionsByEndpoint: [String: ColabServerSession] = [:]
    public private(set) var detachedManagedEndpoints: Set<String> = []
    public private(set) var recentRuns: [ComputeRunHistoryEntry] = []
    public private(set) var secretMetadata: [ComputeSecretKind: ComputeSecretMetadata] = [:]
    public private(set) var toolchainReport: ComputeToolchainReport?
    public private(set) var customModelsByID: [String: ComputeModelSpec] = [:]

    // MARK: Active Run Telemetry & Port Input Draft
    public var portInputDraft: String = "8000"
    public private(set) var activeSessionName: String?
    public private(set) var pendingAllocationSessionName: String?
    public private(set) var activeMeasuredVRAMGB: Double?
    public private(set) var activeAllocationAccelerator: ColabAccelerator?
    public private(set) var activeTunnelHandle: ComputeTunnelHandle?
    public private(set) var activePublicExposure: ComputePublicExposureHandle?
    public private(set) var activeDriveChallenge: ComputeDriveMountChallenge?
    public private(set) var runStartedAt: Date?
    public private(set) var billingStartedAt: Date?
    public private(set) var watchdogDeadlineAt: Date?
    public private(set) var lastSavedToDriveAt: Date?
    public private(set) var lastErrorDetails: String?
    public private(set) var lastSSHErrorDetails: String?
    public private(set) var lastCloudflareErrorDetails: String?
    public private(set) var modelSwapProgress: ComputeWorkloadProgress?
    public private(set) var modelSwapLastErrorDetails: String?
    public private(set) var diagnosticTimeline: [ComputeDiagnosticTimelineEntry] = []
    public private(set) var isDiagnosticBundleCopied: Bool = false
    public private(set) var lastAllocationError: ComputeBackendError?
    public private(set) var activeTakeoverOriginSession: ColabServerSession?
    public private(set) var kernelHeartbeatPhase: ComputeKernelHeartbeatPhase = .idle
    public private(set) var artifactSyncPhase: ComputeArtifactSyncPhase = .idle
    public private(set) var activeArtifactSyncLocalDirectoryPath: String?
    public private(set) var sessionSyncedArtifactsCount: Int = 0
    public private(set) var sessionSyncedArtifactsBytes: Int64 = 0

    /// Forwarding projections backed by `telemetry` for non-stage consumers and tests.
    public var workloadProgress: ComputeWorkloadProgress? { telemetry.workloadProgress }
    public var liveElapsedSeconds: Int { telemetry.liveElapsedSeconds }
    public var liveBilledCostCU: Double { telemetry.liveBilledCostCU }
    public var driveRemainingSeconds: Int { telemetry.driveRemainingSeconds }
    public var sniperRemainingSeconds: Int { telemetry.sniperRemainingSeconds }
    public var autoRetryRemainingSeconds: Int { telemetry.sniperRemainingSeconds }

    // MARK: Managed Background Tasks (Cancelled Cleanly on Teardown)
    @ObservationIgnored private var activePipelineTask: Task<Void, Never>?
    @ObservationIgnored private var activeCheckTasks: [ComputeCheckItemID: Task<Void, Never>] = [:]
    @ObservationIgnored private var meterTimerTask: Task<Void, Never>?
    @ObservationIgnored private var meterTimerGeneration: UInt64 = 0
    @ObservationIgnored private var kernelHeartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var kernelHeartbeatGeneration: UInt64 = 0
    @ObservationIgnored private var kernelHeartbeatRunID: UInt64 = 0
    @ObservationIgnored private var artifactSyncLoopTask: Task<Void, Never>?
    @ObservationIgnored private var manualArtifactSyncTask: Task<Void, Never>?
    @ObservationIgnored private var isArtifactSyncInFlight: Bool = false
    @ObservationIgnored private var driveCountdownTask: Task<Void, Never>?
    private final class WakeObserverBox: @unchecked Sendable {
        private struct TokenHolder: @unchecked Sendable {
            let raw: any NSObjectProtocol
        }

        private let lock = OSAllocatedUnfairLock<TokenHolder?>(initialState: nil)

        func install(_ token: any NSObjectProtocol) {
            let holder = TokenHolder(raw: token)
            let previous = lock.withLock { current -> TokenHolder? in
                let old = current
                current = holder
                return old
            }
            if let previous {
                NSWorkspace.shared.notificationCenter.removeObserver(previous.raw)
            }
        }

        func invalidate() {
            let previous = lock.withLock { current -> TokenHolder? in
                let old = current
                current = nil
                return old
            }
            if let previous {
                NSWorkspace.shared.notificationCenter.removeObserver(previous.raw)
            }
        }

        deinit {
            invalidate()
        }
    }

    @ObservationIgnored private var sniperTickTask: Task<Void, Never>?
    @ObservationIgnored private let wakeObserverBox = WakeObserverBox()
    @ObservationIgnored private var driveRequestTask: Task<Void, Never>?
    @ObservationIgnored private var sshTunnelTask: Task<Void, Never>?
    @ObservationIgnored private var cloudflareExposureTask: Task<Void, Never>?
    @ObservationIgnored private var diagnosticCopyHitstopTask: Task<Void, Never>?
    @ObservationIgnored private var lastTimelineStageTimestamp: Date?
    @ObservationIgnored private var customModelLookupTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var hfSearchTask: Task<Void, Never>?
    @ObservationIgnored private var popoverTimerTask: Task<Void, Never>?
    @ObservationIgnored private var balanceHoverTimerTask: Task<Void, Never>?
    @ObservationIgnored private var hitstopTimerTask: Task<Void, Never>?
    @ObservationIgnored private var receiptTimerTask: Task<Void, Never>?
    @ObservationIgnored private var readyConfirmTimerTask: Task<Void, Never>?
    @ObservationIgnored private var portDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var renewalConfirmTask: Task<Void, Never>?
    @ObservationIgnored private var secretRemoveTimerTask: Task<Void, Never>?
    @ObservationIgnored private var oauthTask: Task<Void, Never>?
    @ObservationIgnored private var configSheetActionTask: Task<Void, Never>?
    @ObservationIgnored private var proxyRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var manualUsageRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var persistDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var activeBootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var orphanRowTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var orphanStopTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var orphanBulkTimer: Task<Void, Never>?
    @ObservationIgnored private var orphanSettledTimer: Task<Void, Never>?
    @ObservationIgnored private var codingAgentTask: Task<Void, Never>?
    @ObservationIgnored private var codexCopyHitstopTask: Task<Void, Never>?
    @ObservationIgnored private var activeModelSwapTask: Task<Void, Never>?
    @ObservationIgnored private var modelSwapHitstopTask: Task<Void, Never>?
    @ObservationIgnored private var codingAgentGeneration: UInt64 = 0
    @ObservationIgnored private var lastPublishedCodingAgentDescriptor: CodingAgentEndpointDescriptor?
    @ObservationIgnored private var oauthGeneration: UInt64 = 0
    @ObservationIgnored private var configSheetActionGeneration: UInt64 = 0
    @ObservationIgnored private var hfSearchGeneration: UInt64 = 0
    @ObservationIgnored private var usageRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var envRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var proxyRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var isActiveRunExternalTakeover: Bool = false
    @ObservationIgnored private var lastProgressEmitUptimeNs: UInt64 = 0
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
    @ObservationIgnored internal var artifactSyncIntervalOverride: Duration? = nil

    private enum PendingUnknownVRAMAction: Sendable, Equatable {
        case startRun
        case startWindowedSniper
        case startImmediateSniper
    }

    public init(
        proxyHub: ProxyHubViewModel,
        backend: any ComputeBackendService,
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager(),
        paths: AppSupportPaths = AppSupportPaths(),
        logCenter: AppLogCenter = .shared,
        enableIO: Bool = true,
        l10nProvider: @escaping @MainActor () -> L10n = { L10n(.system) },
        initialRecentRuns: [ComputeRunHistoryEntry] = [],
        activityController: (any SystemActivityAsserting)? = nil
    ) {
        self.proxyHub = proxyHub
        self.backend = backend
        self.codingAgentManager = codingAgentManager
        self.activityController = activityController ?? SystemActivityAssertionManager()
        self.paths = paths
        self.logCenter = logCenter
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider
        self.recentRuns = initialRecentRuns
        self.portInputDraft = String(draftConfig.localPort)
        startWakeObserverIfNeeded()
    }

    deinit {
        wakeObserverBox.invalidate()
    }

    private func startWakeObserverIfNeeded() {
        let token = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.reconcileSniperClock()
            }
        }
        wakeObserverBox.install(token)
    }

    // MARK: - Derived Domain Projections (Pure Computed Properties)

    public var activeAccount: ComputeAccountSummary? {
        accounts.first(where: \.isActive) ?? accounts.first
    }

    public var hasHFToken: Bool {
        secretMetadata[.huggingFace]?.isPresent == true
    }

    public var hasCFToken: Bool {
        secretMetadata[.cloudflareTunnel]?.isPresent == true
    }

    public func modelSpec(for config: ComputeDraftConfig) -> ComputeModelSpec? {
        if let customRepo = config.customModelRepoID, !customRepo.isEmpty {
            let friendlyName = customModelEntry(repoID: customRepo, recipe: config.recipe)?.displayName
                ?? ComputeCustomModelEntry.defaultDisplayName(for: customRepo)
            if let fetched = customModelsByID[customRepo] {
                return ComputeModelSpec(
                    id: fetched.id,
                    recipe: config.recipe,
                    displayName: friendlyName,
                    hfRepoID: fetched.hfRepoID ?? customRepo,
                    requiresHFToken: fetched.requiresHFToken,
                    weightsGBByQuant: fetched.weightsGBByQuant,
                    kvCacheGB: fetched.kvCacheGB
                )
            }
            return ComputeModelSpec(
                id: customRepo,
                recipe: config.recipe,
                displayName: friendlyName,
                hfRepoID: customRepo,
                requiresHFToken: false,
                weightsGBByQuant: nil,
                kvCacheGB: nil
            )
        }
        return ComputeModelCatalog.model(id: config.modelID)
    }

    public func modelSpec(for target: ComputeModelSwapTarget) -> ComputeModelSpec? {
        if let customRepo = target.customModelRepoID, !customRepo.isEmpty {
            let friendlyName = customModelEntry(repoID: customRepo, recipe: target.recipe)?.displayName
                ?? (target.displayName.isEmpty ? ComputeCustomModelEntry.defaultDisplayName(for: customRepo) : target.displayName)
            if let fetched = customModelsByID[customRepo] {
                return ComputeModelSpec(
                    id: fetched.id,
                    recipe: target.recipe,
                    displayName: friendlyName,
                    hfRepoID: fetched.hfRepoID ?? customRepo,
                    requiresHFToken: fetched.requiresHFToken,
                    weightsGBByQuant: fetched.weightsGBByQuant,
                    kvCacheGB: fetched.kvCacheGB
                )
            }
            return ComputeModelSpec(
                id: customRepo,
                recipe: target.recipe,
                displayName: friendlyName,
                hfRepoID: customRepo,
                requiresHFToken: false,
                weightsGBByQuant: nil,
                kvCacheGB: nil
            )
        }
        return ComputeModelCatalog.model(id: target.modelID)
    }

    public var currentModelSpec: ComputeModelSpec? {
        modelSpec(for: draftConfig)
    }

    public var activeExecutionModelSpec: ComputeModelSpec? {
        modelSpec(for: effectiveExecutionConfig)
    }

    public var currentVRAMEstimate: ComputeVRAMEstimate {
        ComputeVRAMEstimator.estimate(
            config: effectiveExecutionConfig,
            model: activeExecutionModelSpec,
            actualMeasuredVRAMGB: activeMeasuredVRAMGB
        )
    }

    /// Whether the currently running GPU session supports in-place model hot-swapping.
    public var canHotSwapModelInCurrentState: Bool {
        pipelineMachine.isRunning
            && effectiveExecutionConfig.recipe.supportsModelHotSwap
            && !pipelineMachine.isCanceling
    }

    public var isModelHotSwapInFlight: Bool {
        modelSwapMachine.isBusy
    }

    /// Authoritative VRAM capacity in GB used for in-place hot-swap compatibility checks.
    public var effectiveHotSwapVRAMCapacityGB: Double {
        if let measured = activeMeasuredVRAMGB, measured.isFinite, measured > 0 {
            return measured
        }
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        return effectiveExecutionConfig.effectiveRequire80GB ? gpu.nominalVRAMGB : gpu.conservativeWorstCaseVRAMGB
    }

    public var compatibleSniperLadder: [SniperCandidate] {
        SniperCandidate.buildCompatibleLadder(
            from: draftConfig,
            model: currentModelSpec,
            allowFallbackTiers: sniperScheduleConfig.allowFallbackTiers,
            allowRelaxHighMem: sniperScheduleConfig.allowRelaxHighMem
        )
    }

    public var sniperBestHoursSummary: [SniperHourWinRateSummary] {
        let gpuSpecific = sniperTelemetry.bestHours(for: draftConfig.accelerator, minSamples: 3, limit: 3)
        if !gpuSpecific.isEmpty {
            return gpuSpecific
        }
        return sniperTelemetry.bestHours(for: nil, minSamples: 3, limit: 3)
    }

    public var requiresPySocksForProxy: Bool {
        proxyHub.config.routingMode == .externalProxy && proxyHub.config.portMode == .socks5Only
    }

    public var isNetworkOnlineForCompute: Bool {
        switch proxyHub.config.routingMode {
        case .direct:
            return true
        case .externalProxy:
            if let health = proxyHub.probeState.report {
                return health.isHealthy
            }
            return proxyHub.activeErrorMessage == nil
        }
    }

    public var portDraftValidationError: ComputePortValidationError? {
        let trimmed = portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            return .outOfRange
        }
        return ComputeDraftConfig.validatePort(parsed)
    }

    public var launchGateVerdict: ComputeLaunchGateVerdict {
        launchGateVerdict(for: draftConfig)
    }

    private func launchGateVerdict(for config: ComputeDraftConfig) -> ComputeLaunchGateVerdict {
        // Fail-closed: before toolchainReport is probed, never assume CLI/PySocks/Keyring/SSH are ready.
        // Validate invalid port draft without corrupting `draftConfig.localPort` to `0` on disk.
        var evaluatedConfig = config
        if let draftPortErr = portDraftValidationError {
            evaluatedConfig.localPort = (draftPortErr == .reservedByColab8080)
                ? ComputeDraftConfig.forbiddenColabRuntimePort
                : 0
        }
        let input = ComputeGateInput(
            config: evaluatedConfig,
            model: currentModelSpec,
            guards: guardsConfig,
            activeAccount: activeAccount,
            isNetworkOnline: isNetworkOnlineForCompute,
            requiresPySocksForProxy: requiresPySocksForProxy,
            hasPySocks: toolchainReport?.hasPySocks ?? false,
            isCLIToolchainAvailable: toolchainReport?.isColabCLIReady ?? false,
            isKeyringUnlocked: toolchainReport?.isKeyringAvailable ?? false,
            sshKeyStatus: toolchainReport?.sshKeyStatus ?? .missing,
            hasHFToken: hasHFToken
        )
        return ComputeLaunchGateEvaluator.evaluate(input)
    }

    public var hasConfigProblems: Bool {
        if case .hasProblems = preflightCheckMachine.readinessSummary {
            return true
        }
        if case .blocked(let reason) = launchGateVerdict {
            switch reason {
            case .cliToolchainUnavailable, .socks5MissingPySocks, .keyringLocked,
                 .noActiveAccount, .accountExpired, .sshKeyUnsupported, .missingHFToken:
                return true
            case .networkOffline, .invalidPort, .balanceUnknown, .balanceBelowFloor, .insufficientVRAM:
                return false
            }
        }
        return false
    }

    public var sidebarBadgeTone: StatusDotTone? {
        switch pipelineMachine.state {
        case .ready:
            return .green
        case .recoveringTunnel, .channelUnavailable:
            return .amber
        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling:
            return .amber
        case .sessionLost:
            return .red
        case .failed:
            return sniperMachine.state.isActive ? .amber : .red
        case .idle, .receipt:
            if sniperMachine.state.isActive {
                return .amber
            }
            if !orphanBannerMachine.endpoints.isEmpty || orphanBannerMachine.bannerPhase == .scanFailed {
                return .amber
            }
            return nil
        }
    }

    public var externalSessionsOrdered: [ColabServerSession] {
        orphanBannerMachine.endpoints.compactMap { endpoint in
            externalSessionsByEndpoint[endpoint] ?? ColabServerSession(
                endpoint: endpoint,
                sessionName: nil,
                accelerator: activeAllocationAccelerator,
                hardwareLabel: activeAllocationAccelerator?.cliFlagValue ?? "GPU",
                isHighMem: false,
                origin: .unnamedExternal,
                estimatedCUPerHour: (activeAllocationAccelerator ?? .t4).estimatedCUPerHour,
                ageMinutes: nil,
                accountID: activeAccount?.id ?? ""
            )
        }
    }

    public var externalTotalCUPerHour: Double {
        externalSessionsOrdered.reduce(0.0) { $0 + $1.estimatedCUPerHour }
    }

    public var localSSHAccessURLString: String {
        let port = activeTunnelHandle?.localPort ?? effectiveExecutionConfig.localPort
        let path = effectiveExecutionConfig.recipe.defaultEndpointPath
        return "http://127.0.0.1:\(port)\(path)"
    }

    public var activeCloudflareAccessURLString: String? {
        guard let pub = activePublicExposure else { return nil }
        var base = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") {
            base.removeLast()
        }
        guard !base.isEmpty else { return nil }
        let path = effectiveExecutionConfig.recipe.defaultEndpointPath
        return base + path
    }

    /// `true` when Local SSH is currently unavailable while the Cloudflare channel is active and serving.
    public var isUsingCloudflareAsPrimaryEndpoint: Bool {
        !tunnelMachine.isSSHConnected && tunnelMachine.isCloudflareActive && activeCloudflareAccessURLString != nil
    }

    public var effectiveAccessURLString: String {
        if tunnelMachine.isSSHConnected {
            return localSSHAccessURLString
        }
        if let cfURL = activeCloudflareAccessURLString, tunnelMachine.isCloudflareActive {
            return cfURL
        }
        return localSSHAccessURLString
    }

    public var effectiveRemainingSeconds: Int? {
        guard let deadline = watchdogDeadlineAt else { return nil }
        return max(0, Int(deadline.timeIntervalSinceNow))
    }

    public var currentRateCUPerHour: Double {
        (activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator).estimatedCUPerHour
    }

    public var installedCodingAgents: [CodingAgentKind] {
        CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.isInstalled == true }
    }

    public var importedCodingAgents: [CodingAgentKind] {
        CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .imported }
    }

    public var staleCodingAgents: [CodingAgentKind] {
        CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .staleNeedsCleanup }
    }

    public var hasStaleCodingAgentBindings: Bool {
        !pipelineMachine.isRunning && !staleCodingAgents.isEmpty
    }

    public var activeCodingAgentDescriptor: CodingAgentEndpointDescriptor? {
        let execConfig = effectiveExecutionConfig
        guard pipelineMachine.isRunning,
              !pipelineMachine.isChannelUnavailable,
              execConfig.recipe == .llm,
              let endpointID = pipelineMachine.activeEndpoint
        else {
            return nil
        }
        if !tunnelMachine.isSSHConnected,
           tunnelMachine.isCloudflareActive,
           let pub = activePublicExposure
        {
            var root = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
            while root.hasSuffix("/") {
                root.removeLast()
            }
            let alias = CodingAgentEndpointDescriptor.makeModelAlias(for: execConfig)
            let displayName = activeExecutionModelSpec?.displayName
                ?? execConfig.customModelRepoID?.split(separator: "/").last.map(String.init)
                ?? execConfig.modelID
            let contextWindow = CodingAgentEndpointDescriptor.recommendedContextWindow(
                measuredVRAMGB: activeMeasuredVRAMGB,
                accelerator: execConfig.accelerator
            )
            let maxTokens = CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: contextWindow)
            let reasoning = CodingAgentEndpointDescriptor.detectsReasoningSupport(
                modelID: execConfig.modelID,
                customModelRepoID: execConfig.customModelRepoID
            )
            return CodingAgentEndpointDescriptor(
                endpointID: endpointID,
                baseURLRoot: root,
                openAIBaseURL: "\(root)/v1",
                modelAlias: alias,
                modelDisplayName: displayName,
                contextWindow: contextWindow,
                maxTokens: maxTokens,
                supportsReasoning: reasoning
            )
        }
        let port = activeTunnelHandle?.localPort ?? execConfig.localPort
        return CodingAgentEndpointDescriptor.make(
            endpointID: endpointID,
            localPort: port,
            config: execConfig,
            modelSpec: activeExecutionModelSpec,
            measuredVRAMGB: activeMeasuredVRAMGB
        )
    }

    public var codexLaunchCommand: String {
        "codex -p \(CodingAgentEndpointDescriptor.codexProfileName)"
    }

    // MARK: - Bootstrap, Persistence & Refresh

    private struct PersistedArmedSniperState: Codable, Sendable, Equatable {
        var schedule: SniperWindowSchedule
        var cadence: SniperCadence
        var candidates: [SniperCandidate]
        var maxAttempts: Int
        var keepMacAwake: Bool
        var windowStartAt: Date
        var windowEndAt: Date
        var confirmedUnknownVRAM: Bool
    }

    private struct LossyDecodable<Element: Decodable>: Decodable {
        let value: Element?

        init(from decoder: any Decoder) throws {
            self.value = try? Element(from: decoder)
        }
    }

    private struct ComputePersistedState: Codable, Sendable {
        var draftConfig: ComputeDraftConfig
        var guardsConfig: ComputeGuardsConfig
        var artifactSyncConfig: ComputeArtifactSyncConfig
        var recentRuns: [ComputeRunHistoryEntry]
        var agentPreferences: CodingAgentBindingPreferences
        var savedCustomModels: [ComputeCustomModelEntry]
        var favoriteModelKeys: [String]
        var customModelMetadataCache: [String: ComputeModelSpec]
        var autoRetryOnAllocationFailure: Bool
        var sniperScheduleConfig: SniperScheduleConfig
        var sniperTelemetry: SniperTelemetryRingBuffer
        var armedSniperState: PersistedArmedSniperState?

        private enum CodingKeys: String, CodingKey {
            case draftConfig
            case guardsConfig
            case artifactSyncConfig
            case recentRuns
            case agentPreferences
            case savedCustomModels
            case favoriteModelKeys
            case customModelMetadataCache
            case autoRetryOnAllocationFailure
            case autoRetryInterval
            case sniperScheduleConfig
            case sniperTelemetry
            case armedSniperState
        }

        init(
            draftConfig: ComputeDraftConfig,
            guardsConfig: ComputeGuardsConfig,
            artifactSyncConfig: ComputeArtifactSyncConfig,
            recentRuns: [ComputeRunHistoryEntry],
            agentPreferences: CodingAgentBindingPreferences,
            savedCustomModels: [ComputeCustomModelEntry],
            favoriteModelKeys: [String],
            customModelMetadataCache: [String: ComputeModelSpec] = [:],
            autoRetryOnAllocationFailure: Bool,
            sniperScheduleConfig: SniperScheduleConfig,
            sniperTelemetry: SniperTelemetryRingBuffer,
            armedSniperState: PersistedArmedSniperState?
        ) {
            self.draftConfig = draftConfig
            self.guardsConfig = guardsConfig
            self.artifactSyncConfig = artifactSyncConfig
            self.recentRuns = recentRuns
            self.agentPreferences = agentPreferences
            self.savedCustomModels = savedCustomModels
            self.favoriteModelKeys = favoriteModelKeys
            self.customModelMetadataCache = customModelMetadataCache
            self.autoRetryOnAllocationFailure = autoRetryOnAllocationFailure
            self.sniperScheduleConfig = sniperScheduleConfig
            self.sniperTelemetry = sniperTelemetry
            self.armedSniperState = armedSniperState
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.draftConfig = try container.decode(ComputeDraftConfig.self, forKey: .draftConfig)
            self.guardsConfig = try container.decode(ComputeGuardsConfig.self, forKey: .guardsConfig)
            self.artifactSyncConfig = try container.decodeIfPresent(
                ComputeArtifactSyncConfig.self,
                forKey: .artifactSyncConfig
            ) ?? ComputeArtifactSyncConfig()
            self.recentRuns = try container.decodeIfPresent([ComputeRunHistoryEntry].self, forKey: .recentRuns) ?? []
            self.agentPreferences = try container.decodeIfPresent(
                CodingAgentBindingPreferences.self,
                forKey: .agentPreferences
            ) ?? CodingAgentBindingPreferences()
            if let lossyCustoms = try? container.decodeIfPresent(
                [LossyDecodable<ComputeCustomModelEntry>].self,
                forKey: .savedCustomModels
            ) {
                self.savedCustomModels = lossyCustoms.compactMap(\.value)
            } else {
                self.savedCustomModels = []
            }
            self.favoriteModelKeys = try container.decodeIfPresent(
                [String].self,
                forKey: .favoriteModelKeys
            ) ?? []
            if let lossyCache = try? container.decodeIfPresent(
                [String: LossyDecodable<ComputeModelSpec>].self,
                forKey: .customModelMetadataCache
            ) {
                var validCache: [String: ComputeModelSpec] = [:]
                for (rawKey, wrapped) in lossyCache {
                    guard let spec = wrapped.value,
                          let normalizedKey = ComputeCustomModelEntry.normalizedRepoID(rawKey)
                    else {
                        continue
                    }
                    validCache[normalizedKey] = spec
                }
                self.customModelMetadataCache = validCache
            } else {
                self.customModelMetadataCache = [:]
            }
            self.autoRetryOnAllocationFailure = try container.decodeIfPresent(
                Bool.self,
                forKey: .autoRetryOnAllocationFailure
            ) ?? false
            if let decodedSchedule = try container.decodeIfPresent(SniperScheduleConfig.self, forKey: .sniperScheduleConfig) {
                self.sniperScheduleConfig = decodedSchedule
            } else if let legacyInt = try? container.decodeIfPresent(Int.self, forKey: .autoRetryInterval) {
                let migratedCadence: SniperCadence = if legacyInt <= 30 {
                    .balanced
                } else if legacyInt <= 60 {
                    .steady
                } else {
                    .conservative
                }
                self.sniperScheduleConfig = SniperScheduleConfig(cadence: migratedCadence)
            } else if let legacyInterval = try? container.decodeIfPresent(String.self, forKey: .autoRetryInterval) {
                let migratedCadence: SniperCadence = switch legacyInterval {
                case "seconds30", "30": .balanced
                case "minute1", "60": .steady
                default: .conservative
                }
                self.sniperScheduleConfig = SniperScheduleConfig(cadence: migratedCadence)
            } else {
                self.sniperScheduleConfig = SniperScheduleConfig()
            }
            self.sniperTelemetry = try container.decodeIfPresent(
                SniperTelemetryRingBuffer.self,
                forKey: .sniperTelemetry
            ) ?? SniperTelemetryRingBuffer()
            self.armedSniperState = try container.decodeIfPresent(
                PersistedArmedSniperState.self,
                forKey: .armedSniperState
            )
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(draftConfig, forKey: .draftConfig)
            try container.encode(guardsConfig, forKey: .guardsConfig)
            try container.encode(artifactSyncConfig, forKey: .artifactSyncConfig)
            try container.encode(recentRuns, forKey: .recentRuns)
            try container.encode(agentPreferences, forKey: .agentPreferences)
            try container.encode(savedCustomModels, forKey: .savedCustomModels)
            try container.encode(favoriteModelKeys, forKey: .favoriteModelKeys)
            try container.encode(customModelMetadataCache, forKey: .customModelMetadataCache)
            try container.encode(autoRetryOnAllocationFailure, forKey: .autoRetryOnAllocationFailure)
            try container.encode(sniperScheduleConfig, forKey: .sniperScheduleConfig)
            try container.encode(sniperTelemetry, forKey: .sniperTelemetry)
            try container.encodeIfPresent(armedSniperState, forKey: .armedSniperState)
        }
    }

    public func bootstrapIfNeeded() async {
        guard !hasBootstrappedOnce else { return }
        if let existing = activeBootstrapTask {
            await withTaskCancellationHandler {
                await existing.value
            } onCancel: {
                existing.cancel()
            }
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.loadPersistedStateIfEnabled()
            guard !Task.isCancelled else { return }
            await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
            guard !Task.isCancelled else { return }
            await self.refreshEnvironmentSnapshot()
            guard !Task.isCancelled else { return }
            if self.pipelineMachine.state == .idle {
                await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: true)
            }
            guard !Task.isCancelled else { return }
            self.hasBootstrappedOnce = true
            if self._sniperMachine.state.isActive {
                self.reconcileSniperClock(now: self.clockProvider())
            }
        }
        activeBootstrapTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if activeBootstrapTask == task {
            activeBootstrapTask = nil
        }
    }

    /// Invoked by `HimalayaDesktopApp` once `proxyHubViewModel.bootstrap()` finishes synchronizing
    /// the lock-mirrored `ProxyConfig`. Eliminates the startup race when a user switches to the
    /// Compute tab before proxy bootstrap completes.
    public func syncAfterProxyBootstrap() async {
        if let inFlight = activeBootstrapTask {
            inFlight.cancel()
            activeBootstrapTask = nil
            hasBootstrappedOnce = false
            await bootstrapIfNeeded()
            return
        }
        if hasBootstrappedOnce {
            invalidateCheckItem(.proxy)
            invalidateCheckItem(.cliToolchain)
            await refreshEnvironmentSnapshot()
            prefetchMissingCustomModelMetadata(for: effectiveExecutionConfig.recipe)
        } else {
            await bootstrapIfNeeded()
        }
    }

    /// Invoked by `HimalayaDesktopApp` when `ProxyHubViewModel.onConfigChanged` fires.
    /// Invalidates `.proxy`/`.cliToolchain` checks and refreshes the toolchain snapshot (invalidating cache).
    public func handleProxyConfigChanged() {
        invalidateCheckItem(.proxy)
        invalidateCheckItem(.cliToolchain)
        proxyRefreshTask?.cancel()
        proxyRefreshGeneration &+= 1
        let gen = proxyRefreshGeneration
        let needsPySocks = requiresPySocksForProxy
        proxyRefreshTask = Task { [weak self] in
            guard let self else { return }
            let report = try? await self.backend.inspectToolchain(requiresPySocks: needsPySocks)
            guard !Task.isCancelled, self.proxyRefreshGeneration == gen else { return }
            if let report {
                self.toolchainReport = report
            }
            self.prefetchMissingCustomModelMetadata(for: self.effectiveExecutionConfig.recipe)
        }
    }

    private func loadPersistedStateIfEnabled() async {
        guard enableIO, !hasLoadedPersistedState else { return }
        let fileURL = paths.computeHistoryFileURL
        let result = await Task.detached(priority: .userInitiated) { () -> Result<ComputePersistedState?, any Error> in
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return .success(nil)
            }
            return Result {
                try AtomicFileStore.readJSON(ComputePersistedState.self, from: fileURL)
            }
        }.value
        guard !Task.isCancelled else { return }
        hasLoadedPersistedState = true
        switch result {
        case .success(let loaded?):
            isRestoringPersistedState = true
            draftConfig = loaded.draftConfig
            guardsConfig = loaded.guardsConfig
            artifactSyncConfig = loaded.artifactSyncConfig
            recentRuns = Array(loaded.recentRuns.prefix(12))
            agentPreferences = loaded.agentPreferences
            savedCustomModels = Self.deduplicatedCustomModels(loaded.savedCustomModels)
            favoriteModelKeys = Self.deduplicatedStrings(loaded.favoriteModelKeys)
            var restoredMetadata: [String: ComputeModelSpec] = [:]
            for (repoID, spec) in loaded.customModelMetadataCache where Self.hasUsefulCustomMetadata(spec) {
                restoredMetadata[repoID] = spec
            }
            customModelsByID = restoredMetadata
            immediateAutoRetryEnabled = loaded.autoRetryOnAllocationFailure
            sniperScheduleConfig = loaded.sniperScheduleConfig
            sniperTelemetry = loaded.sniperTelemetry
            portInputDraft = String(draftConfig.localPort)
            isRestoringPersistedState = false

            prefetchMissingCustomModelMetadata(for: draftConfig.recipe)

            if let armed = loaded.armedSniperState, !armed.candidates.isEmpty {
                let now = clockProvider()
                let gen = _sniperMachine.nextGeneration
                let rem = max(1, Int(ceil(armed.windowStartAt.timeIntervalSince(now))))
                _sniperMachine = ComputeSniperMachine(
                    state: .armed(
                        generation: gen,
                        schedule: armed.schedule,
                        cadence: armed.cadence,
                        candidates: armed.candidates,
                        maxAttempts: armed.maxAttempts,
                        keepMacAwake: armed.keepMacAwake,
                        windowStartAt: armed.windowStartAt,
                        windowEndAt: armed.windowEndAt,
                        remainingToStartSeconds: rem
                    ),
                    nextGeneration: gen &+ 1
                )
                sniperConfirmedUnknownVRAM = armed.confirmedUnknownVRAM
                telemetry.sniperRemainingSeconds = _sniperMachine.state.remainingSeconds
                sniperPhaseRevision &+= 1

                // Fail-closed reconciliation on launch/restore:
                // - If now >= windowEndAt: immediately expire `.once` or roll `.daily` to tomorrow (never launch outside window).
                // - If now < windowStartAt: arm tick timer + system activity assertion while awaiting window open.
                // - If inside active window: defer launch until environment snapshot finishes (or launch now if already loaded).
                if now >= armed.windowEndAt || (accounts.first != nil && toolchainReport != nil) {
                    reconcileSniperClock(now: now)
                } else if now < armed.windowStartAt {
                    let actMode: SystemActivityAssertionMode = armed.keepMacAwake ? .preventAppNapAndIdleSleep : .preventAppNap
                    applySniperEffects([.updateActivityMode(actMode), .startTickTimer(generation: gen)])
                }
            }
        case .success(nil):
            break
        case .failure(let error):
            isRestoringPersistedState = false
            logCompute(.warning, "Failed to load persisted compute state: \(error)")
        }
    }

    private func schedulePersistState() {
        guard enableIO else { return }
        hasPendingPersist = true
        persistDebounceTask?.cancel()
        persistDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.persistDebounceTask = nil
            self.enqueuePersistStateNow()
        }
    }

    private func currentPersistedArmedSniperState() -> PersistedArmedSniperState? {
        guard case .armed(
            _,
            let schedule,
            let cadence,
            let candidates,
            let maxAttempts,
            let keepMacAwake,
            let windowStartAt,
            let windowEndAt,
            _
        ) = _sniperMachine.state else {
            return nil
        }
        return PersistedArmedSniperState(
            schedule: schedule,
            cadence: cadence,
            candidates: candidates,
            maxAttempts: maxAttempts,
            keepMacAwake: keepMacAwake,
            windowStartAt: windowStartAt,
            windowEndAt: windowEndAt,
            confirmedUnknownVRAM: sniperConfirmedUnknownVRAM
        )
    }

    private func enqueuePersistStateNow() {
        guard enableIO, hasPendingPersist else { return }
        hasPendingPersist = false
        let sanitizedMetadataCache = customModelsByID.filter { _, spec in
            Self.hasUsefulCustomMetadata(spec)
        }
        let snapshot = ComputePersistedState(
            draftConfig: draftConfig,
            guardsConfig: guardsConfig,
            artifactSyncConfig: artifactSyncConfig,
            recentRuns: Array(recentRuns.prefix(12)),
            agentPreferences: agentPreferences,
            savedCustomModels: savedCustomModels,
            favoriteModelKeys: favoriteModelKeys,
            customModelMetadataCache: sanitizedMetadataCache,
            autoRetryOnAllocationFailure: immediateAutoRetryEnabled,
            sniperScheduleConfig: sniperScheduleConfig,
            sniperTelemetry: sniperTelemetry,
            armedSniperState: currentPersistedArmedSniperState()
        )
        let targetPaths = paths
        let historyURL = paths.computeHistoryFileURL
        let capturedLogCenter = logCenter
        persistenceQueue.enqueue {
            do {
                try targetPaths.ensureComputeDirectories()
                try AtomicFileStore.writeJSON(snapshot, to: historyURL, permissions: 0o600)
            } catch {
                capturedLogCenter.log(
                    .warning,
                    category: .compute,
                    source: "Compute",
                    "Failed to persist compute state: \(error.localizedDescription)"
                )
            }
        }
    }

    private func flushPendingPersistence() async {
        persistDebounceTask?.cancel()
        persistDebounceTask = nil
        if hasPendingPersist {
            enqueuePersistStateNow()
        }
        await persistenceQueue.flush()
    }

    public func flushPersistenceForTesting() async {
        await flushPendingPersistence()
    }

    public func adoptExistingKeyringAccount() {
        Task { [weak self] in
            guard let self else { return }
            do {
                if let adopted = try await self.backend.adoptActiveKeyringAccount() {
                    self.accounts = (try? await self.backend.listAccounts()) ?? [adopted]
                    self.invalidateCheckItem(.account)
                    self.configCenterInlineError = nil
                    HimalayaHaptics.success()
                    await self.refreshUsageAndSessions(for: adopted.id)
                    self.triggerConfigCheckRefreshIfIdle()
                }
            } catch {
                self.configCenterInlineError = self.makeInlineError(for: error)
                self.logCompute(.warning, "Adopt keyring account failed: \(error)")
            }
        }
    }

    public func refreshEnvironmentSnapshot() async {
        envRefreshGeneration &+= 1
        let gen = envRefreshGeneration
        do {
            var loadedAccounts = try await backend.listAccounts()
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            if loadedAccounts.isEmpty,
               let adopted = try? await backend.adoptActiveKeyringAccount()
            {
                guard !Task.isCancelled, envRefreshGeneration == gen else { return }
                loadedAccounts = (try? await backend.listAccounts()) ?? [adopted]
            }
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            accounts = loadedAccounts
            if let metaList = try? await backend.loadSecretMetadata() {
                guard !Task.isCancelled, envRefreshGeneration == gen else { return }
                var map: [ComputeSecretKind: ComputeSecretMetadata] = [:]
                for item in metaList {
                    map[item.kind] = item
                }
                secretMetadata = map
            }
            let report = try? await backend.inspectToolchain(requiresPySocks: requiresPySocksForProxy)
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            toolchainReport = report
            cancelAllCheckTasks()
            lastConfigCheckedAt = nil
            let resetEffects = preflightCheckMachine.transition(.reset(hasCloudflareToken: hasCFToken))
            applyCheckEffects(resetEffects)
            if activeRoute == .configCenter {
                triggerConfigCheckRefreshIfIdle()
            }

            if let active = activeAccount {
                await refreshUsageAndSessions(for: active.id)
            } else {
                applyOrphanEffects(orphanBannerMachine.transition(.accountSignedOut))
            }
        } catch {
            logCompute(.warning, "Failed to refresh compute environment: \(error)")
        }
    }

    /// Triggers an on-demand usage & session refresh for the active Google Colab account
    /// (used by the `.balanceUnknown` quick-fix button to unblock launch after syncing CU balance).
    public func refreshUsageAndSessions() {
        guard let accountID = activeAccount?.id else { return }
        manualUsageRefreshTask?.cancel()
        manualUsageRefreshTask = Task { [weak self] in
            await self?.refreshUsageAndSessions(for: accountID)
        }
    }

    public func refreshUsageAndSessions(for accountID: String) async {
        usageRefreshGeneration &+= 1
        let gen = usageRefreshGeneration
        usageRefreshPhase = .refreshing
        defer {
            if usageRefreshGeneration == gen {
                usageRefreshPhase = .idle
            }
        }
        var detectedOAuthRequired = false

        do {
            let usage = try await backend.fetchUsage(accountID: accountID)
            guard !Task.isCancelled,
                  usageRefreshGeneration == gen,
                  activeAccount?.id == accountID
            else { return }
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

        guard !Task.isCancelled,
              usageRefreshGeneration == gen,
              activeAccount?.id == accountID
        else { return }

        do {
            let sessions = try await backend.listServerSessions(accountID: accountID)
            guard !Task.isCancelled,
                  usageRefreshGeneration == gen,
                  activeAccount?.id == accountID
            else { return }
            for session in sessions where session.origin == .managedByHimalaya {
                managedSessionCacheByEndpoint[session.endpoint] = session
            }

            // App restart recovery: if idle and a Himalaya-managed session is still alive (not detached by user),
            // exclude it from external banner and seamlessly reattach via `.appRestartRecovery`.
            var recoveredManagedSession: ColabServerSession?
            if pipelineMachine.state == .idle {
                recoveredManagedSession = sessions.first {
                    $0.origin == .managedByHimalaya && !detachedManagedEndpoints.contains($0.endpoint)
                }
            }

            let excludedEndpoint = recoveredManagedSession?.endpoint ?? pipelineMachine.activeEndpoint
            let externals = sessions.filter { $0.endpoint != excludedEndpoint }
            var map: [String: ColabServerSession] = [:]
            for session in externals {
                map[session.endpoint] = session
            }
            externalSessionsByEndpoint = map
            let effects = orphanBannerMachine.transition(.sessionsRefreshed(endpoints: externals.map(\.endpoint)))
            applyOrphanEffects(effects)

            if let managed = recoveredManagedSession {
                activeSessionName = managed.sessionName
                activeAllocationAccelerator = managed.accelerator ?? draftConfig.accelerator
                let reattachEffects = pipelineMachine.transition(
                    .startReattach(endpoint: managed.endpoint, origin: .appRestartRecovery)
                )
                applyPipelineEffects(reattachEffects)
            }
        } catch let err as ComputeBackendError where err == .oauthAuthorizationRequired {
            detectedOAuthRequired = true
            guard !Task.isCancelled,
                  usageRefreshGeneration == gen,
                  activeAccount?.id == accountID
            else { return }
            let effects = orphanBannerMachine.transition(.scanFailed)
            applyOrphanEffects(effects)
            logCompute(.warning, "External session scan requires OAuth re-authorization")
        } catch {
            guard !Task.isCancelled,
                  usageRefreshGeneration == gen,
                  activeAccount?.id == accountID
            else { return }
            let effects = orphanBannerMachine.transition(.scanFailed)
            applyOrphanEffects(effects)
            logCompute(.warning, "External session scan failed (fail-closed): \(error)")
        }

        if detectedOAuthRequired,
           !Task.isCancelled,
           usageRefreshGeneration == gen,
           activeAccount?.id == accountID
        {
            if let refreshedAccounts = try? await backend.listAccounts(),
               !Task.isCancelled,
               usageRefreshGeneration == gen
            {
                accounts = refreshedAccounts
            } else if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].isExpired = true
            }
            invalidateCheckItem(.account)
        }
    }

    // MARK: - Draft Editing (Optimistic Local Preferences)

    public var selectedRecipe: ComputeRecipe {
        get { draftConfig.recipe }
        set {
            guard newValue != draftConfig.recipe else { return }
            selectRecipe(newValue)
        }
    }

    public func selectRecipe(_ recipe: ComputeRecipe) {
        guard !pipelineMachine.isBusy else { return }
        cancelSniper()
        HimalayaHaptics.snap()
        draftConfig = ComputeDraftConfig.defaultConfig(for: recipe, guards: guardsConfig)
        portInputDraft = String(draftConfig.localPort)
        footerNotice = .none
    }

    public func selectAccelerator(_ gpu: ColabAccelerator) {
        guard !pipelineMachine.isBusy else { return }
        cancelSniper()
        draftConfig.accelerator = gpu
        if !gpu.supports80GBStrictFilter {
            draftConfig.require80GB = false
        }
        if !gpu.supportsHighMem {
            draftConfig.requestHighMem = false
        }
        footerNotice = .none
    }

    public func setRequire80GB(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.require80GB = draftConfig.accelerator.supports80GBStrictFilter && enabled
    }

    public func setRequestHighMem(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.requestHighMem = draftConfig.accelerator.effectiveHighMemFlag(requested: enabled)
    }

    public func setMountDrive(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.mountDrive = enabled
        if !enabled {
            draftConfig.saveBeforeShutdown = false
        }
    }

    public func selectBuiltInModel(_ model: ComputeModelSpec) {
        guard !pipelineMachine.isBusy else { return }
        cancelSniper()
        draftConfig.modelID = model.id
        draftConfig.customModelRepoID = nil
        footerNotice = .none
    }

    public func selectCustomModelRepo(_ repoID: String) {
        guard !pipelineMachine.isBusy else { return }
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelSniper()
        draftConfig.customModelRepoID = trimmed
        if draftConfig.recipe != .notebook,
           let entry = ComputeCustomModelEntry(recipe: draftConfig.recipe, repoID: trimmed),
           !savedCustomModels.contains(where: { $0.recipe == entry.recipe && $0.repoID == entry.repoID })
        {
            savedCustomModels.insert(entry, at: 0)
            schedulePersistState()
        }
        footerNotice = .none
        fetchMetadataForCustomRepo(trimmed)
    }

    // MARK: - Saved Custom Models & Favorites

    public func savedCustomModels(for recipe: ComputeRecipe) -> [ComputeCustomModelEntry] {
        savedCustomModels.filter { $0.recipe == recipe }
    }

    public func customModelEntry(repoID: String, recipe: ComputeRecipe) -> ComputeCustomModelEntry? {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        return savedCustomModels.first { $0.recipe == recipe && $0.repoID == trimmed }
    }

    public func isFavoriteBuiltInModel(_ modelID: String) -> Bool {
        favoriteModelKeys.contains(ComputeModelFavoriteKey.builtIn(modelID))
    }

    public func isFavoriteCustomModel(repoID: String, recipe: ComputeRecipe) -> Bool {
        favoriteModelKeys.contains(ComputeModelFavoriteKey.custom(recipe: recipe, repoID: repoID))
    }

    @discardableResult
    public func addCustomModel(
        repoID: String,
        displayName: String? = nil,
        recipe: ComputeRecipe? = nil,
        selectImmediately: Bool = true,
        markFavorite: Bool = false
    ) -> ComputeCustomModelEntry? {
        let targetRecipe = recipe ?? draftConfig.recipe
        guard let entry = ComputeCustomModelEntry(
            recipe: targetRecipe,
            repoID: repoID,
            displayName: displayName
        ) else {
            return nil
        }

        if let existingIndex = savedCustomModels.firstIndex(where: { $0.recipe == targetRecipe && $0.repoID == entry.repoID }) {
            let trimmedCustomName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedCustomName.isEmpty {
                savedCustomModels[existingIndex].displayName = trimmedCustomName
            }
        } else {
            savedCustomModels.insert(entry, at: 0)
        }

        if markFavorite {
            let favKey = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: entry.repoID)
            if !favoriteModelKeys.contains(favKey) {
                favoriteModelKeys.insert(favKey, at: 0)
            }
        }

        schedulePersistState()

        if selectImmediately && !pipelineMachine.isBusy && targetRecipe == draftConfig.recipe {
            cancelSniper()
            draftConfig.customModelRepoID = entry.repoID
            footerNotice = .none
            fetchMetadataForCustomRepo(entry.repoID)
        }

        return customModelEntry(repoID: entry.repoID, recipe: targetRecipe) ?? entry
    }

    public func removeCustomModel(repoID: String, recipe: ComputeRecipe) {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        let previousCount = savedCustomModels.count
        savedCustomModels.removeAll { $0.recipe == recipe && $0.repoID == trimmed }
        let favKey = ComputeModelFavoriteKey.custom(recipe: recipe, repoID: trimmed)
        favoriteModelKeys.removeAll { $0 == favKey }
        if !pipelineMachine.isBusy && draftConfig.recipe == recipe && draftConfig.customModelRepoID == trimmed {
            draftConfig.customModelRepoID = nil
        }
        let stillReferenced = (draftConfig.customModelRepoID == trimmed)
            || (activeExecutionConfig?.customModelRepoID == trimmed)
            || savedCustomModels.contains(where: { $0.repoID == trimmed })
        if !stillReferenced {
            customModelLookupTasks.removeValue(forKey: trimmed)?.cancel()
            customModelsByID.removeValue(forKey: trimmed)
        }
        if savedCustomModels.count != previousCount {
            schedulePersistState()
        }
    }

    public func toggleFavoriteBuiltInModel(_ modelID: String) {
        let key = ComputeModelFavoriteKey.builtIn(modelID)
        if let idx = favoriteModelKeys.firstIndex(of: key) {
            favoriteModelKeys.remove(at: idx)
        } else {
            favoriteModelKeys.insert(key, at: 0)
        }
        schedulePersistState()
    }

    public func toggleFavoriteCustomModel(
        repoID: String,
        displayName: String? = nil,
        recipe: ComputeRecipe? = nil
    ) {
        let targetRecipe = recipe ?? draftConfig.recipe
        guard let normalized = ComputeCustomModelEntry.normalizedRepoID(repoID),
              targetRecipe != .notebook
        else {
            return
        }
        let key = ComputeModelFavoriteKey.custom(recipe: targetRecipe, repoID: normalized)
        if let idx = favoriteModelKeys.firstIndex(of: key) {
            favoriteModelKeys.remove(at: idx)
            schedulePersistState()
        } else {
            if !savedCustomModels.contains(where: { $0.recipe == targetRecipe && $0.repoID == normalized }),
               let entry = ComputeCustomModelEntry(recipe: targetRecipe, repoID: normalized, displayName: displayName)
            {
                savedCustomModels.insert(entry, at: 0)
            }
            favoriteModelKeys.insert(key, at: 0)
            schedulePersistState()
            ensureCustomModelMetadataLoaded(repoID: normalized, recipe: targetRecipe)
        }
    }

    public func ensureCustomModelMetadataLoaded(repoID: String, recipe: ComputeRecipe? = nil) {
        guard let normalized = ComputeCustomModelEntry.normalizedRepoID(repoID) else { return }
        if let existing = customModelsByID[normalized], Self.hasCompleteEnoughVRAMMetadata(existing) {
            return
        }
        fetchMetadataForCustomRepo(normalized, recipe: recipe ?? effectiveExecutionConfig.recipe)
    }

    /// Prefetches missing VRAM metadata for the currently selected custom model and saved/favorited custom models
    /// without cancelling sibling lookups or clobbering last-known-good persisted metadata.
    public func prefetchMissingCustomModelMetadata(for recipe: ComputeRecipe? = nil) {
        let targetRecipe = recipe ?? effectiveExecutionConfig.recipe
        guard targetRecipe != .notebook else { return }

        var candidateRepos: [String] = []
        if let activeCustom = effectiveExecutionConfig.customModelRepoID,
           let normalized = ComputeCustomModelEntry.normalizedRepoID(activeCustom)
        {
            candidateRepos.append(normalized)
        }
        if let draftCustom = draftConfig.customModelRepoID,
           let normalized = ComputeCustomModelEntry.normalizedRepoID(draftCustom),
           !candidateRepos.contains(normalized)
        {
            candidateRepos.append(normalized)
        }
        for entry in savedCustomModels(for: targetRecipe) where isFavoriteCustomModel(repoID: entry.repoID, recipe: targetRecipe) {
            if !candidateRepos.contains(entry.repoID) {
                candidateRepos.append(entry.repoID)
            }
        }
        for entry in savedCustomModels(for: targetRecipe) where !candidateRepos.contains(entry.repoID) {
            candidateRepos.append(entry.repoID)
        }

        // Bound background fan-out to avoid bursty HF API traffic on launch/popover open.
        for repoID in candidateRepos.prefix(8) {
            ensureCustomModelMetadataLoaded(repoID: repoID, recipe: targetRecipe)
        }
    }

    private static func hasUsefulCustomMetadata(_ spec: ComputeModelSpec) -> Bool {
        let hasValidWeight = spec.weightsGBByQuant?.values.contains(where: { $0.isFinite && $0 > 0 }) ?? false
        let hasValidKV = spec.kvCacheGB.map { $0.isFinite && $0 >= 0 } ?? false
        return hasValidWeight || hasValidKV || spec.requiresHFToken
    }

    private static func hasCompleteEnoughVRAMMetadata(_ spec: ComputeModelSpec) -> Bool {
        let hasValidWeight = spec.weightsGBByQuant?.values.contains(where: { $0.isFinite && $0 > 0 }) ?? false
        let hasValidKV = spec.kvCacheGB.map { $0.isFinite && $0 >= 0 } ?? false
        return hasValidWeight && hasValidKV
    }

    private static func sanitizedWeights(_ raw: [QuantizationPreset: Double]?) -> [QuantizationPreset: Double]? {
        guard let raw else { return nil }
        let filtered = raw.filter { _, value in value.isFinite && value > 0 }
        return filtered.isEmpty ? nil : filtered
    }

    private func fetchMetadataForCustomRepo(_ repoID: String, recipe: ComputeRecipe? = nil) {
        guard let normalized = ComputeCustomModelEntry.normalizedRepoID(repoID) else { return }
        if customModelLookupTasks[normalized] != nil {
            return
        }
        let targetRecipe = recipe ?? draftConfig.recipe
        let task = Task { [weak self] in
            defer {
                self?.customModelLookupTasks.removeValue(forKey: normalized)
            }
            guard let self else { return }
            if let fetched = try? await self.backend.fetchHFModelMetadata(repoID: normalized) {
                guard !Task.isCancelled else { return }
                let fetchedWeights = Self.sanitizedWeights(fetched.weightsGBByQuant)
                let fetchedKV = fetched.kvCacheGB.flatMap { ($0.isFinite && $0 >= 0) ? $0 : nil }
                let hasFetchedSignal = (fetchedWeights != nil) || (fetchedKV != nil) || fetched.isGated

                // Graceful degradation & anti-negative-cache: NEVER overwrite last-known-good metadata
                // or cache an empty degraded response when offline / before proxy bootstrap completes.
                guard hasFetchedSignal else { return }

                let existing = self.customModelsByID[normalized]
                let mergedWeights = fetchedWeights ?? existing?.weightsGBByQuant
                let mergedKV = fetchedKV ?? existing?.kvCacheGB
                let friendlyName = self.customModelEntry(repoID: normalized, recipe: targetRecipe)?.displayName
                    ?? ComputeCustomModelEntry.defaultDisplayName(for: normalized)
                let updatedSpec = ComputeModelSpec(
                    id: normalized,
                    recipe: targetRecipe,
                    displayName: friendlyName,
                    hfRepoID: normalized,
                    requiresHFToken: fetched.isGated,
                    weightsGBByQuant: mergedWeights,
                    kvCacheGB: mergedKV
                )
                if self.customModelsByID[normalized] != updatedSpec {
                    self.customModelsByID[normalized] = updatedSpec
                    self.schedulePersistState()
                }
            }
        }
        customModelLookupTasks[normalized] = task
    }

    private static func deduplicatedCustomModels(_ entries: [ComputeCustomModelEntry]) -> [ComputeCustomModelEntry] {
        var seen = Set<String>()
        var result: [ComputeCustomModelEntry] = []
        for entry in entries where seen.insert(entry.id).inserted {
            result.append(entry)
        }
        return result
    }

    private static func deduplicatedStrings(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items where !item.isEmpty && seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }

    public func selectQuantization(_ preset: QuantizationPreset) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.quantization = preset
    }

    public func updateHFModelSearchQuery(_ rawQuery: String, debounceMs: Int = 250, limit: Int = 6) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        hfSearchQuery = trimmed
        hfSearchTask?.cancel()
        hfSearchTask = nil
        hfSearchGeneration &+= 1
        let gen = hfSearchGeneration

        guard draftConfig.recipe == .llm, trimmed.count >= 2 else {
            hfSearchResults = []
            isSearchingHFModels = false
            hfSearchError = nil
            return
        }

        isSearchingHFModels = true
        hfSearchError = nil

        hfSearchTask = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled, let self, self.hfSearchGeneration == gen else { return }
            do {
                let items = try await self.backend.searchHFModels(query: trimmed, limit: limit)
                guard !Task.isCancelled, self.hfSearchGeneration == gen else { return }
                self.hfSearchResults = items
                self.isSearchingHFModels = false
                self.hfSearchError = nil
            } catch let err as ComputeBackendError where err == .cancelled {
                guard self.hfSearchGeneration == gen else { return }
                self.isSearchingHFModels = false
            } catch is CancellationError {
                guard self.hfSearchGeneration == gen else { return }
                self.isSearchingHFModels = false
            } catch {
                guard !Task.isCancelled, self.hfSearchGeneration == gen else { return }
                self.hfSearchResults = []
                self.isSearchingHFModels = false
                self.hfSearchError = self.l10nProvider().computeBackendErrorMessage(
                    (error as? ComputeBackendError) ?? .backendFailure(code: "hf_search_failed")
                )
            }
        }
    }

    public func clearHFModelSearch() {
        hfSearchTask?.cancel()
        hfSearchTask = nil
        hfSearchGeneration &+= 1
        hfSearchQuery = ""
        hfSearchResults = []
        isSearchingHFModels = false
        hfSearchError = nil
    }

    public func updatePortInputDraft(_ raw: String) {
        guard !pipelineMachine.isBusy else { return }
        portInputDraft = raw
        portDebounceTask?.cancel()
        portDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(ComputeStageUXMachine.portInputDebounceMs))
            guard !Task.isCancelled, let self else { return }
            self.commitPortDraft()
        }
    }

    public func commitPortDraft() {
        portDebounceTask?.cancel()
        portDebounceTask = nil
        guard !pipelineMachine.isBusy else { return }
        let trimmed = portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = Int(trimmed), ComputeDraftConfig.validatePort(parsed) == nil {
            draftConfig.localPort = parsed
        }
    }

    public func setCloudflareEnabled(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.enableCloudflareTunnel = enabled
    }

    public func setCloudflareExposureMinutes(_ minutes: Int) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.cloudflareExposureMinutes = minutes
    }

    public func setIdleShutdownMinutes(_ minutes: Int) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.idleShutdownMinutes = minutes
    }

    public func setSaveBeforeShutdown(_ enabled: Bool) {
        guard !pipelineMachine.isBusy else { return }
        draftConfig.saveBeforeShutdown = draftConfig.mountDrive && enabled
    }

    public func loadRecentRun(_ entry: ComputeRunHistoryEntry) {
        guard !pipelineMachine.isBusy, entry.canLoadIntoComposer else { return }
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
            case .startWindowedSniper:
                pendingUnknownVRAMAction = .startRun
                startWindowedSniper(confirmUnknownVRAM: true)
                return
            case .startImmediateSniper:
                pendingUnknownVRAMAction = .startRun
                startImmediateSniper(confirmUnknownVRAM: true)
                return
            case .startRun:
                break
            }
        }
        guard !pipelineMachine.isBusy else { return }
        commitPortDraft()
        if !isSniperLaunchInFlight && _sniperMachine.state != .idle {
            cancelSniper()
        }
        let execConfig = effectiveExecutionConfig
        let verdict = launchGateVerdict(for: execConfig)
        switch verdict {
        case .blocked(let reason):
            if isSniperLaunchInFlight {
                switch reason {
                case .balanceUnknown, .networkOffline:
                    // Proceed into `.preflight` so `executePreflight` attempts `refreshUsageAndSessions()`
                    // and routes unresolved transient blocks through `proxyOrBalanceTransient`.
                    break
                default:
                    lastPreflightBlockedReason = reason
                    if case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                        let cand = candidates.indices.contains(idx) ? candidates[idx] : candidates.first
                        let outcome: SniperProbeOutcome = switch reason {
                        case .balanceBelowFloor: .hardBlocked(.balanceBelowFloor)
                        case .accountExpired, .keyringLocked, .noActiveAccount: .hardBlocked(.oauthAuthorizationRequired)
                        default: .hardBlocked(.launchGateBlocked)
                        }
                        let now = clockProvider()
                        let gpu = cand?.accelerator ?? execConfig.accelerator
                        recordSniperTelemetry(at: now, accelerator: gpu, outcome: Self.telemetryOutcome(for: outcome))
                        applySniperEffects(
                            transitionSniper(
                                .probeOutcome(
                                    generation: gen,
                                    outcome: outcome,
                                    now: now,
                                    jitterUnit: jitterUnitProvider(),
                                    calendar: calendar
                                )
                            )
                        )
                    }
                    return
                }
            } else {
                return
            }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            if isSniperLaunchInFlight {
                if case .probing(let gen, _, _, _, _, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                    applySniperEffects(
                        transitionSniper(
                            .probeOutcome(
                                generation: gen,
                                outcome: .hardBlocked(.launchGateBlocked),
                                now: clockProvider(),
                                jitterUnit: jitterUnitProvider(),
                                calendar: calendar
                            )
                        )
                    )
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
            activeRunOriginatesFromSniper = false
            wasAcquiredBySniper = false
        }

        footerNotice = .none
        lastErrorDetails = nil
        lastSSHErrorDetails = nil
        lastCloudflareErrorDetails = nil
        lastAllocationError = nil
        lastPreflightBlockedReason = nil
        activeMeasuredVRAMGB = nil
        activeAllocationAccelerator = nil
        activeTunnelHandle = nil
        activePublicExposure = nil
        activeDriveChallenge = nil
        activeTakeoverOriginSession = nil
        isActiveRunExternalTakeover = false
        let startedAt = clockProvider()
        runStartedAt = startedAt
        diagnosticTimeline = []
        lastTimelineStageTimestamp = startedAt
        recordTimelineMilestone(
            stage: "start_run",
            detail: "recipe=\(execConfig.recipe.rawValue) gpu=\(execConfig.accelerator.cliFlagValue) port=\(execConfig.localPort) cf=\(execConfig.enableCloudflareTunnel) cfMin=\(execConfig.cloudflareExposureMinutes)"
        )
        billingStartedAt = nil
        watchdogDeadlineAt = nil
        lastSavedToDriveAt = nil
        kernelHeartbeatPhase = .idle
        artifactSyncPhase = .idle
        activeArtifactSyncLocalDirectoryPath = nil
        sessionSyncedArtifactsCount = 0
        sessionSyncedArtifactsBytes = 0
        lastPublishedCodingAgentDescriptor = nil
        abortModelSwapForPipelineExit()
        telemetry.resetForNewRun()

        sendUXEvent(.closePopover)
        let effects = pipelineMachine.transition(.startNewRun)
        applyPipelineEffects(effects)
    }

    public func requestCancelActiveRun() {
        guard pipelineMachine.isStarting else { return }
        cancelSniper()
        HimalayaHaptics.tap()
        activePipelineTask?.cancel()
        sshTunnelTask?.cancel()
        sshTunnelTask = nil
        cloudflareExposureTask?.cancel()
        cloudflareExposureTask = nil
        stopDriveCountdown()
        if _driveConsentMachine.isInFlight {
            let driveCancelEffects = transitionDriveConsent(.cancel)
            applyDriveConsentEffects(driveCancelEffects)
        }
        let effects = pipelineMachine.transition(.requestCancel)
        applyPipelineEffects(effects)
    }

    public func presentStopConfirmation() {
        guard pipelineMachine.isRunning else { return }
        presentSheet(.stopConfirmation)
    }

    public func confirmWindDownStop(reason: ColabWindDownReason = .manualStop) {
        dismissActiveSheet()
        guard shouldKeepBillingMaintenanceAlive else { return }
        HimalayaHaptics.tap()
        let saveToDrive = effectiveExecutionConfig.effectiveSaveBeforeShutdown && _driveConsentMachine.state == .mounted
        let effects = pipelineMachine.transition(.requestWindDown(reason: reason, saveToDrive: saveToDrive))
        applyPipelineEffects(effects)
    }

    public func resetFromTerminalState() {
        cancelSniper()
        let effects = pipelineMachine.transition(.resetToIdle)
        applyPipelineEffects(effects)
        clearActiveAllocationTelemetry()
        footerNotice = .none
        lastErrorDetails = nil
        lastSSHErrorDetails = nil
        lastCloudflareErrorDetails = nil
        lastAllocationError = nil
        lastPreflightBlockedReason = nil
        wasAcquiredBySniper = false
        isActiveRunExternalTakeover = false
        kernelHeartbeatPhase = .idle
        artifactSyncPhase = .idle
        activeArtifactSyncLocalDirectoryPath = nil
        sessionSyncedArtifactsCount = 0
        sessionSyncedArtifactsBytes = 0
        stopMeterTimer()
    }

    // MARK: - Unified GPU Sniper ("定时抢卡" & "缺卡自动抢算力")

    public func setImmediateAutoRetryEnabled(_ enabled: Bool) {
        immediateAutoRetryEnabled = enabled
        if !enabled && _sniperMachine.state.isActive {
            cancelSniper()
        }
    }

    public func setAutoRetryOnAllocationFailure(_ enabled: Bool) {
        setImmediateAutoRetryEnabled(enabled)
    }

    public func updateSniperScheduleConfig(_ updated: SniperScheduleConfig) {
        var sanitized = updated
        sanitized.maxWindowAttempts = SniperScheduleConfig.clampWindowAttempts(updated.maxWindowAttempts)
        let oldConfig = sniperScheduleConfig
        sniperScheduleConfig = sanitized
        if _sniperMachine.state.isActive {
            if sanitized.cadence != oldConfig.cadence {
                let effects = transitionSniper(
                    .updateCadence(sanitized.cadence, now: clockProvider(), jitterUnit: jitterUnitProvider())
                )
                applySniperEffects(effects)
            }
            if sanitized.keepMacAwakeInWindow != oldConfig.keepMacAwakeInWindow {
                let effects = transitionSniper(.updateKeepMacAwake(sanitized.keepMacAwakeInWindow))
                applySniperEffects(effects)
            }
        }
    }

    public func updateSniperCadence(_ cadence: SniperCadence) {
        var next = sniperScheduleConfig
        next.cadence = cadence
        updateSniperScheduleConfig(next)
    }

    public func startWindowedSniper(confirmUnknownVRAM: Bool = false) {
        guard !pipelineMachine.isBusy else { return }
        commitPortDraft()
        let verdict = launchGateVerdict(for: draftConfig)
        switch verdict {
        case .blocked(let reason):
            switch reason {
            case .balanceUnknown, .networkOffline:
                // Transient balance/network state may resolve by window open; allow arming.
                break
            default:
                return
            }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            pendingUnknownVRAMAction = .startWindowedSniper
            presentSheet(.unknownVRAMConfirmation)
            return
        case .ready, .requiresUnknownVRAMConfirmation:
            sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
        }

        let candidates = compatibleSniperLadder
        guard !candidates.isEmpty else { return }
        sniperScheduleConfig.enabled = true
        lastErrorDetails = nil
        lastAllocationError = nil
        lastPreflightBlockedReason = nil
        footerNotice = .none
        wasAcquiredBySniper = false
        sendUXEvent(.closePopover)

        let effects = transitionSniper(
            .startWindowed(
                schedule: sniperScheduleConfig.schedule,
                cadence: sniperScheduleConfig.cadence,
                candidates: candidates,
                maxAttempts: sniperScheduleConfig.maxWindowAttempts,
                keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
                pipelineBusy: pipelineMachine.isBusy,
                now: clockProvider(),
                calendar: calendar
            )
        )
        applySniperEffects(effects)
        schedulePersistState()
        logCompute(
            .info,
            "Armed scheduled GPU sniper window (\(sniperScheduleConfig.schedule.startMinute)-\(sniperScheduleConfig.schedule.endMinute), recurrence=\(sniperScheduleConfig.schedule.recurrence.rawValue), cadence=\(sniperScheduleConfig.cadence.rawValue), candidates=\(candidates.map(\.accelerator.cliFlagValue).joined(separator: "->")))"
        )
    }

    public func startImmediateSniper(confirmUnknownVRAM: Bool = false) {
        guard !pipelineMachine.isBusy else { return }
        if case .failed(let reason) = pipelineMachine.state, !reason.supportsAutoRetry {
            return
        }
        let verdict = launchGateVerdict(for: draftConfig)
        switch verdict {
        case .blocked(let reason):
            switch reason {
            case .balanceUnknown, .networkOffline:
                break
            default:
                return
            }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            pendingUnknownVRAMAction = .startImmediateSniper
            presentSheet(.unknownVRAMConfirmation)
            return
        case .ready, .requiresUnknownVRAMConfirmation:
            sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
        }

        immediateAutoRetryEnabled = true
        let candidates = compatibleSniperLadder
        let effects = transitionSniper(
            .startImmediate(
                cadence: sniperScheduleConfig.cadence,
                candidates: candidates,
                maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts,
                keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
                now: clockProvider(),
                jitterUnit: jitterUnitProvider(),
                pipelineBusy: pipelineMachine.isBusy
            )
        )
        applySniperEffects(effects)
        logCompute(
            .info,
            "Started immediate GPU sniper cadence=\(sniperScheduleConfig.cadence.rawValue) (max \(ComputeSniperMachine.defaultImmediateMaxAttempts) attempts)"
        )
    }

    public func triggerSniperNow() {
        guard _sniperMachine.state.isWaiting else {
            rerunAfterSessionLost()
            return
        }
        HimalayaHaptics.tap()
        let effects = transitionSniper(
            .triggerNow(now: clockProvider(), pipelineBusy: pipelineMachine.isBusy, calendar: calendar)
        )
        applySniperEffects(effects)
    }

    public func cancelSniper() {
        sniperTickTask?.cancel()
        sniperTickTask = nil
        telemetry.sniperRemainingSeconds = 0
        guard _sniperMachine.state != .idle else { return }
        let wasArmed = _sniperMachine.state.isArmed
        let cancelEffects = transitionSniper(.cancel)
        applySniperEffects(cancelEffects)
        if case .stopped = _sniperMachine.state {
            let dismissEffects = transitionSniper(.dismissToIdle)
            applySniperEffects(dismissEffects)
        }
        if wasArmed {
            schedulePersistState()
        }
    }

    public func dismissStoppedSniperToIdle() {
        guard case .stopped = _sniperMachine.state else { return }
        let effects = transitionSniper(.dismissToIdle)
        applySniperEffects(effects)
    }

    public func reconcileSniperClock(now: Date? = nil) {
        guard _sniperMachine.state.isActive else { return }
        let effectiveNow = now ?? clockProvider()
        let effects = transitionSniper(
            .reconcileClock(
                generation: nil,
                now: effectiveNow,
                pipelineBusy: pipelineMachine.isBusy,
                calendar: calendar
            )
        )
        applySniperEffects(effects)
    }

    /// Splits failure text into a human-readable summary and optional technical details
    /// so user-facing reasons are shown immediately without duplicating the failed heading.
    public func resolvedFailureErrorPresentation(
        for reason: ColabPipelineFailureReason,
        l10n: L10n
    ) -> (summary: String, details: String?) {
        if case .stopUnverified = reason {
            let raw = lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
            let distinct = (raw != nil && !raw!.isEmpty && raw != l10n.computeStopUnverifiedSummary) ? raw : nil
            return (l10n.computeStopUnverifiedSummary, distinct)
        }
        guard let raw = lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (l10n.computeFailedTitle, nil)
        }
        if let splitRange = raw.range(of: "\n\n") {
            let humanPart = String(raw[..<splitRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let techPart = String(raw[splitRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !humanPart.isEmpty {
                return (humanPart, techPart.isEmpty ? nil : techPart)
            }
        }
        if let codeRange = raw.range(of: " [code: ") {
            let humanPart = String(raw[..<codeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let techPart = String(raw[codeRange.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !humanPart.isEmpty {
                return (humanPart, techPart)
            }
        }
        return (raw, nil)
    }

    /// Concise single-line failure summary for `.channelUnavailable` so the error card headline never duplicates the green preserve-GPU banner.
    public func resolvedChannelUnavailableErrorSummary(l10n: L10n) -> String {
        var headlines: [String] = []
        for raw in [lastSSHErrorDetails, lastCloudflareErrorDetails] {
            guard let raw else { continue }
            let firstLine = raw
                .components(separatedBy: .newlines)
                .first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !firstLine.isEmpty else { continue }
            let trimmed = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "。.,，"))
            if !trimmed.isEmpty, !headlines.contains(trimmed) {
                headlines.append(trimmed)
            }
        }
        if !headlines.isEmpty {
            return headlines.joined(separator: " · ")
        }
        return l10n.computeChannelUnavailableErrorSummaryFallback
    }

    /// Plain-language caption showing whether Python `colab` CLI subprocesses currently route through the external proxy or direct/TUN.
    public func activeCLIRouteCaption(l10n: L10n) -> String {
        let cfg = proxyHub.config
        if cfg.usesExternalProxy {
            let port = cfg.portMode == .socks5Only ? cfg.effectiveSocksPort : cfg.effectiveHttpPort
            return l10n.computeChannelCLIRouteExternal("\(cfg.normalizedHost):\(port)")
        }
        return l10n.computeChannelCLIRouteDirect
    }

    /// Combines sanitized SSH and Cloudflare error diagnostics for the `.channelUnavailable` recovery card.
    public func resolvedChannelUnavailableErrorDetails(l10n: L10n) -> String? {
        var sections: [String] = []
        if let sshErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastSSHErrorDetails) {
            sections.append("[\(l10n.computeChannelSSHLabel)]\n\(sshErr)")
        }
        if let cfErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastCloudflareErrorDetails) {
            sections.append("[\(l10n.computeChannelCloudflareLabel)]\n\(cfErr)")
        }
        if sections.isEmpty,
           let fallback = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastErrorDetails)
        {
            sections.append(fallback)
        }
        guard !sections.isEmpty else { return nil }
        return ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(sections.joined(separator: "\n\n"))
    }

    /// Resolves a concise, truthful user-facing reason for the active sniper waiting line.
    public func resolvedSniperReasonShort(
        for reason: ColabPipelineFailureReason?,
        backoff: ComputeSniperMachine.BackoffReason?,
        l10n: L10n
    ) -> String {
        if let lastAllocationError {
            switch lastAllocationError {
            case .allocationCapacity503, .gatewayTimeout502_504:
                return l10n.computeAutoRetryNoStockShort
            default:
                break
            }
        }
        if let backoff {
            return l10n.computeSniperBackoffReasonLabel(backoff)
        }
        if let reason {
            let summary = resolvedFailureErrorPresentation(for: reason, l10n: l10n).summary
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.,，")))
            if !summary.isEmpty && summary != l10n.computeFailedTitle {
                return summary
            }
        }
        return l10n.computeAutoRetryNoStockShort
    }

    private func clearActiveAllocationTelemetry() {
        activeAllocationAccelerator = nil
        activeMeasuredVRAMGB = nil
        activeExecutionConfig = nil
        activeRunMaxRunMinutesOverride = nil
        activeRunOriginatesFromSniper = false
        lastPublishedCodingAgentDescriptor = nil
        abortModelSwapForPipelineExit()
    }

    public func rerunAfterSessionLost() {
        resetFromTerminalState()
        requestStartRun()
    }

    public func triggerManualTunnelReconnect() {
        retrySSHChannel()
    }

    /// Reconnects or enables ONLY the Local SSH channel without touching Cloudflare or the running GPU.
    public func retrySSHChannel() {
        guard pipelineMachine.isRunning, let endpoint = pipelineMachine.activeEndpoint else { return }
        lastSSHErrorDetails = nil
        recordTimelineMilestone(stage: "user_retry_ssh", detail: "endpoint=\(endpoint)")
        switch tunnelMachine.state {
        case .active:
            let effects = tunnelMachine.transition(.requestManualReconnect)
            applyTunnelEffects(effects, pipelineRunID: pipelineMachine.activeRunID)
        case .disconnected, .lockedClosed, .sessionLost:
            let reset = tunnelMachine.transition(.resetForNewSession)
            applyTunnelEffects(reset, pipelineRunID: pipelineMachine.activeRunID)
            let open = tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false))
            applyTunnelEffects(open, pipelineRunID: pipelineMachine.activeRunID)
        }
    }

    /// Starts, retries, or restarts ONLY the Cloudflare channel without touching Local SSH or the running GPU.
    public func retryOrEnableCloudflareChannel() {
        guard pipelineMachine.isRunning, let endpoint = pipelineMachine.activeEndpoint else { return }
        lastCloudflareErrorDetails = nil
        recordTimelineMilestone(stage: "user_retry_cloudflare", detail: "endpoint=\(endpoint)")
        switch tunnelMachine.state {
        case .active(_, _, let cfPhase):
            var combinedEffects: [ColabTunnelMachine.Effect] = []
            if cfPhase == .active || cfPhase == .starting {
                combinedEffects.append(contentsOf: tunnelMachine.transition(.closeCloudflare))
            }
            combinedEffects.append(contentsOf: tunnelMachine.transition(.requestCloudflareEnable))
            applyTunnelEffects(combinedEffects, pipelineRunID: pipelineMachine.activeRunID)
        case .disconnected, .lockedClosed, .sessionLost:
            let reset = tunnelMachine.transition(.resetForNewSession)
            applyTunnelEffects(reset, pipelineRunID: pipelineMachine.activeRunID)
            let open = tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: false, enableCloudflare: true))
            applyTunnelEffects(open, pipelineRunID: pipelineMachine.activeRunID)
        }
    }

    /// Explicitly closes ONLY the Cloudflare channel, preserving Local SSH and the running GPU.
    public func closeCloudflareChannel() {
        closeActivePublicExposure(expired: false)
    }

    /// From `.channelUnavailable`, re-opens configured channels without re-allocating or reloading the GPU model.
    public func retryAllChannels() {
        guard case .channelUnavailable(let runID, let endpoint) = pipelineMachine.state else { return }
        lastSSHErrorDetails = nil
        lastCloudflareErrorDetails = nil
        lastErrorDetails = nil
        recordTimelineMilestone(stage: "user_retry_all_channels", detail: "endpoint=\(endpoint)")
        let effects = pipelineMachine.transition(.retryExpose(runID: runID))
        applyPipelineEffects(effects)
    }

    public func simulateTunnelDropForActiveRun(manual: Bool = false) {
        let runID = pipelineMachine.activeRunID
        guard runID != 0 else { return }
        if tunnelMachine.isSSHConnected {
            let event: ColabTunnelMachine.Event = manual
                ? .requestManualReconnect
                : .connectionDropped(generation: tunnelMachine.activeGeneration)
            let effects = tunnelMachine.transition(event)
            applyTunnelEffects(effects, pipelineRunID: runID)
        } else {
            let effects = pipelineMachine.transition(.tunnelDropped(runID: runID, manual: manual))
            applyPipelineEffects(effects)
        }
    }

    public func extendActiveSessionWatchdog() {
        guard pipelineMachine.isRunning,
              let accountID = activeAccount?.id,
              let sessionName = activeSessionName,
              renewalPhase != .renewing
        else { return }
        renewalPhase = .renewing
        let expectedRunID = pipelineMachine.activeRunID
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.extendWatchdogDeadline(
                    accountID: accountID,
                    sessionName: sessionName,
                    additionalSeconds: 7200
                )
                guard self.pipelineMachine.activeRunID == expectedRunID else { return }
                let base = self.watchdogDeadlineAt ?? Date()
                self.watchdogDeadlineAt = base.addingTimeInterval(7200)
                self.renewalPhase = .confirmed
                HimalayaHaptics.success()
                self.renewalConfirmTask?.cancel()
                self.renewalConfirmTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1600))
                    guard !Task.isCancelled, let self else { return }
                    self.renewalPhase = .idle
                }
            } catch {
                self.renewalPhase = .idle
            }
        }
    }

    public func closeActivePublicExposure(expired: Bool = false) {
        let accountID = activeAccount?.id
        let sessionName = activeSessionName
        let cfGen = tunnelMachine.activeCloudflareGeneration
        let event: ColabTunnelMachine.Event = expired
            ? .cloudflareExpired(generation: cfGen > 0 ? cfGen : nil)
            : .closeCloudflare
        recordTimelineMilestone(stage: expired ? "cloudflare_expired" : "user_close_cloudflare")
        let tunnelEffects = tunnelMachine.transition(event)
        applyTunnelEffects(tunnelEffects)
        cloudflareExposureTask?.cancel()
        cloudflareExposureTask = nil
        activePublicExposure = nil
        if !tunnelEffects.contains(.closeCloudflareTunnel),
           let accountID,
           let sessionName
        {
            Task { [backend] in
                await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
            }
        }
    }

    // MARK: - Drive Consent User Actions

    public func openDriveAuthorizationURL() {
        guard let url = activeDriveChallenge?.authorizationURL else { return }
        NSWorkspace.shared.open(url)
    }

    public func confirmDriveConsentAuthorized() {
        let effects = transitionDriveConsent(.userConfirmedConsent)
        applyDriveConsentEffects(effects)
    }

    public func renewDriveConsentLink() {
        let effects = transitionDriveConsent(.renewAuthLink)
        applyDriveConsentEffects(effects)
    }

    public func skipDriveConsentAndContinue() {
        let effects = transitionDriveConsent(.skipDrive)
        applyDriveConsentEffects(effects)
    }

    // MARK: - External Billing Banner Actions

    public func toggleExternalBannerExpanded() {
        applyOrphanEffects(orphanBannerMachine.transition(.toggleExpanded))
    }

    public func retryExternalSessionScan() {
        guard let accountID = activeAccount?.id else { return }
        Task { [weak self] in
            await self?.refreshUsageAndSessions(for: accountID)
        }
    }

    public func handleExternalStopButton(endpoint: String) {
        let phase = orphanBannerMachine.rowPhase(for: endpoint)
        switch phase {
        case .idle:
            applyOrphanEffects(orphanBannerMachine.transition(.armStop(endpoint: endpoint)))
        case .confirmingStop:
            applyOrphanEffects(orphanBannerMachine.transition(.confirmStop(endpoint: endpoint)))
        case .unverifiedStop:
            applyOrphanEffects(orphanBannerMachine.transition(.retryStop(endpoint: endpoint)))
        default:
            break
        }
    }

    public func handleExternalStopAllButton() {
        if orphanBannerMachine.bulkStop.isConfirming {
            applyOrphanEffects(orphanBannerMachine.transition(.confirmStopAll))
        } else {
            applyOrphanEffects(orphanBannerMachine.transition(.armStopAll))
        }
    }

    public func requestTakeoverExternalSession(endpoint: String) {
        let effects = orphanBannerMachine.transition(
            .requestAttach(endpoint: endpoint, pipelineBusy: pipelineMachine.isBusy)
        )
        applyOrphanEffects(effects)
    }

    // MARK: - Config Center & Credentials Actions

    public func openConfigCenter(pane: ComputeConfigPane? = nil) {
        if let pane {
            selectedConfigPane = pane
        }
        configCenterInlineError = nil
        resetSecretRemovePhase()
        sendUXEvent(.closePopover)
        sendUXEvent(.dismissBalanceHover)
        activeRoute = .configCenter

        let needsAutoCheck: Bool
        if let checkedAt = lastConfigCheckedAt {
            let isStale = Date().timeIntervalSince(checkedAt) >= Self.configCheckFreshnessSeconds
            let isNotAllReady = !preflightCheckMachine.readinessSummary.isAllReady
            needsAutoCheck = isNotAllReady || isStale
        } else {
            needsAutoCheck = true
        }
        if needsAutoCheck && !preflightCheckMachine.isChecking {
            startCheckAllConfigItems()
        }
    }

    internal func setLastConfigCheckedAtForTesting(_ date: Date?) {
        lastConfigCheckedAt = date
    }

    public func returnToStageFromConfigCenter() {
        activeRoute = .stage
        configCenterInlineError = nil
        resetSecretRemovePhase()
    }

    public func resetSecretRemovePhase() {
        secretRemoveTimerTask?.cancel()
        secretRemoveTimerTask = nil
        secretRemovePhase = .idle
    }

    public func clearConfigCenterInlineError() {
        configCenterInlineError = nil
    }

    public func presentSheet(_ sheet: ComputeSheetPresentation) {
        configSheetActionTask?.cancel()
        configSheetActionTask = nil
        configSheetActionGeneration &+= 1
        configSheetActionPhase = .idle
        activeSheet = sheet
    }

    public func dismissActiveSheet() {
        configSheetActionTask?.cancel()
        configSheetActionTask = nil
        configSheetActionGeneration &+= 1
        configSheetActionPhase = .idle
        activeSheet = nil
    }

    public func startCheckAllConfigItems() {
        if preflightCheckMachine.isChecking {
            let effects = preflightCheckMachine.transition(.cancelCheckAll)
            applyCheckEffects(effects)
            return
        }
        let effects = preflightCheckMachine.transition(.startCheckAll(hasCloudflareToken: hasCFToken))
        applyCheckEffects(effects)
    }

    private func triggerConfigCheckRefreshIfIdle() {
        guard !preflightCheckMachine.isChecking else { return }
        let effects = preflightCheckMachine.transition(.startCheckAll(hasCloudflareToken: hasCFToken))
        applyCheckEffects(effects)
    }

    public func beginOAuthAccountFlow(reauthorizingAccountID: String? = nil) {
        oauthTask?.cancel()
        oauthGeneration &+= 1
        let gen = oauthGeneration
        configSheetActionPhase = .idle
        oauthPhase = .requestingURL
        activeSheet = .oauth(reauthorizingAccountID: reauthorizingAccountID)
        oauthTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.backend.beginAccountAuthorization(
                    reauthorizingAccountID: reauthorizingAccountID
                )
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .awaitingCode(url: result.authorizationURL, sessionToken: result.sessionToken)
            } catch {
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .failed(message: self.localizedBackendError(error))
            }
        }
    }

    public func submitOAuthAuthorizationCode(_ code: String, reauthorizingAccountID: String?) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let currentURL: URL = if case .awaitingCode(let url, _) = oauthPhase {
            url
        } else {
            URL(string: "https://accounts.google.com")!
        }
        oauthTask?.cancel()
        oauthGeneration &+= 1
        let gen = oauthGeneration
        oauthPhase = .submittingCode(url: currentURL)
        oauthTask = Task { [weak self] in
            guard let self else { return }
            do {
                let account = try await self.backend.completeAccountAuthorization(
                    authorizationCode: trimmed,
                    reauthorizingAccountID: reauthorizingAccountID
                )
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.accounts = (try? await self.backend.listAccounts()) ?? [account]
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .idle
                self.activeSheet = nil
                self.configCenterInlineError = nil
                self.invalidateCheckItem(.account)
                HimalayaHaptics.success()
                await self.refreshUsageAndSessions(for: account.id)
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.oauthGeneration == gen else { return }
                self.oauthPhase = .failed(message: self.localizedBackendError(error))
            }
        }
    }

    public func cancelOAuthFlow() {
        oauthGeneration &+= 1
        oauthTask?.cancel()
        oauthTask = nil
        activeSheet = nil
        oauthPhase = .idle
        Task { [backend] in
            await backend.cancelAccountAuthorization()
        }
    }

    public func confirmSwitchAccount(_ account: ComputeAccountSummary) {
        guard !pipelineMachine.isBusy else {
            configSheetActionPhase = .failed(
                summary: l10nProvider().computeAccountSwitchBusyError,
                details: nil
            )
            logCompute(.warning, "Rejected account switch while compute pipeline is busy")
            return
        }
        configSheetActionTask?.cancel()
        configSheetActionGeneration &+= 1
        let gen = configSheetActionGeneration
        configSheetActionPhase = .submitting
        configSheetActionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.switchActiveAccount(accountID: account.id)
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.accounts = (try? await self.backend.listAccounts()) ?? self.accounts
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.invalidateCheckItem(.account)
                self.configSheetActionPhase = .idle
                self.configCenterInlineError = nil
                self.activeSheet = nil
                HimalayaHaptics.success()
                await self.refreshUsageAndSessions(for: account.id)
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                let errInfo = self.makeInlineError(for: error)
                self.configSheetActionPhase = .failed(summary: errInfo.summary, details: errInfo.details)
                self.logCompute(.warning, "Switch account failed: \(error)")
            }
        }
    }

    public func confirmRemoveAccount(_ account: ComputeAccountSummary) {
        guard !pipelineMachine.isBusy else {
            configSheetActionPhase = .failed(
                summary: l10nProvider().computeAccountRemoveBusyError,
                details: nil
            )
            logCompute(.warning, "Rejected account removal while compute pipeline is busy")
            return
        }
        configSheetActionTask?.cancel()
        configSheetActionGeneration &+= 1
        let gen = configSheetActionGeneration
        configSheetActionPhase = .submitting
        configSheetActionTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.removeAccount(accountID: account.id)
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.accounts = (try? await self.backend.listAccounts()) ?? []
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.invalidateCheckItem(.account)
                self.configSheetActionPhase = .idle
                self.configCenterInlineError = nil
                self.activeSheet = nil
                HimalayaHaptics.success()
                if let active = self.activeAccount {
                    await self.refreshUsageAndSessions(for: active.id)
                } else {
                    self.usageSnapshot = nil
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(.accountSignedOut))
                }
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                let errInfo = self.makeInlineError(for: error)
                self.configSheetActionPhase = .failed(summary: errInfo.summary, details: errInfo.details)
                self.logCompute(.warning, "Remove account failed: \(error)")
            }
        }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) {
        configSheetActionTask?.cancel()
        configSheetActionGeneration &+= 1
        let gen = configSheetActionGeneration
        configSheetActionPhase = .submitting
        configSheetActionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let meta = try await self.backend.saveSecret(kind: kind, value: value)
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                self.secretMetadata[kind] = meta
                let checkItem: ComputeCheckItemID = (kind == .huggingFace) ? .hfToken : .cfToken
                self.invalidateCheckItem(checkItem)
                self.configSheetActionPhase = .idle
                self.configCenterInlineError = nil
                self.activeSheet = nil
                HimalayaHaptics.success()
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.configSheetActionGeneration == gen else { return }
                let errInfo = self.makeInlineError(for: error)
                self.configSheetActionPhase = .failed(summary: errInfo.summary, details: errInfo.details)
                self.logCompute(.warning, "Save secret failed: \(error)")
            }
        }
    }

    public func handleRemoveSecretTap(kind: ComputeSecretKind, confirmTimeoutMs: Int = 3_000) {
        if secretRemovePhase == .confirming(kind) {
            resetSecretRemovePhase()
            configCenterInlineError = nil
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.backend.removeSecret(kind: kind)
                    self.secretMetadata[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
                    let checkItem: ComputeCheckItemID = (kind == .huggingFace) ? .hfToken : .cfToken
                    self.invalidateCheckItem(checkItem)
                    self.triggerConfigCheckRefreshIfIdle()
                } catch {
                    self.configCenterInlineError = self.makeInlineError(for: error)
                    self.logCompute(.warning, "Remove secret failed: \(error)")
                }
            }
        } else {
            secretRemovePhase = .confirming(kind)
            secretRemoveTimerTask?.cancel()
            let delayMs = max(1, confirmTimeoutMs)
            secretRemoveTimerTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self else { return }
                if self.secretRemovePhase == .confirming(kind) {
                    self.secretRemovePhase = .idle
                }
            }
        }
    }

    public func ensureEd25519SSHKey(regenerate: Bool) {
        configCenterInlineError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.backend.ensureEd25519SSHKey(regenerate: regenerate)
                self.toolchainReport = try? await self.backend.inspectToolchain(requiresPySocks: self.requiresPySocksForProxy)
                self.invalidateCheckItem(.sshKey)
                HimalayaHaptics.success()
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                self.configCenterInlineError = self.makeInlineError(for: error)
                self.logCompute(.warning, "SSH key setup failed: \(error)")
            }
        }
    }

    // MARK: - Clipboard & Copy Confirmations

    public func copyAccessAddress() {
        copyToPasteboard(effectiveAccessURLString)
        sendUXEvent(.triggerCopiedConfirmation)
        HimalayaHaptics.tap()
    }

    public func copySSHAddress() {
        copyToPasteboard(localSSHAccessURLString)
        HimalayaToastCenter.shared.show(l10nProvider().copiedToast, tone: .success, deduplicationKey: "compute.copy.ssh")
        HimalayaHaptics.tap()
    }

    public func copyCurlCommand() {
        let modelName = CodingAgentEndpointDescriptor.makeModelAlias(for: effectiveExecutionConfig)
        let curl = """
        curl \(effectiveAccessURLString)/chat/completions \\
          -H "Content-Type: application/json" \\
          -d '{"model":"\(modelName)","messages":[{"role":"user","content":"Hello"}]}'
        """
        copyToPasteboard(curl)
        HimalayaToastCenter.shared.show(l10nProvider().copiedToast, tone: .success, deduplicationKey: "compute.copy.curl")
        HimalayaHaptics.tap()
    }

    // MARK: - Diagnostic Timeline & One-Click Copy Bundle

    private func recordTimelineMilestone(stage: String, detail: String? = nil) {
        let now = clockProvider()
        let duration: Double? = lastTimelineStageTimestamp.map { max(0.0, now.timeIntervalSince($0)) }
        let sanitizedDetail = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail)
        diagnosticTimeline.append(
            ComputeDiagnosticTimelineEntry(
                timestamp: now,
                stage: stage,
                durationSeconds: duration,
                detail: sanitizedDetail
            )
        )
        if diagnosticTimeline.count > 80 {
            diagnosticTimeline.removeFirst(diagnosticTimeline.count - 80)
        }
        lastTimelineStageTimestamp = now
    }

    /// Builds a complete, sanitized, secret-redacted Markdown diagnostic report capturing environment,
    /// proxy mode/port, dual-channel status, stage timeline, sanitized stderr tails (<= 4KB), and recent Compute+Proxy logs.
    public func buildDiagnosticBundle(l10n: L10n? = nil) -> String {
        let activeL10n = l10n ?? l10nProvider()
        let now = clockProvider()
        let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let cfg = proxyHub.config
        let proxyModeSummary: String
        let proxyPortValue: Int?
        switch cfg.routingMode {
        case .direct:
            proxyModeSummary = "direct"
            proxyPortValue = nil
        case .externalProxy:
            proxyModeSummary = "externalProxy (\(cfg.portMode.rawValue), host=\(cfg.normalizedHost))"
            proxyPortValue = cfg.effectiveHttpPort
        }

        let execConfig = effectiveExecutionConfig
        let gpu = activeAllocationAccelerator ?? execConfig.accelerator
        let gpuSummary = "\(gpu.cliFlagValue) (strict80GB=\(execConfig.effectiveRequire80GB), highMem=\(execConfig.effectiveHighMem))"
        let modelName = activeExecutionModelSpec?.displayName ?? execConfig.customModelRepoID ?? execConfig.modelID
        let swapSummarySuffix = diagnosticModelSwapSummary().map { " | hotSwap=\($0)" } ?? ""
        let modelSummary = "\(execConfig.recipe.rawValue): \(modelName) (quant=\(execConfig.quantization.rawValue))\(swapSummarySuffix)"
        let vramSummary: String = {
            if let measured = activeMeasuredVRAMGB {
                return String(format: "%.1f GB measured", measured)
            }
            if let breakdown = currentVRAMEstimate.breakdown {
                return String(format: "%.1f / %.0f GB estimated", breakdown.requiredGB, breakdown.capacityGB)
            }
            return String(format: "unknown (capacity %.0f GB)", currentVRAMEstimate.capacityGB)
        }()

        let sshStatusText: String = switch tunnelMachine.state.sshPhase {
        case .disabled:
            "disabled"
        case .connecting:
            "connecting (port \(execConfig.localPort))"
        case .connected:
            "connected (\(localSSHAccessURLString))"
        case .reconnecting(let attempt):
            "reconnecting (attempt \(attempt)/\(ColabTunnelMachine.maxReconnectAttempts), port \(execConfig.localPort))"
        case .failed:
            "failed (port \(execConfig.localPort))"
        }

        let cfStatusText: String = {
            let lifetimeTag = execConfig.isCloudflareSessionLifetime
                ? "session-lifetime"
                : "\(execConfig.cloudflareExposureMinutes)m"
            switch tunnelMachine.state.cloudflarePhase {
            case .disabled:
                return "disabled (\(lifetimeTag))"
            case .starting:
                return "starting (\(lifetimeTag))"
            case .active:
                let urlText = activePublicExposure?.publicURL.absoluteString ?? "active"
                let modeText = (activePublicExposure?.isSessionLifetime ?? true) ? "session-lifetime" : lifetimeTag
                return "active (\(urlText), \(modeText))"
            case .failed:
                return "failed (\(lifetimeTag))"
            case .expired:
                return "expired (\(lifetimeTag))"
            }
        }()

        let stageLabel = Self.diagnosticStageLabel(for: pipelineMachine.state)

        // Collect recent 150 Compute + Proxy log entries (split into Compute and Proxy sections)
        let recentEntries = logCenter.snapshot().entries.filter {
            $0.category == .compute || $0.category == .proxy
        }.suffix(150)

        let computeLogLines: [String] = recentEntries
            .filter { $0.category == .compute }
            .map { "[\($0.level.shortCode)] [\($0.source)] \($0.message)" }
        let proxyLogLines: [String] = recentEntries
            .filter { $0.category == .proxy }
            .map { "[\($0.level.shortCode)] [\($0.source)] \($0.message)" }

        let combinedErrorDetail: String? = {
            var parts: [String] = []
            if let channelOrPipelineDetail = resolvedChannelUnavailableErrorDetails(l10n: activeL10n)
                ?? ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(lastErrorDetails)
            {
                parts.append(channelOrPipelineDetail)
            }
            if let swapStateText = diagnosticModelSwapSummary(),
               let swapErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(modelSwapLastErrorDetails)
            {
                parts.append("[ModelHotSwap: \(swapStateText)]\n\(swapErr)")
            } else if let swapErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(modelSwapLastErrorDetails) {
                parts.append("[ModelHotSwap]\n\(swapErr)")
            }
            guard !parts.isEmpty else { return nil }
            return ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(parts.joined(separator: "\n\n"))
        }()
        let errorSummary: String? = {
            if case .failed(let reason) = pipelineMachine.state {
                return resolvedFailureErrorPresentation(for: reason, l10n: activeL10n).summary
            }
            if case .channelUnavailable = pipelineMachine.state {
                return activeL10n.computeChannelUnavailableBannerTitle
            }
            if case .sessionLost(_, let reason, _) = pipelineMachine.state {
                return "\(activeL10n.computeSessionLostTitle) (\(reason.rawValue))"
            }
            if case .failed(_, _, let target, let reason, _, _) = modelSwapMachine.state {
                return "\(activeL10n.computeHotSwapFailureSummary(reason)) (\(target.displayName))"
            }
            if let raw = lastErrorDetails?.components(separatedBy: "\n\n").first, !raw.isEmpty {
                return raw
            }
            return nil
        }()

        let input = ComputeDiagnosticBundleInput(
            generatedAt: now,
            appVersion: appVersion,
            proxyMode: proxyModeSummary,
            proxyPort: proxyPortValue,
            pipelineStage: stageLabel,
            endpoint: pipelineMachine.activeEndpoint,
            gpuSummary: gpuSummary,
            modelSummary: modelSummary,
            vramSummary: vramSummary,
            localSSHStatus: sshStatusText,
            cloudflareStatus: cfStatusText,
            timeline: diagnosticTimeline,
            errorSummary: errorSummary,
            errorDetailTail: combinedErrorDetail,
            recentComputeLogs: computeLogLines,
            recentProxyLogs: proxyLogLines
        )
        return ComputeDiagnosticBundleFormatter.format(input)
    }

    public func copyDiagnosticBundle(l10n: L10n? = nil) {
        let activeL10n = l10n ?? l10nProvider()
        let bundle = buildDiagnosticBundle(l10n: activeL10n)
        copyToPasteboard(bundle)
        isDiagnosticBundleCopied = true
        HimalayaHaptics.success()
        HimalayaToastCenter.shared.show(
            activeL10n.computeDiagnosticBundleCopiedToast,
            tone: .success,
            deduplicationKey: "compute.copy.diagnostic"
        )
        diagnosticCopyHitstopTask?.cancel()
        diagnosticCopyHitstopTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self else { return }
            self.isDiagnosticBundleCopied = false
        }
    }

    private static func diagnosticStageLabel(for state: ColabPipelineMachine.State) -> String {
        switch state {
        case .idle: return "idle"
        case .preflight(let id): return "preflight (run=\(id))"
        case .allocating(let id, let attempt): return "allocating (run=\(id), attempt=\(attempt))"
        case .mountingDrive(let id, _, let after): return "mountingDrive (run=\(id), afterBootstrap=\(after))"
        case .bootstrapping(let id, _, let pendingDrive): return "bootstrapping (run=\(id), pendingDrive=\(pendingDrive))"
        case .exposing(let id, _): return "exposing (run=\(id))"
        case .channelUnavailable(let id, _): return "channelUnavailable (run=\(id), gpuPreserved=true)"
        case .ready(let id, _, _): return "ready (run=\(id))"
        case .recoveringTunnel(let id, _, let attempt): return "recoveringTunnel (run=\(id), attempt=\(attempt))"
        case .reattaching(let id, _, let origin): return "reattaching (run=\(id), origin=\(origin.rawValue))"
        case .windingDown(let id, _, let save): return "windingDown (run=\(id), saveToDrive=\(save))"
        case .canceling(let id, _): return "canceling (run=\(id))"
        case .receipt(_, let dur, let cu, _): return String(format: "receipt (%ds, %.2f CU)", dur, cu)
        case .sessionLost(_, let reason, _): return "sessionLost (\(reason.rawValue))"
        case .failed(let reason): return "failed (\(reason))"
        }
    }

    // MARK: - Coding Agent Integration Actions & Lifecycle Loop

    public func toggleCodingAgentEnabled(_ agent: CodingAgentKind) {
        var next = agentPreferences
        next.hasCustomizedSelection = true
        if next.enabledAgents.contains(agent) {
            next.enabledAgents.remove(agent)
        } else {
            next.enabledAgents.insert(agent)
        }
        agentPreferences = next
        HimalayaHaptics.snap()
    }

    public func setCodingAgentAutoImport(_ enabled: Bool) {
        agentPreferences.autoImportOnReady = enabled
    }

    public func setCodingAgentAutoCleanup(_ enabled: Bool) {
        agentPreferences.autoCleanupOnStop = enabled
    }

    public func copyCodexLaunchCommand() {
        copyToPasteboard(codexLaunchCommand)
        codingAgentActionPhase = .copiedCodexCommand
        HimalayaHaptics.tap()
        codexCopyHitstopTask?.cancel()
        codexCopyHitstopTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self else { return }
            if self.codingAgentActionPhase == .copiedCodexCommand {
                self.codingAgentActionPhase = .idle
            }
        }
    }

    public func refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: Bool) async {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        let activeEndpoint = pipelineMachine.activeEndpoint
        let statuses = await codingAgentManager.currentStatuses(activeEndpointID: activeEndpoint)
        guard codingAgentGeneration == gen else { return }
        applyDetectedCodingAgentStatuses(statuses)

        let hasStale = statuses.values.contains { $0.phase == .staleNeedsCleanup }
        if allowAutoCleanup && hasStale && activeEndpoint == nil && agentPreferences.autoCleanupOnStop {
            let cleanedStatuses = await codingAgentManager.cleanupBindings(agents: nil)
            guard codingAgentGeneration == gen else { return }
            applyDetectedCodingAgentStatuses(cleanedStatuses)
        }
    }

    public func importSelectedCodingAgents() {
        guard let descriptor = activeCodingAgentDescriptor else { return }
        let selectedInstalled = agentPreferences.enabledAgents.filter { codingAgentStatuses[$0]?.isInstalled == true }
        let targets: Set<CodingAgentKind> = selectedInstalled.isEmpty
            ? Set(installedCodingAgents)
            : selectedInstalled
        guard !targets.isEmpty else { return }

        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentActionPhase = .importing
        codingAgentTask?.cancel()
        codingAgentTask = Task { [weak self] in
            guard let self else { return }
            let statuses = await self.codingAgentManager.importBindings(agents: targets, descriptor: descriptor)
            guard !Task.isCancelled, self.codingAgentGeneration == gen else {
                if self.codingAgentGeneration == gen, self.codingAgentActionPhase == .importing {
                    self.codingAgentActionPhase = .idle
                }
                return
            }
            self.applyDetectedCodingAgentStatuses(statuses)
            self.codingAgentActionPhase = .idle
            if statuses.values.contains(where: { $0.phase == .imported }) {
                HimalayaHaptics.success()
            }
        }
    }

    public func cleanupCodingAgents(agents: Set<CodingAgentKind>? = nil) {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentActionPhase = .cleaning
        codingAgentTask?.cancel()
        codingAgentTask = Task { [weak self] in
            guard let self else { return }
            let statuses = await self.codingAgentManager.cleanupBindings(agents: agents)
            guard !Task.isCancelled, self.codingAgentGeneration == gen else {
                if self.codingAgentGeneration == gen, self.codingAgentActionPhase == .cleaning {
                    self.codingAgentActionPhase = .idle
                }
                return
            }
            self.applyDetectedCodingAgentStatuses(statuses)
            self.codingAgentActionPhase = .idle
            HimalayaHaptics.success()
        }
    }

    private func applyDetectedCodingAgentStatuses(_ statuses: [CodingAgentKind: CodingAgentBindingState]) {
        codingAgentStatuses = statuses
        if !agentPreferences.hasCustomizedSelection {
            let installed = Set(statuses.values.filter(\.isInstalled).map(\.agent))
            if agentPreferences.enabledAgents != installed {
                isRestoringPersistedState = true
                agentPreferences.enabledAgents = installed
                isRestoringPersistedState = false
            }
        }
    }

    private func handleLLMReadyCodingAgents(runID: UInt64) {
        lastStopCleanedAgentCount = 0
        guard effectiveExecutionConfig.recipe == .llm else { return }
        if let currentDescriptor = activeCodingAgentDescriptor {
            lastPublishedCodingAgentDescriptor = currentDescriptor
        }
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentTask?.cancel()
        codingAgentTask = Task { [weak self] in
            guard let self else { return }
            guard self.pipelineMachine.activeRunID == runID,
                  let descriptor = self.activeCodingAgentDescriptor
            else {
                return
            }
            self.lastPublishedCodingAgentDescriptor = descriptor
            let current = await self.codingAgentManager.currentStatuses(activeEndpointID: descriptor.endpointID)
            guard !Task.isCancelled,
                  self.codingAgentGeneration == gen,
                  self.pipelineMachine.activeRunID == runID
            else {
                return
            }
            self.applyDetectedCodingAgentStatuses(current)

            guard self.agentPreferences.autoImportOnReady,
                  !self.isActiveRunExternalTakeover
            else {
                return
            }
            let targets = self.agentPreferences.enabledAgents.filter { current[$0]?.isInstalled == true }
            guard !targets.isEmpty else { return }

            self.codingAgentActionPhase = .importing
            let updated = await self.codingAgentManager.importBindings(agents: targets, descriptor: descriptor)
            guard !Task.isCancelled,
                  self.codingAgentGeneration == gen,
                  self.pipelineMachine.activeRunID == runID
            else {
                if self.codingAgentGeneration == gen, self.codingAgentActionPhase == .importing {
                    self.codingAgentActionPhase = .idle
                }
                return
            }
            self.applyDetectedCodingAgentStatuses(updated)
            self.codingAgentActionPhase = .idle
        }
    }

    private func performAutomaticCodingAgentCleanup() async -> Int {
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        let before = await codingAgentManager.currentStatuses(activeEndpointID: nil)
        let pendingCount = before.values.filter {
            $0.phase == .imported || $0.phase == .staleNeedsCleanup
        }.count
        guard pendingCount > 0 else {
            if codingAgentGeneration == gen {
                applyDetectedCodingAgentStatuses(before)
            }
            return 0
        }
        let after = await codingAgentManager.cleanupBindings(agents: nil)
        if codingAgentGeneration == gen {
            applyDetectedCodingAgentStatuses(after)
            codingAgentActionPhase = .idle
        }
        let remainingFailedOrStale = after.values.filter {
            $0.phase == .failed || $0.phase == .staleNeedsCleanup
        }.count
        return max(0, pendingCount - remainingFailedOrStale)
    }

    private func reconcileCodingAgentsForActiveEndpointIfReady(runID: UInt64) {
        guard case .ready(let activeID, _, _) = pipelineMachine.state,
              activeID == runID,
              effectiveExecutionConfig.recipe == .llm,
              tunnelMachine.isAnyChannelUsable,
              let descriptor = activeCodingAgentDescriptor
        else {
            return
        }
        guard lastPublishedCodingAgentDescriptor != descriptor else {
            return
        }
        handleLLMReadyCodingAgents(runID: runID)
    }

    /// Rebinds all currently `.imported` coding agents after an in-place model hot-swap
    /// so updated `modelAlias`, `modelDisplayName`, `contextWindow`, and `supportsReasoning`
    /// are written immediately even though the endpoint URL / port did not change.
    private func rebindImportedCodingAgentsAfterModelSwap(runID: UInt64) {
        guard pipelineMachine.activeRunID == runID,
              pipelineMachine.isRunning,
              effectiveExecutionConfig.recipe == .llm,
              let descriptor = activeCodingAgentDescriptor
        else {
            return
        }
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentTask?.cancel()
        codingAgentTask = Task { [weak self] in
            guard let self else { return }
            let current = await self.codingAgentManager.currentStatuses(activeEndpointID: descriptor.endpointID)
            guard !Task.isCancelled,
                  self.codingAgentGeneration == gen,
                  self.pipelineMachine.activeRunID == runID
            else {
                return
            }
            self.applyDetectedCodingAgentStatuses(current)

            var targets = Set(
                current.values
                    .filter { $0.phase == .imported }
                    .map(\.agent)
            )
            if targets.isEmpty,
               self.agentPreferences.autoImportOnReady,
               !self.isActiveRunExternalTakeover
            {
                targets = self.agentPreferences.enabledAgents.filter { current[$0]?.isInstalled == true }
            }
            guard !targets.isEmpty else {
                self.lastPublishedCodingAgentDescriptor = descriptor
                return
            }

            self.codingAgentActionPhase = .importing
            let updated = await self.codingAgentManager.importBindings(agents: targets, descriptor: descriptor)
            guard !Task.isCancelled,
                  self.codingAgentGeneration == gen,
                  self.pipelineMachine.activeRunID == runID
            else {
                if self.codingAgentGeneration == gen, self.codingAgentActionPhase == .importing {
                    self.codingAgentActionPhase = .idle
                }
                return
            }
            self.lastPublishedCodingAgentDescriptor = descriptor
            self.applyDetectedCodingAgentStatuses(updated)
            self.codingAgentActionPhase = .idle
        }
    }

    private func handleSessionLostCodingAgents() {
        lastPublishedCodingAgentDescriptor = nil
        codingAgentGeneration &+= 1
        let gen = codingAgentGeneration
        codingAgentTask?.cancel()
        codingAgentTask = Task { [weak self] in
            guard let self else { return }
            if self.agentPreferences.autoCleanupOnStop {
                _ = await self.performAutomaticCodingAgentCleanup()
            } else {
                let statuses = await self.codingAgentManager.currentStatuses(activeEndpointID: nil)
                guard !Task.isCancelled, self.codingAgentGeneration == gen else { return }
                self.applyDetectedCodingAgentStatuses(statuses)
            }
        }
    }

    public func copyPublicExposureURL() {
        guard let url = activePublicExposure?.publicURL else { return }
        copyToPasteboard(url.absoluteString)
        HimalayaToastCenter.shared.show(l10nProvider().copiedToast, tone: .success, deduplicationKey: "compute.copy.public")
        HimalayaHaptics.tap()
    }

    public func copyConfigurationSummary() {
        let modelName = currentModelSpec?.displayName ?? draftConfig.modelID
        let summary = "Recipe=\(draftConfig.recipe.rawValue) GPU=\(draftConfig.accelerator.cliFlagValue) Require80GB=\(draftConfig.effectiveRequire80GB) Drive=\(draftConfig.mountDrive) Model=\(modelName) Quant=\(draftConfig.quantization.rawValue) Port=\(draftConfig.localPort) Idle=\(draftConfig.idleShutdownMinutes)m"
        copyToPasteboard(summary)
        HimalayaToastCenter.shared.show(
            l10nProvider().computeSummaryCopiedToast,
            tone: .success,
            deduplicationKey: "compute.copy.summary"
        )
        HimalayaHaptics.tap()
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    // MARK: - Keyboard Shortcuts (IME-Safe via HimalayaKeyboardSafety)

    @discardableResult
    public func handleCommandReturn() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(),
              activeRoute == .stage,
              activeSheet == nil,
              !pipelineMachine.isBusy
        else {
            return false
        }
        requestStartRun()
        return true
    }

    @discardableResult
    public func handleEscape() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return false }
        if activeSheet != nil {
            if case .oauth = activeSheet {
                cancelOAuthFlow()
            } else {
                dismissActiveSheet()
            }
            return true
        }
        if stageUXMachine.popoverPhase.isVisible {
            sendUXEvent(.closePopover)
            return true
        }
        if activeRoute == .configCenter {
            returnToStageFromConfigCenter()
            return true
        }
        if pipelineMachine.isStarting {
            requestCancelActiveRun()
            return true
        }
        if _sniperMachine.state.isActive {
            if case .failed = pipelineMachine.state {
                resetFromTerminalState()
            } else {
                cancelSniper()
            }
            return true
        }
        if pipelineMachine.state == .idle, case .stopped = _sniperMachine.state {
            dismissStoppedSniperToIdle()
            return true
        }
        return false
    }

    @discardableResult
    public func handleOpenConfigShortcut() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(),
              activeSheet == nil,
              activeRoute == .stage
        else {
            return false
        }
        openConfigCenter()
        return true
    }

    // MARK: - Stage UX Machine Forwarding

    public func updateContentWidth(_ width: CGFloat) {
        let zone = ComputeWidthZone.classify(Double(width))
        sendUXEvent(.widthZoneChanged(zone))
    }

    public func sendUXEvent(_ event: ComputeStageUXMachine.Event) {
        let effects = stageUXMachine.transition(event)
        applyUXEffects(effects)
    }

    // MARK: - Host App Termination (Red Line 5: ONLY close local tunnels, NEVER stop remote VM)

    /// Read-only fast predicate used by `HimalayaAppDelegate.applicationShouldTerminate(_:)` to
    /// decide whether async local teardown (`.terminateLater`) is required or the app can return
    /// `.terminateNow` immediately.
    public var requiresAsyncShutdownOnAppTerminate: Bool {
        if activeTunnelHandle != nil || pipelineMachine.activeEndpoint != nil || pipelineMachine.isBusy {
            return true
        }
        switch tunnelMachine.state {
        case .active(_, let ssh, let cf):
            if ssh.isConnected || ssh.isInFlight || cf.isActive || cf.isInFlight {
                return true
            }
        case .disconnected, .lockedClosed, .sessionLost:
            break
        }

        if activePublicExposure != nil {
            return true
        }
        let cfPhase = tunnelMachine.state.cloudflarePhase
        if cfPhase == .starting || cfPhase == .active {
            return true
        }

        if oauthPhase != .idle {
            return true
        }
        if case .oauth = activeSheet {
            return true
        }

        if codingAgentActionPhase != .idle || artifactSyncPhase == .syncing {
            return true
        }
        if agentPreferences.autoCleanupOnStop {
            let hasPendingAgentCleanup = codingAgentStatuses.values.contains {
                $0.phase == .imported || $0.phase == .staleNeedsCleanup
            }
            if hasPendingAgentCleanup {
                return true
            }
        }

        if hasPendingPersist || persistenceQueue.hasPendingWork {
            return true
        }

        return false
    }

    /// Cancels purely in-memory local tasks when taking the `.terminateNow` fast path.
    public func cancelLocalTasksForImmediateTermination() {
        cancelAllLocalTasks()
        _ = tunnelMachine.transition(.lockForShutdown)
    }

    public func handleApplicationWillTerminate() {
        Task { @MainActor [weak self] in
            await self?.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    /// Unified async termination entry point shared by production (`applicationShouldTerminate`)
    /// and tests. Strictly flushes persistence first (protecting state against the 2.5s exit budget),
    /// then shuts down local SSH tunnels, optional Cloudflare exposure, coding agent bindings, and
    /// local helper subprocesses — NEVER calls `stopAndVerifySession`.
    public func shutdownLocalSubprocessesOnAppTerminate() async {
        cancelAllLocalTasks()
        await flushPendingPersistence()

        let endpointToClose = activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint
        let cfAccountID = activeAccount?.id
        let cfSessionName = activeSessionName
        let hasActivePublicExposure = (activePublicExposure != nil) || (tunnelMachine.state.cloudflarePhase == .starting || tunnelMachine.state.cloudflarePhase == .active)

        let lockEffects = tunnelMachine.transition(.lockForShutdown)
        var shouldCloseLocalTunnel = (endpointToClose != nil)
        var shouldCloseCloudflare = hasActivePublicExposure
        for effect in lockEffects {
            switch effect {
            case .terminateLocalSSHForward:
                shouldCloseLocalTunnel = true
            case .closeCloudflareTunnel:
                shouldCloseCloudflare = true
            case .spawnLocalSSHForward, .startCloudflareTunnel, .notifyTunnelReady,
                 .notifyAllChannelsRecovering, .notifyAllChannelsUnavailable, .notifySessionLost:
                break
            }
        }
        cloudflareExposureTask?.cancel()
        cloudflareExposureTask = nil
        activePublicExposure = nil

        if shouldCloseLocalTunnel, let endpointToClose {
            await backend.closeLocalTunnel(endpoint: endpointToClose)
        }
        if shouldCloseCloudflare, let cfAccountID, let cfSessionName {
            await backend.closeCloudflareExposure(accountID: cfAccountID, sessionName: cfSessionName)
        }
        if agentPreferences.autoCleanupOnStop {
            _ = await performAutomaticCodingAgentCleanup()
        }
        await backend.shutdownLocalSubprocessesOnly()
        if hasPendingPersist || persistenceQueue.hasPendingWork {
            await flushPendingPersistence()
        }
        logCompute(.info, "Closed local compute tunnels and flushed persistence on app termination (remote VMs left untouched)")
    }

    private func cancelAllCheckTasks() {
        for task in activeCheckTasks.values {
            task.cancel()
        }
        activeCheckTasks.removeAll()
    }

    private func invalidateCheckItem(_ item: ComputeCheckItemID) {
        activeCheckTasks.removeValue(forKey: item)?.cancel()
        let effects = preflightCheckMachine.transition(
            .invalidate(item: item, hasCloudflareToken: hasCFToken)
        )
        applyCheckEffects(effects)
    }

    private func cancelAllLocalTasks() {
        activePipelineTask?.cancel()
        activePipelineTask = nil
        cancelAllCheckTasks()
        meterTimerGeneration &+= 1
        meterTimerTask?.cancel()
        meterTimerTask = nil
        kernelHeartbeatGeneration &+= 1
        kernelHeartbeatTask?.cancel()
        kernelHeartbeatTask = nil
        kernelHeartbeatRunID = 0
        artifactSyncLoopTask?.cancel()
        artifactSyncLoopTask = nil
        manualArtifactSyncTask?.cancel()
        manualArtifactSyncTask = nil
        isArtifactSyncInFlight = false
        driveCountdownTask?.cancel()
        driveCountdownTask = nil
        sniperTickTask?.cancel()
        sniperTickTask = nil
        wakeObserverBox.invalidate()
        activityController.updateActivity(mode: .none, reason: "app_terminate")
        driveRequestTask?.cancel()
        driveRequestTask = nil
        sshTunnelTask?.cancel()
        sshTunnelTask = nil
        cloudflareExposureTask?.cancel()
        cloudflareExposureTask = nil
        diagnosticCopyHitstopTask?.cancel()
        diagnosticCopyHitstopTask = nil
        for task in customModelLookupTasks.values {
            task.cancel()
        }
        customModelLookupTasks.removeAll()
        hfSearchTask?.cancel()
        hfSearchTask = nil
        popoverTimerTask?.cancel()
        popoverTimerTask = nil
        balanceHoverTimerTask?.cancel()
        balanceHoverTimerTask = nil
        hitstopTimerTask?.cancel()
        hitstopTimerTask = nil
        receiptTimerTask?.cancel()
        receiptTimerTask = nil
        readyConfirmTimerTask?.cancel()
        readyConfirmTimerTask = nil
        portDebounceTask?.cancel()
        portDebounceTask = nil
        renewalConfirmTask?.cancel()
        renewalConfirmTask = nil
        secretRemoveTimerTask?.cancel()
        secretRemoveTimerTask = nil
        oauthTask?.cancel()
        oauthTask = nil
        configSheetActionTask?.cancel()
        configSheetActionTask = nil
        proxyRefreshTask?.cancel()
        proxyRefreshTask = nil
        manualUsageRefreshTask?.cancel()
        manualUsageRefreshTask = nil
        if usageRefreshPhase != .idle {
            usageRefreshPhase = .idle
        }
        activeBootstrapTask?.cancel()
        activeBootstrapTask = nil
        orphanBulkTimer?.cancel()
        orphanBulkTimer = nil
        orphanSettledTimer?.cancel()
        orphanSettledTimer = nil
        codingAgentTask?.cancel()
        codingAgentTask = nil
        codexCopyHitstopTask?.cancel()
        codexCopyHitstopTask = nil
        activeModelSwapTask?.cancel()
        activeModelSwapTask = nil
        modelSwapHitstopTask?.cancel()
        modelSwapHitstopTask = nil
        if modelSwapMachine.state != .idle {
            _ = modelSwapMachine.transition(.abortForPipelineExit)
        }
        modelSwapProgress = nil
        if codingAgentActionPhase != .idle {
            codingAgentActionPhase = .idle
        }
        for task in orphanRowTimers.values {
            task.cancel()
        }
        orphanRowTimers.removeAll()
        for task in orphanStopTasks.values {
            task.cancel()
        }
        orphanStopTasks.removeAll()
    }

    // MARK: - Pipeline Effect Execution

    private func applyPipelineEffects(_ effects: [ColabPipelineMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .runPreflight(let runID):
                recordTimelineMilestone(stage: "preflight", detail: "run=\(runID)")
                executePreflight(runID: runID)

            case .allocateSession(let runID, let attempt):
                recordTimelineMilestone(stage: "allocating", detail: "run=\(runID) attempt=\(attempt)")
                executeAllocateSession(runID: runID, attempt: attempt)

            case .releaseRejectedEndpointAndRetryAllocate(let runID, let rejectedEndpoint, let nextAttempt):
                recordTimelineMilestone(stage: "release_40gb_retry", detail: "rejected=\(rejectedEndpoint) nextAttempt=\(nextAttempt)")
                executeReleaseAndRetryAllocate(runID: runID, rejectedEndpoint: rejectedEndpoint, nextAttempt: nextAttempt)

            case .releaseRejectedEndpoint(let endpoint):
                if let accountID = activeAccount?.id {
                    Task { [backend] in
                        _ = try? await backend.stopAndVerifySession(
                            accountID: accountID,
                            endpoint: endpoint,
                            sessionName: nil,
                            saveToDrive: false
                        )
                    }
                }

            case .startDriveMount(let runID, let endpoint):
                _ = runID
                recordTimelineMilestone(stage: "mountingDrive", detail: "endpoint=\(endpoint)")
                let driveEffects = transitionDriveConsent(.reset)
                applyDriveConsentEffects(driveEffects)
                let startEffects = transitionDriveConsent(.startConsent)
                applyDriveConsentEffects(startEffects)

            case .startBootstrapWorkload(let runID, let endpoint):
                recordTimelineMilestone(stage: "bootstrapping", detail: "endpoint=\(endpoint)")
                executeBootstrapWorkload(runID: runID, endpoint: endpoint)

            case .openTunnel(let runID, let endpoint):
                recordTimelineMilestone(
                    stage: "exposing",
                    detail: "endpoint=\(endpoint) enableSSH=true enableCF=\(effectiveExecutionConfig.enableCloudflareTunnel)"
                )
                if tunnelMachine.state == .lockedClosed || tunnelMachine.isSessionLost {
                    let resetTunnelEffects = tunnelMachine.transition(.resetForNewSession)
                    applyTunnelEffects(resetTunnelEffects, pipelineRunID: runID)
                }
                let tunnelEffects = tunnelMachine.transition(
                    .open(
                        endpoint: endpoint,
                        enableSSH: true,
                        enableCloudflare: effectiveExecutionConfig.enableCloudflareTunnel
                    )
                )
                applyTunnelEffects(tunnelEffects, pipelineRunID: runID)

            case .reattachTunnel(let runID, let endpoint, let origin):
                recordTimelineMilestone(stage: "reattaching", detail: "endpoint=\(endpoint) origin=\(origin.rawValue)")
                executeReattachTunnel(runID: runID, endpoint: endpoint, origin: origin)

            case .reconnectTunnel(let runID, let endpoint, let attempt, let manual):
                // If `tunnelMachine` already drove this reconnect or has an active channel start, do not double-spawn.
                if !tunnelMachine.isAnyChannelInFlight {
                    executeReconnectTunnel(runID: runID, endpoint: endpoint, attempt: attempt, manual: manual)
                }

            case .lockTunnelClosed(let endpoint):
                sshTunnelTask?.cancel()
                sshTunnelTask = nil
                cloudflareExposureTask?.cancel()
                cloudflareExposureTask = nil
                let tunnelEffects = tunnelMachine.transition(.lockForShutdown)
                applyTunnelEffects(tunnelEffects, explicitCloseEndpoint: endpoint)
                if !tunnelEffects.contains(.terminateLocalSSHForward) {
                    Task { [backend] in
                        await backend.closeLocalTunnel(endpoint: endpoint)
                    }
                }

            case .scheduleReadyConfirmationHitstop(let runID):
                recordTimelineMilestone(stage: "ready", detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)")
                startMeterTimer()
                startSessionMaintenanceLoops(runID: runID)
                HimalayaHaptics.success()
                handleLLMReadyCodingAgents(runID: runID)
                readyConfirmTimerTask?.cancel()
                readyConfirmTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(1600))
                    guard !Task.isCancelled, let self else { return }
                    let next = self.pipelineMachine.transition(.readyConfirmationElapsed(runID: runID))
                    self.applyPipelineEffects(next)
                }

            case .clearReadyConfirmation:
                readyConfirmTimerTask?.cancel()
                readyConfirmTimerTask = nil

            case .markExternalSessionTakenOver(let endpoint):
                let attachGen = orphanBannerMachine.attachGeneration
                applyOrphanEffects(
                    orphanBannerMachine.transition(
                        .attachSucceeded(endpoint: endpoint, generation: attachGen > 0 ? attachGen : nil)
                    )
                )

            case .abortPreBillingLaunch(let runID):
                activePipelineTask?.cancel()
                clearActiveAllocationTelemetry()
                footerNotice = .cancelledNoCharge
                let next = pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil))
                applyPipelineEffects(next)

            case .abortAllocationAndReconcile(let runID):
                activePipelineTask?.cancel()
                executeAbortAllocationAndReconcile(runID: runID)

            case .detachReattachWithoutUnassign(let runID, let endpoint, let origin):
                activePipelineTask?.cancel()
                executeDetachReattach(runID: runID, endpoint: endpoint, origin: origin)

            case .restoreExternalSessionAfterDetach(let endpoint, let origin, let costCU):
                _ = costCU
                if pipelineMachine.state == .idle {
                    telemetry.liveBilledCostCU = 0.0
                    footerNotice = .cancelledReattachDetached
                    clearActiveAllocationTelemetry()
                }
                if origin == .externalTakeover {
                    let attachGen = orphanBannerMachine.attachGeneration
                    applyOrphanEffects(
                        orphanBannerMachine.transition(
                            .attachCancelledOrFailed(endpoint: endpoint, generation: attachGen > 0 ? attachGen : nil)
                        )
                    )
                } else {
                    detachedManagedEndpoints.insert(endpoint)
                    if let cached = managedSessionCacheByEndpoint[endpoint] {
                        externalSessionsByEndpoint[endpoint] = cached
                    }
                    applyOrphanEffects(orphanBannerMachine.transition(.surfaceDetachedSession(endpoint: endpoint)))
                }

            case .stopAndVerifySession(let runID, let endpoint, let saveToDrive, let reason):
                recordTimelineMilestone(stage: "windingDown", detail: "reason=\(reason.rawValue) saveToDrive=\(saveToDrive)")
                stopMeterTimer()
                executeStopAndVerify(runID: runID, endpoint: endpoint, saveToDrive: saveToDrive, reason: reason)

            case .scheduleReceiptHitstop(let durationMs):
                stopMeterTimer()
                sendUXEvent(.triggerReceiptHold)
                HimalayaHaptics.success()
                receiptTimerTask?.cancel()
                receiptTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(durationMs))
                    guard !Task.isCancelled, let self else { return }
                    self.clearActiveAllocationTelemetry()
                    let next = self.pipelineMachine.transition(.receiptDismissed)
                    self.applyPipelineEffects(next)
                }

            case .recordSessionLost(let endpoint, let reason, let costCU):
                recordTimelineMilestone(stage: "sessionLost", detail: "endpoint=\(endpoint) reason=\(reason.rawValue)")
                stopMeterTimer()
                recordHistory(outcome: .sessionLost, costCU: costCU)
                clearActiveAllocationTelemetry()
                lastErrorDetails = "endpoint=\(endpoint), reason=\(reason.rawValue)"
                logCompute(.warning, "Remote session lost: reason=\(reason.rawValue)")
                handleSessionLostCodingAgents()
            }
        }
        reconcileSniperWithPipelineState()
        reconcileModelSwapWithPipelineState()
    }

    // MARK: - In-Place Model Hot-Swap (Preserve GPU & Dual Channels)

    /// Pure pre-swap VRAM & token admission check against the live GPU's actual measured VRAM.
    public func evaluateModelSwap(
        _ target: ComputeModelSwapTarget,
        confirmedUnknownVRAM: Bool = false
    ) -> ComputeModelSwapVRAMVerdict {
        ComputeModelSwapPlanner.evaluate(
            target: target,
            activeConfig: effectiveExecutionConfig,
            activeMeasuredVRAMGB: activeMeasuredVRAMGB,
            hasHFToken: hasHFToken,
            confirmedUnknownVRAM: confirmedUnknownVRAM,
            targetModelSpec: modelSpec(for: target),
            activeAccelerator: activeAllocationAccelerator
        )
    }

    /// Starts an in-place model hot-swap on the currently running Colab GPU without releasing
    /// the VM or tearing down SSH/Cloudflare channels. Fail-closed against VRAM overflow and missing HF tokens.
    public func startModelHotSwap(
        target: ComputeModelSwapTarget,
        confirmedUnknownVRAM: Bool = false
    ) {
        guard canHotSwapModelInCurrentState,
              !modelSwapMachine.isBusy,
              pipelineMachine.activeRunID > 0
        else {
            return
        }
        let verdict = evaluateModelSwap(target, confirmedUnknownVRAM: confirmedUnknownVRAM)
        guard verdict.isAllowed else {
            return
        }

        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel {
            sendUXEvent(.closePopover)
        }
        modelSwapProgress = nil
        modelSwapLastErrorDetails = nil
        HimalayaHaptics.tap()

        let effects = modelSwapMachine.transition(
            .startSwap(
                runID: pipelineMachine.activeRunID,
                target: target,
                previousConfig: effectiveExecutionConfig,
                pipelineIsRunning: pipelineMachine.isRunning
            )
        )
        applyModelSwapEffects(effects)
    }

    /// Cancels an in-flight model hot-swap while keeping the GPU and dual channels intact.
    public func cancelModelHotSwap() {
        guard modelSwapMachine.isSwapping else { return }
        HimalayaHaptics.tap()
        let effects = modelSwapMachine.transition(.requestCancel)
        applyModelSwapEffects(effects)
    }

    /// Retries the most recently failed hot-swap target on the preserved GPU.
    public func retryFailedModelSwap() {
        guard case .failed(_, _, let target, let reason, _, _) = modelSwapMachine.state,
              reason != .sessionLost404
        else {
            return
        }
        startModelHotSwap(target: target, confirmedUnknownVRAM: true)
    }

    /// Restores the previously serving model when a hot-swap failed after stopping the old remote server.
    public func restorePreviousModelAfterSwapFailure() {
        guard canHotSwapModelInCurrentState,
              modelSwapMachine.canRestorePreviousModel,
              pipelineMachine.activeRunID > 0
        else {
            return
        }
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel {
            sendUXEvent(.closePopover)
        }
        modelSwapProgress = nil
        modelSwapLastErrorDetails = nil
        HimalayaHaptics.tap()

        let effects = modelSwapMachine.transition(
            .restorePreviousModel(
                runID: pipelineMachine.activeRunID,
                pipelineIsRunning: pipelineMachine.isRunning
            )
        )
        applyModelSwapEffects(effects)
    }

    /// Dismisses a non-blocking hot-swap failure banner.
    public func dismissModelSwapFailure() {
        let effects = modelSwapMachine.transition(.dismissFailure)
        applyModelSwapEffects(effects)
        modelSwapProgress = nil
        modelSwapLastErrorDetails = nil
    }

    private func reconcileModelSwapWithPipelineState() {
        guard !pipelineMachine.isRunning else { return }
        abortModelSwapForPipelineExit()
    }

    private func abortModelSwapForPipelineExit() {
        if stageUXMachine.popoverPhase.activeToken == .hotSwapModel {
            sendUXEvent(.closePopover)
        }
        if modelSwapMachine.state != .idle {
            let effects = modelSwapMachine.transition(.abortForPipelineExit)
            applyModelSwapEffects(effects)
        }
        activeModelSwapTask?.cancel()
        activeModelSwapTask = nil
        modelSwapHitstopTask?.cancel()
        modelSwapHitstopTask = nil
        if modelSwapMachine.state != .idle {
            _ = modelSwapMachine.transition(.abortForPipelineExit)
        }
        modelSwapProgress = nil
        modelSwapProgress = nil
        modelSwapLastErrorDetails = nil
    }

    private func applyModelSwapEffects(_ effects: [ColabModelSwapMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .executeModelSwap(let runID, let swapID, let target, let previousConfig):
                executeModelSwap(
                    runID: runID,
                    swapID: swapID,
                    target: target,
                    previousConfig: previousConfig
                )

            case .cancelSwapTask:
                activeModelSwapTask?.cancel()

            case .commitSwappedConfig(let runID, let target):
                guard pipelineMachine.activeRunID == runID else { continue }
                let updatedExecution = target.applying(to: effectiveExecutionConfig)
                activeExecutionConfig = updatedExecution
                if draftConfig.recipe == target.recipe {
                    draftConfig = target.applying(to: draftConfig)
                } else {
                    schedulePersistState()
                }
                if let customRepo = target.customModelRepoID, !customRepo.isEmpty {
                    ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: target.recipe)
                }
                modelSwapProgress = nil
                modelSwapLastErrorDetails = nil
                recordTimelineMilestone(
                    stage: "model_swap_succeeded",
                    detail: "model=\(target.displayName) quant=\(target.quantization.rawValue)"
                )
                logCompute(.info, "Model hot-swap succeeded in place: \(target.displayName) (\(target.quantization.rawValue))")
                HimalayaHaptics.success()

            case .rebindCodingAgents(let runID):
                rebindImportedCodingAgentsAfterModelSwap(runID: runID)

            case .scheduleSuccessHitstop(let runID, let swapID):
                modelSwapHitstopTask?.cancel()
                modelSwapHitstopTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(ColabModelSwapMachine.successHitstopMs))
                    guard !Task.isCancelled, let self else { return }
                    let next = self.modelSwapMachine.transition(
                        .successHitstopElapsed(runID: runID, swapID: swapID)
                    )
                    self.modelSwapProgress = nil
                    self.applyModelSwapEffects(next)
                }
            }
        }
    }

    private func executeModelSwap(
        runID: UInt64,
        swapID: UInt64,
        target: ComputeModelSwapTarget,
        previousConfig: ComputeDraftConfig
    ) {
        guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
            let err = ComputeBackendError.activeAccountNotAdopted
            modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(localizedBackendError(err))
            let effects = modelSwapMachine.transition(
                .swapFailed(
                    runID: runID,
                    swapID: swapID,
                    reason: .backendError,
                    oldServerStopped: false
                )
            )
            applyModelSwapEffects(effects)
            return
        }

        var targetConfig = target.applying(to: previousConfig)
        if let resolvedGPU = activeAllocationAccelerator {
            targetConfig.accelerator = resolvedGPU
            if !resolvedGPU.supports80GBStrictFilter {
                targetConfig.require80GB = false
            }
        }
        let maxRunOverride = activeRunMaxRunMinutesOverride
        recordTimelineMilestone(
            stage: "model_swap_start",
            detail: "swap=\(swapID) target=\(target.displayName) quant=\(target.quantization.rawValue)"
        )
        logCompute(.info, "Starting in-place model hot-swap (swap=\(swapID)): \(target.displayName)")

        let progressGate = OSAllocatedUnfairLock<(
            stage: ComputeWorkloadStage?,
            oldServerStopped: Bool,
            lastEmitNs: UInt64
        )>(initialState: (nil, !modelSwapMachine.oldModelStillServing, 0))

        modelSwapHitstopTask?.cancel()
        modelSwapHitstopTask = nil
        activeModelSwapTask?.cancel()
        activeModelSwapTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.bootstrapWorkload(
                    accountID: accountID,
                    sessionName: sessionName,
                    config: targetConfig,
                    maxRunMinutesOverride: maxRunOverride,
                    preserveWatchdogDeadline: true
                ) { progress in
                    let now = DispatchTime.now().uptimeNanoseconds
                    let hasMeasuredVRAM = (progress.measuredVRAMGB ?? 0) > 0
                    let mappedStage = Self.modelSwapStage(for: progress.stage)
                    let decision = progressGate.withLock { gate -> (shouldForward: Bool, oldStopped: Bool) in
                        let nextOldStopped = gate.oldServerStopped || progress.oldServerStopped || mappedStage != .downloading
                        let oldStoppedChanged = nextOldStopped != gate.oldServerStopped
                        let isStageChange = gate.stage != progress.stage
                        let isComplete = progress.fractionCompleted >= 1.0
                        gate.oldServerStopped = nextOldStopped
                        if hasMeasuredVRAM || isStageChange || isComplete || oldStoppedChanged || now &- gate.lastEmitNs >= 250_000_000 {
                            gate.stage = progress.stage
                            gate.lastEmitNs = now
                            return (true, nextOldStopped)
                        }
                        return (false, nextOldStopped)
                    }
                    guard decision.shouldForward else { return }
                    Task { @MainActor [weak self] in
                        guard let self,
                              self.pipelineMachine.activeRunID == runID,
                              self.modelSwapMachine.activeSwapID == swapID,
                              self.modelSwapMachine.isBusy
                        else {
                            return
                        }
                        if self.modelSwapMachine.isSwapping {
                            self.modelSwapProgress = progress
                        }
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 {
                            self.activeMeasuredVRAMGB = measured
                        }
                        let next = self.modelSwapMachine.transition(
                            .progressUpdated(
                                runID: runID,
                                swapID: swapID,
                                stage: mappedStage,
                                oldServerStopped: decision.oldStopped
                            )
                        )
                        self.applyModelSwapEffects(next)
                    }
                }

                guard self.pipelineMachine.activeRunID == runID,
                      self.modelSwapMachine.activeSwapID == swapID
                else {
                    return
                }
                // Even if cancel raced right at the finish line, bootstrapWorkload exited 0 and passed
                // remote /health == 200. Late-commit faithfully so local state and Coding Agents match the GPU.
                let next = self.modelSwapMachine.transition(
                    .swapSucceeded(runID: runID, swapID: swapID)
                )
                self.applyModelSwapEffects(next)
            } catch {
                guard self.pipelineMachine.activeRunID == runID,
                      self.modelSwapMachine.activeSwapID == swapID
                else {
                    return
                }
                let finalState = progressGate.withLock { $0 }
                let isCancellation = Task.isCancelled
                    || (error is CancellationError)
                    || ((error as? ComputeBackendError) == .cancelled)
                    || self.modelSwapMachine.isCanceling

                if isCancellation {
                    let stillServing = self.modelSwapMachine.oldModelStillServing && !finalState.oldServerStopped
                    self.modelSwapProgress = nil
                    self.recordTimelineMilestone(
                        stage: "model_swap_canceled",
                        detail: "swap=\(swapID) oldModelStillServing=\(stillServing)"
                    )
                    let next = self.modelSwapMachine.transition(
                        .cancelCompleted(
                            runID: runID,
                            swapID: swapID,
                            oldModelStillServing: stillServing
                        )
                    )
                    self.applyModelSwapEffects(next)
                    return
                }

                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404 {
                    self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(
                        self.localizedBackendError(computeErr)
                    )
                    self.modelSwapProgress = nil
                    self.recordTimelineMilestone(
                        stage: "model_swap_session_lost_404",
                        detail: "swap=\(swapID)"
                    )
                    let swapEffects = self.modelSwapMachine.transition(
                        .swapFailed(
                            runID: runID,
                            swapID: swapID,
                            reason: .sessionLost404,
                            oldServerStopped: true
                        )
                    )
                    self.applyModelSwapEffects(swapEffects)
                    let pipelineEffects = self.pipelineMachine.transition(
                        .remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)
                    )
                    self.applyPipelineEffects(pipelineEffects)
                    return
                }

                let activeStage = self.modelSwapMachine.activeStage ?? Self.modelSwapStage(for: finalState.stage ?? .pullingModel)
                let reason = Self.classifyModelSwapFailureReason(
                    error: error,
                    stage: activeStage,
                    oldServerStopped: finalState.oldServerStopped
                )
                self.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(
                    self.localizedBackendError(error)
                )
                self.modelSwapProgress = nil
                self.recordTimelineMilestone(
                    stage: "model_swap_failed",
                    detail: "swap=\(swapID) reason=\(reason.rawValue) oldStopped=\(finalState.oldServerStopped)"
                )
                self.logCompute(.warning, "Model hot-swap failed (GPU preserved): reason=\(reason.rawValue), oldStopped=\(finalState.oldServerStopped)")
                // HARD INVARIANT: Never emit failure/stop/close events to pipelineMachine or tunnelMachine.
                let next = self.modelSwapMachine.transition(
                    .swapFailed(
                        runID: runID,
                        swapID: swapID,
                        reason: reason,
                        oldServerStopped: finalState.oldServerStopped
                    )
                )
                self.applyModelSwapEffects(next)
            }
        }
    }

    private nonisolated static func modelSwapStage(for stage: ComputeWorkloadStage) -> ColabModelSwapMachine.Stage {
        switch stage {
        case .installingWatchdog, .pullingModel:
            return .downloading
        case .startingServer:
            return .restartingServer
        case .healthChecking:
            return .healthChecking
        }
    }

    private static func classifyModelSwapFailureReason(
        error: any Error,
        stage: ColabModelSwapMachine.Stage,
        oldServerStopped: Bool
    ) -> ColabModelSwapMachine.FailureReason {
        let lower: String
        let structuredToken: String?
        if let computeErr = error as? ComputeBackendError {
            switch computeErr {
            case .sessionLost404:
                return .sessionLost404
            case .backendFailure(let code):
                lower = code.lowercased()
                let rawHead = lower
                    .split(whereSeparator: { $0 == ":" || $0 == "|" || $0.isWhitespace })
                    .first
                    .map(String.init)
                structuredToken = rawHead
            default:
                lower = String(describing: computeErr).lowercased()
                structuredToken = nil
            }
        } else {
            lower = error.localizedDescription.lowercased()
            structuredToken = nil
        }

        // 1. Exact priority mapping for structured remote `HIMALAYA_WORKLOAD_ERR:` codes
        if let token = structuredToken {
            switch token {
            case "hf_auth_401", "hf_auth_403":
                return .missingHFToken
            case "hf_not_found_404", "disk_insufficient", "download_failed", "download_timeout":
                return .downloadFailed
            case "server_start_oom", "workload_exited_early":
                return .serverStartOrOOMFailed
            case "warmup_timeout", "workload_healthcheck_timeout":
                return .healthCheckTimeout
            default:
                break
            }
        }

        // 2. Fallback heuristic classification
        if lower.contains("hf_auth_401")
            || lower.contains("hf_auth_403")
            || lower.contains("hf_token")
            || lower.contains("gated")
            || lower.contains("401")
            || lower.contains("403")
            || lower.contains("unauthorized")
            || lower.contains("forbidden")
        {
            return .missingHFToken
        }
        if lower.contains("warmup_timeout")
            || lower.contains("workload_healthcheck_timeout")
            || lower.contains("health_timeout")
            || lower.contains("healthcheck")
            || lower.contains("health_check")
            || (stage == .healthChecking && lower.contains("timeout"))
        {
            return .healthCheckTimeout
        }
        if lower.contains("server_start_oom")
            || lower.contains("workload_exited_early")
            || lower.contains("oom")
            || lower.contains("out of memory")
            || lower.contains("cuda")
            || lower.contains("server_start")
            || lower.contains("workload_warmup_failed")
        {
            return .serverStartOrOOMFailed
        }
        // Any download/disk/not-found failure — including Tier-2 disk reclaim failures after oldServerStopped == true —
        // MUST classify as `.downloadFailed` rather than misleadingly claiming OOM.
        if stage == .downloading
            || lower.contains("hf_not_found_404")
            || lower.contains("disk_insufficient")
            || lower.contains("download")
            || lower.contains("hf_hub")
            || lower.contains("disk")
            || lower.contains("space")
        {
            return .downloadFailed
        }
        if stage == .restartingServer {
            return .serverStartOrOOMFailed
        }
        if stage == .healthChecking {
            return .healthCheckTimeout
        }
        return oldServerStopped ? .serverStartOrOOMFailed : .backendError
    }

    private func diagnosticModelSwapSummary() -> String? {
        switch modelSwapMachine.state {
        case .idle:
            return nil
        case .swapping(_, let swapID, let target, let stage, let oldStillServing, _):
            return "swapping(id=\(swapID), target=\(target.displayName), stage=\(stage.rawValue), oldStillServing=\(oldStillServing))"
        case .canceling(_, let swapID, let target, let oldStillServing, _):
            return "canceling(id=\(swapID), target=\(target.displayName), oldStillServing=\(oldStillServing))"
        case .succeeded(_, let swapID, let target):
            return "succeeded(id=\(swapID), target=\(target.displayName))"
        case .failed(_, let swapID, let target, let reason, let oldStillServing, _):
            return "failed(id=\(swapID), target=\(target.displayName), reason=\(reason.rawValue), oldStillServing=\(oldStillServing))"
        }
    }

    // MARK: - Sniper FSM Execution

    private struct SniperCoarsePhase: Equatable {
        enum Kind: Equatable {
            case idle
            case armed(generation: UInt64, recurrence: SniperRecurrence, cadence: SniperCadence, keepMacAwake: Bool)
            case waiting(
                generation: UInt64,
                candidateIndex: Int,
                attempt: Int,
                maxAttempts: Int,
                cadence: SniperCadence,
                backoff: ComputeSniperMachine.BackoffReason
            )
            case probing(generation: UInt64, candidateIndex: Int, attempt: Int, maxAttempts: Int)
            case stopped(reason: ComputeSniperMachine.StopReason)
        }

        let kind: Kind

        init(_ state: ComputeSniperMachine.State) {
            switch state {
            case .idle:
                self.kind = .idle
            case .armed(let gen, let schedule, let cadence, _, _, let keepAwake, _, _, _):
                self.kind = .armed(generation: gen, recurrence: schedule.recurrence, cadence: cadence, keepMacAwake: keepAwake)
            case .waiting(let gen, _, let cadence, _, let idx, let attempt, let maxAttempts, _, _, _, _, _, _, _, let backoff):
                self.kind = .waiting(
                    generation: gen,
                    candidateIndex: idx,
                    attempt: attempt,
                    maxAttempts: maxAttempts,
                    cadence: cadence,
                    backoff: backoff
                )
            case .probing(let gen, _, _, _, let idx, let attempt, let maxAttempts, _, _, _, _, _, _):
                self.kind = .probing(generation: gen, candidateIndex: idx, attempt: attempt, maxAttempts: maxAttempts)
            case .stopped(let reason):
                self.kind = .stopped(reason: reason)
            }
        }
    }

    private func transitionSniper(_ event: ComputeSniperMachine.Event) -> [ComputeSniperMachine.Effect] {
        let beforeArmed = currentPersistedArmedSniperState()
        let oldPhase = SniperCoarsePhase(_sniperMachine.state)
        let effects = _sniperMachine.transition(event)
        let newRemaining = _sniperMachine.state.remainingSeconds
        if telemetry.sniperRemainingSeconds != newRemaining {
            telemetry.sniperRemainingSeconds = newRemaining
        }
        let newPhase = SniperCoarsePhase(_sniperMachine.state)
        if oldPhase != newPhase {
            sniperPhaseRevision &+= 1
        }
        let afterArmed = currentPersistedArmedSniperState()
        if beforeArmed != afterArmed {
            schedulePersistState()
        }
        return effects
    }

    private func applySniperEffects(_ effects: [ComputeSniperMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelTickTimer:
                sniperTickTask?.cancel()
                sniperTickTask = nil

            case .startTickTimer(let generation):
                sniperTickTask?.cancel()
                let tickDuration = sniperTickDuration
                sniperTickTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: tickDuration)
                        guard !Task.isCancelled, let self else { return }
                        guard self._sniperMachine.state.activeGeneration == generation else {
                            return
                        }
                        let now = self.clockProvider()
                        let nextEffects = self.transitionSniper(
                            .reconcileClock(
                                generation: generation,
                                now: now,
                                pipelineBusy: self.pipelineMachine.isBusy,
                                calendar: self.calendar
                            )
                        )
                        self.applySniperEffects(nextEffects)
                    }
                }

            case .updateActivityMode(let mode):
                activityController.updateActivity(
                    mode: mode,
                    reason: "Himalaya GPU Sniper (\(mode.rawValue))"
                )

            case .launchProbe(let generation, let candidate, let attempt):
                guard !pipelineMachine.isBusy else { continue }
                var execConfig = draftConfig
                execConfig.accelerator = candidate.accelerator
                execConfig.requestHighMem = candidate.requestHighMem
                execConfig.require80GB = candidate.require80GB
                let isWindowed: Bool = if case .probing(_, .windowed, _, _, _, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                    true
                } else {
                    false
                }
                if isWindowed && sniperScheduleConfig.extendIdleGuardOnGrab {
                    execConfig.idleShutdownMinutes = ComputeGuardsConfig.maxIdleMinutes
                    activeRunMaxRunMinutesOverride = ComputeGuardsConfig.maxRunMinutesLimit
                } else {
                    activeRunMaxRunMinutesOverride = nil
                }
                activeExecutionConfig = execConfig
                activeRunOriginatesFromSniper = true
                wasAcquiredBySniper = false
                let maxAttempts = _sniperMachine.state.maxAttempts
                logCompute(
                    .info,
                    "Sniper launching GPU allocation attempt \(attempt)/\(maxAttempts) (\(candidate.accelerator.cliFlagValue), highMem=\(candidate.requestHighMem), require80GB=\(candidate.require80GB), gen=\(generation))"
                )
                isSniperLaunchInFlight = true
                requestStartRun(confirmUnknownVRAM: sniperConfirmedUnknownVRAM)
                isSniperLaunchInFlight = false
            }
        }
    }

    private func recordSniperTelemetry(
        at date: Date,
        accelerator: ColabAccelerator,
        outcome: SniperTelemetryOutcome
    ) {
        let hour = calendar.component(.hour, from: date)
        sniperTelemetry.record(
            SniperTelemetryRecord(
                timestamp: date,
                hourOfDay: hour,
                accelerator: accelerator,
                outcome: outcome
            )
        )
        schedulePersistState()
    }

    private static func telemetryOutcome(for outcome: SniperProbeOutcome) -> SniperTelemetryOutcome {
        switch outcome {
        case .capacityMiss503:
            return .capacityMiss
        case .rateLimited429:
            return .rateLimited429
        case .precondition412:
            return .precondition412
        case .acceleratorRejected400:
            return .rejected400
        case .proxyOrBalanceTransient, .hardBlocked:
            return .hardBlocked
        }
    }

    private func reconcileSniperWithPipelineState() {
        switch pipelineMachine.state {
        case .mountingDrive, .bootstrapping, .exposing, .channelUnavailable, .ready, .recoveringTunnel, .reattaching:
            if case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                let cand = candidates.indices.contains(idx) ? candidates[idx] : candidates.first
                let now = clockProvider()
                if let gpu = activeAllocationAccelerator ?? cand?.accelerator {
                    recordSniperTelemetry(at: now, accelerator: gpu, outcome: .acquired)
                }
                wasAcquiredBySniper = true
                logCompute(.info, "GPU allocated; sniper acquired resource cleanly")
                applySniperEffects(transitionSniper(.probeSucceeded(generation: gen)))
            } else if _sniperMachine.state.isActive {
                cancelSniper()
            }

        case .failed(let reason):
            if case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = _sniperMachine.state {
                let cand = candidates.indices.contains(idx) ? candidates[idx] : candidates.first
                let outcome: SniperProbeOutcome
                if reason == .preflightRejected, let blockReason = lastPreflightBlockedReason {
                    switch blockReason {
                    case .balanceUnknown, .networkOffline:
                        outcome = .proxyOrBalanceTransient
                    case .balanceBelowFloor:
                        outcome = .hardBlocked(.balanceBelowFloor)
                    case .accountExpired, .keyringLocked, .noActiveAccount:
                        outcome = .hardBlocked(.oauthAuthorizationRequired)
                    default:
                        outcome = .hardBlocked(.launchGateBlocked)
                    }
                } else {
                    outcome = SniperProbeOutcome.fromPipelineFailureReason(reason)
                }
                let now = clockProvider()
                if let gpu = cand?.accelerator ?? activeExecutionConfig?.accelerator {
                    recordSniperTelemetry(at: now, accelerator: gpu, outcome: Self.telemetryOutcome(for: outcome))
                }
                let prevAttempt = _sniperMachine.state.currentAttempt
                let effects = transitionSniper(
                    .probeOutcome(
                        generation: gen,
                        outcome: outcome,
                        now: now,
                        jitterUnit: jitterUnitProvider(),
                        calendar: calendar
                    )
                )
                applySniperEffects(effects)
                switch _sniperMachine.state {
                case .stopped(let stopReason):
                    logCompute(.warning, "Sniper halted after attempt \(prevAttempt): \(stopReason)")
                case .waiting(_, _, _, _, _, let nextAttempt, let maxAttempts, _, _, _, _, _, _, let rem, let backoff):
                    logCompute(.info, "Sniper attempt \(prevAttempt) settled (\(backoff)); next attempt \(nextAttempt)/\(maxAttempts) in \(rem)s")
                case .armed:
                    logCompute(.info, "Sniper window ended on attempt \(prevAttempt); rolled over to next daily window")
                case .idle, .probing:
                    break
                }
            } else if immediateAutoRetryEnabled && _sniperMachine.state == .idle && reason.supportsAutoRetry {
                let now = clockProvider()
                let candidates = compatibleSniperLadder
                let effects = transitionSniper(
                    .startImmediate(
                        cadence: sniperScheduleConfig.cadence,
                        candidates: candidates,
                        maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts,
                        keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
                        now: now,
                        jitterUnit: jitterUnitProvider(),
                        pipelineBusy: pipelineMachine.isBusy
                    )
                )
                applySniperEffects(effects)
                logCompute(.info, "GPU capacity unavailable; immediate sniper armed (cadence=\(sniperScheduleConfig.cadence.rawValue))")
            }

        case .preflight, .allocating, .canceling:
            // Strict `.canceling` mutex: NEVER advance sniper until pipeline finishes teardown and enters `.failed`/`.idle`.
            break

        case .idle, .sessionLost, .windingDown, .receipt:
            if _sniperMachine.state.isProbing {
                cancelSniper()
            } else if pipelineMachine.state == .idle, case .stopped(.acquired) = _sniperMachine.state {
                applySniperEffects(transitionSniper(.dismissToIdle))
            }
        }
    }

    private func executePreflight(runID: UInt64) {
        activePipelineTask?.cancel()
        lastPreflightBlockedReason = nil
        let isSniper = activeRunOriginatesFromSniper
        let configToValidate = effectiveExecutionConfig
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            if self.toolchainReport == nil {
                self.toolchainReport = try? await self.backend.inspectToolchain(
                    requiresPySocks: self.requiresPySocksForProxy
                )
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            var verdict = self.launchGateVerdict(for: configToValidate)
            if isSniper,
               case .blocked(.balanceUnknown) = verdict,
               let accountID = self.activeAccount?.id
            {
                await self.refreshUsageAndSessions(for: accountID)
                guard self.pipelineMachine.activeRunID == runID else { return }
                verdict = self.launchGateVerdict(for: configToValidate)
            }
            if verdict.isBlocked {
                if case .blocked(let reason) = verdict {
                    self.lastPreflightBlockedReason = reason
                }
                let next = self.pipelineMachine.transition(.preflightFailed(runID: runID))
                self.applyPipelineEffects(next)
                return
            }
            let next = self.pipelineMachine.transition(.preflightPassed(runID: runID))
            self.applyPipelineEffects(next)
        }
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
        let request = ComputeAllocationRequest(
            accountID: accountID,
            sessionName: sessionName,
            accelerator: execConfig.accelerator,
            requestHighMem: execConfig.requestHighMem,
            require80GB: execConfig.effectiveRequire80GB
        )
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.backend.allocateSession(request: request)
                if self.pendingAllocationSessionName == sessionName {
                    self.pendingAllocationSessionName = nil
                }
                // Always feed allocationSucceeded so anti-orphan-billing releases late endpoints even if runID changed
                if self.pipelineMachine.activeRunID != runID {
                    let next = self.pipelineMachine.transition(
                        .allocationSucceeded(
                            runID: runID,
                            endpoint: result.endpoint,
                            requiresDriveMount: false,
                            deferDriveMountAfterBootstrap: false
                        )
                    )
                    self.applyPipelineEffects(next)
                    return
                }
                if execConfig.effectiveRequire80GB && result.measuredVRAMGB < 70.0 {
                    let next = self.pipelineMachine.transition(
                        .allocationInsufficientVRAM(runID: runID, rejectedEndpoint: result.endpoint)
                    )
                    self.applyPipelineEffects(next)
                    return
                }
                self.activeSessionName = result.sessionName
                self.activeMeasuredVRAMGB = result.measuredVRAMGB
                self.activeAllocationAccelerator = result.accelerator
                self.lastAllocationError = nil
                self.billingStartedAt = self.clockProvider()
                let effectiveMaxRun = self.activeRunMaxRunMinutesOverride ?? self.guardsConfig.maxRunMinutes
                self.watchdogDeadlineAt = self.clockProvider().addingTimeInterval(TimeInterval(effectiveMaxRun * 60))
                self.logCompute(.info, "Allocated GPU \(result.accelerator.cliFlagValue) (\(Int(result.measuredVRAMGB)) GB) attempt=\(attempt)")
                let next = self.pipelineMachine.transition(
                    .allocationSucceeded(
                        runID: runID,
                        endpoint: result.endpoint,
                        requiresDriveMount: execConfig.mountDrive,
                        deferDriveMountAfterBootstrap: execConfig.recipe != .comfyui
                    )
                )
                self.applyPipelineEffects(next)
            } catch {
                if self.pendingAllocationSessionName == sessionName {
                    self.pendingAllocationSessionName = nil
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                let backendError = error as? ComputeBackendError
                self.lastAllocationError = backendError
                self.lastErrorDetails = self.localizedBackendError(error)
                if backendError == .oauthAuthorizationRequired {
                    self.invalidateCheckItem(.account)
                }
                let failureReason: ColabPipelineFailureReason = if let backendError {
                    ColabPipelineFailureReason.fromAllocationError(backendError)
                } else {
                    .allocationCapacity503
                }
                self.recordTimelineMilestone(stage: "allocation_failed", detail: self.lastErrorDetails)
                let next = self.pipelineMachine.transition(.allocationFailed(runID: runID, reason: failureReason))
                self.applyPipelineEffects(next)
            }
        }
    }

    private func executeReleaseAndRetryAllocate(runID: UInt64, rejectedEndpoint: String, nextAttempt: Int) {
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)))
            return
        }
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            _ = try? await self.backend.stopAndVerifySession(
                accountID: accountID,
                endpoint: rejectedEndpoint,
                sessionName: nil,
                saveToDrive: false
            )
            guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
            self.executeAllocateSession(runID: runID, attempt: nextAttempt)
        }
    }

    private func executeBootstrapWorkload(runID: UInt64, endpoint: String) {
        guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.bootstrapFailed(runID: runID)))
            return
        }
        let configSnapshot = effectiveExecutionConfig
        let maxRunOverride = activeRunMaxRunMinutesOverride
        let progressGate = OSAllocatedUnfairLock<(stage: ComputeWorkloadStage?, lastEmitNs: UInt64)>(
            initialState: (nil, 0)
        )
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.backend.bootstrapWorkload(
                    accountID: accountID,
                    sessionName: sessionName,
                    config: configSnapshot,
                    maxRunMinutesOverride: maxRunOverride
                ) { progress in
                    let now = DispatchTime.now().uptimeNanoseconds
                    let hasMeasuredVRAM = (progress.measuredVRAMGB ?? 0) > 0
                    let shouldForward = progressGate.withLock { gate -> Bool in
                        let isStageChange = gate.stage != progress.stage
                        let isComplete = progress.fractionCompleted >= 1.0
                        if hasMeasuredVRAM || isStageChange || isComplete || now &- gate.lastEmitNs >= 250_000_000 {
                            gate.stage = progress.stage
                            gate.lastEmitNs = now
                            return true
                        }
                        return false
                    }
                    guard shouldForward else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.pipelineMachine.activeRunID == runID else { return }
                        self.lastProgressEmitUptimeNs = now
                        self.telemetry.workloadProgress = progress
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 {
                            self.activeMeasuredVRAMGB = measured
                        }
                    }
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                let next = self.pipelineMachine.transition(.bootstrapSucceeded(runID: runID))
                self.applyPipelineEffects(next)
            } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                self.recordTimelineMilestone(stage: "bootstrap_failed", detail: self.lastErrorDetails)
                let next = self.pipelineMachine.transition(.bootstrapFailed(runID: runID))
                self.applyPipelineEffects(next)
            }
        }
    }

    private func executeReattachTunnel(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
            return
        }
        activeTakeoverOriginSession = externalSessionsByEndpoint[endpoint]
        isActiveRunExternalTakeover = (origin == .externalTakeover)
        let resolvedAccelerator = activeTakeoverOriginSession?.accelerator ?? draftConfig.accelerator
        activeAllocationAccelerator = resolvedAccelerator
        var reattachedExec = activeExecutionConfig ?? draftConfig
        reattachedExec.accelerator = resolvedAccelerator
        if !resolvedAccelerator.supports80GBStrictFilter {
            reattachedExec.require80GB = false
        }
        activeExecutionConfig = reattachedExec
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            do {
                let adoptedName: String
                if origin == .externalTakeover {
                    adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                } else {
                    adoptedName = self.activeSessionName ?? "reattach-\(endpoint)"
                }
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.activeSessionName = adoptedName
                let resetEffects = self.tunnelMachine.transition(.resetForNewSession)
                self.applyTunnelEffects(resetEffects, pipelineRunID: runID)
                let openEffects = self.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false))
                self.applyTunnelEffects(openEffects, pipelineRunID: runID)
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                let next = self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: true))
                self.applyPipelineEffects(next)
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                let next = self.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: self.liveBilledCostCU))
                self.applyPipelineEffects(next)
            } catch {
                guard !Task.isCancelled, self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = self.localizedBackendError(error)
                let next = self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false))
                self.applyPipelineEffects(next)
            }
        }
    }

    private func executeReconnectTunnel(runID: UInt64, endpoint: String, attempt: Int, manual: Bool) {
        _ = attempt
        guard activeAccount?.id != nil else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(
                pipelineMachine.transition(
                    .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)
                )
            )
            return
        }

        // Delegate reconnect directly to `tunnelMachine` so SSH retries never split-brain or kill Cloudflare.
        switch tunnelMachine.state {
        case .active:
            let dropEvent: ColabTunnelMachine.Event = manual
                ? .requestManualReconnect
                : (tunnelMachine.isSSHConnected
                    ? .connectionDropped(generation: tunnelMachine.activeGeneration)
                    : .requestManualReconnect)
            let dropEffects = tunnelMachine.transition(dropEvent)
            applyTunnelEffects(dropEffects, pipelineRunID: runID)
        case .disconnected, .lockedClosed, .sessionLost:
            let resetEffects = tunnelMachine.transition(.resetForNewSession)
            applyTunnelEffects(resetEffects, pipelineRunID: runID)
            let openEffects = tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false))
            applyTunnelEffects(openEffects, pipelineRunID: runID)
        }
    }

    private func executeAbortAllocationAndReconcile(runID: UInt64) {
        let accountID = activeAccount?.id
        let pendingName = pendingAllocationSessionName
        pendingAllocationSessionName = nil
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            if let accountID {
                let liveSessions = (try? await self.backend.listServerSessions(accountID: accountID)) ?? []
                if let pendingName,
                   let orphan = liveSessions.first(where: { $0.sessionName == pendingName })
                {
                    do {
                        let stopResult = try await self.backend.stopAndVerifySession(
                            accountID: accountID,
                            endpoint: orphan.endpoint,
                            sessionName: orphan.sessionName,
                            saveToDrive: false
                        )
                        guard self.pipelineMachine.activeRunID == runID else { return }
                        if !stopResult.verifiedStopped {
                            self.clearActiveAllocationTelemetry()
                            self.lastErrorDetails = self.l10nProvider().computeStopUnverifiedSummary
                            let failNext = self.pipelineMachine.transition(
                                .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))
                            )
                            self.applyPipelineEffects(failNext)
                            return
                        }
                    } catch {
                        guard self.pipelineMachine.activeRunID == runID else { return }
                        self.clearActiveAllocationTelemetry()
                        self.lastErrorDetails = self.localizedBackendError(error)
                        let failNext = self.pipelineMachine.transition(
                            .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))
                        )
                        self.applyPipelineEffects(failNext)
                        return
                    }
                }
                await self.refreshUsageAndSessions(for: accountID)
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            self.clearActiveAllocationTelemetry()
            self.footerNotice = .cancelledNoCharge
            let next = self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil))
            self.applyPipelineEffects(next)
        }
    }

    private func executeDetachReattach(runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        let accountID = activeAccount?.id
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            await self.backend.closeLocalTunnel(endpoint: endpoint)
            if origin == .externalTakeover, let accountID {
                let detachFn = self.backend.releaseAdoptedExternalBinding
                await detachFn(accountID, endpoint)
            }
            self.isActiveRunExternalTakeover = false
            if self.agentPreferences.autoCleanupOnStop {
                _ = await self.performAutomaticCodingAgentCleanup()
            } else {
                await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            self.clearActiveAllocationTelemetry()
            let next = self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil))
            self.applyPipelineEffects(next)
        }
    }

    private func executeStopAndVerify(runID: UInt64, endpoint: String, saveToDrive: Bool, reason: ColabWindDownReason) {
        let isCanceling: Bool = if case .canceling = pipelineMachine.state { true } else { false }
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            let event: ColabPipelineMachine.Event = isCanceling
                ? .cancelUnverified(runID: runID)
                : .windDownUnverified(runID: runID)
            applyPipelineEffects(pipelineMachine.transition(event))
            return
        }
        let sessionName = activeSessionName
        let duration = liveElapsedSeconds
        let cost = liveBilledCostCU
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            var cleanedAgentCount = 0
            if self.agentPreferences.autoCleanupOnStop {
                cleanedAgentCount = await self.performAutomaticCodingAgentCleanup()
            }
            if !isCanceling {
                await self.performFinalBestEffortArtifactSyncBeforeStop(
                    accountID: accountID,
                    endpoint: endpoint,
                    sessionName: sessionName
                )
            }
            do {
                let result = try await self.backend.stopAndVerifySession(
                    accountID: accountID,
                    endpoint: endpoint,
                    sessionName: sessionName,
                    saveToDrive: saveToDrive
                )
                guard self.pipelineMachine.activeRunID == runID else { return }
                if result.verifiedStopped {
                    self.lastStopCleanedAgentCount = cleanedAgentCount
                    if !self.agentPreferences.autoCleanupOnStop {
                        await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                    }
                    if saveToDrive {
                        self.lastSavedToDriveAt = Date()
                    }
                    if isCanceling {
                        self.recordHistory(outcome: .cancelled, costCU: cost)
                        self.clearActiveAllocationTelemetry()
                        // Billing truth: a remote GPU was already allocated & billed; NEVER display `.cancelledNoCharge`.
                        self.footerNotice = .none
                        let next = self.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil))
                        self.applyPipelineEffects(next)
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
                        let next = self.pipelineMachine.transition(
                            .windDownVerified(runID: runID, durationSeconds: duration, costCU: cost)
                        )
                        self.applyPipelineEffects(next)
                    }
                    await self.refreshUsageAndSessions(for: accountID)
                } else {
                    if !self.agentPreferences.autoCleanupOnStop {
                        await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                    }
                    self.lastErrorDetails = self.l10nProvider().computeStopUnverifiedSummary
                    let event: ColabPipelineMachine.Event = isCanceling
                        ? .cancelUnverified(runID: runID)
                        : .windDownUnverified(runID: runID)
                    self.applyPipelineEffects(self.pipelineMachine.transition(event))
                }
            } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                if !self.agentPreferences.autoCleanupOnStop {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
                self.lastErrorDetails = self.localizedBackendError(error)
                let event: ColabPipelineMachine.Event = isCanceling
                    ? .cancelUnverified(runID: runID)
                    : .windDownUnverified(runID: runID)
                self.applyPipelineEffects(self.pipelineMachine.transition(event))
            }
        }
    }

    // MARK: - Tunnel Effect Execution

    private func applyTunnelEffects(
        _ effects: [ColabTunnelMachine.Effect],
        pipelineRunID: UInt64? = nil,
        explicitCloseEndpoint: String? = nil,
        suppressReconnectSpawn: Bool = false,
        deferLocalTunnelClose: Bool = false
    ) {
        let runID = pipelineRunID ?? pipelineMachine.activeRunID
        let hasPendingSSHSpawn = !suppressReconnectSpawn && effects.contains {
            if case .spawnLocalSSHForward = $0 { return true }
            return false
        }
        let hasPendingCFStart = effects.contains {
            if case .startCloudflareTunnel = $0 { return true }
            return false
        }

        for effect in effects {
            switch effect {
            case .spawnLocalSSHForward(let generation, let endpoint, let attempt):
                guard !suppressReconnectSpawn else { continue }
                guard let accountID = activeAccount?.id else {
                    let msg = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    lastSSHErrorDetails = msg
                    lastErrorDetails = msg
                    let failEffects = tunnelMachine.transition(.sshFailed(generation: generation))
                    applyTunnelEffects(failEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort
                let sessionName = activeSessionName
                sshTunnelTask?.cancel()
                sshTunnelTask = Task { [weak self] in
                    guard let self else { return }
                    if attempt > 0 {
                        await self.backend.closeLocalTunnel(endpoint: endpoint)
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        if self.enableIO {
                            let backoffSeconds = min(8, attempt * 2)
                            try? await Task.sleep(for: .seconds(backoffSeconds))
                            guard !Task.isCancelled,
                                  self.pipelineMachine.activeRunID == runID,
                                  self.tunnelMachine.activeGeneration == generation
                            else { return }
                        }
                    }
                    do {
                        let handle = try await self.backend.openLocalTunnel(
                            accountID: accountID,
                            sessionName: sessionName,
                            endpoint: endpoint,
                            localPort: port,
                            remotePort: port
                        )
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else {
                            await self.backend.closeLocalTunnel(endpoint: endpoint)
                            return
                        }
                        self.activeTunnelHandle = handle
                        self.lastSSHErrorDetails = nil
                        if case .reattaching = self.pipelineMachine.state {
                            let now = self.clockProvider()
                            self.billingStartedAt = now
                            self.watchdogDeadlineAt = now.addingTimeInterval(TimeInterval(self.guardsConfig.maxRunMinutes * 60))
                        }
                        self.recordTimelineMilestone(stage: "ssh_connected", detail: "port=\(handle.localPort) attempt=\(attempt)")
                        let nextTunnel = self.tunnelMachine.transition(.connectionEstablished(generation: generation))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .sessionLost404 {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(err)
                        self.lastSSHErrorDetails = msg
                        self.lastErrorDetails = msg
                        self.recordTimelineMilestone(stage: "ssh_error_404", detail: msg)
                        let nextTunnel = self.tunnelMachine.transition(.remoteNotFound404(generation: generation, channel: .ssh))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(err)
                        self.lastSSHErrorDetails = msg
                        self.lastErrorDetails = msg
                        self.recordTimelineMilestone(stage: "ssh_proxy_guard_blocked", detail: msg)
                        let nextTunnel = self.tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation, channel: .ssh))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where {
                        if case .localPortInUse = err { return true }
                        return false
                    }() {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(err)
                        self.lastSSHErrorDetails = msg
                        self.lastErrorDetails = msg
                        self.recordTimelineMilestone(stage: "ssh_port_in_use", detail: msg)
                        let nextTunnel = self.tunnelMachine.transition(.sshFailed(generation: generation))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(error)
                        self.lastSSHErrorDetails = msg
                        if !self.tunnelMachine.isCloudflareActive {
                            self.lastErrorDetails = msg
                        }
                        self.recordTimelineMilestone(stage: "ssh_attempt_failed", detail: "attempt=\(attempt) \(msg)")
                        let event: ColabTunnelMachine.Event
                        if case .reattaching = self.pipelineMachine.state {
                            event = .sshFailed(generation: generation)
                        } else {
                            event = .reconnectAttemptFailed(generation: generation, isHTTP404: false)
                        }
                        let nextTunnel = self.tunnelMachine.transition(event)
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    }
                }

            case .terminateLocalSSHForward:
                sshTunnelTask?.cancel()
                sshTunnelTask = nil
                if !tunnelMachine.isSSHConnected {
                    activeTunnelHandle = nil
                }
                guard !deferLocalTunnelClose && !hasPendingSSHSpawn else { continue }
                if let ep = explicitCloseEndpoint ?? activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint {
                    Task { [backend] in
                        await backend.closeLocalTunnel(endpoint: ep)
                    }
                }

            case .startCloudflareTunnel(let generation, _):
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    let msg = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    lastCloudflareErrorDetails = msg
                    let failEffects = tunnelMachine.transition(.cloudflareFailed(generation: generation))
                    applyTunnelEffects(failEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = effectiveExecutionConfig.localPort
                let minutes = effectiveExecutionConfig.cloudflareExposureMinutes
                cloudflareExposureTask?.cancel()
                cloudflareExposureTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let pub = try await self.backend.openCloudflareExposure(
                            accountID: accountID,
                            sessionName: sessionName,
                            remotePort: port,
                            exposureMinutes: minutes
                        )
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        self.activePublicExposure = pub
                        self.lastCloudflareErrorDetails = nil
                        self.recordTimelineMilestone(
                            stage: "cloudflare_active",
                            detail: "sessionLifetime=\(pub.isSessionLifetime) port=\(port)"
                        )
                        let readyEffects = self.tunnelMachine.transition(.cloudflareReady(generation: generation))
                        self.applyTunnelEffects(readyEffects, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .sessionLost404 {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(err)
                        self.lastCloudflareErrorDetails = msg
                        self.lastErrorDetails = msg
                        self.recordTimelineMilestone(stage: "cloudflare_error_404", detail: msg)
                        let lostEffects = self.tunnelMachine.transition(.remoteNotFound404(generation: generation, channel: .cloudflare))
                        self.applyTunnelEffects(lostEffects, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(err)
                        self.lastCloudflareErrorDetails = msg
                        self.lastErrorDetails = msg
                        self.recordTimelineMilestone(stage: "cloudflare_proxy_guard_blocked", detail: msg)
                        let guardEffects = self.tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation, channel: .cloudflare))
                        self.applyTunnelEffects(guardEffects, pipelineRunID: runID)
                    } catch {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        let msg = self.localizedBackendError(error)
                        self.lastCloudflareErrorDetails = msg
                        if !self.tunnelMachine.isSSHConnected {
                            self.lastErrorDetails = msg
                        }
                        self.recordTimelineMilestone(stage: "cloudflare_failed", detail: msg)
                        let failEffects = self.tunnelMachine.transition(.cloudflareFailed(generation: generation))
                        self.applyTunnelEffects(failEffects, pipelineRunID: runID)
                    }
                }

            case .closeCloudflareTunnel:
                cloudflareExposureTask?.cancel()
                cloudflareExposureTask = nil
                activePublicExposure = nil
                guard !hasPendingCFStart else { continue }
                if let accountID = activeAccount?.id, let sessionName = activeSessionName {
                    Task { [backend] in
                        await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
                    }
                }

            case .notifyTunnelReady:
                recordTimelineMilestone(
                    stage: "channel_ready",
                    detail: "ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)"
                )
                switch pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID,
                     .channelUnavailable(let activeID, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.exposeSucceeded(runID: runID)))
                case .recoveringTunnel(let activeID, let endpoint, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.tunnelRecovered(runID: runID)))
                    if meterTimerTask == nil {
                        startMeterTimer()
                    }
                    ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
                    handleLLMReadyCodingAgents(runID: runID)
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.reattachSucceeded(runID: runID)))
                default:
                    break
                }

            case .notifyAllChannelsRecovering:
                recordTimelineMilestone(stage: "channels_recovering")
                if case .ready(let activeID, _, _) = pipelineMachine.state, activeID == runID {
                    applyPipelineEffects(pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)))
                }

            case .notifyAllChannelsUnavailable(let endpoint):
                if hasPendingCFStart || hasPendingSSHSpawn {
                    continue
                }
                recordTimelineMilestone(
                    stage: "channelUnavailable",
                    detail: "gpuPreserved=true ssh=\(tunnelMachine.state.sshPhase) cf=\(tunnelMachine.state.cloudflarePhase.rawValue)"
                )
                switch pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID,
                     .ready(let activeID, _, _) where activeID == runID,
                     .recoveringTunnel(let activeID, _, _) where activeID == runID:
                    // Preserve-GPU-First: transition to `.channelUnavailable`, NEVER call `stopAndVerifySession`,
                    // and keep live billing meter + 8-min kernel heartbeat running to protect the GPU!
                    applyPipelineEffects(pipelineMachine.transition(.exposeFailed(runID: runID)))
                    if pipelineMachine.isChannelUnavailable {
                        if meterTimerTask == nil {
                            startMeterTimer()
                        }
                        ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
                    }
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
                default:
                    break
                }

            case .notifySessionLost(_, let reason):
                let event: ColabPipelineMachine.Event = switch reason {
                case .http404NotFound:
                    .remoteSessionLost404(runID: runID, costCU: liveBilledCostCU)
                case .proxyGuardBlockedAssign:
                    .proxyGuardBlockedAssign(runID: runID, costCU: liveBilledCostCU)
                case .reconnectAttemptsExhausted:
                    .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)
                }
                applyPipelineEffects(pipelineMachine.transition(event))
            }
        }
        reconcileCodingAgentsForActiveEndpointIfReady(runID: runID)
    }

    // MARK: - Drive Consent Effect Execution

    private struct DriveConsentCoarsePhase: Equatable {
        enum Tag: Equatable {
            case idle
            case waitingForAuthLink
            case awaitingUserConsent
            case linkExpired
            case verifyingMount
            case mounted
            case skipped
            case timedOut
            case cancelled
        }

        let tag: Tag
        let generation: UInt64

        init(_ state: ColabDriveConsentMachine.State) {
            self.generation = state.activeGeneration
            switch state {
            case .idle: self.tag = .idle
            case .waitingForAuthLink: self.tag = .waitingForAuthLink
            case .awaitingUserConsent: self.tag = .awaitingUserConsent
            case .linkExpired: self.tag = .linkExpired
            case .verifyingMount: self.tag = .verifyingMount
            case .mounted: self.tag = .mounted
            case .skipped: self.tag = .skipped
            case .timedOut: self.tag = .timedOut
            case .cancelled: self.tag = .cancelled
            }
        }
    }

    /// Transitions `_driveConsentMachine`, mirroring `remainingSeconds` into `telemetry.driveRemainingSeconds`
    /// and ONLY bumping `driveConsentPhaseRevision` when the coarse phase or generation changes.
    private func transitionDriveConsent(_ event: ColabDriveConsentMachine.Event) -> [ColabDriveConsentMachine.Effect] {
        let beforePhase = DriveConsentCoarsePhase(_driveConsentMachine.state)
        let effects = _driveConsentMachine.transition(event)
        let afterPhase = DriveConsentCoarsePhase(_driveConsentMachine.state)
        let nextRemaining = _driveConsentMachine.remainingSeconds
        if telemetry.driveRemainingSeconds != nextRemaining {
            telemetry.driveRemainingSeconds = nextRemaining
        }
        if beforePhase != afterPhase {
            driveConsentPhaseRevision &+= 1
        }
        return effects
    }

    private func applyDriveConsentEffects(_ effects: [ColabDriveConsentMachine.Effect]) {
        let runID = pipelineMachine.activeRunID
        for effect in effects {
            switch effect {
            case .requestDriveAuthLink(let generation):
                startDriveCountdown(generation: generation)
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    let next = transitionDriveConsent(.authLinkExpired(generation: generation))
                    applyDriveConsentEffects(next)
                    return
                }
                driveRequestTask?.cancel()
                driveRequestTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let challenge = try await self.backend.requestDriveMount(
                            accountID: accountID,
                            sessionName: sessionName
                        )
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.activeDriveChallenge = challenge
                        let next = self.transitionDriveConsent(.authLinkReceived(generation: generation))
                        self.applyDriveConsentEffects(next)
                    } catch {
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.lastErrorDetails = self.localizedBackendError(error)
                        let next = self.transitionDriveConsent(.authLinkExpired(generation: generation))
                        self.applyDriveConsentEffects(next)
                    }
                }

            case .verifyProcMountsFuseDrive(let generation):
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    let next = transitionDriveConsent(
                        .mountVerificationCompleted(
                            generation: generation,
                            hasFuseDriveInProcMounts: false,
                            hasMyDriveDirectory: false
                        )
                    )
                    applyDriveConsentEffects(next)
                    return
                }
                driveRequestTask?.cancel()
                driveRequestTask = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let result = try await self.backend.confirmDriveMountAndVerify(
                            accountID: accountID,
                            sessionName: sessionName
                        )
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        let next = self.transitionDriveConsent(
                            .mountVerificationCompleted(
                                generation: generation,
                                hasFuseDriveInProcMounts: result.verifiedViaProcMounts,
                                hasMyDriveDirectory: result.hasMyDriveDirectory
                            )
                        )
                        self.applyDriveConsentEffects(next)
                    } catch {
                        guard !Task.isCancelled, self._driveConsentMachine.activeGeneration == generation else { return }
                        self.lastErrorDetails = self.localizedBackendError(error)
                        let next = self.transitionDriveConsent(
                            .mountVerificationCompleted(
                                generation: generation,
                                hasFuseDriveInProcMounts: false,
                                hasMyDriveDirectory: false
                            )
                        )
                        self.applyDriveConsentEffects(next)
                    }
                }

            case .notifyDriveMounted:
                stopDriveCountdown()
                driveRequestTask?.cancel()
                driveRequestTask = nil
                applyPipelineEffects(pipelineMachine.transition(.driveMountVerified(runID: runID)))

            case .abortDriveMountProcess:
                stopDriveCountdown()
                driveRequestTask?.cancel()
                driveRequestTask = nil
                if let accountID = activeAccount?.id, let sessionName = activeSessionName {
                    Task { [backend] in
                        await backend.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
                    }
                }

            case .continuePipelineWithoutDrive:
                stopDriveCountdown()
                driveRequestTask?.cancel()
                driveRequestTask = nil
                // Do NOT permanently mutate `draftConfig.saveBeforeShutdown`; per-run stop already checks `driveConsentMachine.state == .mounted`.
                applyPipelineEffects(pipelineMachine.transition(.driveMountSkipped(runID: runID)))

            case .abortDriveMountAndCancelPipeline:
                stopDriveCountdown()
                driveRequestTask?.cancel()
                driveRequestTask = nil
                if let accountID = activeAccount?.id, let sessionName = activeSessionName {
                    Task { [backend] in
                        await backend.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
                    }
                }
                applyPipelineEffects(pipelineMachine.transition(.driveMountTimedOut(runID: runID)))
            }
        }
    }

    private func startDriveCountdown(generation: UInt64) {
        driveCountdownTask?.cancel()
        driveCountdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled,
                      let self,
                      self._driveConsentMachine.activeGeneration == generation
                else { return }
                let effects = self.transitionDriveConsent(
                    .tickSecondForGeneration(generation: generation)
                )
                self.applyDriveConsentEffects(effects)
            }
        }
    }

    private func stopDriveCountdown() {
        driveCountdownTask?.cancel()
        driveCountdownTask = nil
    }

    // MARK: - Config Center Check Machine Effects (Parallel Fan-Out)

    private func applyCheckEffects(_ effects: [ComputePreflightCheckMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelAllCheckTasks:
                cancelAllCheckTasks()

            case .runCheckItem(let generation, let item, let timeoutSeconds):
                activeCheckTasks[item]?.cancel()
                let accountID = activeAccount?.id
                let needsPySocks = requiresPySocksForProxy
                activeCheckTasks[item] = Task { [weak self] in
                    guard let self else { return }
                    let timeoutTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeoutSeconds))
                        guard !Task.isCancelled,
                              let self,
                              self.preflightCheckMachine.probeGeneration == generation
                        else { return }
                        self.activeCheckTasks.removeValue(forKey: item)?.cancel()
                        let timeoutEffects = self.preflightCheckMachine.transition(
                            .itemTimedOut(generation: generation, item: item)
                        )
                        if !self.preflightCheckMachine.isChecking {
                            self.lastConfigCheckedAt = Date()
                        }
                        self.applyCheckEffects(timeoutEffects)
                    }
                    let status = await withTaskCancellationHandler {
                        await self.backend.runCheckItem(
                            item,
                            accountID: accountID,
                            requiresPySocks: needsPySocks
                        )
                    } onCancel: {
                        timeoutTask.cancel()
                    }
                    timeoutTask.cancel()
                    guard !Task.isCancelled, self.preflightCheckMachine.probeGeneration == generation else { return }
                    self.activeCheckTasks.removeValue(forKey: item)
                    let next = self.preflightCheckMachine.transition(
                        .itemCompleted(generation: generation, item: item, status: status)
                    )
                    if !self.preflightCheckMachine.isChecking {
                        self.lastConfigCheckedAt = Date()
                    }
                    self.applyCheckEffects(next)
                }
            }
        }
    }

    // MARK: - Orphan External Billing Banner Effects

    private func applyOrphanEffects(_ effects: [OrphanInstancesBannerMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .scheduleRowConfirmExpiry(let endpoint, let generation, let delayMs):
                orphanRowTimers[endpoint]?.cancel()
                orphanRowTimers[endpoint] = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.applyOrphanEffects(
                        self.orphanBannerMachine.transition(.confirmStopExpired(endpoint: endpoint, generation: generation))
                    )
                }

            case .cancelRowConfirmExpiry(let endpoint):
                orphanRowTimers[endpoint]?.cancel()
                orphanRowTimers.removeValue(forKey: endpoint)

            case .scheduleBulkConfirmExpiry(let generation, let delayMs):
                orphanBulkTimer?.cancel()
                orphanBulkTimer = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.applyOrphanEffects(
                        self.orphanBannerMachine.transition(.bulkStopExpired(generation: generation))
                    )
                }

            case .stopExternalSession(let endpoint):
                let stopGen = orphanBannerMachine.activeStopGeneration(for: endpoint)
                guard let accountID = activeAccount?.id else {
                    applyOrphanEffects(
                        orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen))
                    )
                    return
                }
                let sessionName = externalSessionsByEndpoint[endpoint]?.sessionName
                orphanStopTasks[endpoint]?.cancel()
                orphanStopTasks[endpoint] = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let result = try await self.backend.stopAndVerifySession(
                            accountID: accountID,
                            endpoint: endpoint,
                            sessionName: sessionName,
                            saveToDrive: false
                        )
                        guard !Task.isCancelled else { return }
                        if result.verifiedStopped {
                            self.applyOrphanEffects(
                                self.orphanBannerMachine.transition(.stopVerified(endpoint: endpoint, generation: stopGen))
                            )
                            try? await Task.sleep(for: .milliseconds(900))
                            guard !Task.isCancelled else { return }
                            if stopGen == nil || self.orphanBannerMachine.activeStopGeneration(for: endpoint) == stopGen {
                                self.externalSessionsByEndpoint.removeValue(forKey: endpoint)
                            }
                            self.orphanStopTasks.removeValue(forKey: endpoint)
                            self.applyOrphanEffects(
                                self.orphanBannerMachine.transition(.removeStoppedRow(endpoint: endpoint, generation: stopGen))
                            )
                        } else {
                            self.orphanStopTasks.removeValue(forKey: endpoint)
                            self.applyOrphanEffects(
                                self.orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen))
                            )
                        }
                    } catch {
                        guard !Task.isCancelled else { return }
                        self.orphanStopTasks.removeValue(forKey: endpoint)
                        self.applyOrphanEffects(
                            self.orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen))
                        )
                    }
                }

            case .startPipelineExternalTakeover(let endpoint):
                let next = pipelineMachine.transition(.startReattach(endpoint: endpoint, origin: .externalTakeover))
                applyPipelineEffects(next)

            case .scheduleSettledDismiss(let delayMs):
                let settledGen = orphanBannerMachine.settledGeneration
                orphanSettledTimer?.cancel()
                orphanSettledTimer = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    let event: OrphanInstancesBannerMachine.Event = settledGen > 0
                        ? .settledHoldExpiredForGeneration(generation: settledGen)
                        : .settledHoldExpired
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(event))
                }
            }
        }
    }

    // MARK: - Stage UX Machine Effects

    private func applyUXEffects(_ effects: [ComputeStageUXMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .schedulePopoverClose(let gen, let delayMs):
                popoverTimerTask?.cancel()
                popoverTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.sendUXEvent(.popoverLingerExpired(generation: gen))
                }
            case .cancelPopoverTimer:
                popoverTimerTask?.cancel()
                popoverTimerTask = nil

            case .scheduleBalanceHoverOpen(let gen, let delayMs):
                balanceHoverTimerTask?.cancel()
                balanceHoverTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.sendUXEvent(.balanceHoverDelayExpired(generation: gen))
                }
            case .scheduleBalanceHoverClose(let gen, let delayMs):
                balanceHoverTimerTask?.cancel()
                balanceHoverTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.sendUXEvent(.balanceLeaveLingerExpired(generation: gen))
                }
            case .cancelBalanceHoverTimer:
                balanceHoverTimerTask?.cancel()
                balanceHoverTimerTask = nil

            case .scheduleHitstopExpiry(let gen, let delayMs):
                hitstopTimerTask?.cancel()
                hitstopTimerTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, let self else { return }
                    self.sendUXEvent(.hitstopExpired(generation: gen))
                }
            case .cancelHitstopTimer:
                hitstopTimerTask?.cancel()
                hitstopTimerTask = nil
            }
        }
    }

    // MARK: - 1Hz Running Meter, Cost Guards & History

    /// True while an already-billed GPU session must keep live metering, cost guards, and Colab kernel heartbeats alive,
    /// including `.ready`, `.recoveringTunnel`, `.channelUnavailable`, and `.exposing` during `retryAllChannels()`.
    private var shouldKeepBillingMaintenanceAlive: Bool {
        if pipelineMachine.isRunning {
            return true
        }
        if billingStartedAt != nil, case .exposing = pipelineMachine.state {
            return true
        }
        return false
    }

    private func startMeterTimer() {
        meterTimerTask?.cancel()
        meterTimerGeneration &+= 1
        let gen = meterTimerGeneration
        let tickInterval = meterTickInterval
        meterTimerTask = Task { [weak self] in
            defer {
                if let self, self.meterTimerGeneration == gen {
                    self.meterTimerTask = nil
                }
            }
            var patrolTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self, self.meterTimerGeneration == gen else { return }
                guard self.shouldKeepBillingMaintenanceAlive else { return }
                let now = self.clockProvider()
                let started = self.billingStartedAt ?? self.runStartedAt ?? now
                let elapsed = max(0, Int(now.timeIntervalSince(started)))
                self.telemetry.liveElapsedSeconds = elapsed
                self.telemetry.liveBilledCostCU = (Double(elapsed) / 3600.0) * self.currentRateCUPerHour

                if let pub = self.activePublicExposure, let expiresAt = pub.expiresAt, now >= expiresAt {
                    self.closeActivePublicExposure(expired: true)
                }
                if self.evaluateRunningCostGuards(now: now) {
                    return
                }

                patrolTicks += 1
                if patrolTicks % 2 == 0,
                   self.tunnelMachine.isSSHConnected,
                   case .ready(let runID, let endpoint, _) = self.pipelineMachine.state
                {
                    let expectedSSHGen = self.tunnelMachine.activeGeneration
                    let alive = await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                    guard !Task.isCancelled, self.meterTimerGeneration == gen else { return }
                    if !alive,
                       self.tunnelMachine.isSSHConnected,
                       self.tunnelMachine.activeGeneration == expectedSSHGen,
                       case .ready(let currentRunID, let currentEndpoint, _) = self.pipelineMachine.state,
                       currentRunID == runID,
                       currentEndpoint == endpoint
                    {
                        self.logCompute(.warning, "Local SSH tunnel process exited; entering automatic SSH reconnect")
                        self.recordTimelineMilestone(stage: "ssh_patrol_drop", detail: "endpoint=\(endpoint)")
                        let effects = self.tunnelMachine.transition(.connectionDropped(generation: expectedSSHGen))
                        self.applyTunnelEffects(effects, pipelineRunID: runID)
                    }
                }
            }
        }
    }

    internal func setActivePublicExposureForTesting(_ exposure: ComputePublicExposureHandle?) {
        self.activePublicExposure = exposure
    }

    /// Evaluates active max-run duration and balance-floor cost guards while a GPU session is running.
    /// Returns `true` if a guard triggered an automatic wind-down stop.
    @discardableResult
    public func evaluateRunningCostGuards(now: Date = Date()) -> Bool {
        guard shouldKeepBillingMaintenanceAlive else { return false }

        if let deadline = watchdogDeadlineAt, now >= deadline {
            logCompute(.warning, "Max run duration guard reached; winding down automatically")
            confirmWindDownStop(reason: .maxRunLimitReached)
            return true
        }
        let effectiveMaxRunMinutes = activeRunMaxRunMinutesOverride ?? guardsConfig.maxRunMinutes
        if liveElapsedSeconds >= effectiveMaxRunMinutes * 60 {
            logCompute(.warning, "Max run minutes (\(effectiveMaxRunMinutes)m) reached; winding down automatically")
            confirmWindDownStop(reason: .maxRunLimitReached)
            return true
        }
        let baseBalance = usageSnapshot?.balanceCU ?? activeAccount?.lastKnownBalanceCU
        if let base = baseBalance,
           guardsConfig.balanceFloorCU > 0,
           (base - liveBilledCostCU) <= guardsConfig.balanceFloorCU
        {
            logCompute(.warning, "Balance floor guard (\(guardsConfig.balanceFloorCU) CU) reached; winding down automatically")
            confirmWindDownStop(reason: .balanceFloorReached)
            return true
        }
        return false
    }

    internal func setMeterTelemetryForTesting(elapsedSeconds: Int, billedCostCU: Double, deadline: Date? = nil) {
        self.telemetry.liveElapsedSeconds = elapsedSeconds
        self.telemetry.liveBilledCostCU = billedCostCU
        if let deadline {
            self.watchdogDeadlineAt = deadline
        }
    }

    internal func setWorkloadProgressForTesting(_ progress: ComputeWorkloadProgress?) {
        self.telemetry.workloadProgress = progress
        if let measured = progress?.measuredVRAMGB, measured.isFinite, measured > 0 {
            self.activeMeasuredVRAMGB = measured
        }
    }

    internal func backfillMeasuredVRAM(fromProgressLine line: String) {
        guard let range = line.range(of: "HIMALAYA_VRAM_MIB:") else { return }
        let raw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let mib = Double(raw), mib.isFinite, mib > 0 else { return }
        let gib = (mib / 1024.0 * 10.0).rounded() / 10.0
        if gib > 0 {
            activeMeasuredVRAMGB = gib
        }
    }

    internal func applyDriveConsentEventForTesting(_ event: ColabDriveConsentMachine.Event) {
        let effects = transitionDriveConsent(event)
        applyDriveConsentEffects(effects)
    }

    private func stopMeterTimer() {
        meterTimerGeneration &+= 1
        meterTimerTask?.cancel()
        meterTimerTask = nil
        stopSessionMaintenanceLoops()
    }

    // MARK: - Guarded 8-Minute Kernel Heartbeat & Continuous Local Artifact Sync

    /// Resolved remote artifact source directory for the active recipe (`nil` for LLM inference).
    public var activeArtifactSyncRemoteDirectory: String? {
        ComputeArtifactSyncConfig.defaultRemoteDirectory(
            for: effectiveExecutionConfig.recipe,
            driveMounted: _driveConsentMachine.state == .mounted
        )
    }

    /// Whether continuous artifact sync applies to the current recipe (ComfyUI / Notebook).
    public var supportsArtifactSyncForActiveRecipe: Bool {
        activeArtifactSyncRemoteDirectory != nil
    }

    /// Effective local base directory where per-session artifact folders are created.
    public var resolvedArtifactSyncBaseDirectoryURL: URL {
        artifactSyncConfig.resolvedBaseDirectoryURL()
    }

    /// Effective local target directory URL for the active/last session (falls back to base folder).
    public var activeArtifactSyncLocalDirectoryURL: URL {
        if let activePath = activeArtifactSyncLocalDirectoryPath, !activePath.isEmpty {
            return URL(fileURLWithPath: activePath, isDirectory: true)
        }
        return resolvedArtifactSyncBaseDirectoryURL
    }

    public func chooseArtifactSyncBaseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = resolvedArtifactSyncBaseDirectoryURL
        if panel.runModal() == .OK, let selected = panel.url {
            artifactSyncConfig.localBaseDirectoryPath = selected.path
        }
    }

    public func resetArtifactSyncBaseDirectoryToDefault() {
        artifactSyncConfig.localBaseDirectoryPath = nil
    }

    public func openLocalArtifactDirectory() {
        let targetURL = activeArtifactSyncLocalDirectoryURL
        if enableIO {
            try? FileManager.default.createDirectory(at: targetURL, withIntermediateDirectories: true)
            NSWorkspace.shared.open(targetURL)
        }
    }

    public func triggerManualArtifactSync() {
        guard case .ready(let runID, let endpoint, _) = pipelineMachine.state,
              let accountID = activeAccount?.id,
              let remoteDir = activeArtifactSyncRemoteDirectory,
              !isArtifactSyncInFlight
        else { return }

        let sessionName = activeSessionName
        let localDir = ensureActiveArtifactSyncLocalDirectoryPath(endpoint: endpoint, sessionName: sessionName)
        let request = ComputeArtifactSyncRequest(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: endpoint,
            remoteDirectory: remoteDir,
            localDirectoryPath: localDir,
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: effectiveExecutionConfig.recipe)
        )
        manualArtifactSyncTask?.cancel()
        manualArtifactSyncTask = Task { [weak self] in
            guard let self else { return }
            await self.runSingleArtifactSyncPass(runID: runID, request: request, isManual: true)
            self.manualArtifactSyncTask = nil
        }
    }

    private func ensureActiveArtifactSyncLocalDirectoryPath(endpoint: String, sessionName: String?) -> String {
        if let existing = activeArtifactSyncLocalDirectoryPath, !existing.isEmpty {
            return existing
        }
        let folderName = ComputeArtifactSyncConfig.sessionFolderName(
            recipe: effectiveExecutionConfig.recipe,
            sessionName: sessionName,
            endpoint: endpoint
        )
        let targetURL = resolvedArtifactSyncBaseDirectoryURL.appendingPathComponent(folderName, isDirectory: true)
        activeArtifactSyncLocalDirectoryPath = targetURL.path
        return targetURL.path
    }

    private func startSessionMaintenanceLoops(runID: UInt64) {
        guard pipelineMachine.isRunning,
              pipelineMachine.activeRunID == runID,
              let endpoint = pipelineMachine.activeEndpoint
        else { return }

        ensureKernelHeartbeatRunning(runID: runID, endpoint: endpoint)
        if case .ready = pipelineMachine.state {
            startArtifactSyncLoopIfEligible(runID: runID, endpoint: endpoint)
        }
    }

    private func ensureKernelHeartbeatRunning(runID: UInt64, endpoint: String) {
        if kernelHeartbeatTask != nil,
           kernelHeartbeatRunID == runID,
           pipelineMachine.activeRunID == runID,
           pipelineMachine.activeEndpoint == endpoint
        {
            return
        }
        startKernelHeartbeatLoop(runID: runID, endpoint: endpoint)
    }

    private func stopSessionMaintenanceLoops() {
        kernelHeartbeatGeneration &+= 1
        kernelHeartbeatTask?.cancel()
        kernelHeartbeatTask = nil
        kernelHeartbeatRunID = 0
        artifactSyncLoopTask?.cancel()
        artifactSyncLoopTask = nil
        manualArtifactSyncTask?.cancel()
        manualArtifactSyncTask = nil
        isArtifactSyncInFlight = false
    }

    private func reconcileArtifactSyncLoopWithConfigChange() {
        guard case .ready(let runID, let endpoint, _) = pipelineMachine.state else { return }
        if artifactSyncConfig.enabled {
            startArtifactSyncLoopIfEligible(runID: runID, endpoint: endpoint)
        } else {
            artifactSyncLoopTask?.cancel()
            artifactSyncLoopTask = nil
        }
    }

    private func startKernelHeartbeatLoop(runID: UInt64, endpoint: String) {
        kernelHeartbeatGeneration &+= 1
        let gen = kernelHeartbeatGeneration
        kernelHeartbeatTask?.cancel()
        kernelHeartbeatTask = nil
        kernelHeartbeatRunID = 0
        guard let sessionName = activeSessionName, !sessionName.isEmpty else {
            kernelHeartbeatPhase = .idle
            return
        }
        kernelHeartbeatRunID = runID
        if case .idle = kernelHeartbeatPhase {
            kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0)
        }

        let interval = kernelHeartbeatInterval
        kernelHeartbeatTask = Task { [weak self] in
            defer {
                if let self, self.kernelHeartbeatGeneration == gen {
                    self.kernelHeartbeatTask = nil
                    self.kernelHeartbeatRunID = 0
                }
            }
            guard let self, self.kernelHeartbeatGeneration == gen else { return }
            let initialShouldContinue = await self.performSingleKernelHeartbeat(
                runID: runID,
                endpoint: endpoint,
                interval: interval
            )
            guard initialShouldContinue else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.kernelHeartbeatGeneration == gen else { return }
                let shouldContinue = await self.performSingleKernelHeartbeat(
                    runID: runID,
                    endpoint: endpoint,
                    interval: interval
                )
                if !shouldContinue {
                    return
                }
            }
        }
    }

    private func performSingleKernelHeartbeat(
        runID: UInt64,
        endpoint: String,
        interval: Duration
    ) async -> Bool {
        guard shouldKeepBillingMaintenanceAlive,
              pipelineMachine.activeRunID == runID,
              pipelineMachine.activeEndpoint == endpoint,
              let accountID = activeAccount?.id,
              let currentSession = activeSessionName,
              !currentSession.isEmpty
        else {
            return shouldKeepBillingMaintenanceAlive && pipelineMachine.activeRunID == runID
        }

        do {
            let result = try await backend.sendKernelHeartbeat(
                accountID: accountID,
                sessionName: currentSession,
                endpoint: endpoint
            )
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == endpoint
            else { return false }

            let nextCount = kernelHeartbeatPhase.beatCount + 1
            kernelHeartbeatPhase = .active(lastBeatAt: result.timestamp, beatCount: nextCount)
            if nextCount == 1 {
                logCompute(.info, "Guarded Colab kernel heartbeat verified (interval \(interval))")
            }
            return true
        } catch let error as ComputeBackendError {
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == endpoint
            else { return false }
            switch error {
            case .cancelled:
                return false
            case .proxyGuardBlockedAssign:
                logCompute(.error, "Kernel heartbeat blocked forbidden Client.assign; marking session lost")
                let effects = pipelineMachine.transition(
                    .proxyGuardBlockedAssign(runID: runID, costCU: liveBilledCostCU)
                )
                applyPipelineEffects(effects)
                return false
            case .sessionLost404:
                logCompute(.warning, "Kernel heartbeat detected reclaimed remote runtime (404)")
                let effects = pipelineMachine.transition(
                    .remoteSessionLost404(runID: runID, costCU: liveBilledCostCU)
                )
                applyPipelineEffects(effects)
                return false
            default:
                let detail = localizedBackendError(error)
                kernelHeartbeatPhase = .degraded(
                    lastBeatAt: kernelHeartbeatPhase.lastBeatAt,
                    beatCount: kernelHeartbeatPhase.beatCount,
                    detail: detail
                )
                logCompute(.warning, "Kernel heartbeat transient failure: \(detail)")
                return true
            }
        } catch {
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == endpoint
            else { return false }
            let detail = error.localizedDescription
            kernelHeartbeatPhase = .degraded(
                lastBeatAt: kernelHeartbeatPhase.lastBeatAt,
                beatCount: kernelHeartbeatPhase.beatCount,
                detail: detail
            )
            logCompute(.warning, "Kernel heartbeat transient error: \(detail)")
            return true
        }
    }

    private func startArtifactSyncLoopIfEligible(runID: UInt64, endpoint: String) {
        artifactSyncLoopTask?.cancel()
        artifactSyncLoopTask = nil

        guard artifactSyncConfig.enabled,
              activeArtifactSyncRemoteDirectory != nil
        else { return }

        _ = ensureActiveArtifactSyncLocalDirectoryPath(endpoint: endpoint, sessionName: activeSessionName)
        let interval = artifactSyncIntervalOverride ?? .seconds(artifactSyncConfig.intervalSeconds)

        artifactSyncLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                guard self.artifactSyncConfig.enabled else { return }
                guard case .ready(let currentRunID, let currentEndpoint, _) = self.pipelineMachine.state,
                      currentRunID == runID,
                      currentEndpoint == endpoint,
                      let accountID = self.activeAccount?.id,
                      let remoteDir = self.activeArtifactSyncRemoteDirectory
                else {
                    if !self.pipelineMachine.isRunning || self.pipelineMachine.activeRunID != runID {
                        return
                    }
                    continue
                }

                let localDir = self.ensureActiveArtifactSyncLocalDirectoryPath(
                    endpoint: endpoint,
                    sessionName: self.activeSessionName
                )
                let request = ComputeArtifactSyncRequest(
                    accountID: accountID,
                    sessionName: self.activeSessionName,
                    endpoint: endpoint,
                    remoteDirectory: remoteDir,
                    localDirectoryPath: localDir,
                    excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: self.effectiveExecutionConfig.recipe)
                )
                let shouldContinue = await self.runSingleArtifactSyncPass(
                    runID: runID,
                    request: request,
                    isManual: false
                )
                if !shouldContinue {
                    return
                }
            }
        }
    }

    @discardableResult
    private func runSingleArtifactSyncPass(
        runID: UInt64,
        request: ComputeArtifactSyncRequest,
        isManual: Bool
    ) async -> Bool {
        guard !isArtifactSyncInFlight else { return true }
        isArtifactSyncInFlight = true
        let previousPhase = artifactSyncPhase
        artifactSyncPhase = .syncing
        defer {
            isArtifactSyncInFlight = false
        }

        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == request.endpoint
            else {
                artifactSyncPhase = previousPhase
                return false
            }

            if result.downloadedFiles > 0 {
                sessionSyncedArtifactsCount += result.downloadedFiles
                sessionSyncedArtifactsBytes += result.downloadedBytes
                logCompute(
                    .info,
                    "Synced \(result.downloadedFiles) artifact(s) (\(ByteCountFormatter.string(fromByteCount: result.downloadedBytes, countStyle: .file))) to local directory"
                )
            } else if isManual {
                logCompute(.info, "Manual artifact sync complete (all \(result.skippedUpToDateFiles) files up to date)")
            }
            artifactSyncPhase = .synced(lastResult: result)
            return true
        } catch let error as ComputeBackendError {
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == request.endpoint
            else {
                artifactSyncPhase = previousPhase
                return false
            }
            switch error {
            case .cancelled:
                artifactSyncPhase = previousPhase
                return false
            case .proxyGuardBlockedAssign:
                logCompute(.error, "Artifact sync blocked forbidden Client.assign; marking session lost")
                artifactSyncPhase = .failed(detail: localizedBackendError(error))
                let effects = pipelineMachine.transition(
                    .proxyGuardBlockedAssign(runID: runID, costCU: liveBilledCostCU)
                )
                applyPipelineEffects(effects)
                return false
            case .sessionLost404:
                logCompute(.warning, "Artifact sync detected reclaimed remote runtime (404)")
                artifactSyncPhase = .failed(detail: localizedBackendError(error))
                let effects = pipelineMachine.transition(
                    .remoteSessionLost404(runID: runID, costCU: liveBilledCostCU)
                )
                applyPipelineEffects(effects)
                return false
            default:
                let detail = localizedBackendError(error)
                artifactSyncPhase = .failed(detail: detail)
                logCompute(.warning, "Artifact sync transient failure: \(detail)")
                return true
            }
        } catch {
            guard !Task.isCancelled,
                  pipelineMachine.activeRunID == runID,
                  pipelineMachine.activeEndpoint == request.endpoint
            else {
                artifactSyncPhase = previousPhase
                return false
            }
            let detail = error.localizedDescription
            artifactSyncPhase = .failed(detail: detail)
            logCompute(.warning, "Artifact sync transient error: \(detail)")
            return true
        }
    }

    private func performFinalBestEffortArtifactSyncBeforeStop(
        accountID: String,
        endpoint: String,
        sessionName: String?
    ) async {
        guard artifactSyncConfig.enabled,
              let remoteDir = activeArtifactSyncRemoteDirectory,
              !isArtifactSyncInFlight
        else { return }

        let localDir = ensureActiveArtifactSyncLocalDirectoryPath(endpoint: endpoint, sessionName: sessionName)
        let request = ComputeArtifactSyncRequest(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: endpoint,
            remoteDirectory: remoteDir,
            localDirectoryPath: localDir,
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: effectiveExecutionConfig.recipe),
            minFileAgeSeconds: 0.5,
            timeoutSeconds: 12
        )
        isArtifactSyncInFlight = true
        artifactSyncPhase = .syncing
        defer { isArtifactSyncInFlight = false }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            if result.downloadedFiles > 0 {
                sessionSyncedArtifactsCount += result.downloadedFiles
                sessionSyncedArtifactsBytes += result.downloadedBytes
                logCompute(
                    .info,
                    "Final pre-stop artifact sync pulled \(result.downloadedFiles) file(s) before VM teardown"
                )
            }
            artifactSyncPhase = .synced(lastResult: result)
        } catch {
            logCompute(.warning, "Final pre-stop artifact sync skipped/failed (proceeding with teardown): \(error)")
        }
    }

    private func recordHistory(outcome: ComputeRunOutcome, costCU: Double) {
        let execConfig = effectiveExecutionConfig
        let modelName = activeExecutionModelSpec?.displayName ?? execConfig.customModelRepoID ?? execConfig.modelID
        let gpuLabel = (activeAllocationAccelerator ?? execConfig.accelerator).cliFlagValue
        let title = "\(gpuLabel) · \(modelName)"
        let entry = ComputeRunHistoryEntry(
            title: title,
            startedAt: runStartedAt ?? Date(),
            durationSeconds: liveElapsedSeconds,
            estimatedCostCU: costCU,
            outcome: outcome,
            recipe: execConfig.recipe,
            draftSnapshot: execConfig,
            wasExternalTakeover: activeTakeoverOriginSession != nil,
            externalEndpoint: activeTakeoverOriginSession?.endpoint
        )
        recentRuns.insert(entry, at: 0)
        if recentRuns.count > 12 {
            recentRuns.removeLast(recentRuns.count - 12)
        }
        schedulePersistState()
    }

    private func logCompute(_ level: AppLogLevel, _ message: String) {
        guard enableIO else { return }
        logCenter.log(level, category: .compute, source: "Compute", message)
    }

    public func localizedBackendError(_ error: any Error) -> String {
        if let computeErr = error as? ComputeBackendError {
            let base = l10nProvider().computeBackendErrorMessage(computeErr)
            switch computeErr {
            case .backendFailure(let code):
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "\(base) [code: \(trimmed)]"
                }
            case .tunnelStartupTimedOut(_, let detail),
                 .sshTunnelFailed(_, let detail),
                 .cloudflareTunnelFailed(let detail):
                if let sanitized = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail) {
                    return "\(base)\n\n\(sanitized)"
                }
            default:
                break
            }
            return base
        }
        return error.localizedDescription
    }

    private func makeInlineError(for error: any Error) -> ComputeInlineError {
        if let computeErr = error as? ComputeBackendError {
            let summary = l10nProvider().computeBackendErrorMessage(computeErr)
            switch computeErr {
            case .backendFailure(let code):
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return ComputeInlineError(summary: summary, details: "code=\(trimmed)")
                }
            case .tunnelStartupTimedOut(_, let detail),
                 .sshTunnelFailed(_, let detail),
                 .cloudflareTunnelFailed(let detail):
                return ComputeInlineError(
                    summary: summary,
                    details: ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail)
                )
            default:
                break
            }
            return ComputeInlineError(summary: summary, details: nil)
        }
        return ComputeInlineError(summary: error.localizedDescription, details: nil)
    }

    // MARK: - Formatting Helpers (Zero ICU DateFormatter / NumberFormatter)

    public static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    public static func formatRunnableHoursMinutes(_ seconds: Int, l10n: L10n) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        return l10n.computeFormatRunnableDuration(hours: hours, minutes: minutes)
    }

    public static func formatClockHHMM(_ date: Date) -> String {
        let cal = Calendar.current
        let hour = cal.component(.hour, from: date)
        let minute = cal.component(.minute, from: date)
        return String(format: "%02d:%02d", hour, minute)
    }
}
