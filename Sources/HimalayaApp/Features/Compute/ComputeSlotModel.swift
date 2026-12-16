import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import Observation

// MARK: - Isolated High-Frequency Telemetry Model (1Hz / 4Hz — Per Slot)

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
        liveElapsedSeconds = 0
        liveBilledCostCU = 0.0
        workloadProgress = nil
        modelSwapProgress = nil
        driveRemainingSeconds = 0
        sniperRemainingSeconds = 0
    }
}

// MARK: - Per-Slot Diagnostic & DisplayLink-Safe UI Snapshot Models

internal enum ComputePendingUnknownVRAMAction: Sendable, Equatable {
    case startRun
    case startWindowedSniper
    case startImmediateSniper
}

/// Preserves cold-start reattach verification parameters while a slot waits in `.channelUnavailable`
/// before ownership (`inspectOnly` + `claimActive`) has ever been verified on this launch.
internal struct PendingColdStartReattachContext: Sendable {
    let runID: UInt64
    let endpoint: String
    let origin: ColabReattachOrigin
    let forceClaim: Bool
    let resolvedAccelerator: ColabAccelerator
    let persistedLease: ActiveRunLease?

    func matches(runID: UInt64, endpoint: String) -> Bool {
        self.runID == runID && self.endpoint == endpoint
    }
}

/// Structured HTTP 412 diagnostic context attached to a slot when allocation fails with 412.
/// Distinguishes single-account concurrency caps from temporary GPU stockouts and surfaces
/// alternate logged-in accounts without disturbing live sibling slots.
public struct ComputeSlot412DiagnosticContext: Sendable, Equatable, Hashable {
    public let accountID: String
    public let observedActiveAssignments: Int?
    public let localActiveSlotCountOnAccount: Int
    public let isLikelyConcurrencyLimit: Bool
    public let suggestedAlternateAccounts: [ComputeAccountSummary]

    public init(
        accountID: String,
        observedActiveAssignments: Int?,
        localActiveSlotCountOnAccount: Int,
        isLikelyConcurrencyLimit: Bool,
        suggestedAlternateAccounts: [ComputeAccountSummary]
    ) {
        self.accountID = accountID
        self.observedActiveAssignments = observedActiveAssignments
        self.localActiveSlotCountOnAccount = max(0, localActiveSlotCountOnAccount)
        self.isLikelyConcurrencyLimit = isLikelyConcurrencyLimit
        self.suggestedAlternateAccounts = suggestedAlternateAccounts
    }

    public var primarySuggestedAlternateAccount: ComputeAccountSummary? {
        suggestedAlternateAccounts.first
    }
}

/// Immutable `Sendable` row snapshot for Phase 4 SwiftUI `ForEach` slot-switcher bars (DisplayLink-safe).
public struct ComputeSlotTabSnapshot: Sendable, Equatable, Hashable, Identifiable {
    public let id: ComputeSlotID
    public let displayAlias: String
    public let recipe: ComputeRecipe
    public let accelerator: ColabAccelerator
    public let localPort: Int
    public let portAutoAdjustedFrom: Int?
    public let accountID: String?
    public let accountEmail: String?
    public let accountBadge: String?
    public let accountBalanceCU: Double?
    public let phase: ComputeSlotLifecyclePhase
    public let statusTone: StatusDotTone?
    public let isSelected: Bool
    public let isCodingAgentOwner: Bool
    public let canClose: Bool
    public let canCancelWithoutStopConfirmation: Bool
    public let isSniperActive: Bool
    public let isBilling: Bool
    public let isRunning: Bool
    public let isParkedForShuttle: Bool
    public let isHandedOff: Bool
    public let endpoint: String?
    public let isSSHConnected: Bool
    public let isCloudflareActive: Bool
    public let has412ConcurrencyHint: Bool
    public let isAwaitingDriveConsent: Bool
    public let isDriveMountTimedOut: Bool

    public var canCloseDirectly: Bool { canClose }
    public var isStarting: Bool { phase == .starting }
    public var isStopping: Bool { phase == .stopping }

    public init(
        id: ComputeSlotID,
        displayAlias: String,
        recipe: ComputeRecipe,
        accelerator: ColabAccelerator,
        localPort: Int,
        portAutoAdjustedFrom: Int?,
        accountID: String?,
        accountEmail: String?,
        accountBadge: String?,
        accountBalanceCU: Double? = nil,
        phase: ComputeSlotLifecyclePhase,
        statusTone: StatusDotTone?,
        isSelected: Bool,
        isCodingAgentOwner: Bool,
        canClose: Bool,
        canCancelWithoutStopConfirmation: Bool = false,
        isSniperActive: Bool,
        isBilling: Bool,
        isRunning: Bool,
        isParkedForShuttle: Bool,
        isHandedOff: Bool,
        endpoint: String?,
        isSSHConnected: Bool,
        isCloudflareActive: Bool,
        has412ConcurrencyHint: Bool,
        isAwaitingDriveConsent: Bool = false,
        isDriveMountTimedOut: Bool = false
    ) {
        self.id = id
        self.displayAlias = displayAlias
        self.recipe = recipe
        self.accelerator = accelerator
        self.localPort = localPort
        self.portAutoAdjustedFrom = portAutoAdjustedFrom
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.accountBadge = accountBadge
        self.accountBalanceCU = accountBalanceCU
        self.phase = phase
        self.statusTone = statusTone
        self.isSelected = isSelected
        self.isCodingAgentOwner = isCodingAgentOwner
        self.canClose = canClose
        self.canCancelWithoutStopConfirmation = canCancelWithoutStopConfirmation
        self.isSniperActive = isSniperActive
        self.isBilling = isBilling
        self.isRunning = isRunning
        self.isParkedForShuttle = isParkedForShuttle
        self.isHandedOff = isHandedOff
        self.endpoint = endpoint
        self.isSSHConnected = isSSHConnected
        self.isCloudflareActive = isCloudflareActive
        self.has412ConcurrencyHint = has412ConcurrencyHint
        self.isAwaitingDriveConsent = isAwaitingDriveConsent
        self.isDriveMountTimedOut = isDriveMountTimedOut
    }
}

/// Immutable `Sendable` standby hint surfaced when an idle slot selects an account that already has live/external load.
public struct ComputeStandbyBusyAccountHint: Sendable, Equatable, Hashable {
    public let accountID: String
    public let accountEmail: String
    public let activeSessionCount: Int
    public let suggestedAlternateAccount: ComputeAccountSummary?
    public let suggestedAlternateBalanceCU: Double?

    public init(
        accountID: String,
        accountEmail: String,
        activeSessionCount: Int,
        suggestedAlternateAccount: ComputeAccountSummary?,
        suggestedAlternateBalanceCU: Double?
    ) {
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.activeSessionCount = max(0, activeSessionCount)
        self.suggestedAlternateAccount = suggestedAlternateAccount
        self.suggestedAlternateBalanceCU = suggestedAlternateBalanceCU
    }
}

/// Single-pass precomputed readiness projection for a slot's stage card (avoids repeated VRAM/gate estimation per body pass).
public struct ComputeSlotStageReadiness: Sendable, Equatable {
    public let slotID: ComputeSlotID
    public let modelSpec: ComputeModelSpec?
    public let vramEstimate: ComputeVRAMEstimate
    public let launchGateVerdict: ComputeLaunchGateVerdict
    public let standbyBusyAccountHint: ComputeStandbyBusyAccountHint?

    public init(
        slotID: ComputeSlotID,
        modelSpec: ComputeModelSpec?,
        vramEstimate: ComputeVRAMEstimate,
        launchGateVerdict: ComputeLaunchGateVerdict,
        standbyBusyAccountHint: ComputeStandbyBusyAccountHint?
    ) {
        self.slotID = slotID
        self.modelSpec = modelSpec
        self.vramEstimate = vramEstimate
        self.launchGateVerdict = launchGateVerdict
        self.standbyBusyAccountHint = standbyBusyAccountHint
    }
}

/// Immutable `Sendable` telemetry-free multi-slot summary snapshot for StatusBarPopoverView and sidebar badges (DisplayLink-safe, 0Hz on 1Hz telemetry).
public struct ComputeMenuBarSummary: Sendable, Equatable, Hashable {
    public let totalSlotCount: Int
    public let activeRunningSlotCount: Int
    public let billingSlotCount: Int
    public let stoppingSlotCount: Int
    public let sniperActiveSlotCount: Int
    public let parkedSlotCount: Int
    public let errorSlotCount: Int
    public let externalOrphanCount: Int
    public let totalActiveRateCUPerHour: Double
    public let sidebarBadgeTone: StatusDotTone?
    public let slotTabs: [ComputeSlotTabSnapshot]

    public init(
        totalSlotCount: Int,
        activeRunningSlotCount: Int,
        billingSlotCount: Int,
        stoppingSlotCount: Int = 0,
        sniperActiveSlotCount: Int,
        parkedSlotCount: Int,
        errorSlotCount: Int,
        externalOrphanCount: Int,
        totalActiveRateCUPerHour: Double,
        sidebarBadgeTone: StatusDotTone?,
        slotTabs: [ComputeSlotTabSnapshot]
    ) {
        self.totalSlotCount = totalSlotCount
        self.activeRunningSlotCount = activeRunningSlotCount
        self.billingSlotCount = billingSlotCount
        self.stoppingSlotCount = stoppingSlotCount
        self.sniperActiveSlotCount = sniperActiveSlotCount
        self.parkedSlotCount = parkedSlotCount
        self.errorSlotCount = errorSlotCount
        self.externalOrphanCount = externalOrphanCount
        self.totalActiveRateCUPerHour = totalActiveRateCUPerHour
        self.sidebarBadgeTone = sidebarBadgeTone
        self.slotTabs = slotTabs
    }
}

// MARK: - Per-Slot Scoped Task Bag (Strict Sibling Cancellation Isolation)

@MainActor
internal final class ComputeSlotTaskBag {
    enum Slot: Hashable {
        case pipeline
        case meterTimer
        case tunnelLivenessPatrol
        case kernelHeartbeat
        case artifactSyncLoop
        case manualArtifactSync
        case driveCountdown
        case driveRequest
        case sniperTick
        case sshTunnel
        case cloudflareExposure
        case readyConfirmTimer
        case receiptTimer
        case portDebounce
        case renewalConfirm
        case extendWatchdog
        case activeModelSwap
        case modelSwapHitstop
        case modelSwapCancelTimeout
        case modelSwapReconcile
        case backgroundTunnelReconnect
        case leaseRecovery
        case reattachReconcile
        case metadataLaunchAwait
        case guardShutdownFence
        case shuttleAction
        case wakeOwnerInspect
        case verify404
    }

    private var single: [Slot: Task<Void, Never>] = [:]

    func task(for slot: Slot) -> Task<Void, Never>? { single[slot] }
    func has(_ slot: Slot) -> Bool { single[slot] != nil }
    func set(_ slot: Slot, task: Task<Void, Never>) {
        single[slot]?.cancel()
        single[slot] = task
    }
    func clearIfMatching(_ slot: Slot, task: Task<Void, Never>) {
        if single[slot] == task { single[slot] = nil }
    }
    func clearWithoutCancel(_ slot: Slot) {
        single.removeValue(forKey: slot)
    }
    func cancel(_ slot: Slot) {
        single.removeValue(forKey: slot)?.cancel()
    }
    func after(_ slot: Slot, ms: Int, action: @escaping @MainActor () -> Void) {
        let clamped = max(1, ms)
        set(slot, task: Task {
            try? await Task.sleep(for: .milliseconds(clamped))
            guard !Task.isCancelled else { return }
            action()
        })
    }
    func cancelAll() {
        for task in single.values { task.cancel() }
        single.removeAll()
    }
}

// MARK: - ComputeSlotModel (Per-Slot Isolated Runtime Owner)

/// `@MainActor @Observable` per-slot runtime owner holding 5 independent FSMs, isolated high-frequency telemetry,
/// scoped `ComputeSlotTaskBag`, per-slot SSH 429 zombie reaper state, and monotonic stale-completion guards.
/// Cancelling, failing, or stopping a `ComputeSlotModel` can NEVER mutate or cancel any sibling slot.
@MainActor
@Observable
public final class ComputeSlotModel: Identifiable {
    // MARK: Identity & Account Binding
    public let id: ComputeSlotID
    @ObservationIgnored internal var onProjectionStateChanged: (() -> Void)?
    public internal(set) var displayAlias: String {
        didSet { if displayAlias != oldValue { onProjectionStateChanged?() } }
    }
    /// Per-slot Google account binding (`nil` follows the default active account until bound or started).
    public internal(set) var boundAccountID: String? {
        didSet { if boundAccountID != oldValue { onProjectionStateChanged?() } }
    }
    /// Authoritative account ID owning the active/recovered run on this slot.
    public internal(set) var activeRunAccountID: String? {
        didSet { if activeRunAccountID != oldValue { onProjectionStateChanged?() } }
    }

    // MARK: 5 Independent Per-Slot Authoritative FSMs
    public internal(set) var pipelineMachine = ColabPipelineMachine() {
        didSet { if pipelineMachine != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var tunnelMachine = ColabTunnelMachine() {
        didSet { if tunnelMachine != oldValue { onProjectionStateChanged?() } }
    }
    @ObservationIgnored internal var _driveConsentMachine = ColabDriveConsentMachine()
    internal var driveConsentPhaseRevision: UInt64 = 0
    public var driveConsentMachine: ColabDriveConsentMachine {
        _ = driveConsentPhaseRevision
        return _driveConsentMachine
    }
    public internal(set) var modelSwapMachine = ColabModelSwapMachine()
    @ObservationIgnored internal var _sniperMachine = ComputeSniperMachine()
    internal var sniperPhaseRevision: UInt64 = 0 {
        didSet { if sniperPhaseRevision != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var sniperWaitTotalSeconds: Int = 0
    public var sniperMachine: ComputeSniperMachine {
        _ = sniperPhaseRevision
        return _sniperMachine
    }

    // MARK: High-Frequency Isolated Telemetry & Scoped Task Bag
    public let telemetry = ComputeLiveTelemetryModel()
    @ObservationIgnored internal let tasks = ComputeSlotTaskBag()

    // MARK: Per-Slot Configuration & Lease State
    public internal(set) var draftConfig: ComputeDraftConfig {
        didSet { if draftConfig != oldValue { onProjectionStateChanged?() } }
    }
    public var portInputDraft: String
    public internal(set) var portAutoAdjustedFrom: Int? {
        didSet { if portAutoAdjustedFrom != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var activeExecutionConfig: ComputeDraftConfig? {
        didSet { if activeExecutionConfig != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var activeRunMaxRunMinutesOverride: Int?
    @ObservationIgnored internal var activeRunInitialMaxRunMinutes: Int?
    public internal(set) var wasAcquiredBySniper: Bool = false
    public internal(set) var activeRunLease: ActiveRunLease? {
        didSet { if activeRunLease != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var isAwaitingMetadataBeforeLaunch: Bool = false
    public internal(set) var footerNotice: ComputeFooterNotice = .none
    public internal(set) var renewalPhase: ComputeRenewalPhase = .idle
    public internal(set) var isBalanceFloorWarningActive: Bool = false
    public internal(set) var lastStopCleanedAgentCount: Int = 0

    // MARK: Active Run Telemetry, Tunnel, Shuttle, Artifacts & Diagnostics
    @ObservationIgnored public internal(set) var activeSessionName: String?
    @ObservationIgnored public internal(set) var pendingAllocationSessionName: String?
    @ObservationIgnored public internal(set) var pendingAllocationNotebookHash: String?
    public internal(set) var activeMeasuredVRAMGB: Double?
    public internal(set) var activeAllocationAccelerator: ColabAccelerator? {
        didSet { if activeAllocationAccelerator != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var activeRuntimeRegion: ColabRuntimeRegion?
    public internal(set) var activeMeasuredTokPerSec: Double?
    public internal(set) var activeActualContextWindow: Int?
    public internal(set) var activeMMProjFile: String?
    public internal(set) var activeRemoteAuth: RemoteAuthSnapshot?
    public internal(set) var activeRemoteDisplayName: String?
    public internal(set) var localOwnedLeaseEpoch: Int?
    public internal(set) var measuredBurnRateSnapshot: MeasuredBurnRateSnapshot? {
        didSet { if measuredBurnRateSnapshot != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var isShuttleActionInFlight: Bool = false
    public internal(set) var activeTunnelHandle: ComputeTunnelHandle? {
        didSet { if activeTunnelHandle != oldValue { onProjectionStateChanged?() } }
    }
    public internal(set) var activePublicExposure: ComputePublicExposureHandle?
    public internal(set) var activeDriveChallenge: ComputeDriveMountChallenge?
    @ObservationIgnored internal var pendingDriveCancelTask: Task<Void, Never>?
    @ObservationIgnored internal var driveCancelSequence: UInt64 = 0
    public internal(set) var runStartedAt: Date?
    @ObservationIgnored public internal(set) var billingStartedAt: Date?
    public internal(set) var watchdogDeadlineAt: Date?
    public internal(set) var lastSavedToDriveAt: Date?
    public internal(set) var lastErrorDetails: String?
    public internal(set) var lastSSHErrorDetails: String?
    public internal(set) var lastCloudflareErrorDetails: String?
    public internal(set) var lastCloudflareFailureWasRateLimit: Bool = false
    public internal(set) var cloudflareRateLimitCooldownUntil: Date?
    public internal(set) var modelSwapLastErrorDetails: String?
    @ObservationIgnored public internal(set) var diagnosticTimeline: [ComputeDiagnosticTimelineEntry] = []
    public internal(set) var lastAllocationError: ComputeBackendError?
    public internal(set) var concurrencyLimit412Context: ComputeSlot412DiagnosticContext? {
        didSet { if concurrencyLimit412Context != oldValue { onProjectionStateChanged?() } }
    }
    @ObservationIgnored public internal(set) var activeTakeoverOriginSession: ColabServerSession?
    @ObservationIgnored internal var lastKnownRunID: UInt64 = 0
    @ObservationIgnored internal var lastObservedSniperGeneration: UInt64 = 0
    @ObservationIgnored internal var lastNotifiedWebhookErrorKey: String?
    public internal(set) var kernelHeartbeatPhase: ComputeKernelHeartbeatPhase = .idle
    public internal(set) var artifactSyncPhase: ComputeArtifactSyncPhase = .idle
    @ObservationIgnored public internal(set) var activeArtifactSyncLocalDirectoryPath: String?
    public internal(set) var sessionSyncedArtifactsCount: Int = 0
    public internal(set) var sessionSyncedArtifactsBytes: Int64 = 0

    // MARK: Per-Slot Linearizability Guards, SSH 429 Reaper & Internal Runtime Flags
    @ObservationIgnored internal var activeRemoteServingPort: Int?
    @ObservationIgnored internal var pendingReleaseToken: UserReleaseToken?
    @ObservationIgnored internal var pendingStopClearsCodingAgents: Bool = false
    @ObservationIgnored internal var usageSnapshotBilledBaselineCU: Double = 0.0
    @ObservationIgnored internal var localPortInUseRetryCount: Int = 0
    @ObservationIgnored internal var consecutiveSSH429Count: Int = 0
    @ObservationIgnored internal var needsRemoteSSHReapBeforeNextOpen: Bool = false
    @ObservationIgnored internal var lastRemoteSSHReapAt: Date?
    @ObservationIgnored internal var sniperRequestedActivityMode: SystemActivityAssertionMode = .none
    @ObservationIgnored internal var preAllocationKnownEndpoints: Set<String> = []
    @ObservationIgnored internal var preAllocationHadBaselineSessionScan: Bool = false
    @ObservationIgnored internal var pendingAllocationAccelerator: ColabAccelerator?
    @ObservationIgnored internal var slotOperationEpoch: UInt64 = 0
    @ObservationIgnored internal var meterTimerGeneration: UInt64 = 0
    @ObservationIgnored internal var tunnelLivenessPatrolGeneration: UInt64 = 0
    @ObservationIgnored internal var leaseRecoveryGeneration: UInt64 = 0
    @ObservationIgnored internal var kernelHeartbeatGeneration: UInt64 = 0
    @ObservationIgnored internal var kernelHeartbeatRunID: UInt64 = 0
    @ObservationIgnored internal var isArtifactSyncInFlight: Bool = false
    @ObservationIgnored internal var lastTimelineStageTimestamp: Date?
    @ObservationIgnored internal var isActiveRunExternalTakeover: Bool = false
    @ObservationIgnored internal var isActiveRunHimalayaManagedShuttle: Bool = false
    @ObservationIgnored internal var pendingAttachRemoteSwapdAlive: Bool = false
    @ObservationIgnored internal var pendingAttachRemoteSwapTarget: ComputeModelSwapTarget?
    @ObservationIgnored internal var pendingReattachForceClaim: Bool = false
    @ObservationIgnored internal var pendingColdStartReattach: PendingColdStartReattachContext?
    @ObservationIgnored internal var pendingReattachWorkloadReconcileRunID: UInt64?
    @ObservationIgnored internal var lastValidExtraLlamaArgs: String = ""
    @ObservationIgnored internal var burnRateCalibrationBaseline: (accountID: String, accelerator: ColabAccelerator, snapshot: ComputeUsageSnapshot)?
    @ObservationIgnored internal var shuttleOperationGeneration: UInt64 = 0
    @ObservationIgnored internal var guardFenceGeneration: UInt64 = 0
    @ObservationIgnored internal var wakeInspectGeneration: UInt64 = 0
    @ObservationIgnored internal var verify404Generation: UInt64 = 0
    @ObservationIgnored internal var sniperConfirmedUnknownVRAM = false
    @ObservationIgnored internal var isSniperLaunchInFlight = false
    @ObservationIgnored internal var activeRunOriginatesFromSniper = false
    @ObservationIgnored internal var lastPreflightBlockedReason: ComputeBlockReason?
    @ObservationIgnored internal var pendingUnknownVRAMAction: ComputePendingUnknownVRAMAction = .startRun
    @ObservationIgnored internal var lastPublishedCodingAgentDescriptor: CodingAgentEndpointDescriptor?
    @ObservationIgnored internal var inFlightCodingAgentDescriptor: CodingAgentEndpointDescriptor?
    @ObservationIgnored internal var activeAllocationTask: Task<Void, Never>?
    @ObservationIgnored internal var cancelledAllocationLateResult: (endpoint: String, sessionName: String?)?

    public init(
        id: ComputeSlotID,
        displayAlias: String,
        draftConfig: ComputeDraftConfig,
        boundAccountID: String? = nil,
        portAutoAdjustedFrom: Int? = nil
    ) {
        self.id = id
        self.displayAlias = displayAlias
        self.draftConfig = draftConfig
        self.portInputDraft = String(draftConfig.localPort)
        self.boundAccountID = boundAccountID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.portAutoAdjustedFrom = portAutoAdjustedFrom
        self.lastValidExtraLlamaArgs = draftConfig.isExtraLlamaArgsValid ? draftConfig.extraLlamaArgs : ""
    }

    // MARK: Derived Per-Slot Projections

    public var effectiveExecutionConfig: ComputeDraftConfig { activeExecutionConfig ?? draftConfig }
    public var recipe: ComputeRecipe { effectiveExecutionConfig.recipe }
    public var localPort: Int { activeTunnelHandle?.localPort ?? effectiveExecutionConfig.localPort }
    public var remoteServingPort: Int { activeRemoteServingPort ?? effectiveExecutionConfig.localPort }
    public var activeEndpoint: String? { pipelineMachine.activeEndpoint }
    public var leasedOrActiveEndpoint: String? { pipelineMachine.activeEndpoint ?? activeRunLease?.endpoint }

    public var accountID: String? {
        activeRunAccountID ?? activeRunLease?.accountID ?? boundAccountID
    }

    public func effectiveAccountID(fallbackActiveAccountID: String?) -> String? {
        activeRunAccountID ?? activeRunLease?.accountID ?? boundAccountID ?? fallbackActiveAccountID
    }

    public var canCancelWithoutStopConfirmation: Bool {
        switch pipelineMachine.state {
        case .preflight, .allocating, .reattaching: true
        default: false
        }
    }

    public var shouldKeepBillingMaintenanceAlive: Bool {
        pipelineMachine.isRunning
            || pipelineMachine.isWorkloadFailed
            || (billingStartedAt != nil && { if case .exposing = pipelineMachine.state { true } else { false } }())
    }

    public var currentIncrementalCostCU: Double {
        max(0.0, telemetry.liveBilledCostCU - usageSnapshotBilledBaselineCU)
    }

    public var desiredActivityMode: SystemActivityAssertionMode {
        ComputeMultiSlotCoordinator.slotActivityMode(
            pipelineState: pipelineMachine.state,
            sniperActivityMode: sniperRequestedActivityMode
        )
    }

    public var coordinatorPhase: ComputeSlotLifecyclePhase {
        switch pipelineMachine.state {
        case .windingDown, .canceling:
            return .stopping
        case .parkedForShuttle:
            return .parkedForShuttle
        case .ready, .recoveringTunnel, .channelUnavailable, .workloadFailed:
            return .running
        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching:
            return .starting
        case .handedOff:
            return leasedOrActiveEndpoint != nil ? .parkedForShuttle : .idle
        case .idle, .receipt, .sessionLost, .failed:
            if activeRunLease?.isValid == true {
                switch activeRunLease?.shuttleState {
                case .parkedKeepalive, .detachedOffline: return .parkedForShuttle
                case .active, .none: return .starting
                }
            }
            return sniperMachine.state.isActive ? .sniperActive : .idle
        }
    }

    public var statusTone: StatusDotTone? {
        switch pipelineMachine.state {
        case .ready: .green
        case .recoveringTunnel, .channelUnavailable, .workloadFailed, .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling: .amber
        case .parkedForShuttle(_, let keepaliveActive, _): keepaliveActive ? .neutral : nil
        case .handedOff: nil
        case .sessionLost: .red
        case .failed: sniperMachine.state.isActive ? .amber : .red
        case .idle, .receipt: sniperMachine.state.isActive ? .amber : nil
        }
    }

    public var isDegradedLiveGPU: Bool {
        switch pipelineMachine.state {
        case .channelUnavailable, .workloadFailed, .recoveringTunnel: true
        case .mountingDrive:
            switch _driveConsentMachine.state {
            case .awaitingUserConsent, .linkExpired: true
            default: false
            }
        default: false
        }
    }

    public var localSSHAccessURLString: String {
        "http://127.0.0.1:\(activeTunnelHandle?.localPort ?? effectiveExecutionConfig.localPort)\(effectiveExecutionConfig.recipe.defaultEndpointPath)"
    }

    public var activeCloudflareAccessURLString: String? {
        guard let pub = activePublicExposure else { return nil }
        var base = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        return base.isEmpty ? nil : base + effectiveExecutionConfig.recipe.defaultEndpointPath
    }

    public var isUsingCloudflareAsPrimaryEndpoint: Bool {
        !tunnelMachine.isSSHConnected && tunnelMachine.isCloudflareActive && activeCloudflareAccessURLString != nil
    }

    public var effectiveAccessURLString: String {
        if tunnelMachine.isSSHConnected { return localSSHAccessURLString }
        if let cfURL = activeCloudflareAccessURLString, tunnelMachine.isCloudflareActive { return cfURL }
        return localSSHAccessURLString
    }

    public var effectiveRemainingSeconds: Int? {
        watchdogDeadlineAt.map { max(0, Int($0.timeIntervalSinceNow)) }
    }

    public var canHotSwapModelInCurrentState: Bool {
        pipelineMachine.isRunning && effectiveExecutionConfig.recipe.supportsModelHotSwap && !pipelineMachine.isCanceling
    }

    public var isModelHotSwapInFlight: Bool {
        modelSwapMachine.isBusy
    }

    public var effectiveHotSwapVRAMCapacityGB: Double {
        if let m = activeMeasuredVRAMGB, m.isFinite, m > 0 { return m }
        let gpu = activeAllocationAccelerator ?? effectiveExecutionConfig.accelerator
        return effectiveExecutionConfig.effectiveRequire80GB ? gpu.usableVRAMGiB : gpu.conservativeUsableVRAMGiB
    }

    public var activeArtifactSyncRemoteDirectory: String? {
        ComputeArtifactSyncConfig.defaultRemoteDirectory(
            for: effectiveExecutionConfig.recipe,
            driveMounted: driveConsentMachine.state == .mounted
        )
    }

    public var supportsArtifactSyncForActiveRecipe: Bool {
        activeArtifactSyncRemoteDirectory != nil
    }

    public func currentPersistedArmedSniperState() -> ArmedSniperPersistedState? {
        guard case .armed(_, let schedule, let cadence, let candidates, let maxAttempts, let keepMacAwake, let windowStartAt, let windowEndAt, _) = sniperMachine.state else {
            return nil
        }
        return ArmedSniperPersistedState(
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

    internal func requiresAsyncShutdownOnAppTerminate() -> Bool {
        if activeTunnelHandle != nil || pipelineMachine.activeEndpoint != nil || pipelineMachine.isBusy { return true }
        if case .active(_, let ssh, let cf) = tunnelMachine.state, ssh.isConnected || ssh.isInFlight || cf.isActive || cf.isInFlight {
            return true
        }
        if activePublicExposure != nil || tunnelMachine.state.cloudflarePhase == .starting || tunnelMachine.state.cloudflarePhase == .active {
            return true
        }
        if artifactSyncPhase == .syncing { return true }
        return false
    }

    internal func sanitizedPersistedDraftConfig() -> ComputeDraftConfig {
        var persisted = draftConfig
        if !persisted.isExtraLlamaArgsValid {
            persisted.extraLlamaArgs = lastValidExtraLlamaArgs
        }
        return persisted
    }

    internal func cancelAllLocalTasksForTermination() {
        slotOperationEpoch &+= 1
        meterTimerGeneration &+= 1
        tunnelLivenessPatrolGeneration &+= 1
        leaseRecoveryGeneration &+= 1
        kernelHeartbeatGeneration &+= 1
        kernelHeartbeatRunID = 0
        shuttleOperationGeneration &+= 1
        guardFenceGeneration &+= 1
        wakeInspectGeneration &+= 1
        verify404Generation &+= 1
        isArtifactSyncInFlight = false
        isAwaitingMetadataBeforeLaunch = false
        sniperRequestedActivityMode = .none
        activeAllocationTask?.cancel()
        activeAllocationTask = nil
        cancelledAllocationLateResult = nil
        pendingColdStartReattach = nil
        pendingReattachWorkloadReconcileRunID = nil
        tasks.cancelAll()
        if renewalPhase != .idle { renewalPhase = .idle }
        if modelSwapMachine.state != .idle { _ = modelSwapMachine.transition(.abortForPipelineExit) }
        telemetry.modelSwapProgress = nil
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
