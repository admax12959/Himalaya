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
    public internal(set) var autoRetryRemainingSeconds: Int = 0

    public init() {}

    public func resetForNewRun() {
        liveElapsedSeconds = 0
        liveBilledCostCU = 0.0
        workloadProgress = nil
        driveRemainingSeconds = 0
        autoRetryRemainingSeconds = 0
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
    @ObservationIgnored private var _autoRetryMachine = ComputeAutoRetryMachine()
    private var autoRetryPhaseRevision: UInt64 = 0

    /// Coarse-phase-tracked projection of `ComputeAutoRetryMachine`.
    /// Pure 1Hz countdown ticks update `telemetry.autoRetryRemainingSeconds` without bumping
    /// `autoRetryPhaseRevision`, preventing 1Hz redraws of the full Stage Card.
    public var autoRetryMachine: ComputeAutoRetryMachine {
        _ = autoRetryPhaseRevision
        return _autoRetryMachine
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
    public var autoRetryOnAllocationFailure: Bool = false {
        didSet {
            guard !isRestoringPersistedState, autoRetryOnAllocationFailure != oldValue else { return }
            schedulePersistState()
        }
    }
    public var autoRetryInterval: ComputeAutoRetryInterval = .minute1 {
        didSet {
            guard !isRestoringPersistedState, autoRetryInterval != oldValue else { return }
            schedulePersistState()
        }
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
    public var autoRetryRemainingSeconds: Int { telemetry.autoRetryRemainingSeconds }

    // MARK: Managed Background Tasks (Cancelled Cleanly on Teardown)
    @ObservationIgnored private var activePipelineTask: Task<Void, Never>?
    @ObservationIgnored private var activeCheckTasks: [ComputeCheckItemID: Task<Void, Never>] = [:]
    @ObservationIgnored private var meterTimerTask: Task<Void, Never>?
    @ObservationIgnored private var kernelHeartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var artifactSyncLoopTask: Task<Void, Never>?
    @ObservationIgnored private var manualArtifactSyncTask: Task<Void, Never>?
    @ObservationIgnored private var isArtifactSyncInFlight: Bool = false
    @ObservationIgnored private var driveCountdownTask: Task<Void, Never>?
    @ObservationIgnored private var autoRetryCountdownTask: Task<Void, Never>?
    @ObservationIgnored private var driveRequestTask: Task<Void, Never>?
    @ObservationIgnored private var cloudflareExposureTask: Task<Void, Never>?
    @ObservationIgnored private var customModelLookupTask: Task<Void, Never>?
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
    @ObservationIgnored private var codingAgentGeneration: UInt64 = 0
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
    @ObservationIgnored private var autoRetryConfirmedUnknownVRAM = false
    @ObservationIgnored private var isAutoRetryLaunchInFlight = false
    @ObservationIgnored internal var autoRetryTickDuration: Duration = .seconds(1)
    @ObservationIgnored internal var kernelHeartbeatInterval: Duration = .seconds(480)
    @ObservationIgnored internal var artifactSyncIntervalOverride: Duration? = nil

    public init(
        proxyHub: ProxyHubViewModel,
        backend: any ComputeBackendService,
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager(),
        paths: AppSupportPaths = AppSupportPaths(),
        logCenter: AppLogCenter = .shared,
        enableIO: Bool = true,
        l10nProvider: @escaping @MainActor () -> L10n = { L10n(.system) },
        initialRecentRuns: [ComputeRunHistoryEntry] = []
    ) {
        self.proxyHub = proxyHub
        self.backend = backend
        self.codingAgentManager = codingAgentManager
        self.paths = paths
        self.logCenter = logCenter
        self.enableIO = enableIO
        self.l10nProvider = l10nProvider
        self.recentRuns = initialRecentRuns
        self.portInputDraft = String(draftConfig.localPort)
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

    public var currentModelSpec: ComputeModelSpec? {
        if let customRepo = draftConfig.customModelRepoID, !customRepo.isEmpty {
            let friendlyName = customModelEntry(repoID: customRepo, recipe: draftConfig.recipe)?.displayName ?? customRepo
            if let fetched = customModelsByID[customRepo] {
                return ComputeModelSpec(
                    id: fetched.id,
                    recipe: draftConfig.recipe,
                    displayName: friendlyName,
                    hfRepoID: fetched.hfRepoID ?? customRepo,
                    requiresHFToken: fetched.requiresHFToken,
                    weightsGBByQuant: fetched.weightsGBByQuant,
                    kvCacheGB: fetched.kvCacheGB
                )
            }
            return ComputeModelSpec(
                id: customRepo,
                recipe: draftConfig.recipe,
                displayName: friendlyName,
                hfRepoID: customRepo,
                requiresHFToken: false,
                weightsGBByQuant: nil,
                kvCacheGB: nil
            )
        }
        return ComputeModelCatalog.model(id: draftConfig.modelID)
    }

    public var currentVRAMEstimate: ComputeVRAMEstimate {
        ComputeVRAMEstimator.estimate(
            config: draftConfig,
            model: currentModelSpec,
            actualMeasuredVRAMGB: activeMeasuredVRAMGB
        )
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
        // Fail-closed: before toolchainReport is probed, never assume CLI/PySocks/Keyring/SSH are ready.
        // Validate invalid port draft without corrupting `draftConfig.localPort` to `0` on disk.
        var evaluatedConfig = draftConfig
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
        case .recoveringTunnel:
            return .amber
        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling:
            return .amber
        case .sessionLost:
            return .red
        case .failed:
            return autoRetryMachine.state.isActive ? .amber : .red
        case .idle, .receipt:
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

    public var effectiveAccessURLString: String {
        let port = activeTunnelHandle?.localPort ?? draftConfig.localPort
        let path = draftConfig.recipe.defaultEndpointPath
        return "http://127.0.0.1:\(port)\(path)"
    }

    public var effectiveRemainingSeconds: Int? {
        guard let deadline = watchdogDeadlineAt else { return nil }
        return max(0, Int(deadline.timeIntervalSinceNow))
    }

    public var currentRateCUPerHour: Double {
        (activeAllocationAccelerator ?? draftConfig.accelerator).estimatedCUPerHour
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
        guard pipelineMachine.isRunning,
              draftConfig.recipe == .llm,
              let endpointID = pipelineMachine.activeEndpoint
        else {
            return nil
        }
        let port = activeTunnelHandle?.localPort ?? draftConfig.localPort
        return CodingAgentEndpointDescriptor.make(
            endpointID: endpointID,
            localPort: port,
            config: draftConfig,
            modelSpec: currentModelSpec,
            measuredVRAMGB: activeMeasuredVRAMGB
        )
    }

    public var codexLaunchCommand: String {
        "codex -p \(CodingAgentEndpointDescriptor.codexProfileName)"
    }

    // MARK: - Bootstrap, Persistence & Refresh

    private struct ComputePersistedState: Codable, Sendable {
        var draftConfig: ComputeDraftConfig
        var guardsConfig: ComputeGuardsConfig
        var artifactSyncConfig: ComputeArtifactSyncConfig
        var recentRuns: [ComputeRunHistoryEntry]
        var agentPreferences: CodingAgentBindingPreferences
        var savedCustomModels: [ComputeCustomModelEntry]
        var favoriteModelKeys: [String]
        var autoRetryOnAllocationFailure: Bool
        var autoRetryInterval: ComputeAutoRetryInterval

        private enum CodingKeys: String, CodingKey {
            case draftConfig
            case guardsConfig
            case artifactSyncConfig
            case recentRuns
            case agentPreferences
            case savedCustomModels
            case favoriteModelKeys
            case autoRetryOnAllocationFailure
            case autoRetryInterval
        }

        init(
            draftConfig: ComputeDraftConfig,
            guardsConfig: ComputeGuardsConfig,
            artifactSyncConfig: ComputeArtifactSyncConfig,
            recentRuns: [ComputeRunHistoryEntry],
            agentPreferences: CodingAgentBindingPreferences,
            savedCustomModels: [ComputeCustomModelEntry],
            favoriteModelKeys: [String],
            autoRetryOnAllocationFailure: Bool,
            autoRetryInterval: ComputeAutoRetryInterval
        ) {
            self.draftConfig = draftConfig
            self.guardsConfig = guardsConfig
            self.artifactSyncConfig = artifactSyncConfig
            self.recentRuns = recentRuns
            self.agentPreferences = agentPreferences
            self.savedCustomModels = savedCustomModels
            self.favoriteModelKeys = favoriteModelKeys
            self.autoRetryOnAllocationFailure = autoRetryOnAllocationFailure
            self.autoRetryInterval = autoRetryInterval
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
            self.savedCustomModels = try container.decodeIfPresent(
                [ComputeCustomModelEntry].self,
                forKey: .savedCustomModels
            ) ?? []
            self.favoriteModelKeys = try container.decodeIfPresent(
                [String].self,
                forKey: .favoriteModelKeys
            ) ?? []
            self.autoRetryOnAllocationFailure = try container.decodeIfPresent(
                Bool.self,
                forKey: .autoRetryOnAllocationFailure
            ) ?? false
            self.autoRetryInterval = try container.decodeIfPresent(
                ComputeAutoRetryInterval.self,
                forKey: .autoRetryInterval
            ) ?? .minute1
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
            autoRetryOnAllocationFailure = loaded.autoRetryOnAllocationFailure
            autoRetryInterval = loaded.autoRetryInterval
            portInputDraft = String(draftConfig.localPort)
            isRestoringPersistedState = false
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

    private func enqueuePersistStateNow() {
        guard enableIO, hasPendingPersist else { return }
        hasPendingPersist = false
        let snapshot = ComputePersistedState(
            draftConfig: draftConfig,
            guardsConfig: guardsConfig,
            artifactSyncConfig: artifactSyncConfig,
            recentRuns: Array(recentRuns.prefix(12)),
            agentPreferences: agentPreferences,
            savedCustomModels: savedCustomModels,
            favoriteModelKeys: favoriteModelKeys,
            autoRetryOnAllocationFailure: autoRetryOnAllocationFailure,
            autoRetryInterval: autoRetryInterval
        )
        let targetPaths = paths
        let historyURL = paths.computeHistoryFileURL
        persistenceQueue.enqueue {
            try? targetPaths.ensureComputeDirectories()
            try? AtomicFileStore.writeJSON(snapshot, to: historyURL, permissions: 0o600)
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
        cancelAutoRetry()
        HimalayaHaptics.snap()
        draftConfig = ComputeDraftConfig.defaultConfig(for: recipe, guards: guardsConfig)
        portInputDraft = String(draftConfig.localPort)
        footerNotice = .none
    }

    public func selectAccelerator(_ gpu: ColabAccelerator) {
        guard !pipelineMachine.isBusy else { return }
        cancelAutoRetry()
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
        cancelAutoRetry()
        draftConfig.modelID = model.id
        draftConfig.customModelRepoID = nil
        footerNotice = .none
    }

    public func selectCustomModelRepo(_ repoID: String) {
        guard !pipelineMachine.isBusy else { return }
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelAutoRetry()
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
            cancelAutoRetry()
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
        }
    }

    private func fetchMetadataForCustomRepo(_ repoID: String) {
        let targetRecipe = draftConfig.recipe
        customModelLookupTask?.cancel()
        customModelLookupTask = Task { [weak self] in
            guard let self else { return }
            if let fetched = try? await self.backend.fetchHFModelMetadata(repoID: repoID) {
                guard !Task.isCancelled else { return }
                let friendlyName = self.customModelEntry(repoID: repoID, recipe: targetRecipe)?.displayName ?? repoID
                self.customModelsByID[repoID] = ComputeModelSpec(
                    id: repoID,
                    recipe: targetRecipe,
                    displayName: friendlyName,
                    hfRepoID: repoID,
                    requiresHFToken: fetched.isGated,
                    weightsGBByQuant: fetched.weightsGBByQuant,
                    kvCacheGB: fetched.kvCacheGB
                )
            }
        }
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
        guard !pipelineMachine.isBusy else { return }
        commitPortDraft()
        if !isAutoRetryLaunchInFlight && _autoRetryMachine.state != .idle {
            cancelAutoRetry()
        }
        switch launchGateVerdict {
        case .blocked:
            if isAutoRetryLaunchInFlight {
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }
            return
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            if isAutoRetryLaunchInFlight {
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }
            presentSheet(.unknownVRAMConfirmation)
            return
        case .ready, .requiresUnknownVRAMConfirmation:
            autoRetryConfirmedUnknownVRAM = confirmUnknownVRAM || launchGateVerdict.requiresConfirmation
        }

        footerNotice = .none
        lastErrorDetails = nil
        lastAllocationError = nil
        activeMeasuredVRAMGB = nil
        activeAllocationAccelerator = nil
        activeTunnelHandle = nil
        activePublicExposure = nil
        activeDriveChallenge = nil
        activeTakeoverOriginSession = nil
        isActiveRunExternalTakeover = false
        runStartedAt = Date()
        billingStartedAt = nil
        watchdogDeadlineAt = nil
        lastSavedToDriveAt = nil
        kernelHeartbeatPhase = .idle
        artifactSyncPhase = .idle
        activeArtifactSyncLocalDirectoryPath = nil
        sessionSyncedArtifactsCount = 0
        sessionSyncedArtifactsBytes = 0
        telemetry.resetForNewRun()

        sendUXEvent(.closePopover)
        let effects = pipelineMachine.transition(.startNewRun)
        applyPipelineEffects(effects)
    }

    public func requestCancelActiveRun() {
        guard pipelineMachine.isStarting else { return }
        cancelAutoRetry()
        HimalayaHaptics.tap()
        activePipelineTask?.cancel()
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
        guard pipelineMachine.isRunning else { return }
        HimalayaHaptics.tap()
        let saveToDrive = draftConfig.effectiveSaveBeforeShutdown && _driveConsentMachine.state == .mounted
        let effects = pipelineMachine.transition(.requestWindDown(reason: reason, saveToDrive: saveToDrive))
        applyPipelineEffects(effects)
    }

    public func resetFromTerminalState() {
        cancelAutoRetry()
        let effects = pipelineMachine.transition(.resetToIdle)
        applyPipelineEffects(effects)
        clearActiveAllocationTelemetry()
        footerNotice = .none
        lastErrorDetails = nil
        lastAllocationError = nil
        isActiveRunExternalTakeover = false
        kernelHeartbeatPhase = .idle
        artifactSyncPhase = .idle
        activeArtifactSyncLocalDirectoryPath = nil
        sessionSyncedArtifactsCount = 0
        sessionSyncedArtifactsBytes = 0
        stopMeterTimer()
    }

    // MARK: - GPU Allocation Auto-Retry ("抢算力")

    public func setAutoRetryOnAllocationFailure(_ enabled: Bool) {
        autoRetryOnAllocationFailure = enabled
        if !enabled && _autoRetryMachine.state.isActive {
            cancelAutoRetry()
        }
    }

    public func updateAutoRetryInterval(_ interval: ComputeAutoRetryInterval) {
        autoRetryInterval = interval
        if _autoRetryMachine.state.isActive {
            let effects = transitionAutoRetry(.updateInterval(intervalSeconds: interval.seconds))
            applyAutoRetryEffects(effects)
        }
    }

    public func startAutoRetry(interval: ComputeAutoRetryInterval? = nil) {
        guard case .failed(let reason) = pipelineMachine.state, reason.supportsAutoRetry else {
            return
        }
        if let interval {
            autoRetryInterval = interval
        }
        autoRetryOnAllocationFailure = true
        let effects = transitionAutoRetry(.start(intervalSeconds: autoRetryInterval.seconds))
        applyAutoRetryEffects(effects)
        logCompute(
            .info,
            "Started GPU allocation auto-retry every \(autoRetryInterval.seconds)s (max \(ComputeAutoRetryMachine.defaultMaxAttempts) attempts)"
        )
    }

    public func triggerAutoRetryNow() {
        guard _autoRetryMachine.state.isWaiting else {
            rerunAfterSessionLost()
            return
        }
        HimalayaHaptics.tap()
        let effects = transitionAutoRetry(.triggerNow)
        applyAutoRetryEffects(effects)
    }

    public func cancelAutoRetry() {
        autoRetryCountdownTask?.cancel()
        autoRetryCountdownTask = nil
        telemetry.autoRetryRemainingSeconds = 0
        guard _autoRetryMachine.state != .idle else { return }
        let effects = transitionAutoRetry(.cancel)
        applyAutoRetryEffects(effects)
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
        if let codeRange = raw.range(of: " [code: ") {
            let humanPart = String(raw[..<codeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let techPart = String(raw[codeRange.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !humanPart.isEmpty {
                return (humanPart, techPart)
            }
        }
        return (raw, nil)
    }

    /// Resolves a concise, truthful user-facing reason for the active auto-retry waiting line.
    /// Shows "No stock available" only for explicit 503 capacity shortage or 80GB pool exhaustion;
    /// preserves the real localized failure summary for 412/400 or other errors so failures are never masked.
    public func resolvedAutoRetryReasonShort(
        for reason: ColabPipelineFailureReason,
        l10n: L10n
    ) -> String {
        if lastAllocationError == .allocationCapacity503 {
            return l10n.computeAutoRetryNoStockShort
        }
        let summary = resolvedFailureErrorPresentation(for: reason, l10n: l10n).summary
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.,，")))
        if !summary.isEmpty && summary != l10n.computeFailedTitle {
            return summary
        }
        return l10n.computeAutoRetryNoStockShort
    }

    private func clearActiveAllocationTelemetry() {
        activeAllocationAccelerator = nil
        activeMeasuredVRAMGB = nil
    }

    public func rerunAfterSessionLost() {
        resetFromTerminalState()
        requestStartRun()
    }

    public func triggerManualTunnelReconnect() {
        guard case .ready(let runID, _, _) = pipelineMachine.state else { return }
        let effects = pipelineMachine.transition(.tunnelDropped(runID: runID, manual: true))
        applyPipelineEffects(effects)
    }

    public func simulateTunnelDropForActiveRun(manual: Bool = false) {
        let runID = pipelineMachine.activeRunID
        guard runID != 0 else { return }
        let effects = pipelineMachine.transition(.tunnelDropped(runID: runID, manual: manual))
        applyPipelineEffects(effects)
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
        let event: ColabTunnelMachine.Event = expired ? .cloudflareExpired : .closeCloudflare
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

    public func copyCurlCommand() {
        let modelName = CodingAgentEndpointDescriptor.makeModelAlias(for: draftConfig)
        let curl = """
        curl \(effectiveAccessURLString)/chat/completions \\
          -H "Content-Type: application/json" \\
          -d '{"model":"\(modelName)","messages":[{"role":"user","content":"Hello"}]}'
        """
        copyToPasteboard(curl)
        HimalayaToastCenter.shared.show(l10nProvider().copiedToast, tone: .success, deduplicationKey: "compute.copy.curl")
        HimalayaHaptics.tap()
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
        guard draftConfig.recipe == .llm else { return }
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

    private func handleSessionLostCodingAgents() {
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
        if _autoRetryMachine.state.isActive {
            if case .failed = pipelineMachine.state {
                resetFromTerminalState()
            } else {
                cancelAutoRetry()
            }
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
        case .connecting, .connected, .reconnecting:
            return true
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
            case .spawnLocalSSHForward, .startCloudflareTunnel, .notifyTunnelReady, .notifySessionLost:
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
        meterTimerTask?.cancel()
        meterTimerTask = nil
        kernelHeartbeatTask?.cancel()
        kernelHeartbeatTask = nil
        artifactSyncLoopTask?.cancel()
        artifactSyncLoopTask = nil
        manualArtifactSyncTask?.cancel()
        manualArtifactSyncTask = nil
        isArtifactSyncInFlight = false
        driveCountdownTask?.cancel()
        driveCountdownTask = nil
        autoRetryCountdownTask?.cancel()
        autoRetryCountdownTask = nil
        driveRequestTask?.cancel()
        driveRequestTask = nil
        cloudflareExposureTask?.cancel()
        cloudflareExposureTask = nil
        customModelLookupTask?.cancel()
        customModelLookupTask = nil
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
                executePreflight(runID: runID)

            case .allocateSession(let runID, let attempt):
                executeAllocateSession(runID: runID, attempt: attempt)

            case .releaseRejectedEndpointAndRetryAllocate(let runID, let rejectedEndpoint, let nextAttempt):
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
                _ = endpoint
                _ = runID
                let driveEffects = transitionDriveConsent(.reset)
                applyDriveConsentEffects(driveEffects)
                let startEffects = transitionDriveConsent(.startConsent)
                applyDriveConsentEffects(startEffects)

            case .startBootstrapWorkload(let runID, let endpoint):
                executeBootstrapWorkload(runID: runID, endpoint: endpoint)

            case .openTunnel(let runID, let endpoint):
                let resetTunnelEffects = tunnelMachine.transition(.resetForNewSession)
                applyTunnelEffects(resetTunnelEffects, pipelineRunID: runID)
                let tunnelEffects = tunnelMachine.transition(
                    .open(endpoint: endpoint, enableCloudflare: draftConfig.enableCloudflareTunnel)
                )
                applyTunnelEffects(tunnelEffects, pipelineRunID: runID)

            case .reattachTunnel(let runID, let endpoint, let origin):
                executeReattachTunnel(runID: runID, endpoint: endpoint, origin: origin)

            case .reconnectTunnel(let runID, let endpoint, let attempt, let manual):
                executeReconnectTunnel(runID: runID, endpoint: endpoint, attempt: attempt, manual: manual)

            case .lockTunnelClosed(let endpoint):
                let tunnelEffects = tunnelMachine.transition(.lockForShutdown)
                applyTunnelEffects(tunnelEffects, explicitCloseEndpoint: endpoint)
                if !tunnelEffects.contains(.terminateLocalSSHForward) {
                    Task { [backend] in
                        await backend.closeLocalTunnel(endpoint: endpoint)
                    }
                }

            case .scheduleReadyConfirmationHitstop(let runID):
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
                stopMeterTimer()
                recordHistory(outcome: .sessionLost, costCU: costCU)
                clearActiveAllocationTelemetry()
                lastErrorDetails = "endpoint=\(endpoint), reason=\(reason.rawValue)"
                logCompute(.warning, "Remote session lost: reason=\(reason.rawValue)")
                handleSessionLostCodingAgents()
            }
        }
        reconcileAutoRetryWithPipelineState()
    }

    // MARK: - Auto-Retry FSM Execution

    private struct AutoRetryCoarsePhase: Equatable {
        enum Kind: Equatable {
            case idle
            case waiting(generation: UInt64, attempt: Int, maxAttempts: Int, intervalSeconds: Int)
            case attempting(generation: UInt64, attempt: Int, maxAttempts: Int, intervalSeconds: Int)
            case exhausted(attempts: Int)
        }
        let kind: Kind

        init(_ state: ComputeAutoRetryMachine.State) {
            switch state {
            case .idle:
                self.kind = .idle
            case .waiting(let gen, let attempt, let maxAttempts, let interval, _):
                self.kind = .waiting(generation: gen, attempt: attempt, maxAttempts: maxAttempts, intervalSeconds: interval)
            case .attempting(let gen, let attempt, let maxAttempts, let interval):
                self.kind = .attempting(generation: gen, attempt: attempt, maxAttempts: maxAttempts, intervalSeconds: interval)
            case .exhausted(let attempts):
                self.kind = .exhausted(attempts: attempts)
            }
        }
    }

    private func transitionAutoRetry(_ event: ComputeAutoRetryMachine.Event) -> [ComputeAutoRetryMachine.Effect] {
        let oldPhase = AutoRetryCoarsePhase(_autoRetryMachine.state)
        let effects = _autoRetryMachine.transition(event)
        let newRemaining = _autoRetryMachine.state.remainingSeconds
        if telemetry.autoRetryRemainingSeconds != newRemaining {
            telemetry.autoRetryRemainingSeconds = newRemaining
        }
        let newPhase = AutoRetryCoarsePhase(_autoRetryMachine.state)
        if oldPhase != newPhase {
            autoRetryPhaseRevision &+= 1
        }
        return effects
    }

    private func applyAutoRetryEffects(_ effects: [ComputeAutoRetryMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelCountdownTimer:
                autoRetryCountdownTask?.cancel()
                autoRetryCountdownTask = nil

            case .startCountdownTimer(let generation):
                autoRetryCountdownTask?.cancel()
                let tickDuration = autoRetryTickDuration
                autoRetryCountdownTask = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: tickDuration)
                        guard !Task.isCancelled, let self else { return }
                        guard case .waiting(let activeGen, _, _, _, _) = self._autoRetryMachine.state,
                              activeGen == generation
                        else {
                            return
                        }
                        let nextEffects = self.transitionAutoRetry(.tick(generation: generation))
                        self.applyAutoRetryEffects(nextEffects)
                    }
                }

            case .triggerRetryLaunch(_, let attempt):
                logCompute(.info, "Auto-retry launching GPU allocation attempt \(attempt)/\(ComputeAutoRetryMachine.defaultMaxAttempts)")
                isAutoRetryLaunchInFlight = true
                requestStartRun(confirmUnknownVRAM: autoRetryConfirmedUnknownVRAM)
                isAutoRetryLaunchInFlight = false
            }
        }
    }

    private func reconcileAutoRetryWithPipelineState() {
        switch pipelineMachine.state {
        case .mountingDrive, .bootstrapping, .exposing, .ready, .recoveringTunnel, .reattaching:
            if _autoRetryMachine.state != .idle {
                logCompute(.info, "GPU allocated; clearing auto-retry state")
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }

        case .failed(let reason):
            if reason.supportsAutoRetry {
                if _autoRetryMachine.state.isAttempting {
                    let prevAttempt = _autoRetryMachine.state.currentAttempt
                    let effects = transitionAutoRetry(.retryableFailureOccurred)
                    applyAutoRetryEffects(effects)
                    if case .exhausted(let total) = _autoRetryMachine.state {
                        logCompute(.warning, "Auto-retry exhausted after \(total) consecutive attempts")
                    } else if case .waiting(_, let nextAttempt, let maxAttempts, let interval, _) = _autoRetryMachine.state {
                        logCompute(.info, "Auto-retry attempt \(prevAttempt) unavailable; scheduling attempt \(nextAttempt)/\(maxAttempts) in \(interval)s")
                    }
                } else if autoRetryOnAllocationFailure && _autoRetryMachine.state == .idle {
                    let effects = transitionAutoRetry(.start(intervalSeconds: autoRetryInterval.seconds))
                    applyAutoRetryEffects(effects)
                    logCompute(.info, "GPU capacity unavailable; auto-retry armed every \(autoRetryInterval.seconds)s")
                }
            } else if _autoRetryMachine.state.isActive {
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }

        case .idle, .sessionLost, .windingDown, .receipt:
            if _autoRetryMachine.state.isActive {
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }

        case .canceling(_, let kind):
            // Preserve auto-retry across automatic cleanup of a rejected 3rd 40GB A100 VM leading to .allocationExhausted.
            if case .newRunBilled(_, let failureAfterCleanup) = kind,
               failureAfterCleanup?.supportsAutoRetry == true
            {
                break
            }
            if _autoRetryMachine.state.isActive {
                applyAutoRetryEffects(transitionAutoRetry(.nonRetryableOutcomeOrAllocated))
            }

        case .preflight, .allocating:
            break
        }
    }

    private func executePreflight(runID: UInt64) {
        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            if self.toolchainReport == nil {
                self.toolchainReport = try? await self.backend.inspectToolchain(
                    requiresPySocks: self.requiresPySocksForProxy
                )
            }
            guard self.pipelineMachine.activeRunID == runID else { return }
            let verdict = self.launchGateVerdict
            if verdict.isBlocked {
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
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID)))
            return
        }
        let sessionName = "himalaya-\(draftConfig.recipe.rawValue)-\(runID)"
        pendingAllocationSessionName = sessionName
        let request = ComputeAllocationRequest(
            accountID: accountID,
            sessionName: sessionName,
            accelerator: draftConfig.accelerator,
            requestHighMem: draftConfig.requestHighMem,
            require80GB: draftConfig.effectiveRequire80GB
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
                if self.draftConfig.effectiveRequire80GB && result.measuredVRAMGB < 70.0 {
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
                self.billingStartedAt = Date()
                self.watchdogDeadlineAt = Date().addingTimeInterval(TimeInterval(self.guardsConfig.maxRunMinutes * 60))
                self.logCompute(.info, "Allocated GPU \(result.accelerator.cliFlagValue) (\(Int(result.measuredVRAMGB)) GB) attempt=\(attempt)")
                let next = self.pipelineMachine.transition(
                    .allocationSucceeded(
                        runID: runID,
                        endpoint: result.endpoint,
                        requiresDriveMount: self.draftConfig.mountDrive,
                        deferDriveMountAfterBootstrap: self.draftConfig.recipe != .comfyui
                    )
                )
                self.applyPipelineEffects(next)
            } catch {
                if self.pendingAllocationSessionName == sessionName {
                    self.pendingAllocationSessionName = nil
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                self.lastAllocationError = error as? ComputeBackendError
                self.lastErrorDetails = self.localizedBackendError(error)
                let next = self.pipelineMachine.transition(.allocationFailed(runID: runID))
                self.applyPipelineEffects(next)
            }
        }
    }

    private func executeReleaseAndRetryAllocate(runID: UInt64, rejectedEndpoint: String, nextAttempt: Int) {
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(pipelineMachine.transition(.allocationFailed(runID: runID)))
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
        let configSnapshot = draftConfig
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
                    config: configSnapshot
                ) { progress in
                    let now = DispatchTime.now().uptimeNanoseconds
                    let shouldForward = progressGate.withLock { gate -> Bool in
                        let isStageChange = gate.stage != progress.stage
                        let isComplete = progress.fractionCompleted >= 1.0
                        if isStageChange || isComplete || now &- gate.lastEmitNs >= 250_000_000 {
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
                    }
                }
                guard self.pipelineMachine.activeRunID == runID else { return }
                let next = self.pipelineMachine.transition(.bootstrapSucceeded(runID: runID))
                self.applyPipelineEffects(next)
            } catch {
                guard self.pipelineMachine.activeRunID == runID else { return }
                self.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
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
        activeAllocationAccelerator = activeTakeoverOriginSession?.accelerator ?? draftConfig.accelerator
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
                let openEffects = self.tunnelMachine.transition(.open(endpoint: endpoint, enableCloudflare: false))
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
        guard let accountID = activeAccount?.id else {
            lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(
                pipelineMachine.transition(
                    .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)
                )
            )
            return
        }

        // Synchronize `tunnelMachine` with `pipelineMachine` reconnects so SSH and Cloudflare generations never split-brain.
        if attempt == 1 {
            if tunnelMachine.isConnected {
                let dropEvent: ColabTunnelMachine.Event = manual
                    ? .requestManualReconnect
                    : .connectionDropped(generation: tunnelMachine.activeGeneration)
                let dropEffects = tunnelMachine.transition(dropEvent)
                applyTunnelEffects(dropEffects, pipelineRunID: runID, suppressReconnectSpawn: true, deferLocalTunnelClose: true)
            } else if !tunnelMachine.isReconnecting {
                let resetEffects = tunnelMachine.transition(.resetForNewSession)
                applyTunnelEffects(resetEffects, pipelineRunID: runID, suppressReconnectSpawn: true, deferLocalTunnelClose: true)
                let openEffects = tunnelMachine.transition(.open(endpoint: endpoint, enableCloudflare: false))
                applyTunnelEffects(openEffects, pipelineRunID: runID, suppressReconnectSpawn: true, deferLocalTunnelClose: true)
            }
        }
        let expectedTunnelGen = tunnelMachine.activeGeneration

        activePipelineTask?.cancel()
        activePipelineTask = Task { [weak self] in
            guard let self else { return }
            await self.backend.closeLocalTunnel(endpoint: endpoint)
            guard !Task.isCancelled,
                  self.pipelineMachine.activeRunID == runID,
                  self.tunnelMachine.activeGeneration == expectedTunnelGen
            else { return }
            if !manual && self.enableIO && attempt > 1 {
                let backoffSeconds = min(8, 1 << (attempt - 1))
                try? await Task.sleep(for: .seconds(backoffSeconds))
                guard !Task.isCancelled,
                      self.pipelineMachine.activeRunID == runID,
                      self.tunnelMachine.activeGeneration == expectedTunnelGen
                else { return }
            }
            let port = self.activeTunnelHandle?.localPort ?? self.draftConfig.localPort
            do {
                let handle = try await self.backend.openLocalTunnel(
                    accountID: accountID,
                    sessionName: self.activeSessionName,
                    endpoint: endpoint,
                    localPort: port,
                    remotePort: port
                )
                guard !Task.isCancelled,
                      self.pipelineMachine.activeRunID == runID,
                      self.tunnelMachine.activeGeneration == expectedTunnelGen
                else {
                    await self.backend.closeLocalTunnel(endpoint: endpoint)
                    return
                }
                self.activeTunnelHandle = handle
                let establishedEffects = self.tunnelMachine.transition(.connectionEstablished(generation: expectedTunnelGen))
                self.applyTunnelEffects(establishedEffects, pipelineRunID: runID)
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled,
                      self.pipelineMachine.activeRunID == runID,
                      self.tunnelMachine.activeGeneration == expectedTunnelGen
                else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                let lostEffects = self.tunnelMachine.transition(.remoteNotFound404(generation: expectedTunnelGen))
                self.applyTunnelEffects(lostEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled,
                      self.pipelineMachine.activeRunID == runID,
                      self.tunnelMachine.activeGeneration == expectedTunnelGen
                else { return }
                self.lastErrorDetails = self.localizedBackendError(err)
                let guardEffects = self.tunnelMachine.transition(.proxyGuardBlockedAssign(generation: expectedTunnelGen))
                self.applyTunnelEffects(guardEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
            } catch {
                guard !Task.isCancelled,
                      self.pipelineMachine.activeRunID == runID,
                      self.tunnelMachine.activeGeneration == expectedTunnelGen
                else { return }
                self.lastErrorDetails = self.localizedBackendError(error)
                let failEffects = self.tunnelMachine.transition(
                    .reconnectAttemptFailed(generation: expectedTunnelGen, isHTTP404: false)
                )
                self.applyTunnelEffects(failEffects, pipelineRunID: runID, suppressReconnectSpawn: true, deferLocalTunnelClose: !self.tunnelMachine.isSessionLost)
                if !self.tunnelMachine.isSessionLost {
                    let next = self.pipelineMachine.transition(
                        .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: self.liveBilledCostCU)
                    )
                    self.applyPipelineEffects(next)
                }
            }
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
        for effect in effects {
            switch effect {
            case .spawnLocalSSHForward(let generation, let endpoint, _):
                guard !suppressReconnectSpawn else { continue }
                guard let accountID = activeAccount?.id else {
                    lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    let lockEffects = tunnelMachine.transition(.lockForShutdown)
                    applyTunnelEffects(lockEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
                    switch pipelineMachine.state {
                    case .reattaching:
                        applyPipelineEffects(pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)))
                    case .recoveringTunnel:
                        applyPipelineEffects(
                            pipelineMachine.transition(
                                .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: liveBilledCostCU)
                            )
                        )
                    default:
                        applyPipelineEffects(pipelineMachine.transition(.exposeFailed(runID: runID)))
                    }
                    return
                }
                let port = draftConfig.localPort
                let sessionName = activeSessionName
                activePipelineTask?.cancel()
                activePipelineTask = Task { [weak self] in
                    guard let self else { return }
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
                        if case .reattaching = self.pipelineMachine.state {
                            self.billingStartedAt = Date()
                            self.watchdogDeadlineAt = Date().addingTimeInterval(TimeInterval(self.guardsConfig.maxRunMinutes * 60))
                        }
                        let nextTunnel = self.tunnelMachine.transition(.connectionEstablished(generation: generation))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .sessionLost404 {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        self.lastErrorDetails = self.localizedBackendError(err)
                        let nextTunnel = self.tunnelMachine.transition(.remoteNotFound404(generation: generation))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        self.lastErrorDetails = self.localizedBackendError(err)
                        let nextTunnel = self.tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation))
                        self.applyTunnelEffects(nextTunnel, pipelineRunID: runID)
                    } catch {
                        guard !Task.isCancelled,
                              self.pipelineMachine.activeRunID == runID,
                              self.tunnelMachine.activeGeneration == generation
                        else { return }
                        self.lastErrorDetails = self.localizedBackendError(error)
                        let lockEffects = self.tunnelMachine.transition(.lockForShutdown)
                        self.applyTunnelEffects(lockEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
                        if case .reattaching = self.pipelineMachine.state {
                            let nextPipe = self.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false))
                            self.applyPipelineEffects(nextPipe)
                        } else {
                            let nextPipe = self.pipelineMachine.transition(.exposeFailed(runID: runID))
                            self.applyPipelineEffects(nextPipe)
                        }
                    }
                }

            case .terminateLocalSSHForward:
                guard !deferLocalTunnelClose else { continue }
                if let ep = explicitCloseEndpoint ?? activeTunnelHandle?.endpoint ?? pipelineMachine.activeEndpoint {
                    Task { [backend] in
                        await backend.closeLocalTunnel(endpoint: ep)
                    }
                }

            case .startCloudflareTunnel(let generation, _):
                guard let accountID = activeAccount?.id, let sessionName = activeSessionName else {
                    let failEffects = tunnelMachine.transition(.cloudflareFailed(generation: generation))
                    applyTunnelEffects(failEffects, pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let port = draftConfig.localPort
                let minutes = draftConfig.cloudflareExposureMinutes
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
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        self.activePublicExposure = pub
                        let readyEffects = self.tunnelMachine.transition(.cloudflareReady(generation: generation))
                        self.applyTunnelEffects(readyEffects, pipelineRunID: runID)
                    } catch {
                        guard !Task.isCancelled,
                              self.tunnelMachine.activeCloudflareGeneration == generation
                        else { return }
                        let failEffects = self.tunnelMachine.transition(.cloudflareFailed(generation: generation))
                        self.applyTunnelEffects(failEffects, pipelineRunID: runID)
                    }
                }

            case .closeCloudflareTunnel:
                cloudflareExposureTask?.cancel()
                cloudflareExposureTask = nil
                activePublicExposure = nil
                if let accountID = activeAccount?.id, let sessionName = activeSessionName {
                    Task { [backend] in
                        await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
                    }
                }

            case .notifyTunnelReady:
                switch pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.exposeSucceeded(runID: runID)))
                case .recoveringTunnel(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.tunnelRecovered(runID: runID)))
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(pipelineMachine.transition(.reattachSucceeded(runID: runID)))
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

    private func startMeterTimer() {
        meterTimerTask?.cancel()
        meterTimerTask = Task { [weak self] in
            var patrolTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                guard self.pipelineMachine.isRunning else { return }
                let now = Date()
                let started = self.billingStartedAt ?? self.runStartedAt ?? now
                let elapsed = max(0, Int(now.timeIntervalSince(started)))
                self.telemetry.liveElapsedSeconds = elapsed
                self.telemetry.liveBilledCostCU = (Double(elapsed) / 3600.0) * self.currentRateCUPerHour

                if let pub = self.activePublicExposure, now >= pub.expiresAt {
                    self.closeActivePublicExposure(expired: true)
                }
                if self.evaluateRunningCostGuards(now: now) {
                    return
                }

                patrolTicks += 1
                if patrolTicks % 2 == 0,
                   case .ready(let runID, let endpoint, _) = self.pipelineMachine.state
                {
                    let alive = await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                    guard !Task.isCancelled else { return }
                    if !alive,
                       case .ready(let currentRunID, let currentEndpoint, _) = self.pipelineMachine.state,
                       currentRunID == runID,
                       currentEndpoint == endpoint
                    {
                        self.logCompute(.warning, "Local SSH tunnel process exited; entering automatic reconnect")
                        let effects = self.pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false))
                        self.applyPipelineEffects(effects)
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
        guard pipelineMachine.isRunning else { return false }

        if let deadline = watchdogDeadlineAt, now >= deadline {
            logCompute(.warning, "Max run duration guard reached; winding down automatically")
            confirmWindDownStop(reason: .maxRunLimitReached)
            return true
        }
        if liveElapsedSeconds >= guardsConfig.maxRunMinutes * 60 {
            logCompute(.warning, "Max run minutes (\(guardsConfig.maxRunMinutes)m) reached; winding down automatically")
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
    }

    internal func applyDriveConsentEventForTesting(_ event: ColabDriveConsentMachine.Event) {
        let effects = transitionDriveConsent(event)
        applyDriveConsentEffects(effects)
    }

    private func stopMeterTimer() {
        meterTimerTask?.cancel()
        meterTimerTask = nil
        stopSessionMaintenanceLoops()
    }

    // MARK: - Guarded 8-Minute Kernel Heartbeat & Continuous Local Artifact Sync

    /// Resolved remote artifact source directory for the active recipe (`nil` for LLM inference).
    public var activeArtifactSyncRemoteDirectory: String? {
        ComputeArtifactSyncConfig.defaultRemoteDirectory(
            for: draftConfig.recipe,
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
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: draftConfig.recipe)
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
            recipe: draftConfig.recipe,
            sessionName: sessionName,
            endpoint: endpoint
        )
        let targetURL = resolvedArtifactSyncBaseDirectoryURL.appendingPathComponent(folderName, isDirectory: true)
        activeArtifactSyncLocalDirectoryPath = targetURL.path
        return targetURL.path
    }

    private func startSessionMaintenanceLoops(runID: UInt64) {
        stopSessionMaintenanceLoops()
        guard case .ready(let currentRunID, let endpoint, _) = pipelineMachine.state,
              currentRunID == runID
        else { return }

        startKernelHeartbeatLoop(runID: runID, endpoint: endpoint)
        startArtifactSyncLoopIfEligible(runID: runID, endpoint: endpoint)
    }

    private func stopSessionMaintenanceLoops() {
        kernelHeartbeatTask?.cancel()
        kernelHeartbeatTask = nil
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
        kernelHeartbeatTask?.cancel()
        guard let sessionName = activeSessionName, !sessionName.isEmpty else {
            kernelHeartbeatPhase = .idle
            return
        }
        if case .idle = kernelHeartbeatPhase {
            kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0)
        }

        let interval = kernelHeartbeatInterval
        kernelHeartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                guard case .ready(let currentRunID, let currentEndpoint, _) = self.pipelineMachine.state,
                      currentRunID == runID,
                      currentEndpoint == endpoint,
                      let accountID = self.activeAccount?.id,
                      let currentSession = self.activeSessionName,
                      !currentSession.isEmpty
                else {
                    if !self.pipelineMachine.isRunning || self.pipelineMachine.activeRunID != runID {
                        return
                    }
                    continue
                }

                do {
                    let result = try await self.backend.sendKernelHeartbeat(
                        accountID: accountID,
                        sessionName: currentSession,
                        endpoint: endpoint
                    )
                    guard !Task.isCancelled,
                          self.pipelineMachine.activeRunID == runID,
                          self.pipelineMachine.activeEndpoint == endpoint
                    else { return }

                    let nextCount = self.kernelHeartbeatPhase.beatCount + 1
                    self.kernelHeartbeatPhase = .active(lastBeatAt: result.timestamp, beatCount: nextCount)
                    if nextCount == 1 {
                        self.logCompute(.info, "Guarded Colab kernel heartbeat verified (interval \(interval))")
                    }
                } catch let error as ComputeBackendError {
                    guard !Task.isCancelled,
                          self.pipelineMachine.activeRunID == runID,
                          self.pipelineMachine.activeEndpoint == endpoint
                    else { return }
                    switch error {
                    case .cancelled:
                        return
                    case .proxyGuardBlockedAssign:
                        self.logCompute(.error, "Kernel heartbeat blocked forbidden Client.assign; marking session lost")
                        let effects = self.pipelineMachine.transition(
                            .proxyGuardBlockedAssign(runID: runID, costCU: self.liveBilledCostCU)
                        )
                        self.applyPipelineEffects(effects)
                        return
                    case .sessionLost404:
                        self.logCompute(.warning, "Kernel heartbeat detected reclaimed remote runtime (404)")
                        let effects = self.pipelineMachine.transition(
                            .remoteSessionLost404(runID: runID, costCU: self.liveBilledCostCU)
                        )
                        self.applyPipelineEffects(effects)
                        return
                    default:
                        let detail = self.localizedBackendError(error)
                        self.kernelHeartbeatPhase = .degraded(
                            lastBeatAt: self.kernelHeartbeatPhase.lastBeatAt,
                            beatCount: self.kernelHeartbeatPhase.beatCount,
                            detail: detail
                        )
                        self.logCompute(.warning, "Kernel heartbeat transient failure: \(detail)")
                    }
                } catch {
                    guard !Task.isCancelled,
                          self.pipelineMachine.activeRunID == runID,
                          self.pipelineMachine.activeEndpoint == endpoint
                    else { return }
                    let detail = error.localizedDescription
                    self.kernelHeartbeatPhase = .degraded(
                        lastBeatAt: self.kernelHeartbeatPhase.lastBeatAt,
                        beatCount: self.kernelHeartbeatPhase.beatCount,
                        detail: detail
                    )
                    self.logCompute(.warning, "Kernel heartbeat transient error: \(detail)")
                }
            }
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
                    excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: self.draftConfig.recipe)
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
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: draftConfig.recipe),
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
        let modelName = currentModelSpec?.displayName ?? draftConfig.modelID
        let gpuLabel = (activeAllocationAccelerator ?? draftConfig.accelerator).cliFlagValue
        let title = "\(gpuLabel) · \(modelName)"
        let entry = ComputeRunHistoryEntry(
            title: title,
            startedAt: runStartedAt ?? Date(),
            durationSeconds: liveElapsedSeconds,
            estimatedCostCU: costCU,
            outcome: outcome,
            recipe: draftConfig.recipe,
            draftSnapshot: draftConfig,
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
            if case .backendFailure(let code) = computeErr {
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return "\(base) [code: \(trimmed)]"
                }
            }
            return base
        }
        return error.localizedDescription
    }

    private func makeInlineError(for error: any Error) -> ComputeInlineError {
        if let computeErr = error as? ComputeBackendError {
            let summary = l10nProvider().computeBackendErrorMessage(computeErr)
            if case .backendFailure(let code) = computeErr {
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return ComputeInlineError(summary: summary, details: "code=\(trimmed)")
                }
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
