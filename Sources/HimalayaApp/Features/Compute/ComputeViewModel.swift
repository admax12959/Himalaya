import AppKit
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import Network
import os
import SwiftUI
import UserNotifications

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

// MARK: - Internal Concurrency Utilities (Global TaskBag & 4Hz ProgressThrottleGate)

@MainActor
private final class ComputeGlobalTaskBag {
    enum Slot: Hashable {
        case diagnosticCopyHitstop, hfSearch, modelBrowser, popoverTimer, balanceHoverTimer
        case hitstopTimer, secretRemoveTimer, oauth, configSheetAction, proxyRefresh, manualUsageRefresh
        case persistDebounce, activeBootstrap, orphanBulkTimer, orphanSettledTimer
        case codingAgent, codingAgentAutoSync, codexCopyHitstop, codingAgentOwnershipHitstop, networkPathDebounce, wakeGraceDebounce
        case connectivityTopologyChange, defaultAccountInlineSwitch, defaultAccountSwitchHitstop
        case toolchainLaunch, toolchainPoll, toolchainActivation, toolchainFinalize, toolchainRoute, toolchainRecheck
        case toolchainPurge, toolchainPurgeTimeout, toolchainCustomPath
        case larkWebhookTest
    }
    enum KeyedSlot: Hashable {
        case check(ComputeCheckItemID)
        case orphanRowTimer(String)
        case orphanStop(String)
        case secretRemove(ComputeSecretKind)
        case accountUsageRefresh(String)
        case accountLeaseKeeper(String)
        case larkWebhookDelivery(ColabLarkWebhookDedupKey)
    }

    private var single: [Slot: Task<Void, Never>] = [:]
    private var keyed: [KeyedSlot: Task<Void, Never>] = [:]

    func task(for slot: Slot) -> Task<Void, Never>? { single[slot] }
    func has(_ slot: Slot) -> Bool { single[slot] != nil }
    func set(_ slot: Slot, task: Task<Void, Never>) { single[slot]?.cancel(); single[slot] = task }
    func clearIfMatching(_ slot: Slot, task: Task<Void, Never>) { if single[slot] == task { single[slot] = nil } }
    func cancel(_ slot: Slot) { single.removeValue(forKey: slot)?.cancel() }
    func hasKeyed(_ key: KeyedSlot) -> Bool { keyed[key] != nil }
    func setKeyed(_ key: KeyedSlot, task: Task<Void, Never>) { keyed[key]?.cancel(); keyed[key] = task }
    func cancelKeyed(_ key: KeyedSlot) { keyed.removeValue(forKey: key)?.cancel() }
    func removeKeyedWithoutCancel(_ key: KeyedSlot) { keyed.removeValue(forKey: key) }
    func activeAccountLeaseKeeperKeys() -> [String] {
        keyed.keys.compactMap { if case .accountLeaseKeeper(let id) = $0 { return id }; return nil }
    }
    func cancelAllAccountLeaseKeepers() {
        for key in Array(keyed.keys) { if case .accountLeaseKeeper = key { keyed.removeValue(forKey: key)?.cancel() } }
    }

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

// MARK: - ComputeViewModel (Multi-Slot Container & Coordinator Bridge)

@MainActor
@Observable
public final class ComputeViewModel {
    // MARK: Dependencies & Global Authoritative FSMs
    public let proxyHub: ProxyHubViewModel
    private let backend: any ComputeBackendService
    private let codingAgentManager: any CodingAgentBindingManaging
    private let activityController: any SystemActivityAsserting
    private let paths: AppSupportPaths
    private let logCenter: AppLogCenter
    private let l10nProvider: @MainActor () -> L10n
    private let enableIO: Bool
    @ObservationIgnored private let persistenceQueue = FIFOPersistenceQueue(label: "com.himalaya.compute.history")

    public private(set) var preflightCheckMachine = ComputePreflightCheckMachine()
    public private(set) var orphanBannerMachine = OrphanInstancesBannerMachine() {
        didSet { if orphanBannerMachine != oldValue { refreshCachedProjectionSnapshots() } }
    }

    // UX P0-4 + Upgrade #1: Fine-grained UX observation split (4 orthogonal deduplicated @Observable properties).
    // `_stageUXMachine` is evaluated on a local copy in `sendUXEvent`, emitting ZERO `withMutation` notifications on no-ops!
    @ObservationIgnored private var _stageUXMachine = ComputeStageUXMachine()
    public private(set) var isCompactLayout: Bool = false
    public private(set) var activePopoverToken: ComputePopoverToken?
    public private(set) var isBalanceHoverVisible: Bool = false
    public private(set) var activeHitstopPhase: ComputeHitstopPhase = .none

    /// Backward-compatible read-only view of the underlying `ComputeStageUXMachine` (observes only the 4 deduplicated properties).
    public var stageUXMachine: ComputeStageUXMachine {
        _ = isCompactLayout
        _ = activePopoverToken
        _ = isBalanceHoverVisible
        _ = activeHitstopPhase
        return _stageUXMachine
    }

    // MARK: Multi-Slot Authoritative Container State
    public private(set) var slots: [ComputeSlotModel] {
        didSet { refreshCachedProjectionSnapshots() }
    }
    public private(set) var selectedSlotID: ComputeSlotID {
        didSet { if selectedSlotID != oldValue { refreshCachedProjectionSnapshots() } }
    }
    @ObservationIgnored public private(set) var coordinator: ComputeMultiSlotCoordinator {
        didSet { if coordinator != oldValue { refreshCachedProjectionSnapshots() } }
    }
    public private(set) var codingAgentOwnerSlotID: ComputeSlotID? {
        didSet { if codingAgentOwnerSlotID != oldValue { refreshCachedProjectionSnapshots() } }
    }
    public private(set) var codingAgentOwnershipConfirmedSlotID: ComputeSlotID?
    public private(set) var codingAgentOwnershipErrorSlotID: ComputeSlotID?
    public private(set) var codingAgentOwnershipErrorMessage: String?
    public private(set) var switchingDefaultAccountID: String?
    public private(set) var defaultAccountSwitchConfirmedID: String?
    public private(set) var usageSnapshotByAccount: [String: ComputeUsageSnapshot] = [:] {
        didSet { if usageSnapshotByAccount != oldValue { refreshCachedProjectionSnapshots() } }
    }
    public private(set) var serverSessionsByAccount: [String: [ColabServerSession]] = [:]

    /// Injectable test/presentation hook fired when a slot enters `.awaitingUserConsent` for Google Drive.
    @ObservationIgnored internal var onDriveConsentAttentionNeeded: (@MainActor @Sendable (_ slotAlias: String, _ gpuLabel: String, _ authURL: URL?) -> Void)?

    /// Event-driven cached immutable `Sendable` slot-tab snapshots (0Hz on 1Hz telemetry / 120Hz UX drag).
    public private(set) var cachedSlotTabs: [ComputeSlotTabSnapshot] = []
    /// Event-driven cached immutable `Sendable` telemetry-free menu-bar summary (0Hz on 1Hz telemetry).
    public private(set) var cachedMenuBarSummary: ComputeMenuBarSummary = ComputeMenuBarSummary(
        totalSlotCount: 0,
        activeRunningSlotCount: 0,
        billingSlotCount: 0,
        stoppingSlotCount: 0,
        sniperActiveSlotCount: 0,
        parkedSlotCount: 0,
        errorSlotCount: 0,
        externalOrphanCount: 0,
        totalActiveRateCUPerHour: 0.0,
        sidebarBadgeTone: nil,
        slotTabs: []
    )

    /// The currently focused slot shown on the main stage card. Guaranteed non-nil.
    public var selectedSlot: ComputeSlotModel {
        slots.first(where: { $0.id == selectedSlotID }) ?? slots[0]
    }

    /// Look up any slot by its `ComputeSlotID`.
    public func slot(for id: ComputeSlotID) -> ComputeSlotModel? {
        slots.first { $0.id == id }
    }

    private func isSlotLive(_ slot: ComputeSlotModel) -> Bool {
        slots.contains { $0 === slot }
    }

    // MARK: Backward-Compatible Selected-Slot Forwarding Properties (Phase 3 Source Compatibility)

    public var pipelineMachine: ColabPipelineMachine { selectedSlot.pipelineMachine }
    public var tunnelMachine: ColabTunnelMachine { selectedSlot.tunnelMachine }
    public var driveConsentMachine: ColabDriveConsentMachine { selectedSlot.driveConsentMachine }
    public var modelSwapMachine: ColabModelSwapMachine { selectedSlot.modelSwapMachine }
    public var sniperMachine: ComputeSniperMachine { selectedSlot.sniperMachine }
    public var sniperWaitTotalSeconds: Int { selectedSlot.sniperWaitTotalSeconds }
    public var telemetry: ComputeLiveTelemetryModel { selectedSlot.telemetry }

    public var draftConfig: ComputeDraftConfig {
        get { selectedSlot.draftConfig }
        set {
            let slot = selectedSlot
            let oldValue = slot.draftConfig
            guard newValue != oldValue else { return }
            slot.draftConfig = newValue
            didMutateDraftConfig(on: slot, oldValue: oldValue)
        }
    }

    public var portInputDraft: String {
        get { selectedSlot.portInputDraft }
        set { selectedSlot.portInputDraft = newValue }
    }

    public var footerNotice: ComputeFooterNotice {
        get { selectedSlot.footerNotice }
        set { selectedSlot.footerNotice = newValue }
    }

    public var renewalPhase: ComputeRenewalPhase {
        get { selectedSlot.renewalPhase }
        set { selectedSlot.renewalPhase = newValue }
    }

    public var activeExecutionConfig: ComputeDraftConfig? { selectedSlot.activeExecutionConfig }
    public var activeRunMaxRunMinutesOverride: Int? { selectedSlot.activeRunMaxRunMinutesOverride }
    public var wasAcquiredBySniper: Bool { selectedSlot.wasAcquiredBySniper }
    public var effectiveExecutionConfig: ComputeDraftConfig { selectedSlot.effectiveExecutionConfig }
    public var isAwaitingMetadataBeforeLaunch: Bool { selectedSlot.isAwaitingMetadataBeforeLaunch }
    public var activeRunLease: ActiveRunLease? { selectedSlot.activeRunLease }
    public var activeRunAccountID: String? { selectedSlot.activeRunAccountID }
    public var isBalanceFloorWarningActive: Bool { selectedSlot.isBalanceFloorWarningActive }
    public var lastStopCleanedAgentCount: Int { selectedSlot.lastStopCleanedAgentCount }
    public var activeSessionName: String? { selectedSlot.activeSessionName }
    public var pendingAllocationSessionName: String? { selectedSlot.pendingAllocationSessionName }
    public var pendingAllocationNotebookHash: String? { selectedSlot.pendingAllocationNotebookHash }
    public var activeMeasuredVRAMGB: Double? { selectedSlot.activeMeasuredVRAMGB }
    public var activeAllocationAccelerator: ColabAccelerator? { selectedSlot.activeAllocationAccelerator }
    public var activeRuntimeRegion: ColabRuntimeRegion? { selectedSlot.activeRuntimeRegion }
    public var activeMeasuredTokPerSec: Double? { selectedSlot.activeMeasuredTokPerSec }
    public var activeActualContextWindow: Int? { selectedSlot.activeActualContextWindow }
    public var activeMMProjFile: String? { selectedSlot.activeMMProjFile }
    public var activeRemoteAuth: RemoteAuthSnapshot? { selectedSlot.activeRemoteAuth }
    public var activeRemoteDisplayName: String? { selectedSlot.activeRemoteDisplayName }
    public var localOwnedLeaseEpoch: Int? { selectedSlot.localOwnedLeaseEpoch }
    public var measuredBurnRateSnapshot: MeasuredBurnRateSnapshot? { selectedSlot.measuredBurnRateSnapshot }
    public var isShuttleActionInFlight: Bool { selectedSlot.isShuttleActionInFlight }
    public var activeTunnelHandle: ComputeTunnelHandle? { selectedSlot.activeTunnelHandle }
    public var activePublicExposure: ComputePublicExposureHandle? { selectedSlot.activePublicExposure }
    public var activeDriveChallenge: ComputeDriveMountChallenge? { selectedSlot.activeDriveChallenge }
    public var runStartedAt: Date? { selectedSlot.runStartedAt }
    public var billingStartedAt: Date? { selectedSlot.billingStartedAt }
    public var watchdogDeadlineAt: Date? { selectedSlot.watchdogDeadlineAt }
    public var lastSavedToDriveAt: Date? { selectedSlot.lastSavedToDriveAt }
    public var lastErrorDetails: String? { selectedSlot.lastErrorDetails }
    public var lastSSHErrorDetails: String? { selectedSlot.lastSSHErrorDetails }
    public var lastCloudflareErrorDetails: String? { selectedSlot.lastCloudflareErrorDetails }
    public var lastCloudflareFailureWasRateLimit: Bool { selectedSlot.lastCloudflareFailureWasRateLimit }
    public var cloudflareRateLimitRemainingSeconds: Int { cloudflareRateLimitRemainingSeconds(for: selectedSlot) }
    public var modelSwapLastErrorDetails: String? { selectedSlot.modelSwapLastErrorDetails }
    public var diagnosticTimeline: [ComputeDiagnosticTimelineEntry] { selectedSlot.diagnosticTimeline }
    public var lastAllocationError: ComputeBackendError? { selectedSlot.lastAllocationError }
    public var concurrencyLimit412Context: ComputeSlot412DiagnosticContext? { selectedSlot.concurrencyLimit412Context }
    public var activeTakeoverOriginSession: ColabServerSession? { selectedSlot.activeTakeoverOriginSession }
    public var kernelHeartbeatPhase: ComputeKernelHeartbeatPhase { selectedSlot.kernelHeartbeatPhase }
    public var artifactSyncPhase: ComputeArtifactSyncPhase { selectedSlot.artifactSyncPhase }
    public var activeArtifactSyncLocalDirectoryPath: String? { selectedSlot.activeArtifactSyncLocalDirectoryPath }
    public var sessionSyncedArtifactsCount: Int { selectedSlot.sessionSyncedArtifactsCount }
    public var sessionSyncedArtifactsBytes: Int64 { selectedSlot.sessionSyncedArtifactsBytes }

    public var workloadProgress: ComputeWorkloadProgress? { selectedSlot.telemetry.workloadProgress }
    public var modelSwapProgress: ComputeWorkloadProgress? { selectedSlot.telemetry.modelSwapProgress }
    public var liveElapsedSeconds: Int { selectedSlot.telemetry.liveElapsedSeconds }
    public var liveBilledCostCU: Double { selectedSlot.telemetry.liveBilledCostCU }
    public var driveRemainingSeconds: Int { selectedSlot.telemetry.driveRemainingSeconds }
    public var sniperRemainingSeconds: Int { selectedSlot.telemetry.sniperRemainingSeconds }

    public var usageSnapshot: ComputeUsageSnapshot? {
        guard let acctID = effectiveAccountID(for: selectedSlot) ?? activeAccount?.id else { return nil }
        return usageSnapshotByAccount[acctID]
    }

    // MARK: Global Navigation, Sheet, Account & Catalog State
    public var activeRoute: ComputeRoute = .stage
    public var selectedConfigPane: ComputeConfigPane = .account
    public var activeSheet: ComputeSheetPresentation? {
        didSet {
            guard activeSheet != oldValue else { return }
            if activeSheet == nil {
                if let targetID = pendingUnknownVRAMSlotID, let targetSlot = slot(for: targetID) {
                    targetSlot.pendingUnknownVRAMAction = .startRun
                }
                selectedSlot.pendingUnknownVRAMAction = .startRun
                pendingUnknownVRAMSlotID = nil
                pendingStopConfirmationSlotID = nil
            }
            tasks.cancel(.configSheetAction); configSheetActionGeneration &+= 1
            if configSheetActionPhase != .idle { configSheetActionPhase = .idle }
            if oldValue == .toolchainManager { handleToolchainSheetDismissed() }
            if case .modelBrowser = oldValue { clearModelBrowserState() }
        }
    }
    public var oauthPhase: ComputeOAuthDialogPhase = .idle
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
    public var larkWebhookConfig: ColabLarkWebhookConfig = ColabLarkWebhookConfig() {
        didSet {
            if !isRestoringPersistedState && larkWebhookConfig != oldValue {
                if larkWebhookConfig.provider != oldValue.provider {
                    larkWebhookDeliveryPhase = .idle
                }
                schedulePersistState()
            }
        }
    }
    public private(set) var larkWebhookDeliveryPhase: ColabLarkWebhookDeliveryPhase = .idle
    public var hasLarkWebhookURL: Bool { secretMetadata[.larkWebhookURL]?.isPresent == true }
    public var hasLarkWebhookSecret: Bool { secretMetadata[.larkWebhookSecret]?.isPresent == true }
    public var configuredWebhookURLProvider: ColabWebhookProvider? { secretMetadata[.larkWebhookURL]?.detectedWebhookProvider }
    public var isWebhookURLProviderMismatch: Bool {
        guard hasLarkWebhookURL, let detected = configuredWebhookURLProvider else { return false }
        return detected != larkWebhookConfig.provider
    }
    public private(set) var sniperTelemetry: SniperTelemetryRingBuffer = SniperTelemetryRingBuffer() {
        didSet { cachedSniperBestHoursSummaryByAccelerator.removeAll() }
    }

    public private(set) var savedCustomModels: [ComputeCustomModelEntry] = [] { didSet { rebuildSavedCustomModelsIndex() } }
    public private(set) var favoriteModelKeys: [String] = [] { didSet { favoriteModelKeySet = Set(favoriteModelKeys) } }
    public private(set) var codingAgentStatuses: [CodingAgentKind: CodingAgentBindingState] = [:]
    public private(set) var codingAgentActionPhase: CodingAgentActionPhase = .idle
    public private(set) var accounts: [ComputeAccountSummary] = [] {
        didSet { if accounts != oldValue { refreshCachedProjectionSnapshots() } }
    }
    public private(set) var externalSessionsByEndpoint: [String: ColabServerSession] = [:]
    @ObservationIgnored public private(set) var detachedManagedEndpoints: Set<String> = []
    public private(set) var recentRuns: [ComputeRunHistoryEntry] = []
    public private(set) var secretMetadata: [ComputeSecretKind: ComputeSecretMetadata] = [:]
    public private(set) var toolchainReport: ComputeToolchainReport?
    public private(set) var customModelsByID: [String: ComputeModelSpec] = [:]
    public private(set) var activeMetadataFetchKeys: Set<String> = []
    public private(set) var isTerminating: Bool = false
    public private(set) var isDiagnosticBundleCopied: Bool = false

    // MARK: Colab Toolchain Lifecycle
    public private(set) var toolchainMachine = ColabToolchainSetupMachine(canvas: .install(isReinstallAfterUninstall: false, uvAlreadyPresent: false))
    public private(set) var toolchainRoute: ColabToolchainPreflightRoute = .unconfigured
    public private(set) var toolchainMutationBlockReason: ComputeToolchainMutationBlockReason?
    public private(set) var isToolchainLaunching = false
    public private(set) var isToolchainRechecking = false
    public private(set) var toolchainCustomPathError: String?
    public private(set) var customColabPath: String? {
        didSet { if !isRestoringPersistedState && customColabPath != oldValue { schedulePersistState() } }
    }

    // MARK: Unobserved Internal Tasks, Generations & O(1) Caches
    @ObservationIgnored private let tasks = ComputeGlobalTaskBag()
    @ObservationIgnored private let larkWebhookNotifier: ComputeLarkWebhookNotifier
    @ObservationIgnored private let larkProxyConfigMirror: OSAllocatedUnfairLock<ProxyConfig>
    @ObservationIgnored private var larkWebhookTestGeneration: UInt64 = 0
    @ObservationIgnored private let wakeObserverBox = ComputeWakeObserverBox()
    @ObservationIgnored private let networkPathObserverBox = ComputeNetworkPathObserverBox()
    @ObservationIgnored private var customModelLookupTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var pendingTerminationLocalCloseEndpoints: Set<String> = []
    @ObservationIgnored private var pendingTerminationHadAsyncWork: Bool = false
    @ObservationIgnored internal var ssh429ReapCooldownSeconds: TimeInterval = 30.0
    @ObservationIgnored private var codingAgentAutoSyncGeneration: UInt64 = 0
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
    @ObservationIgnored private var cachedSniperBestHoursSummaryByAccelerator: [ColabAccelerator: [SniperHourWinRateSummary]] = [:]
    @ObservationIgnored private var cachedArtifactBaseDisplayPath: String?
    private struct VRAMEstimateCacheKey: Equatable {
        let config: ComputeDraftConfig
        let model: ComputeModelSpec?
        let measuredVRAMGB: Double?
        let actualContextWindow: Int?
    }
    private struct LaunchGateCacheKey: Equatable {
        let config: ComputeDraftConfig
        let model: ComputeModelSpec?
        let guards: ComputeGuardsConfig
        let activeAccount: ComputeAccountSummary?
        let isNetworkOnline: Bool
        let requiresPySocksForProxy: Bool
        let hasPySocks: Bool
        let isCLIToolchainAvailable: Bool
        let isKeyringUnlocked: Bool
        let sshKeyStatus: ComputeSSHKeyStatus
        let hasHFToken: Bool
        let isToolchainMutationInProgress: Bool
    }
    @ObservationIgnored private var cachedVRAMEstimate: (key: VRAMEstimateCacheKey, value: ComputeVRAMEstimate)?
    @ObservationIgnored private var cachedLaunchGateVerdict: (key: LaunchGateCacheKey, value: ComputeLaunchGateVerdict)?
    private static let accountBadgeAlphabet: [String] = (0..<26).map { String(UnicodeScalar(65 + $0)!) }
    @ObservationIgnored private var completedInitialSessionScanAccounts: Set<String> = []
    @ObservationIgnored private var failedSessionScanAccounts: Set<String> = []
    @ObservationIgnored private var codingAgentGeneration: UInt64 = 0
    @ObservationIgnored private var oauthGeneration: UInt64 = 0
    @ObservationIgnored private var configSheetActionGeneration: UInt64 = 0
    @ObservationIgnored private var secretMutationGeneration: [ComputeSecretKind: UInt64] = [:]
    @ObservationIgnored private var hfSearchGeneration: UInt64 = 0
    @ObservationIgnored private var modelBrowserGeneration: UInt64 = 0
    @ObservationIgnored private var modelBrowserSessionCache: [ComputeModelBrowserRequestKey: [ComputeHFModelSearchItem]] = [:]
    @ObservationIgnored private var modelBrowserCacheOrder: [ComputeModelBrowserRequestKey] = []
    @ObservationIgnored private var usageRefreshGenerationByAccount: [String: UInt64] = [:]
    @ObservationIgnored private var accountLeaseKeeperGenerationByAccount: [String: UInt64] = [:]
    @ObservationIgnored private var inFlightUsageRefreshAccounts: Set<String> = []
    @ObservationIgnored private var connectivityTopologyGeneration: UInt64 = 0
    @ObservationIgnored private var lastKnownProxyFingerprint: String = ""
    @ObservationIgnored private var pendingProxyPoolReset: Bool = false
    @ObservationIgnored private var pendingForceTunnelRebuildOnOnline: Bool = false
    @ObservationIgnored private var inFlightReleasingRejectedEndpoints: Set<String> = []
    @ObservationIgnored private var envRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var proxyRefreshGeneration: UInt64 = 0
    @ObservationIgnored private var defaultAccountInlineSwitchGeneration: UInt64 = 0
    @ObservationIgnored private var isBatchingProjectionRefresh: Bool = false
    @ObservationIgnored private var needsDeferredProjectionRefresh: Bool = false
    @ObservationIgnored private var hasBootstrappedOnce = false
    @ObservationIgnored private var hasLoadedPersistedState = false
    @ObservationIgnored private var hasPendingPersist = false
    @ObservationIgnored private var isRestoringPersistedState = false
    @ObservationIgnored private var managedSessionCacheByEndpoint: [String: ColabServerSession] = [:]
    @ObservationIgnored private var pendingStopConfirmationSlotID: ComputeSlotID?
    @ObservationIgnored private var pendingUnknownVRAMSlotID: ComputeSlotID?
    @ObservationIgnored private var pendingExternalTakeoverForceNewSlotEndpoints: Set<String> = []
    @ObservationIgnored private var pendingRestoredCodingAgentOwnerSlotID: ComputeSlotID?
    @ObservationIgnored private var nextAllocationSessionSequence: UInt64 = 0
    public static let multiSlotSniperMinSpacingSeconds: TimeInterval = 15
    @ObservationIgnored internal var sniperTickDuration: Duration = .seconds(1)
    @ObservationIgnored private var lastGlobalSniperProbeSlotID: ComputeSlotID?
    @ObservationIgnored private var lastGlobalSniperProbeStartedAt: Date?
    @ObservationIgnored private var lastGlobalSniperProbeSettledAt: Date?
    @ObservationIgnored internal var clockProvider: @Sendable () -> Date = { Date() }
    @ObservationIgnored internal var jitterUnitProvider: @Sendable () -> Double = { Double.random(in: 0.0...1.0) }
    @ObservationIgnored internal var calendar: Calendar = .current
    @ObservationIgnored internal var kernelHeartbeatInterval: Duration = .seconds(480)
    @ObservationIgnored internal var accountLeaseKeeperIntervalOverride: Duration?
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

    public init(
        proxyHub: ProxyHubViewModel, backend: any ComputeBackendService,
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager(),
        paths: AppSupportPaths = AppSupportPaths(), logCenter: AppLogCenter = .shared,
        enableIO: Bool = true, l10nProvider: @escaping @MainActor () -> L10n = { L10n(.system) },
        initialRecentRuns: [ComputeRunHistoryEntry] = [], activityController: (any SystemActivityAsserting)? = nil,
        larkWebhookNotifier: ComputeLarkWebhookNotifier? = nil
    ) {
        self.proxyHub = proxyHub; self.backend = backend; self.codingAgentManager = codingAgentManager
        self.activityController = activityController ?? SystemActivityAssertionManager()
        self.paths = paths; self.logCenter = logCenter; self.enableIO = enableIO
        self.l10nProvider = l10nProvider; self.recentRuns = initialRecentRuns
        let proxyMirror = OSAllocatedUnfairLock(initialState: proxyHub.config)
        self.larkProxyConfigMirror = proxyMirror
        self.larkWebhookNotifier = larkWebhookNotifier ?? ComputeLarkWebhookNotifier(
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { proxyMirror.withLock { $0 } }
        )

        var initialCoordinator = ComputeMultiSlotCoordinator()
        let defaultDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        let primaryRecord: ComputeSlotRecord
        if case .success(let rec) = initialCoordinator.createSlot(
            id: .primary,
            recipe: defaultDraft.recipe,
            accelerator: defaultDraft.accelerator,
            preferredPort: defaultDraft.localPort,
            select: true
        ) {
            primaryRecord = rec
        } else {
            primaryRecord = ComputeSlotRecord(
                id: .primary,
                recipe: defaultDraft.recipe,
                accelerator: defaultDraft.accelerator,
                localPort: defaultDraft.localPort,
                displayAlias: ComputeMultiSlotCoordinator.baseAlias(for: defaultDraft.recipe)
            )
        }
        let primarySlot = ComputeSlotModel(
            id: primaryRecord.id,
            displayAlias: primaryRecord.displayAlias,
            draftConfig: defaultDraft,
            boundAccountID: nil
        )
        self.coordinator = initialCoordinator
        self.slots = [primarySlot]
        self.selectedSlotID = primarySlot.id
        self.lastKnownProxyFingerprint = Self.proxyConfigFingerprint(for: proxyHub.config)
        self.attachProjectionObserver(to: primarySlot)
        self.refreshCachedProjectionSnapshots()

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

    // MARK: - Multi-Slot Container Management & Coordinator Invariant Delegation

    /// Runtime local ports currently bound by running/reattached slots that may differ from their idle coordinator slot port.
    private func runtimeExtraOccupiedPorts(excluding slotID: ComputeSlotID? = nil) -> Set<Int> {
        var extra = Set<Int>()
        for s in slots where s.id != slotID {
            let coordPort = coordinator.slot(for: s.id)?.localPort
            if let activePort = s.activeExecutionConfig?.localPort, activePort != coordPort {
                extra.insert(activePort)
            }
            if let tunnelPort = s.activeTunnelHandle?.localPort, tunnelPort != coordPort {
                extra.insert(tunnelPort)
            }
        }
        return extra
    }

    private func attachProjectionObserver(to slot: ComputeSlotModel) {
        slot.onProjectionStateChanged = { [weak self] in
            self?.refreshCachedProjectionSnapshots()
        }
    }

    /// Computes the pure, deterministic load and funding profile for one Google account.
    public func accountLoadProfile(for accountID: String) -> ComputeAccountLoadProfile? {
        // UX-R1 P1-1: Track coarse sibling-slot projection changes (`cachedSlotTabs`) so views observing
        // `standbyBusyAccountHint` / `selectedSlotStageReadiness` invalidate when sibling slots start/stop/snipe.
        _ = cachedSlotTabs
        guard let acct = accounts.first(where: { $0.id == accountID }) else { return nil }
        let liveBalance = usageSnapshotByAccount[acct.id]?.balanceCU ?? acct.lastKnownBalanceCU
        let activeBilling = coordinator.activeBillingSlotCount(forAccount: acct.id)
        let pendingOrSniping = coordinator.pendingOrSnipingSlotCount(forAccount: acct.id)
        let externalCount = externalSessionsByEndpoint.values.reduce(0) { acc, session in
            acc + (session.accountID == acct.id ? 1 : 0)
        }
        return ComputeAccountLoadProfile(
            accountID: acct.id,
            isExpired: acct.isExpired,
            balanceCU: liveBalance,
            balanceFloorCU: guardsConfig.balanceFloorCU,
            activeBillingSlots: activeBilling,
            pendingOrSnipingSlots: pendingOrSniping,
            externalActiveSessions: externalCount
        )
    }

    /// Pure load and funding profiles across all logged-in Google accounts (used for smart default selection, 412 CTA, and standby hints).
    public func accountLoadProfiles() -> [ComputeAccountLoadProfile] {
        accounts.compactMap { accountLoadProfile(for: $0.id) }
    }

    /// Detects when an idle slot's selected account already carries active/pending/external load and exposes the best idle alternate account.
    public func standbyBusyAccountHint(for slotID: ComputeSlotID) -> ComputeStandbyBusyAccountHint? {
        guard let slot = slot(for: slotID),
              !slot.pipelineMachine.isBusy,
              !slot.sniperMachine.state.isActive,
              slot.activeRunLease == nil,
              let acctID = effectiveAccountID(for: slot),
              let account = accounts.first(where: { $0.id == acctID }),
              !account.isExpired,
              let profile = accountLoadProfile(for: acctID),
              profile.totalSessionLoad > 0
        else { return nil }

        let rankedAlternates = rankAlternateAccountsForLaunch(
            accountLoadProfiles(),
            excludingAccountID: acctID,
            includeExpired: false
        )
        let bestIdleAlternateProfile = rankedAlternates.first {
            $0.isTrulyIdle && $0.fundingTier != .insufficientBalance
        }
        let suggestedSummary = bestIdleAlternateProfile.flatMap { alt in
            accounts.first(where: { $0.id == alt.accountID })
        }
        return ComputeStandbyBusyAccountHint(
            accountID: account.id,
            accountEmail: account.email,
            activeSessionCount: profile.totalSessionLoad,
            suggestedAlternateAccount: suggestedSummary,
            suggestedAlternateBalanceCU: bestIdleAlternateProfile?.balanceCU
        )
    }

    private func defaultAccountIDForNewSlot() -> String? {
        let ranked = rankAlternateAccountsForLaunch(
            accountLoadProfiles(),
            excludingAccountID: nil,
            includeExpired: false
        )
        return ranked.first?.accountID ?? activeAccount?.id
    }

    private func syncCoordinatorOwnershipToPublished() {
        if codingAgentOwnerSlotID != coordinator.codingAgentOwnerSlotID {
            codingAgentOwnerSlotID = coordinator.codingAgentOwnerSlotID
            if !isRestoringPersistedState, !isTerminating {
                schedulePersistState()
            }
        }
    }

    private func clearPendingRestoredCodingAgentOwnerIfMatching(_ slotID: ComputeSlotID) {
        guard pendingRestoredCodingAgentOwnerSlotID == slotID else { return }
        pendingRestoredCodingAgentOwnerSlotID = nil
        promoteReadyLLMSlotToCodingAgentOwnerIfUnowned()
    }

    private func promoteReadyLLMSlotToCodingAgentOwnerIfUnowned() {
        guard !isTerminating, coordinator.codingAgentOwnerSlotID == nil, pendingRestoredCodingAgentOwnerSlotID == nil else { return }
        for candidate in slots where candidate.pipelineMachine.isRunning && candidate.effectiveExecutionConfig.recipe == .llm {
            let runID = candidate.pipelineMachine.activeRunID
            if runID > 0 {
                claimOwnershipIfEligibleAndSyncCodingAgents(for: candidate, runID: runID, resetStopCount: false)
                if coordinator.codingAgentOwnerSlotID != nil { break }
            }
        }
    }

    private func syncCoordinatorDisplayAliases() {
        for slot in slots {
            if let record = coordinator.slot(for: slot.id), slot.displayAlias != record.displayAlias {
                slot.displayAlias = record.displayAlias
            }
        }
    }

    /// Reconciles `coordinator` to mirror `slot`'s authoritative FSM state, endpoint, account, and activity mode.
    @discardableResult
    private func syncSlotIntoCoordinator(_ slot: ComputeSlotModel) -> ComputeCodingAgentOwnershipChange? {
        guard isSlotLive(slot) else { return nil }
        let rawEndpoint = slot.leasedOrActiveEndpoint
        let isDetachedLease = (slot.pipelineMachine.activeEndpoint == nil)
            && rawEndpoint.map { detachedManagedEndpoints.contains($0) } == true
        let endpoint = isDetachedLease ? nil : rawEndpoint
        let targetPhase: ComputeSlotLifecyclePhase = isDetachedLease
            ? (slot.sniperMachine.state.isActive ? .sniperActive : .idle)
            : slot.coordinatorPhase
        let acctID = effectiveAccountID(for: slot)
        let gpu = slot.activeAllocationAccelerator ?? slot.effectiveExecutionConfig.accelerator
        var ownershipChange: ComputeCodingAgentOwnershipChange?

        switch targetPhase {
        case .idle:
            if let rec = coordinator.slot(for: slot.id), !rec.isIdle {
                if case .success(let outcome) = coordinator.completeStop(slotID: slot.id) {
                    if outcome.shouldClearGlobalCodingAgentConfig {
                        ownershipChange = ComputeCodingAgentOwnershipChange(previousOwnerSlotID: slot.id, newOwnerSlotID: nil)
                    }
                }
            }
            _ = coordinator.updateIdleSlotConfiguration(
                slotID: slot.id,
                accelerator: slot.draftConfig.accelerator,
                accountID: .some(slot.boundAccountID),
                excludingPorts: runtimeExtraOccupiedPorts(excluding: slot.id)
            )
        case .sniperActive:
            if let rec = coordinator.slot(for: slot.id) {
                if rec.phase != .sniperActive {
                    if !rec.isIdle {
                        _ = coordinator.completeStop(slotID: slot.id)
                    }
                    let keepAwake = (slot.sniperRequestedActivityMode == .preventAppNapAndIdleSleep)
                    _ = coordinator.armSniper(slotID: slot.id, keepMacAwake: keepAwake, accountID: acctID)
                }
            }
        case .starting:
            if let ep = endpoint {
                if let rec = coordinator.slot(for: slot.id), rec.phase == .stopping {
                    _ = coordinator.completeStop(slotID: slot.id)
                }
                if case .success(let change) = coordinator.attachEndpoint(
                    ep,
                    to: slot.id,
                    phase: .starting,
                    accountID: acctID,
                    accelerator: gpu
                ) {
                    ownershipChange = change
                }
            } else {
                if let rec = coordinator.slot(for: slot.id), rec.endpoint != nil {
                    _ = coordinator.detachEndpoint(from: slot.id)
                }
                if let rec = coordinator.slot(for: slot.id), rec.phase != .starting {
                    if rec.phase != .idle && rec.phase != .sniperActive {
                        _ = coordinator.completeStop(slotID: slot.id)
                    }
                    _ = coordinator.beginStarting(slotID: slot.id, accountID: acctID, accelerator: gpu)
                }
            }
        case .running:
            if let ep = endpoint {
                if let rec = coordinator.slot(for: slot.id), rec.phase == .stopping {
                    _ = coordinator.completeStop(slotID: slot.id)
                }
                if case .success(let change) = coordinator.attachEndpoint(
                    ep,
                    to: slot.id,
                    phase: .running,
                    accountID: acctID,
                    accelerator: gpu
                ) {
                    ownershipChange = change
                }
            }
        case .parkedForShuttle:
            if let ep = endpoint {
                let keepalive: Bool
                if slot.pipelineMachine.isHandedOff {
                    keepalive = false
                } else if case .parkedForShuttle(_, let ka, _) = slot.pipelineMachine.state {
                    keepalive = ka
                } else {
                    keepalive = (slot.activeRunLease?.shuttleState == .parkedKeepalive)
                }
                if let rec = coordinator.slot(for: slot.id), rec.endpoint == nil {
                    _ = coordinator.attachEndpoint(ep, to: slot.id, phase: .parkedForShuttle, accountID: acctID, accelerator: gpu)
                }
                if case .success(let change) = coordinator.parkSlotForShuttle(slotID: slot.id, keepaliveActive: keepalive) {
                    ownershipChange = change
                }
            }
        case .stopping:
            if let rec = coordinator.slot(for: slot.id), rec.phase != .stopping {
                if case .success(let outcome) = coordinator.beginStop(slotID: slot.id) {
                    if outcome.shouldClearGlobalCodingAgentConfig {
                        ownershipChange = ComputeCodingAgentOwnershipChange(previousOwnerSlotID: slot.id, newOwnerSlotID: nil)
                    }
                }
            }
        }

        _ = coordinator.updateSlotActivityMode(slot.desiredActivityMode, for: slot.id)
        syncCoordinatorOwnershipToPublished()
        syncCoordinatorDisplayAliases()
        refreshCachedProjectionSnapshots()
        return ownershipChange
    }

    private func didMutateDraftConfig(on slot: ComputeSlotModel, oldValue: ComputeDraftConfig) {
        if slot.draftConfig.isExtraLlamaArgsValid {
            slot.lastValidExtraLlamaArgs = slot.draftConfig.extraLlamaArgs
        }
        if slot.pipelineMachine.isWorkloadFailed, var exec = slot.activeExecutionConfig {
            exec.contextLength = slot.draftConfig.contextLength
            if slot.draftConfig.isExtraLlamaArgsValid {
                exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
            }
            slot.activeExecutionConfig = exec
        }
        if !isRestoringPersistedState {
            if slot.coordinatorPhase == .idle {
                if slot.draftConfig.localPort != oldValue.localPort {
                    if case .success = coordinator.updateSlotLocalPort(
                        slot.draftConfig.localPort,
                        for: slot.id,
                        excluding: runtimeExtraOccupiedPorts(excluding: slot.id)
                    ) {
                        slot.portAutoAdjustedFrom = nil
                    }
                }
                if slot.draftConfig.recipe != oldValue.recipe || slot.draftConfig.accelerator != oldValue.accelerator {
                    _ = coordinator.updateIdleSlotConfiguration(
                        slotID: slot.id,
                        recipe: slot.draftConfig.recipe != oldValue.recipe ? slot.draftConfig.recipe : nil,
                        accelerator: slot.draftConfig.accelerator,
                        explicitLocalPort: slot.draftConfig.localPort,
                        excludingPorts: runtimeExtraOccupiedPorts(excluding: slot.id)
                    )
                    syncCoordinatorDisplayAliases()
                }
            }
            schedulePersistState()
        }
    }

    /// Creates a new isolated idle compute slot with collision-free local port & deduplicated alias.
    /// NEVER restarts, cancels, or modifies any live sibling slot, SSH forward, or Quick Tunnel.
    @discardableResult
    public func createSlot(
        recipe: ComputeRecipe = .llm,
        accelerator: ColabAccelerator? = nil,
        accountID: String? = nil,
        preferredPort: Int? = nil,
        select: Bool = true
    ) -> Result<ComputeSlotModel, ComputeMultiSlotError> {
        withDeferredProjectionRefresh {
            let resolvedAccount = accountID ?? defaultAccountIDForNewSlot()
            let basePreferredPort = preferredPort ?? recipe.defaultLocalPort
            let created = coordinator.createSlot(
                recipe: recipe,
                accelerator: accelerator,
                accountID: resolvedAccount,
                preferredPort: basePreferredPort,
                excludingPorts: runtimeExtraOccupiedPorts(),
                select: select
            )
            switch created {
            case .failure(let err):
                return .failure(err)
            case .success(let record):
                var draft = ComputeDraftConfig.defaultConfig(for: record.recipe, guards: guardsConfig)
                draft.accelerator = record.accelerator
                if !draft.accelerator.supports80GBStrictFilter { draft.require80GB = false }
                if !draft.accelerator.supportsHighMem { draft.requestHighMem = false }
                draft.localPort = record.localPort
                let adjustedFrom: Int? = (record.localPort != basePreferredPort) ? basePreferredPort : nil
                let newSlot = ComputeSlotModel(
                    id: record.id,
                    displayAlias: record.displayAlias,
                    draftConfig: draft,
                    boundAccountID: record.accountID,
                    portAutoAdjustedFrom: adjustedFrom
                )
                attachProjectionObserver(to: newSlot)
                slots.append(newSlot)
                if select {
                    selectedSlotID = newSlot.id
                    sendUXEvent(.closePopover)
                }
                prefetchMissingCustomModelMetadata(for: record.recipe)
                schedulePersistState()
                return .success(newSlot)
            }
        }
    }

    /// Creates a new isolated idle slot from the switcher bar / Config Center using smart unused-recipe defaults.
    /// Auto-allocates a collision-free port (skipping 8080) and NEVER disturbs running sibling slots.
    @discardableResult
    public func createNewSlotFromSwitcher(accountID: String? = nil) -> Result<ComputeSlotModel, ComputeMultiSlotError> {
        let existingRecipes = Set(slots.map { $0.effectiveExecutionConfig.recipe })
        let preferredRecipe: ComputeRecipe = if !existingRecipes.contains(.llm) {
            .llm
        } else if !existingRecipes.contains(.comfyui) {
            .comfyui
        } else if !existingRecipes.contains(.notebook) {
            .notebook
        } else {
            .llm
        }
        let result = createSlot(recipe: preferredRecipe, accountID: accountID, select: true)
        if case .success(let created) = result, let adjustedFrom = created.portAutoAdjustedFrom {
            let activeL10n = l10nProvider()
            HimalayaToastCenter.shared.show(
                activeL10n.computeSlotPortAutoAdjustedToast(port: created.draftConfig.localPort, from: adjustedFrom),
                tone: .info,
                deduplicationKey: "compute.slot.port.adjusted"
            )
        }
        return result
    }

    /// Telemetry-free active slot count for `MainWorkspaceRootView` sidebar badge (NEVER observes 1Hz `slot.telemetry`).
    public var sidebarActiveSlotCount: Int {
        slots.reduce(0) { acc, slot in
            acc + ((slot.pipelineMachine.isBilling || slot.sniperMachine.state.isActive) ? 1 : 0)
        }
    }

    /// Telemetry-free aggregate burn rate across all active billing slots (NEVER observes 1Hz `slot.telemetry`).
    public var totalActiveRateCUPerHour: Double {
        slots.reduce(0.0) { acc, slot in
            acc + (slot.pipelineMachine.isBilling ? currentRateCUPerHour(for: slot) : 0.0)
        }
    }

    /// Automatically picks the next collision-free local port (skipping 8080) for the selected idle slot.
    public func autoPickFreePortForSelectedSlot() {
        let target = selectedSlot
        guard !target.pipelineMachine.isBusy else { return }
        let preferred = target.draftConfig.recipe.defaultLocalPort
        let excluded = runtimeExtraOccupiedPorts(excluding: target.id)
        if let freePort = coordinator.allocateLocalPort(preferred: preferred, excluding: excluded, ignoringSlotID: target.id) {
            updatePortInputDraft(String(freePort))
            commitPortDraft()
            target.portAutoAdjustedFrom = (freePort != preferred) ? preferred : nil
            HimalayaHaptics.snap()
        }
    }

    /// Resolves the display alias of a sibling slot occupying the currently drafted port, if any.
    public func conflictingPortSlotAlias(for slotID: ComputeSlotID) -> String? {
        guard case .conflictWithSlot(let otherID) = slotPortValidationError(for: slotID) else { return nil }
        return slot(for: otherID)?.displayAlias
    }

    /// Consistent short badge ("A", "B", ...) when 2+ Google accounts are signed in.
    public func accountBadge(for accountID: String?) -> String? {
        guard accounts.count >= 2, let accountID else { return nil }
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return nil }
        return index < Self.accountBadgeAlphabet.count ? Self.accountBadgeAlphabet[index] : "\(index + 1)"
    }

    /// Authoritative target slot for the Stop Confirmation sheet (supports stopping non-selected slots via context menu).
    public var stopConfirmationTargetSlot: ComputeSlotModel {
        pendingStopConfirmationSlotID.flatMap { slot(for: $0) } ?? selectedSlot
    }

    /// Number of OTHER active billing slots besides the slot currently targeted by Stop Confirmation.
    public var otherActiveBillingSlotCountExcludingStopTarget: Int {
        let targetID = stopConfirmationTargetSlot.id
        return slots.filter { $0.id != targetID && $0.pipelineMachine.isBilling }.count
    }

    /// Active/running/starting/parked/stopping/leased slots currently using `accountID` (block account removal fail-closed).
    public func activeBlockingSlotTabs(forAccount accountID: String) -> [ComputeSlotTabSnapshot] {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let tabsByID = Dictionary(uniqueKeysWithValues: slotTabs.map { ($0.id, $0) })
        return slots.compactMap { slot in
            let matchesAccount = (slot.activeRunLease?.isValid == true && slot.activeRunLease?.accountID == trimmed)
                || (effectiveAccountID(for: slot) == trimmed)
            guard matchesAccount else { return nil }
            let isBlocking = slot.pipelineMachine.isBusy
                || slot.pipelineMachine.isBilling
                || slot.pipelineMachine.isParkedForShuttle
                || (slot.activeRunLease?.isValid == true)
            guard isBlocking else { return nil }
            return tabsByID[slot.id]
        }
    }

    /// Idle/failed slots with an armed/active sniper bound to `accountID` (warned before account removal).
    public func armedSniperSlotTabs(forAccount accountID: String) -> [ComputeSlotTabSnapshot] {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let tabsByID = Dictionary(uniqueKeysWithValues: slotTabs.map { ($0.id, $0) })
        return slots.compactMap { slot in
            guard !slot.pipelineMachine.isBusy, slot.sniperMachine.state.isActive else { return nil }
            let usesAccount = (slot.boundAccountID == trimmed) || (slot.boundAccountID == nil && effectiveAccountID(for: slot) == trimmed)
            guard usesAccount else { return nil }
            return tabsByID[slot.id]
        }
    }

    /// Unbound (`boundAccountID == nil`) non-busy slots with an active sniper that would be cancelled by switching the global default account.
    public func unboundArmedSniperSlotsAffectingDefaultSwitch() -> [ComputeSlotTabSnapshot] {
        let tabsByID = Dictionary(uniqueKeysWithValues: slotTabs.map { ($0.id, $0) })
        return slots.compactMap { slot in
            guard !slot.pipelineMachine.isBusy, slot.boundAccountID == nil, slot.sniperMachine.state.isActive else { return nil }
            return tabsByID[slot.id]
        }
    }

    public func activeSlotCount(forAccount accountID: String) -> Int {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return slots.filter { $0.pipelineMachine.isBilling && effectiveAccountID(for: $0) == trimmed }.count
    }

    public func totalActiveRateCUPerHour(forAccount accountID: String) -> Double {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0.0 }
        return slots
            .filter { $0.pipelineMachine.isBilling && effectiveAccountID(for: $0) == trimmed }
            .reduce(0.0) { $0 + currentRateCUPerHour(for: $1) }
    }

    /// Pure view-focus switch between slots. NEVER pauses, restarts, or interrupts any slot.
    @discardableResult
    public func selectSlot(_ slotID: ComputeSlotID) -> Result<Void, ComputeMultiSlotError> {
        switch coordinator.selectSlot(slotID) {
        case .failure(let err):
            return .failure(err)
        case .success:
            if selectedSlotID != slotID {
                selectedSlotID = slotID
                sendUXEvent(.closePopover)
                schedulePersistState()
            }
            return .success(())
        }
    }

    /// Selects the next slot in tab order (wrapping around). Safe no-op when only 1 slot exists.
    public func selectNextSlot() {
        guard slots.count > 1, let idx = slots.firstIndex(where: { $0.id == selectedSlotID }) else { return }
        let nextIdx = (idx + 1) % slots.count
        _ = selectSlot(slots[nextIdx].id)
    }

    /// Selects the previous slot in tab order (wrapping around). Safe no-op when only 1 slot exists.
    public func selectPreviousSlot() {
        guard slots.count > 1, let idx = slots.firstIndex(where: { $0.id == selectedSlotID }) else { return }
        let prevIdx = (idx - 1 + slots.count) % slots.count
        _ = selectSlot(slots[prevIdx].id)
    }

    /// Selects the slot at 0-based `index` if in range. Safe no-op for out-of-range indices.
    public func selectSlot(atIndex index: Int) {
        guard slots.indices.contains(index) else { return }
        _ = selectSlot(slots[index].id)
    }

    /// Fail-closed safe close for `⌘W`: closes `selectedSlotID` ONLY if idle and closeable.
    /// NEVER closes or stops a running, starting, parked, stopping, sniper-active, or last remaining slot.
    @discardableResult
    public func closeSelectedSlotIfIdle() -> Bool {
        guard canCloseSlot(selectedSlotID) else { return false }
        if case .success = closeSlot(selectedSlotID) {
            return true
        }
        return false
    }

    /// Fail-closed idle-only slot closure via `ComputeMultiSlotCoordinator`.
    /// Refuses to close running, starting, parked, stopping, sniper-active, or last remaining slots.
    @discardableResult
    public func closeSlot(_ slotID: ComputeSlotID) -> Result<Void, ComputeMultiSlotError> {
        withDeferredProjectionRefresh {
            guard let target = slot(for: slotID) else {
                return .failure(.slotNotFound(slotID))
            }
            _ = syncSlotIntoCoordinator(target)
            guard target.pipelineMachine.state == .idle || target.pipelineMachine.state.isTerminalForClose else {
                return .failure(.cannotCloseNonIdleSlot(slotID, phase: target.coordinatorPhase))
            }
            if target.sniperMachine.state.isActive || target.activeRunLease?.isValid == true {
                return .failure(.cannotCloseNonIdleSlot(slotID, phase: target.coordinatorPhase))
            }
            switch coordinator.closeIdleSlot(slotID, preserveAtLeastOne: true) {
            case .failure(let err):
                return .failure(err)
            case .success:
                target.onProjectionStateChanged = nil
                target.cancelAllLocalTasksForTermination()
                slots.removeAll { $0.id == slotID }
                selectedSlotID = coordinator.selectedSlotID ?? slots[0].id
                clearCodingAgentOwnershipFeedback(for: slotID)
                clearPendingRestoredCodingAgentOwnerIfMatching(slotID)
                reconcileSystemActivityAssertion()
                reconcileAccountLeaseKeepers()
                schedulePersistState()
                return .success(())
            }
        }
    }

    /// Per-slot Google account binding for an idle/failed slot.
    /// NEVER blocked by sibling slots running on another Google account!
    @discardableResult
    public func setSlotAccount(_ slotID: ComputeSlotID, accountID: String?) -> Result<Void, ComputeMultiSlotError> {
        guard let target = slot(for: slotID) else {
            return .failure(.slotNotFound(slotID))
        }
        guard !target.pipelineMachine.isBusy, !target.sniperMachine.state.isActive, target.activeRunLease == nil else {
            return .failure(.slotNotIdle(slotID, phase: target.coordinatorPhase))
        }
        _ = syncSlotIntoCoordinator(target)
        let normalizedTarget: String? = accountID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        switch coordinator.updateIdleSlotConfiguration(
            slotID: slotID,
            accountID: .some(normalizedTarget),
            excludingPorts: runtimeExtraOccupiedPorts(excluding: slotID)
        ) {
        case .failure(let err):
            return .failure(err)
        case .success(let updated):
            target.boundAccountID = updated.accountID
            target.activeRunAccountID = nil
            target.concurrencyLimit412Context = nil
            target.footerNotice = .none
            if case .failed = target.pipelineMachine.state {
                _ = target.pipelineMachine.transition(.resetToIdle)
                target.lastErrorDetails = nil
                target.lastAllocationError = nil
            }
            schedulePersistState()
            if let acctID = updated.accountID, usageSnapshotByAccount[acctID] == nil {
                tasks.setKeyed(.accountUsageRefresh(acctID), task: Task { [weak self] in
                    await self?.refreshUsageAndSessions(for: acctID)
                })
            }
            return .success(())
        }
    }

    @discardableResult
    public func setSelectedSlotAccount(_ accountID: String?) -> Result<Void, ComputeMultiSlotError> {
        setSlotAccount(selectedSlotID, accountID: accountID)
    }

    public func canCloseSlot(_ slotID: ComputeSlotID) -> Bool {
        guard let target = slot(for: slotID) else { return false }
        guard target.pipelineMachine.state == .idle || target.pipelineMachine.state.isTerminalForClose,
              !target.sniperMachine.state.isActive,
              target.activeRunLease == nil
        else { return false }
        return coordinator.canCloseSlot(slotID, preserveAtLeastOne: true)
    }

    public func effectiveAccountID(for slotID: ComputeSlotID) -> String? {
        guard let slot = slot(for: slotID) else { return activeAccount?.id }
        return effectiveAccountID(for: slot)
    }

    private func effectiveAccountID(for slot: ComputeSlotModel) -> String? {
        slot.effectiveAccountID(fallbackActiveAccountID: activeAccount?.id)
    }

    public func accountSummary(for slotID: ComputeSlotID) -> ComputeAccountSummary? {
        guard let slot = slot(for: slotID) else { return nil }
        if let explicitAccountID = slot.accountID {
            return accounts.first(where: { $0.id == explicitAccountID })
        }
        return activeAccount
    }

    public func usageSnapshot(for accountID: String) -> ComputeUsageSnapshot? {
        usageSnapshotByAccount[accountID]
    }

    public func hasActiveLeaseOrBillingSlot(forAccount accountID: String) -> Bool {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if coordinator.hasActiveBillingSlot(forAccount: trimmed) || coordinator.hasPendingAllocation(forAccount: trimmed) {
            return true
        }
        return slots.contains { slot in
            if let lease = slot.activeRunLease, lease.isValid, lease.accountID == trimmed { return true }
            if effectiveAccountID(for: slot) == trimmed {
                if slot.pipelineMachine.isBilling || slot.pipelineMachine.isBusy || slot.pipelineMachine.isParkedForShuttle {
                    return true
                }
            }
            return false
        }
    }

    public var activeRunLeases: [ActiveRunLease] {
        slots.compactMap(\.activeRunLease).filter(\.isValid)
    }

    public var hasAnyActiveRunLease: Bool {
        !activeRunLeases.isEmpty
    }

    public var hasAnyBusySlot: Bool {
        slots.contains { $0.pipelineMachine.isBusy || $0.sniperMachine.state.isActive }
    }

    public var codingAgentOwnerSlot: ComputeSlotModel? {
        guard let ownerID = codingAgentOwnerSlotID else { return nil }
        return slot(for: ownerID)
    }

    public var codingAgentOwnerDescriptor: CodingAgentEndpointDescriptor? {
        guard let ownerID = codingAgentOwnerSlotID else { return nil }
        return activeCodingAgentDescriptor(for: ownerID)
    }

    /// Evaluates per-account aggregated billing state across all active slots sharing `accountID`.
    public func accountBillingAggregate(for accountID: String) -> ComputeAccountBillingAggregate {
        let usage = usageSnapshotByAccount[accountID]
        let fallbackBalance = accounts.first(where: { $0.id == accountID })?.lastKnownBalanceCU
        var incrementalCosts: [ComputeSlotID: Double] = [:]
        var singleMeasured: MeasuredBurnRateSnapshot?
        let billingSlots = coordinator.activeBillingSlots(forAccount: accountID)
        for rec in billingSlots {
            if let s = slot(for: rec.id) {
                incrementalCosts[rec.id] = s.currentIncrementalCostCU
                if billingSlots.count == 1 {
                    singleMeasured = s.measuredBurnRateSnapshot
                }
            }
        }
        return coordinator.evaluateAccountBillingAggregate(
            forAccount: accountID,
            usageSnapshot: usage,
            fallbackBalanceCU: fallbackBalance,
            balanceFloorCU: guardsConfig.balanceFloorCU,
            slotIncrementalCostsCU: incrementalCosts,
            measuredBurnRate: singleMeasured
        )
    }

    /// Isolated 1Hz leaf accessor strictly for per-slot live billing cost text views (NEVER read by container/menu-bar snapshots).
    public func liveBilledCostCU(for slotID: ComputeSlotID) -> Double {
        slot(for: slotID)?.telemetry.liveBilledCostCU ?? 0.0
    }

    /// DisplayLink-safe cached immutable `Sendable` slot tab snapshots for Phase 4 SwiftUI `ForEach`.
    public var slotTabs: [ComputeSlotTabSnapshot] {
        cachedSlotTabs
    }

    /// DisplayLink-safe cached immutable `Sendable` telemetry-free multi-slot summary for StatusBarPopoverView and sidebar badges (0Hz on 1Hz telemetry).
    public var menuBarSummary: ComputeMenuBarSummary {
        cachedMenuBarSummary
    }

    private func withDeferredProjectionRefresh<T>(_ body: () -> T) -> T {
        let wasBatching = isBatchingProjectionRefresh
        isBatchingProjectionRefresh = true
        defer {
            isBatchingProjectionRefresh = wasBatching
            if !wasBatching && needsDeferredProjectionRefresh {
                needsDeferredProjectionRefresh = false
                refreshCachedProjectionSnapshots()
            }
        }
        return body()
    }

    private func refreshCachedProjectionSnapshots() {
        if isBatchingProjectionRefresh {
            needsDeferredProjectionRefresh = true
            return
        }
        let nextTabs = buildSlotTabsSnapshot()
        if cachedSlotTabs != nextTabs {
            cachedSlotTabs = nextTabs
        }
        let nextSummary = buildMenuBarSummarySnapshot(tabs: nextTabs)
        if cachedMenuBarSummary != nextSummary {
            cachedMenuBarSummary = nextSummary
        }
    }

    private func buildSlotTabsSnapshot() -> [ComputeSlotTabSnapshot] {
        let multiAccount = accounts.count >= 2
        var badgeByAccountID: [String: String] = [:]
        var accountByID: [String: ComputeAccountSummary] = [:]
        if !accounts.isEmpty {
            badgeByAccountID.reserveCapacity(accounts.count)
            accountByID.reserveCapacity(accounts.count)
            for (index, acct) in accounts.enumerated() {
                accountByID[acct.id] = acct
                if multiAccount {
                    badgeByAccountID[acct.id] = index < Self.accountBadgeAlphabet.count
                        ? Self.accountBadgeAlphabet[index]
                        : "\(index + 1)"
                }
            }
        }
        return slots.map { slot in
            let acctID = effectiveAccountID(for: slot)
            let acct = acctID.flatMap { accountByID[$0] }
            let liveBalance = acctID.flatMap { usageSnapshotByAccount[$0]?.balanceCU } ?? acct?.lastKnownBalanceCU
            return ComputeSlotTabSnapshot(
                id: slot.id,
                displayAlias: slot.displayAlias,
                recipe: slot.effectiveExecutionConfig.recipe,
                accelerator: slot.activeAllocationAccelerator ?? slot.effectiveExecutionConfig.accelerator,
                localPort: slot.localPort,
                portAutoAdjustedFrom: slot.portAutoAdjustedFrom,
                accountID: acctID,
                accountEmail: acct?.email,
                accountBadge: multiAccount ? (acctID.flatMap { badgeByAccountID[$0] }) : nil,
                accountBalanceCU: liveBalance,
                phase: slot.coordinatorPhase,
                statusTone: slot.statusTone,
                isSelected: slot.id == selectedSlotID,
                isCodingAgentOwner: slot.id == codingAgentOwnerSlotID,
                canClose: canCloseSlot(slot.id),
                canCancelWithoutStopConfirmation: slot.canCancelWithoutStopConfirmation,
                isSniperActive: slot.sniperMachine.state.isActive,
                isBilling: slot.pipelineMachine.isBilling,
                isRunning: slot.pipelineMachine.isRunning,
                isParkedForShuttle: slot.pipelineMachine.isParkedForShuttle,
                isHandedOff: slot.pipelineMachine.isHandedOff,
                endpoint: slot.leasedOrActiveEndpoint,
                isSSHConnected: slot.tunnelMachine.isSSHConnected,
                isCloudflareActive: slot.tunnelMachine.isCloudflareActive,
                has412ConcurrencyHint: slot.concurrencyLimit412Context?.isLikelyConcurrencyLimit == true,
                isAwaitingDriveConsent: {
                    guard case .mountingDrive = slot.pipelineMachine.state else { return false }
                    switch slot.driveConsentMachine.state {
                    case .awaitingUserConsent, .linkExpired: return true
                    default: return false
                    }
                }(),
                isDriveMountTimedOut: {
                    if case .workloadFailed(_, _, .driveMountTimedOut, _) = slot.pipelineMachine.state { return true }
                    return false
                }()
            )
        }
    }

    private func buildMenuBarSummarySnapshot(tabs: [ComputeSlotTabSnapshot]) -> ComputeMenuBarSummary {
        var runningCount = 0
        var billingCount = 0
        var stoppingCount = 0
        var sniperCount = 0
        var parkedCount = 0
        var errorCount = 0
        var totalRate = 0.0
        for slot in slots {
            if slot.pipelineMachine.isRunning { runningCount += 1 }
            if slot.pipelineMachine.isBilling {
                billingCount += 1
                totalRate += currentRateCUPerHour(for: slot)
            }
            if slot.coordinatorPhase == .stopping { stoppingCount += 1 }
            if slot.sniperMachine.state.isActive { sniperCount += 1 }
            if slot.pipelineMachine.isParkedForShuttle { parkedCount += 1 }
            if slot.statusTone == .red { errorCount += 1 }
        }
        return ComputeMenuBarSummary(
            totalSlotCount: slots.count,
            activeRunningSlotCount: runningCount,
            billingSlotCount: billingCount,
            stoppingSlotCount: stoppingCount,
            sniperActiveSlotCount: sniperCount,
            parkedSlotCount: parkedCount,
            errorSlotCount: errorCount,
            externalOrphanCount: orphanBannerMachine.endpoints.count,
            totalActiveRateCUPerHour: totalRate,
            sidebarBadgeTone: sidebarBadgeTone,
            slotTabs: tabs
        )
    }

    // MARK: - Derived Domain Projections (Pure Computed Properties)

    public var localDeviceIdentity: ColabDeviceIdentity { backend.localDeviceIdentity() }
    public var activeAccount: ComputeAccountSummary? { accounts.first(where: \.isActive) ?? accounts.first }
    public var extraLlamaArgsValidationError: ColabLlamaArgsValidationError? { selectedSlot.draftConfig.extraLlamaArgsValidationError }
    public var isExtraLlamaArgsValid: Bool { selectedSlot.draftConfig.isExtraLlamaArgsValid }
    public var hasHFToken: Bool { secretMetadata[.huggingFace]?.isPresent == true }
    public var hasCFToken: Bool { secretMetadata[.cloudflareTunnel]?.isPresent == true }

    public static let cloudflareQuickTunnel429CooldownSeconds: TimeInterval = 30
    @ObservationIgnored internal var cloudflare429CooldownOverrideSeconds: TimeInterval?

    public func cloudflareRateLimitRemainingSeconds(for slot: ComputeSlotModel) -> Int {
        guard !hasCFToken, let until = slot.cloudflareRateLimitCooldownUntil else { return 0 }
        return max(0, Int(ceil(until.timeIntervalSince(clockProvider()))))
    }

    /// Normalizes user-pasted secrets; for Cloudflare Tunnel Token, cleanly extracts the raw token
    /// if the user pasted the full `cloudflared service install <token>` or `--token <token>` command.
    public static func normalizeSecretInput(kind: ComputeSecretKind, rawValue: String) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard kind == .cloudflareTunnel, !trimmed.isEmpty else { return trimmed }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard parts.count >= 2 else { return trimmed }
        for (idx, part) in parts.enumerated() {
            if part == "--token", idx + 1 < parts.count {
                let candidate = parts[idx + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !candidate.isEmpty { return candidate }
            } else if part.hasPrefix("--token=") {
                let candidate = String(part.dropFirst("--token=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if !candidate.isEmpty { return candidate }
            }
        }
        let lowerParts = parts.map { $0.lowercased() }
        if lowerParts.contains("cloudflared"), let installIdx = lowerParts.firstIndex(of: "install"), installIdx + 1 < parts.count {
            let candidate = parts[installIdx + 1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if !candidate.isEmpty, !candidate.hasPrefix("-") { return candidate }
        }
        return trimmed
    }

    public var isFetchingCurrentModelMetadata: Bool {
        let slot = selectedSlot
        let repo = (slot.pipelineMachine.state == .idle) ? slot.draftConfig.customModelRepoID : slot.effectiveExecutionConfig.customModelRepoID
        guard let repo, let key = CanonicalHFRepoID.cacheKey(repo) else { return false }
        return activeMetadataFetchKeys.contains(key)
    }

    public func isFetchingModelMetadata(for repoID: String) -> Bool {
        guard let key = CanonicalHFRepoID.cacheKey(repoID) else { return false }
        return activeMetadataFetchKeys.contains(key)
    }

    /// True ONLY for states that can be cancelled non-destructively without releasing a billed GPU.
    public var canCancelWithoutStopConfirmation: Bool {
        selectedSlot.canCancelWithoutStopConfirmation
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
    public var currentModelSpec: ComputeModelSpec? { modelSpec(for: selectedSlot.draftConfig) }
    public var activeExecutionModelSpec: ComputeModelSpec? { modelSpec(for: selectedSlot.effectiveExecutionConfig) }
    public var currentVRAMEstimate: ComputeVRAMEstimate {
        let activeCtx = selectedSlot.pipelineMachine.isRunning ? selectedSlot.activeActualContextWindow : nil
        return vramEstimate(
            for: selectedSlot.effectiveExecutionConfig,
            model: activeExecutionModelSpec,
            actualMeasuredVRAMGB: selectedSlot.activeMeasuredVRAMGB,
            actualContextWindow: activeCtx
        )
    }

    private func vramEstimate(
        for config: ComputeDraftConfig,
        model: ComputeModelSpec?,
        actualMeasuredVRAMGB: Double?,
        actualContextWindow: Int? = nil
    ) -> ComputeVRAMEstimate {
        let key = VRAMEstimateCacheKey(
            config: config,
            model: model,
            measuredVRAMGB: actualMeasuredVRAMGB,
            actualContextWindow: actualContextWindow
        )
        if let cached = cachedVRAMEstimate, cached.key == key {
            return cached.value
        }
        let computed = ComputeVRAMEstimator.estimate(
            config: config,
            model: model,
            actualMeasuredVRAMGB: actualMeasuredVRAMGB,
            actualContextWindow: actualContextWindow
        )
        cachedVRAMEstimate = (key: key, value: computed)
        return computed
    }

    /// Single-pass stage readiness projection (computes model spec, VRAM estimate, launch gate verdict, and standby busy-account hint once).
    public func stageReadiness(for slotID: ComputeSlotID? = nil) -> ComputeSlotStageReadiness {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        let execConfig = slot.effectiveExecutionConfig
        let execModel = modelSpec(for: execConfig)
        let activeCtx = slot.pipelineMachine.isRunning ? slot.activeActualContextWindow : nil
        let estimate = vramEstimate(for: execConfig, model: execModel, actualMeasuredVRAMGB: slot.activeMeasuredVRAMGB, actualContextWindow: activeCtx)
        let draftModel = (execConfig == slot.draftConfig) ? execModel : modelSpec(for: slot.draftConfig)
        let verdict = launchGateVerdict(for: slot.draftConfig, in: slot, precomputedModel: draftModel)
        let busyHint = standbyBusyAccountHint(for: slot.id)
        return ComputeSlotStageReadiness(
            slotID: slot.id,
            modelSpec: execModel,
            vramEstimate: estimate,
            launchGateVerdict: verdict,
            standbyBusyAccountHint: busyHint
        )
    }

    public var selectedSlotStageReadiness: ComputeSlotStageReadiness {
        stageReadiness(for: selectedSlotID)
    }
    public var canHotSwapModelInCurrentState: Bool { selectedSlot.canHotSwapModelInCurrentState }
    public var isModelHotSwapInFlight: Bool { selectedSlot.isModelHotSwapInFlight }
    public var effectiveHotSwapVRAMCapacityGB: Double { selectedSlot.effectiveHotSwapVRAMCapacityGB }

    public func compatibleSniperLadder(for slotID: ComputeSlotID) -> [SniperCandidate] {
        guard let slot = slot(for: slotID) else { return [] }
        return SniperCandidate.buildCompatibleLadder(
            from: slot.draftConfig,
            model: modelSpec(for: slot.draftConfig),
            allowFallbackTiers: sniperScheduleConfig.allowFallbackTiers,
            allowRelaxHighMem: sniperScheduleConfig.allowRelaxHighMem
        )
    }
    public var compatibleSniperLadder: [SniperCandidate] { compatibleSniperLadder(for: selectedSlotID) }

    public var sniperBestHoursSummary: [SniperHourWinRateSummary] {
        access(keyPath: \.sniperTelemetry)
        let accelerator = selectedSlot.draftConfig.accelerator
        if let cached = cachedSniperBestHoursSummaryByAccelerator[accelerator] { return cached }
        let specific = sniperTelemetry.bestHours(for: accelerator, minSamples: 3, limit: 3)
        let result = specific.isEmpty ? sniperTelemetry.bestHours(for: nil, minSamples: 3, limit: 3) : specific
        cachedSniperBestHoursSummaryByAccelerator[accelerator] = result
        return result
    }

    public var requiresPySocksForProxy: Bool { proxyHub.config.routingMode == .externalProxy && proxyHub.config.portMode == .socks5Only }
    public var isNetworkOnlineForCompute: Bool {
        proxyHub.config.routingMode == .direct || (proxyHub.probeState.report?.isHealthy ?? (proxyHub.activeErrorMessage == nil))
    }

    public func portDraftValidationError(for slotID: ComputeSlotID) -> ComputePortValidationError? {
        guard let slot = slot(for: slotID) else { return .outOfRange }
        guard let parsed = Int(slot.portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .outOfRange }
        return ComputeDraftConfig.validatePort(parsed)
    }

    public var portDraftValidationError: ComputePortValidationError? {
        portDraftValidationError(for: selectedSlotID)
    }

    public func slotPortValidationError(for slotID: ComputeSlotID) -> ComputeSlotPortValidationError? {
        guard let slot = slot(for: slotID) else { return .outsideAllowedRange }
        guard let parsed = Int(slot.portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return .invalidPort(.outOfRange)
        }
        return coordinator.validateLocalPort(parsed, for: slotID, excluding: runtimeExtraOccupiedPorts(excluding: slotID))
    }

    public var launchGateVerdict: ComputeLaunchGateVerdict {
        launchGateVerdict(for: selectedSlot.draftConfig, in: selectedSlot)
    }

    public func launchGateVerdict(for slotID: ComputeSlotID) -> ComputeLaunchGateVerdict {
        guard let slot = slot(for: slotID) else { return .blocked(.noActiveAccount) }
        return launchGateVerdict(for: slot.draftConfig, in: slot)
    }

    private func launchGateVerdict(for config: ComputeDraftConfig, in slot: ComputeSlotModel, precomputedModel: ComputeModelSpec? = nil) -> ComputeLaunchGateVerdict {
        // UX-R1 P1-1: Observe coarse sibling-slot projections (`cachedSlotTabs`) so port collisions via `@ObservationIgnored coordinator` re-evaluate reactively.
        _ = cachedSlotTabs
        var evaluated = config
        if let err = portDraftValidationError(for: slot.id) {
            evaluated.localPort = (err == .reservedByColab8080) ? ComputeDraftConfig.forbiddenColabRuntimePort : 0
        } else if let slotPortErr = coordinator.validateLocalPort(
            evaluated.localPort,
            for: slot.id,
            excluding: runtimeExtraOccupiedPorts(excluding: slot.id)
        ) {
            switch slotPortErr {
            case .invalidPort(.reservedByColab8080):
                evaluated.localPort = ComputeDraftConfig.forbiddenColabRuntimePort
            default:
                evaluated.localPort = 0
            }
        }
        let resolvedModel = precomputedModel ?? modelSpec(for: config)
        let resolvedAccount = accountSummary(for: slot.id)
        let online = isNetworkOnlineForCompute
        let reqPySocks = requiresPySocksForProxy
        let hasPySocks = toolchainReport?.hasPySocks ?? false
        let cliReady = toolchainReport?.isColabCLIReady ?? false
        let keyringUnlocked = toolchainReport?.isKeyringAvailable ?? false
        let sshStatus = toolchainReport?.sshKeyStatus ?? .missing
        let hfToken = hasHFToken
        let toolchainBusy = isToolchainMutationInProgress
        let cacheKey = LaunchGateCacheKey(
            config: evaluated,
            model: resolvedModel,
            guards: guardsConfig,
            activeAccount: resolvedAccount,
            isNetworkOnline: online,
            requiresPySocksForProxy: reqPySocks,
            hasPySocks: hasPySocks,
            isCLIToolchainAvailable: cliReady,
            isKeyringUnlocked: keyringUnlocked,
            sshKeyStatus: sshStatus,
            hasHFToken: hfToken,
            isToolchainMutationInProgress: toolchainBusy
        )
        if let cached = cachedLaunchGateVerdict, cached.key == cacheKey {
            return cached.value
        }
        let computed = ComputeLaunchGateEvaluator.evaluate(ComputeGateInput(
            config: evaluated,
            model: resolvedModel,
            guards: guardsConfig,
            activeAccount: resolvedAccount,
            isNetworkOnline: online,
            requiresPySocksForProxy: reqPySocks,
            hasPySocks: hasPySocks,
            isCLIToolchainAvailable: cliReady,
            isKeyringUnlocked: keyringUnlocked,
            sshKeyStatus: sshStatus,
            hasHFToken: hfToken,
            isToolchainMutationInProgress: toolchainBusy
        ))
        cachedLaunchGateVerdict = (key: cacheKey, value: computed)
        return computed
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
        var hasRed = false
        var hasDegradedAmber = false
        var hasGreen = false
        var hasAmber = false
        var hasNeutral = false
        for slot in slots {
            switch slot.statusTone {
            case .red: hasRed = true
            case .green: hasGreen = true
            case .amber:
                if slot.isDegradedLiveGPU { hasDegradedAmber = true } else { hasAmber = true }
            case .neutral: hasNeutral = true
            case nil: break
            }
        }
        if hasRed { return .red }
        if hasDegradedAmber { return .amber }
        if hasGreen { return .green }
        if hasAmber || !orphanBannerMachine.endpoints.isEmpty || orphanBannerMachine.bannerPhase == .scanFailed {
            return .amber
        }
        if hasNeutral { return .neutral }
        return nil
    }

    public var externalSessionsOrdered: [ColabServerSession] {
        let managed = coordinator.managedEndpoints
        return orphanBannerMachine.endpoints.compactMap { ep in
            if managed.contains(ep) { return nil }
            if let known = externalSessionsByEndpoint[ep] ?? managedSessionCacheByEndpoint[ep] {
                return known
            }
            return ColabServerSession(
                endpoint: ep, sessionName: nil, accelerator: nil,
                hardwareLabel: "GPU", isHighMem: false,
                origin: .unnamedExternal, estimatedCUPerHour: ColabAccelerator.t4.estimatedCUPerHour,
                ageMinutes: nil, accountID: activeAccount?.id ?? ""
            )
        }
    }
    public var externalTotalCUPerHour: Double { externalSessionsOrdered.reduce(0.0) { $0 + $1.estimatedCUPerHour } }
    public var localSSHAccessURLString: String { selectedSlot.localSSHAccessURLString }
    public var activeCloudflareAccessURLString: String? { selectedSlot.activeCloudflareAccessURLString }
    public var isUsingCloudflareAsPrimaryEndpoint: Bool { selectedSlot.isUsingCloudflareAsPrimaryEndpoint }
    public var effectiveAccessURLString: String { selectedSlot.effectiveAccessURLString }
    private func effectiveActiveMaxRunMinutes(for slot: ComputeSlotModel) -> Int {
        slot.activeRunMaxRunMinutesOverride ?? slot.activeRunInitialMaxRunMinutes ?? guardsConfig.maxRunMinutes
    }
    public var isActiveRunMaxRunUnlimited: Bool { effectiveActiveMaxRunMinutes(for: selectedSlot) <= 0 }
    public var effectiveRemainingSeconds: Int? { selectedSlot.effectiveRemainingSeconds }

    public func currentRateCUPerHour(for slotID: ComputeSlotID) -> Double {
        guard let slot = slot(for: slotID) else { return 0.0 }
        return currentRateCUPerHour(for: slot)
    }

    private func currentRateCUPerHour(for slot: ComputeSlotModel) -> Double {
        let gpu = slot.activeAllocationAccelerator ?? slot.effectiveExecutionConfig.accelerator
        if let acctID = effectiveAccountID(for: slot),
           coordinator.activeBillingSlotCount(forAccount: acctID) > 1
               || (usageSnapshotByAccount[acctID]?.activeAssignments ?? 0) > 1 {
            return gpu.estimatedCUPerHour
        }
        return MeasuredBurnRateSnapshot.effectiveRateCUPerHour(for: gpu, measured: slot.measuredBurnRateSnapshot)
    }

    public var currentRateCUPerHour: Double { currentRateCUPerHour(for: selectedSlot) }

    public func isCurrentRateCalibrated(for slotID: ComputeSlotID) -> Bool {
        guard let slot = slot(for: slotID) else { return false }
        let gpu = slot.activeAllocationAccelerator ?? slot.effectiveExecutionConfig.accelerator
        if let acctID = effectiveAccountID(for: slot),
           coordinator.activeBillingSlotCount(forAccount: acctID) > 1
               || (usageSnapshotByAccount[acctID]?.activeAssignments ?? 0) > 1 {
            return false
        }
        guard let measured = slot.measuredBurnRateSnapshot, measured.accelerator == gpu, measured.measuredCUPerHour.isFinite, measured.measuredCUPerHour > 0 else {
            return false
        }
        return true
    }

    public var isCurrentRateCalibrated: Bool { isCurrentRateCalibrated(for: selectedSlotID) }

    public var installedCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.isInstalled == true } }
    public var importedCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .imported } }
    public var staleCodingAgents: [CodingAgentKind] { CodingAgentKind.allCases.filter { codingAgentStatuses[$0]?.phase == .staleNeedsCleanup } }
    public var hasStaleCodingAgentBindings: Bool {
        let ownerRunning = codingAgentOwnerSlot?.pipelineMachine.isRunning == true
        return !ownerRunning && !staleCodingAgents.isEmpty
    }
    public var codexLaunchCommand: String { "codex -p \(CodingAgentEndpointDescriptor.codexProfileName)" }

    /// CE #5 + Carbon audit P0-1: NEVER fall back to `http://127.0.0.1:<port>` unless `.ready` and SSH is connected; return CF descriptor or `nil`.
    public func activeCodingAgentDescriptor(for slotID: ComputeSlotID) -> CodingAgentEndpointDescriptor? {
        guard let slot = slot(for: slotID) else { return nil }
        return activeCodingAgentDescriptor(for: slot)
    }

    private func activeCodingAgentDescriptor(for slot: ComputeSlotModel) -> CodingAgentEndpointDescriptor? {
        let exec = slot.effectiveExecutionConfig
        guard case .ready(_, let ep, _) = slot.pipelineMachine.state, exec.recipe == .llm else { return nil }
        let execSpec = modelSpec(for: exec)
        if slot.tunnelMachine.isSSHConnected {
            return CodingAgentEndpointDescriptor.make(
                endpointID: ep,
                localPort: slot.activeTunnelHandle?.localPort ?? exec.localPort,
                config: exec,
                modelSpec: execSpec,
                measuredVRAMGB: slot.activeMeasuredVRAMGB,
                actualContextWindow: slot.activeActualContextWindow
            )
        }
        if slot.tunnelMachine.isCloudflareActive, let pub = slot.activePublicExposure {
            var root = pub.publicURL.absoluteString.trimmingCharacters(in: .whitespacesAndNewlines)
            while root.hasSuffix("/") { root.removeLast() }
            guard !root.isEmpty else { return nil }
            let ctx = CodingAgentEndpointDescriptor.resolvedContextWindow(
                actualContextWindow: slot.activeActualContextWindow,
                config: exec,
                modelSpec: execSpec,
                measuredVRAMGB: slot.activeMeasuredVRAMGB
            )
            let name = execSpec?.displayName ?? exec.customModelRepoID?.split(separator: "/").last.map(String.init) ?? exec.modelID
            return CodingAgentEndpointDescriptor(
                endpointID: ep, baseURLRoot: root, openAIBaseURL: "\(root)/v1",
                modelAlias: CodingAgentEndpointDescriptor.makeModelAlias(for: exec), modelDisplayName: name,
                contextWindow: ctx, maxTokens: CodingAgentEndpointDescriptor.recommendedMaxTokens(contextWindow: ctx),
                supportsReasoning: CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: exec.modelID, customModelRepoID: exec.customModelRepoID)
            )
        }
        return nil
    }

    public var activeCodingAgentDescriptor: CodingAgentEndpointDescriptor? {
        activeCodingAgentDescriptor(for: selectedSlot)
    }

    // MARK: - Bootstrap, Lossless Multi-Slot Persistence & Startup Recovery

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
                    return self.hasActiveLeaseOrBillingSlot(forAccount: accountID)
                }
            }
            await self.loadPersistedStateIfEnabled(); guard !Task.isCancelled else { return }
            async let initialAgentStatuses: Void = self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
            async let envSnapshot: Void = self.refreshEnvironmentSnapshot()
            _ = await (initialAgentStatuses, envSnapshot)
            guard !Task.isCancelled else { return }
            if !self.hasAnyActiveRunLease && self.slots.allSatisfy({ $0.pipelineMachine.state == .idle }) {
                await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: true)
            }
            guard !Task.isCancelled else { return }
            self.hasBootstrappedOnce = true
            self.reconcileAccountLeaseKeepers()
            let now = self.clockProvider()
            for slot in self.slots where slot.sniperMachine.state.isActive {
                self.reconcileSniperClock(for: slot.id, now: now)
            }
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
        let updatedProxyConfig = proxyHub.config
        larkProxyConfigMirror.withLock { $0 = updatedProxyConfig }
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
        let now = clockProvider()
        for slot in slots where slot.sniperMachine.state.isActive {
            reconcileSniperClock(for: slot.id, now: now)
        }
        guard !isTerminating else { return }
        tasks.after(.wakeGraceDebounce, ms: wakeGraceDelayMs) { [weak self] in
            guard let self, !self.isTerminating else { return }
            self.handleConnectivityTopologyChange(source: "system_wake", isNetworkAvailable: true, forceTunnelRebuildIfReady: false)
        }
    }

    private static func proxyConfigFingerprint(for cfg: ProxyConfig) -> String {
        "\(cfg.routingMode.rawValue)|\(cfg.portMode.rawValue)|\(cfg.host)|\(cfg.mixedPort)|\(cfg.socksPort)|\(cfg.httpPort)|\(cfg.httpsPort)|\(cfg.noProxy)"
    }

    private func handleConnectivityTopologyChange(source: String, isNetworkAvailable: Bool, forceTunnelRebuildIfReady: Bool) {
        guard !isTerminating else { return }
        let currentProxyFingerprint = Self.proxyConfigFingerprint(for: proxyHub.config)
        let proxyFingerprintChanged = (currentProxyFingerprint != lastKnownProxyFingerprint)
        if proxyFingerprintChanged {
            lastKnownProxyFingerprint = currentProxyFingerprint
            pendingProxyPoolReset = true
        }
        if forceTunnelRebuildIfReady {
            pendingForceTunnelRebuildOnOnline = true
        }

        let anySlotNeedsPoolReset = slots.contains { !$0.pipelineMachine.isParkedForShuttle && !$0.pipelineMachine.isHandedOff }
        let hasActiveAllocationOrWindDown = slots.contains { slot in
            switch slot.pipelineMachine.state {
            case .allocating, .windingDown, .canceling:
                return true
            default:
                return false
            }
        }
        let effectiveForceRebuild = forceTunnelRebuildIfReady || pendingForceTunnelRebuildOnOnline
        // P1-2 + Stability-R1 P1-2: Stickily preserve `pendingProxyPoolReset` and `pendingForceTunnelRebuildOnOnline`
        // across offline proxy edits and overlapping NWPathMonitor cancellations until reset & dispatch actually finish.
        // When no proxy change is pending and a slot is mid-allocation/wind-down, skip blindly resetting the worker pool.
        let shouldResetPool = isNetworkAvailable
            && anySlotNeedsPoolReset
            && (pendingProxyPoolReset || !hasActiveAllocationOrWindDown)

        connectivityTopologyGeneration &+= 1
        let gen = connectivityTopologyGeneration
        tasks.set(.connectivityTopologyChange, task: Task { @MainActor [weak self] in
            guard let self, !self.isTerminating else { return }
            if shouldResetPool {
                // P1-2: Serialize pool reset (`await`) strictly BEFORE dispatching slot recovery.
                await self.backend.resetAssignWorkerPool()
                guard !Task.isCancelled, !self.isTerminating, self.connectivityTopologyGeneration == gen else { return }
                self.pendingProxyPoolReset = false
            }
            guard !Task.isCancelled, !self.isTerminating, self.connectivityTopologyGeneration == gen else { return }
            if isNetworkAvailable {
                self.pendingForceTunnelRebuildOnOnline = false
            }
            for slot in self.slots {
                self.handleConnectivityTopologyChange(
                    for: slot,
                    source: source,
                    isNetworkAvailable: isNetworkAvailable,
                    forceTunnelRebuildIfReady: effectiveForceRebuild
                )
            }
        })
    }

    private func handleConnectivityTopologyChange(for slot: ComputeSlotModel, source: String, isNetworkAvailable: Bool, forceTunnelRebuildIfReady: Bool) {
        guard !isTerminating, isSlotLive(slot) else { return }
        recordTimelineMilestone(for: slot, stage: "connectivity_change", detail: "source=\(source) online=\(isNetworkAvailable)")
        // Carbon P0-2: Strictly skip auto SSH reconnect when parked for shuttle or handed off to another Mac.
        if slot.pipelineMachine.isParkedForShuttle || slot.pipelineMachine.isHandedOff {
            return
        }
        if slot.pipelineMachine.state == .idle, let lease = slot.activeRunLease, lease.isValid, isNetworkAvailable, !slot.tasks.has(.leaseRecovery) {
            scheduleLeaseRecovery(for: slot, lease: lease)
            return
        }
        guard slot.pipelineMachine.state.allowsAutoTunnelReconnect || slot.pipelineMachine.isWorkloadFailed || { if case .reattaching = slot.pipelineMachine.state { true } else { false } }() else {
            return
        }
        switch slot.pipelineMachine.state {
        case .ready(let runID, let endpoint, _):
            if forceTunnelRebuildIfReady {
                logCompute(.info, "[\(slot.displayAlias)] Proxy configuration changed while ready; inspecting remote owner before rebuilding tunnel")
                inspectRemoteOwnerBeforeReconnect(for: slot, source: source, runID: runID, endpoint: endpoint) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot) else { return }
                    self.forceReconnectNow(for: slot.id)
                }
            } else if isNetworkAvailable {
                inspectRemoteOwnerBeforeReconnect(for: slot, source: source, runID: runID, endpoint: endpoint) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), !self.isTerminating,
                          case .ready(let curRun, let curEP, _) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                    Task { @MainActor [weak self, weak slot] in
                        guard let self, let slot, self.isSlotLive(slot), !self.isTerminating,
                              case .ready(let checkRun, let checkEP, _) = slot.pipelineMachine.state, checkRun == runID, checkEP == endpoint else { return }
                        let invalidated = await self.backend.consumeTunnelInvalidationSignal(endpoint: endpoint)
                        let alive = invalidated ? false : await self.backend.isLocalTunnelAlive(endpoint: endpoint)
                        guard self.isSlotLive(slot), !self.isTerminating,
                              case .ready(let latestRun, let latestEP, _) = slot.pipelineMachine.state, latestRun == runID, latestEP == endpoint else { return }
                        if !alive {
                            self.logCompute(.warning, "[\(slot.displayAlias)] Tunnel liveness probe failed after \(source); forcing immediate reconnect")
                            self.forceReconnectNow(for: slot.id)
                        }
                    }
                }
            }
        case .channelUnavailable(let runID, let endpoint):
            guard isNetworkAvailable else { return }
            if let coldStart = slot.pendingColdStartReattach,
               coldStart.matches(runID: runID, endpoint: endpoint),
               !(slot.tunnelMachine.state.endpoint == endpoint && slot.tunnelMachine.isAnyChannelUsable)
            {
                logCompute(.info, "[\(slot.displayAlias)] Connectivity changed (\(source)) while in unverified cold-start channelUnavailable; running fail-closed cold-start recovery for \(endpoint)")
                slot.tasks.cancel(.wakeOwnerInspect)
                scheduleColdStartReattachBackgroundReconnect(
                    for: slot,
                    runID: runID,
                    endpoint: endpoint,
                    origin: coldStart.origin,
                    forceClaim: coldStart.forceClaim,
                    resolvedAccelerator: coldStart.resolvedAccelerator,
                    persistedLease: coldStart.persistedLease,
                    attempt: 1,
                    immediate: true
                )
                return
            }
            inspectRemoteOwnerBeforeReconnect(for: slot, source: source, runID: runID, endpoint: endpoint) { [weak self, weak slot] in
                guard let self, let slot, self.isSlotLive(slot), !self.isTerminating,
                      case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                if slot.tunnelMachine.isAnyChannelUsable {
                    self.logCompute(.info, "[\(slot.displayAlias)] Connectivity changed (\(source)) while channelUnavailable with usable channel; reconciling pipeline to ready")
                    _ = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                    if slot.tunnelMachine.isSSHConnected && !forceTunnelRebuildIfReady {
                        return
                    }
                }
                guard !slot.tunnelMachine.isSSHConnected || forceTunnelRebuildIfReady else { return }
                self.logCompute(.info, "[\(slot.displayAlias)] Network/proxy became available (\(source)); resetting backoff and reconnecting \(endpoint)")
                slot.tasks.cancel(.backgroundTunnelReconnect)
                slot.localPortInUseRetryCount = 0
                self.applyTunnelEffects(slot.tunnelMachine.transition(.networkBecameAvailable), for: slot, pipelineRunID: runID)
                if case .channelUnavailable(let latestRun, _) = slot.pipelineMachine.state, latestRun == runID {
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.forceReconnectNow(runID: runID)), for: slot)
                }
            }
        case .recoveringTunnel(let runID, let endpoint, _):
            guard isNetworkAvailable else { return }
            inspectRemoteOwnerBeforeReconnect(for: slot, source: source, runID: runID, endpoint: endpoint) { [weak self, weak slot] in
                guard let self, let slot, self.isSlotLive(slot), !self.isTerminating,
                      case .recoveringTunnel(let curRun, let curEP, _) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                if slot.tunnelMachine.isAnyChannelUsable {
                    self.logCompute(.info, "[\(slot.displayAlias)] Connectivity changed (\(source)) while recovering tunnel with usable channel; reconciling pipeline to ready")
                    _ = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                    if slot.tunnelMachine.isSSHConnected && !forceTunnelRebuildIfReady {
                        return
                    }
                }
                guard !slot.tunnelMachine.isSSHConnected || forceTunnelRebuildIfReady else { return }
                self.logCompute(.info, "[\(slot.displayAlias)] Connectivity changed (\(source)) while recovering tunnel; resetting backoff immediately")
                slot.tasks.cancel(.backgroundTunnelReconnect)
                slot.localPortInUseRetryCount = 0
                self.applyTunnelEffects(slot.tunnelMachine.transition(.networkBecameAvailable), for: slot, pipelineRunID: runID)
            }
        case .exposing(let runID, let endpoint):
            guard isNetworkAvailable, forceTunnelRebuildIfReady || slot.tunnelMachine.state.sshPhase == .failed else { return }
            inspectRemoteOwnerBeforeReconnect(for: slot, source: source, runID: runID, endpoint: endpoint) { [weak self, weak slot] in
                guard let self, let slot, self.isSlotLive(slot), !self.isTerminating,
                      case .exposing(let curRun, let curEP) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint else { return }
                slot.tasks.cancel(.backgroundTunnelReconnect)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.forceReconnectNow(runID: runID)), for: slot)
            }
        case .reattaching(let runID, _, _):
            guard isNetworkAvailable, forceTunnelRebuildIfReady || slot.tunnelMachine.state.sshPhase == .failed else { return }
            slot.tasks.cancel(.backgroundTunnelReconnect)
            applyPipelineEffects(slot.pipelineMachine.transition(.forceReconnectNow(runID: runID)), for: slot)
        case .workloadFailed:
            break
        default:
            break
        }
    }

    /// Carbon P0-2: Lightweight `inspectOnly` owner fence before auto-reconnecting SSH after wake, network switch, or drop.
    /// If another Mac now owns the VM (or lease epoch advanced), silently yields to `.handedOff` without opening SSH.
    private func inspectRemoteOwnerBeforeReconnect(
        for slot: ComputeSlotModel,
        source: String,
        runID: UInt64,
        endpoint: String,
        onStillOwned: @escaping @MainActor () -> Void
    ) {
        guard !isTerminating, isSlotLive(slot), slot.pipelineMachine.state.allowsAutoTunnelReconnect,
              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
        guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName, !sessionName.isEmpty else {
            onStillOwned()
            return
        }
        slot.wakeInspectGeneration &+= 1
        let gen = slot.wakeInspectGeneration
        let expectedEpoch = slot.localOwnedLeaseEpoch
        let opEpoch = slot.slotOperationEpoch
        let localDev = localDeviceIdentity
        slot.tasks.set(.wakeOwnerInspect, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .inspectOnly,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.wakeInspectGeneration == gen,
                      slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint,
                      slot.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                if let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                    self.logCompute(.info, "[\(slot.displayAlias)] Shuttle owner fence triggered on \(source): VM now owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); yielding silently")
                    await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                    return
                }
                self.reconcileRemoteCloudflareTruth(truth, for: slot, runID: runID)
                onStillOwned()
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.wakeInspectGeneration == gen,
                      slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "wake_inspect_\(source)") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                    onStillOwned()
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.wakeInspectGeneration == gen,
                      slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint,
                      slot.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
                self.logCompute(.warning, "[\(slot.displayAlias)] Remote owner inspect before reconnect (\(source)) failed transiently: \(error)")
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
        let result = await Task.detached(priority: .userInitiated) { () -> Result<(state: ComputePersistedState, needsDriveDefaultMigrationPersist: Bool)?, any Error> in
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return .success(nil) }
            return Result {
                let rawData = try Data(contentsOf: fileURL)
                let needsMigPersist: Bool
                if let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                   let ver = obj["driveDefaultMigrationVersion"] as? Int,
                   ver >= ComputePersistedState.currentDriveDefaultMigrationVersion {
                    needsMigPersist = false
                } else {
                    needsMigPersist = true
                }
                let decoded = try AtomicFileStore.readJSON(ComputePersistedState.self, from: fileURL)
                return (decoded, needsMigPersist)
            }
        }.value
        guard !Task.isCancelled else { return }
        hasLoadedPersistedState = true
        switch result {
        case .success(let loadedTuple?):
            let loaded = loadedTuple.state
            let needsDriveMigrationPersist = loadedTuple.needsDriveDefaultMigrationPersist
            isRestoringPersistedState = true
            guardsConfig = loaded.guardsConfig
            artifactSyncConfig = loaded.artifactSyncConfig
            recentRuns = Array(loaded.recentRuns.prefix(12))
            agentPreferences = loaded.agentPreferences
            savedCustomModels = Self.deduplicatedCustomModels(loaded.savedCustomModels)
            favoriteModelKeys = Self.deduplicatedStrings(loaded.favoriteModelKeys)
            customModelsByID = loaded.customModelMetadataCache.filter { Self.hasUsefulCustomMetadata($0.value) }
            immediateAutoRetryEnabled = loaded.autoRetryOnAllocationFailure
            sniperScheduleConfig = loaded.sniperScheduleConfig
            larkWebhookConfig = loaded.larkWebhookConfig
            sniperTelemetry = loaded.sniperTelemetry
            customColabPath = loaded.customColabPath

            var restoredCoordinator = ComputeMultiSlotCoordinator()
            let report = restoredCoordinator.restoreFromPersistedState(loaded)
            if restoredCoordinator.slots.isEmpty {
                _ = restoredCoordinator.createSlot(
                    id: .primary,
                    recipe: loaded.draftConfig.recipe,
                    accelerator: loaded.draftConfig.accelerator,
                    preferredPort: loaded.draftConfig.localPort,
                    select: true
                )
            }

            let descriptorsBySlot = Dictionary(
                loaded.slotDescriptors.map { ($0.slotID, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let leasesBySlot = Dictionary(
                loaded.activeRunLeases.map { ($0.slotID, $0) },
                uniquingKeysWith: { first, _ in first }
            )

            var restoredSlots: [ComputeSlotModel] = []
            for record in restoredCoordinator.slots {
                let descriptor = descriptorsBySlot[record.id]
                let lease = leasesBySlot[record.id]
                var slotDraft: ComputeDraftConfig
                if let descDraft = descriptor?.draftConfig {
                    slotDraft = descDraft
                } else if record.id == .primary {
                    slotDraft = loaded.draftConfig
                } else {
                    slotDraft = ComputeDraftConfig.defaultConfig(for: record.recipe, guards: loaded.guardsConfig)
                    slotDraft.accelerator = record.accelerator
                    slotDraft.localPort = record.localPort
                }

                var portAdjustedFrom: Int? = nil
                if let remappedPort = report.remappedPortsBySlotID[record.id] {
                    portAdjustedFrom = lease?.localPort ?? descriptor?.draftConfig.localPort ?? slotDraft.localPort
                    slotDraft.localPort = remappedPort
                } else if descriptor == nil && record.id != .primary {
                    slotDraft.localPort = record.localPort
                }

                let boundAcct = descriptor?.accountID ?? lease?.accountID ?? record.accountID
                let slotModel = ComputeSlotModel(
                    id: record.id,
                    displayAlias: record.displayAlias,
                    draftConfig: slotDraft,
                    boundAccountID: boundAcct,
                    portAutoAdjustedFrom: portAdjustedFrom
                )

                if let lease, lease.isValid {
                    let effectiveLocalPort = report.remappedPortsBySlotID[record.id] ?? lease.localPort
                    if effectiveLocalPort != lease.localPort {
                        slotModel.activeRemoteServingPort = lease.localPort
                    }
                    slotModel.activeRunLease = ActiveRunLease(
                        slotID: lease.slotID,
                        accountID: lease.accountID,
                        endpoint: lease.endpoint,
                        sessionName: lease.sessionName,
                        accelerator: lease.accelerator,
                        localPort: effectiveLocalPort,
                        recipe: lease.recipe,
                        enableCloudflare: lease.enableCloudflare,
                        acquiredAt: lease.acquiredAt,
                        shuttleState: lease.shuttleState,
                        lastKnownLeaseEpoch: lease.lastKnownLeaseEpoch,
                        handedOffToDeviceName: lease.handedOffToDeviceName,
                        contextLength: lease.contextLength,
                        extraLlamaArgs: lease.extraLlamaArgs
                    )
                    slotModel.activeRunAccountID = lease.accountID
                    slotModel.activeSessionName = lease.sessionName
                    slotModel.activeAllocationAccelerator = lease.accelerator
                }

                restoredSlots.append(slotModel)
            }

            if restoredSlots.isEmpty {
                let fallback = ComputeSlotModel(
                    id: .primary,
                    displayAlias: ComputeMultiSlotCoordinator.baseAlias(for: loaded.draftConfig.recipe),
                    draftConfig: loaded.draftConfig
                )
                restoredSlots = [fallback]
            }

            for slot in restoredSlots {
                attachProjectionObserver(to: slot)
            }
            withDeferredProjectionRefresh {
                coordinator = restoredCoordinator
                slots = restoredSlots
                selectedSlotID = restoredCoordinator.selectedSlotID ?? restoredSlots[0].id
                if let candidateOwnerID = loaded.codingAgentOwnerSlotID,
                   let ownerSlot = restoredSlots.first(where: { $0.id == candidateOwnerID }),
                   let lease = ownerSlot.activeRunLease,
                   lease.isValid,
                   lease.recipe == .llm,
                   (lease.shuttleState == nil || lease.shuttleState == .active) {
                    pendingRestoredCodingAgentOwnerSlotID = candidateOwnerID
                } else {
                    pendingRestoredCodingAgentOwnerSlotID = nil
                }
                syncCoordinatorOwnershipToPublished()
                isRestoringPersistedState = false
            }

            if !report.remappedPortsBySlotID.isEmpty {
                logCompute(.info, "Synced remapped local port(s) on startup restore: \(report.remappedPortsBySlotID)")
                schedulePersistState()
            } else if needsDriveMigrationPersist {
                logCompute(.info, "Migrated legacy LLM mountDrive default in persisted compute history")
                schedulePersistState()
            }

            for slot in slots {
                prefetchMissingCustomModelMetadata(for: slot.draftConfig.recipe)
            }

            if let persistedPath = loaded.customColabPath, await backend.currentCustomColabPath() != persistedPath {
                await backend.updateCustomColabPath(persistedPath)
            }

            // Restore armed scheduled snipers per slot (including lossless legacy primary migration).
            let now = clockProvider()
            for (slotID, armed) in loaded.armedSnipersBySlot.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where armed.isValid {
                guard let slot = slot(for: slotID), slot.activeRunLease == nil else { continue }
                let gen = slot._sniperMachine.nextGeneration
                let rem = max(1, Int(ceil(armed.windowStartAt.timeIntervalSince(now))))
                slot._sniperMachine = ComputeSniperMachine(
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
                slot.sniperConfirmedUnknownVRAM = armed.confirmedUnknownVRAM
                slot.telemetry.sniperRemainingSeconds = slot._sniperMachine.state.remainingSeconds
                slot.sniperPhaseRevision &+= 1
                if now >= armed.windowEndAt || (accounts.first != nil && toolchainReport != nil) {
                    reconcileSniperClock(for: slot.id, now: now)
                } else if now < armed.windowStartAt {
                    applySniperEffects([.updateActivityMode(armed.keepMacAwake ? .preventAppNapAndIdleSleep : .preventAppNap), .startTickTimer(generation: gen)], for: slot)
                }
            }
            reconcileSystemActivityAssertion()
        case .success(nil):
            break
        case .failure(let error):
            isRestoringPersistedState = false
            logCompute(.warning, "Failed to load persisted compute state: \(error)")
        }
    }

    private func schedulePersistState() {
        guard enableIO else { return }; hasPendingPersist = true
        tasks.after(.persistDebounce, ms: 200) { [weak self] in self?.enqueuePersistStateNow() }
    }

    private func persistActiveRunLease(_ lease: ActiveRunLease, for slot: ComputeSlotModel) {
        guard lease.isValid, isSlotLive(slot) else { return }
        let normalizedLease: ActiveRunLease = if lease.slotID == slot.id {
            lease
        } else {
            ActiveRunLease(
                slotID: slot.id,
                accountID: lease.accountID,
                endpoint: lease.endpoint,
                sessionName: lease.sessionName,
                accelerator: lease.accelerator,
                localPort: lease.localPort,
                recipe: lease.recipe,
                enableCloudflare: lease.enableCloudflare,
                acquiredAt: lease.acquiredAt,
                shuttleState: lease.shuttleState,
                lastKnownLeaseEpoch: lease.lastKnownLeaseEpoch,
                handedOffToDeviceName: lease.handedOffToDeviceName,
                contextLength: lease.contextLength,
                extraLlamaArgs: lease.extraLlamaArgs
            )
        }
        slot.activeRunLease = normalizedLease
        slot.activeRunAccountID = normalizedLease.accountID
        if enableIO {
            hasPendingPersist = true
            tasks.cancel(.persistDebounce)
            enqueuePersistStateNow()
        }
    }

    private func clearActiveRunLease(for slot: ComputeSlotModel) {
        clearPendingRestoredCodingAgentOwnerIfMatching(slot.id)
        guard slot.activeRunLease != nil else { return }
        slot.activeRunLease = nil
        if enableIO {
            hasPendingPersist = true
            tasks.cancel(.persistDebounce)
            enqueuePersistStateNow()
        }
    }

    private func enqueuePersistStateNow() {
        guard enableIO, hasPendingPersist else { return }; hasPendingPersist = false
        let primarySlot = slot(for: .primary) ?? selectedSlot
        let primaryDraft = primarySlot.sanitizedPersistedDraftConfig()
        var armedBySlot: [ComputeSlotID: ArmedSniperPersistedState] = [:]
        var descriptors: [ComputeSlotPersistedDescriptor] = []
        var leases: [ActiveRunLease] = []
        for s in slots {
            if let armed = s.currentPersistedArmedSniperState() {
                armedBySlot[s.id] = armed
            }
            if let lease = s.activeRunLease, lease.isValid {
                leases.append(lease)
            }
            descriptors.append(ComputeSlotPersistedDescriptor(
                slotID: s.id,
                draftConfig: s.sanitizedPersistedDraftConfig(),
                accountID: s.boundAccountID ?? s.activeRunAccountID
            ))
        }
        let snapshot = ComputePersistedState(
            draftConfig: primaryDraft,
            guardsConfig: guardsConfig,
            artifactSyncConfig: artifactSyncConfig,
            recentRuns: Array(recentRuns.prefix(12)),
            agentPreferences: agentPreferences,
            savedCustomModels: savedCustomModels,
            favoriteModelKeys: favoriteModelKeys,
            customModelMetadataCache: customModelsByID.filter { Self.hasUsefulCustomMetadata($0.value) },
            autoRetryOnAllocationFailure: immediateAutoRetryEnabled,
            sniperScheduleConfig: sniperScheduleConfig,
            sniperTelemetry: sniperTelemetry,
            armedSnipersBySlot: armedBySlot,
            customColabPath: customColabPath,
            activeRunLeases: leases,
            slotDescriptors: descriptors,
            codingAgentOwnerSlotID: coordinator.codingAgentOwnerSlotID,
            selectedSlotID: selectedSlotID,
            larkWebhookConfig: larkWebhookConfig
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
            // Parallel cold-start DAG (Stability Upgrade #3):
            // Secret metadata, toolchain probe, and account load + tracked lease recovery run concurrently
            // so slow uv/keyring probes NEVER head-of-line block already-authorized lease recovery.
            async let secretsTask: [ComputeSecretMetadata]? = try? await backend.loadSecretMetadata()
            async let toolchainTask: ComputeToolchainReport? = inspectToolchainAndSyncCustomPath(forceRefresh: false)

            var loaded = try await backend.listAccounts()
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            if loaded.isEmpty, let adopted = try? await backend.adoptActiveKeyringAccount() {
                guard !Task.isCancelled, envRefreshGeneration == gen else { return }
                loaded = (try? await backend.listAccounts()) ?? [adopted]
            }
            guard !Task.isCancelled, envRefreshGeneration == gen else { return }
            accounts = loaded

            // P1-8: Register EVERY startup lease recovery into `slot.tasks.set(.leaseRecovery, ...)` so
            // NWPathMonitor / wake notifications can NEVER duplicate recovery on the same slot.
            let leaseRecoveryTargets: [(slot: ComputeSlotModel, lease: ActiveRunLease)] = slots.compactMap { slot in
                guard slot.pipelineMachine.state == .idle, let lease = slot.activeRunLease, lease.isValid else { return nil }
                return (slot, lease)
            }
            let leaseTasks: [Task<Void, Never>] = leaseRecoveryTargets.map { target in
                startTrackedLeaseRecoveryTask(for: target.slot, lease: target.lease)
            }

            async let accountSyncTask: Void = { @MainActor in
                await withTaskCancellationHandler {
                    for task in leaseTasks { await task.value }
                } onCancel: {
                    for task in leaseTasks { task.cancel() }
                }
                guard !Task.isCancelled, !self.isTerminating, self.envRefreshGeneration == gen else { return }
                if !self.accounts.isEmpty {
                    await self.refreshAllAccountsUsageAndSessions()
                } else {
                    self.completedInitialSessionScanAccounts.removeAll()
                    self.failedSessionScanAccounts.removeAll()
                    self.serverSessionsByAccount.removeAll()
                    self.externalSessionsByEndpoint.removeAll()
                    self.applyOrphanEffects(self.orphanBannerMachine.transition(.accountSignedOut))
                }
            }()

            if let metaList = await secretsTask, !Task.isCancelled, envRefreshGeneration == gen {
                secretMetadata = Dictionary(uniqueKeysWithValues: metaList.map { ($0.kind, $0) })
            }
            let report = await toolchainTask
            if !Task.isCancelled, envRefreshGeneration == gen {
                toolchainReport = report; tasks.cancelAllChecks(); lastConfigCheckedAt = nil
                if let report { toolchainMachine.refresh(report: report, now: clockProvider()) }
                applyCheckEffects(preflightCheckMachine.transition(.reset))
                if activeRoute == .configCenter { triggerConfigCheckRefreshIfIdle() }
            }

            await accountSyncTask
            if !Task.isCancelled, !isTerminating, envRefreshGeneration == gen {
                reconcileAccountLeaseKeepers()
            }
        } catch { logCompute(.warning, "Failed to refresh compute environment: \(error)") }
    }

    @discardableResult
    private func startTrackedLeaseRecoveryTask(for slot: ComputeSlotModel, lease: ActiveRunLease) -> Task<Void, Never> {
        slot.leaseRecoveryGeneration &+= 1
        let gen = slot.leaseRecoveryGeneration
        let task = Task { @MainActor [weak self, weak slot] in
            defer {
                if let slot, slot.leaseRecoveryGeneration == gen {
                    slot.tasks.clearWithoutCancel(.leaseRecovery)
                }
            }
            guard let self, let slot, self.isSlotLive(slot) else { return }
            await self.attemptLeaseRecovery(for: slot.id, lease: lease)
        }
        slot.tasks.set(.leaseRecovery, task: task)
        return task
    }

    private func scheduleLeaseRecovery(for slot: ComputeSlotModel, lease: ActiveRunLease) {
        _ = startTrackedLeaseRecoveryTask(for: slot, lease: lease)
    }

    /// Cold-start cross-account recovery using the persisted `ActiveRunLease` for the selected slot.
    public func attemptLeaseRecovery(lease: ActiveRunLease) async {
        let targetSlotID = slot(for: lease.slotID)?.id ?? selectedSlotID
        await attemptLeaseRecovery(for: targetSlotID, lease: lease)
    }

    /// Cold-start cross-account recovery using a slot's persisted `ActiveRunLease`.
    /// Bounded retries with cancellation support; NEVER discards `activeRunLease` unless `verifyEndpointAbsentTwice == .confirmedGone`.
    public func attemptLeaseRecovery(for slotID: ComputeSlotID, lease: ActiveRunLease) async {
        guard let slot = slot(for: slotID), !isTerminating, lease.isValid, slot.pipelineMachine.state == .idle else { return }
        let maxAttempts = 3
        for attempt in 1...maxAttempts {
            guard !Task.isCancelled, !isTerminating, isSlotLive(slot),
                  slot.pipelineMachine.state == .idle,
                  slot.activeRunLease?.endpoint == lease.endpoint else { return }
            do {
                if let recovered = try await backend.recoverManagedSession(for: lease) {
                    guard !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.state == .idle else { return }
                    managedSessionCacheByEndpoint[recovered.endpoint] = recovered
                    slot.activeRunAccountID = lease.accountID
                    slot.boundAccountID = lease.accountID
                    slot.activeSessionName = recovered.sessionName ?? lease.sessionName
                    slot.activeAllocationAccelerator = recovered.accelerator ?? lease.accelerator
                    slot.activeRuntimeRegion = recovered.runtimeRegion
                    slot.billingStartedAt = lease.acquiredAt
                    slot.runStartedAt = lease.acquiredAt
                    var exec = slot.activeExecutionConfig
                        ?? (slot.draftConfig.recipe == lease.recipe ? slot.draftConfig : ComputeDraftConfig.defaultConfig(for: lease.recipe, guards: guardsConfig))
                    exec.recipe = lease.recipe
                    exec.accelerator = recovered.accelerator ?? lease.accelerator
                    exec.localPort = lease.localPort
                    exec.enableCloudflareTunnel = lease.enableCloudflare
                    if let leasedCtx = lease.contextLength {
                        exec.contextLength = leasedCtx
                        exec.extraLlamaArgs = lease.extraLlamaArgs ?? ""
                    } else {
                        if slot.draftConfig.recipe == lease.recipe {
                            exec.contextLength = slot.draftConfig.contextLength
                        }
                        if let leasedArgs = lease.extraLlamaArgs, !leasedArgs.isEmpty {
                            exec.extraLlamaArgs = leasedArgs
                        } else if slot.draftConfig.recipe == lease.recipe, !slot.draftConfig.extraLlamaArgs.isEmpty {
                            exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
                        }
                    }
                    if !exec.accelerator.supports80GBStrictFilter { exec.require80GB = false }
                    slot.activeExecutionConfig = exec
                    slot.pendingReattachForceClaim = false
                    _ = coordinator.attachEndpoint(
                        recovered.endpoint,
                        to: slot.id,
                        phase: .starting,
                        accountID: lease.accountID,
                        accelerator: exec.accelerator
                    )
                    reconcileOrphanBannerWithManagedEndpoints()
                    logCompute(.info, "[\(slot.displayAlias)] Recovered persisted lease endpoint=\(recovered.endpoint) on account=\(lease.accountID) (attempt=\(attempt))")
                    applyPipelineEffects(slot.pipelineMachine.transition(.startReattach(endpoint: recovered.endpoint, origin: .appRestartRecovery)), for: slot)
                    return
                }
                let presence = await backend.verifyEndpointAbsentTwice(accountID: lease.accountID, endpoint: lease.endpoint)
                guard !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.state == .idle else { return }
                switch presence {
                case .confirmedGone:
                    logCompute(.info, "[\(slot.displayAlias)] Persisted lease endpoint=\(lease.endpoint) confirmed absent twice; clearing lease")
                    clearActiveRunLease(for: slot)
                    _ = coordinator.completeStop(slotID: slot.id)
                    syncCoordinatorOwnershipToPublished()
                    reconcileSystemActivityAssertion()
                    return
                case .present:
                    logCompute(.info, "[\(slot.displayAlias)] Persisted lease endpoint=\(lease.endpoint) still present on control plane; attaching directly")
                    slot.activeRunAccountID = lease.accountID
                    slot.boundAccountID = lease.accountID
                    slot.activeSessionName = lease.sessionName
                    slot.activeAllocationAccelerator = lease.accelerator
                    slot.billingStartedAt = lease.acquiredAt
                    slot.runStartedAt = lease.acquiredAt
                    var exec = slot.activeExecutionConfig
                        ?? (slot.draftConfig.recipe == lease.recipe ? slot.draftConfig : ComputeDraftConfig.defaultConfig(for: lease.recipe, guards: guardsConfig))
                    exec.recipe = lease.recipe
                    exec.accelerator = lease.accelerator
                    exec.localPort = lease.localPort
                    exec.enableCloudflareTunnel = lease.enableCloudflare
                    if let leasedCtx = lease.contextLength {
                        exec.contextLength = leasedCtx
                        exec.extraLlamaArgs = lease.extraLlamaArgs ?? ""
                    } else {
                        if slot.draftConfig.recipe == lease.recipe {
                            exec.contextLength = slot.draftConfig.contextLength
                        }
                        if let leasedArgs = lease.extraLlamaArgs, !leasedArgs.isEmpty {
                            exec.extraLlamaArgs = leasedArgs
                        } else if slot.draftConfig.recipe == lease.recipe, !slot.draftConfig.extraLlamaArgs.isEmpty {
                            exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
                        }
                    }
                    if !exec.accelerator.supports80GBStrictFilter { exec.require80GB = false }
                    slot.activeExecutionConfig = exec
                    slot.pendingReattachForceClaim = false
                    _ = coordinator.attachEndpoint(
                        lease.endpoint,
                        to: slot.id,
                        phase: .starting,
                        accountID: lease.accountID,
                        accelerator: lease.accelerator
                    )
                    reconcileOrphanBannerWithManagedEndpoints()
                    applyPipelineEffects(slot.pipelineMachine.transition(.startReattach(endpoint: lease.endpoint, origin: .appRestartRecovery)), for: slot)
                    return
                case .inconclusive(let reason):
                    logCompute(.warning, "[\(slot.displayAlias)] Lease recovery absence check inconclusive (\(reason)); preserving activeRunLease")
                }
            } catch {
                logCompute(.warning, "[\(slot.displayAlias)] Lease recovery attempt \(attempt)/\(maxAttempts) failed (preserving activeRunLease): \(error)")
            }
            if attempt < maxAttempts {
                let delay = leaseRecoveryRetryDelayOverride ?? (enableIO ? .seconds(attempt * 2) : .milliseconds(10))
                try? await Task.sleep(for: delay)
            }
        }
        if !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.state == .idle {
            clearPendingRestoredCodingAgentOwnerIfMatching(slot.id)
        }
    }

    public func refreshUsageAndSessions() {
        guard !accounts.isEmpty else { return }
        tasks.set(.manualUsageRefresh, task: Task { [weak self] in
            await self?.refreshAllAccountsUsageAndSessions()
        })
    }

    /// Concurrently refreshes usage, live assignments, and 1h proxy tokens across all logged-in Google accounts
    /// without mutating global active account state.
    public func refreshAllAccountsUsageAndSessions() async {
        let accountIDs = accounts.map(\.id)
        guard !accountIDs.isEmpty else { return }
        if accountIDs.count == 1 {
            await refreshUsageAndSessions(for: accountIDs[0])
            return
        }
        let refreshTasks = accountIDs.map { accountID in
            Task { @MainActor [weak self] in
                await self?.refreshUsageAndSessions(for: accountID)
            }
        }
        await withTaskCancellationHandler {
            for task in refreshTasks { await task.value }
        } onCancel: {
            for task in refreshTasks { task.cancel() }
        }
    }

    // MARK: - Per-Account Lease Keeper (P0-2 + Stability Upgrade #2: Periodic `account_sync` & Proxy Token TTL Refresh)

    private static let defaultLeaseKeeperIntervalSeconds: TimeInterval = 15 * 60
    private static let minLeaseKeeperIntervalSeconds: TimeInterval = 60
    private static let proxyTokenLifetimeSeconds: TimeInterval = 60 * 60
    private static let proxyTokenRefreshLeadSeconds: TimeInterval = 10 * 60

    private func slotRequiresAccountLeaseKeeper(_ slot: ComputeSlotModel) -> Bool {
        switch slot.pipelineMachine.state {
        case .ready, .workloadFailed, .channelUnavailable, .recoveringTunnel, .reattaching:
            return true
        case .parkedForShuttle(_, let keepaliveActive, _):
            return keepaliveActive
        default:
            return false
        }
    }

    private func accountIDsRequiringLeaseKeeper() -> Set<String> {
        guard !isTerminating else { return [] }
        var needed = Set<String>()
        for slot in slots where slotRequiresAccountLeaseKeeper(slot) {
            if let acctID = effectiveAccountID(for: slot), !acctID.isEmpty {
                needed.insert(acctID)
            }
        }
        return needed
    }

    internal func activeAccountLeaseKeeperAccountIDsForTesting() -> Set<String> {
        Set(tasks.activeAccountLeaseKeeperKeys())
    }

    internal func hasFailedSessionScanForTesting(accountID: String) -> Bool {
        failedSessionScanAccounts.contains(accountID)
    }

    private func nextAccountLeaseKeeperDelay(for accountID: String) -> Duration {
        if let override = accountLeaseKeeperIntervalOverride {
            return override
        }
        let now = clockProvider()
        let baseCadence = Self.defaultLeaseKeeperIntervalSeconds
        if let syncedAt = usageSnapshotByAccount[accountID]?.fetchedAt ?? accounts.first(where: { $0.id == accountID })?.lastSyncedAt {
            let tokenRefreshDeadline = syncedAt.addingTimeInterval(Self.proxyTokenLifetimeSeconds - Self.proxyTokenRefreshLeadSeconds)
            let secondsUntilDeadline = tokenRefreshDeadline.timeIntervalSince(now)
            let bounded = min(baseCadence, max(Self.minLeaseKeeperIntervalSeconds, secondsUntilDeadline))
            return .seconds(Int64(bounded.rounded()))
        }
        return .seconds(Int64(baseCadence))
    }

    private func reconcileAccountLeaseKeepers() {
        guard !isTerminating else {
            tasks.cancelAllAccountLeaseKeepers()
            accountLeaseKeeperGenerationByAccount.removeAll()
            return
        }
        let needed = accountIDsRequiringLeaseKeeper()
        for existingAccountID in tasks.activeAccountLeaseKeeperKeys() where !needed.contains(existingAccountID) {
            accountLeaseKeeperGenerationByAccount[existingAccountID] = (accountLeaseKeeperGenerationByAccount[existingAccountID] ?? 0) &+ 1
            tasks.cancelKeyed(.accountLeaseKeeper(existingAccountID))
        }
        for accountID in needed where !tasks.hasKeyed(.accountLeaseKeeper(accountID)) {
            let gen = (accountLeaseKeeperGenerationByAccount[accountID] ?? 0) &+ 1
            accountLeaseKeeperGenerationByAccount[accountID] = gen
            tasks.setKeyed(.accountLeaseKeeper(accountID), task: Task { @MainActor [weak self] in
                defer {
                    if let self, self.accountLeaseKeeperGenerationByAccount[accountID] == gen {
                        self.tasks.removeKeyedWithoutCancel(.accountLeaseKeeper(accountID))
                    }
                }
                while !Task.isCancelled {
                    guard let self, !self.isTerminating, self.accountLeaseKeeperGenerationByAccount[accountID] == gen else { return }
                    let delay = self.nextAccountLeaseKeeperDelay(for: accountID)
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, !self.isTerminating,
                          self.accountLeaseKeeperGenerationByAccount[accountID] == gen,
                          self.accountIDsRequiringLeaseKeeper().contains(accountID),
                          self.accounts.contains(where: { $0.id == accountID })
                    else { return }
                    await self.refreshUsageAndSessions(for: accountID)
                }
            })
        }
    }

    public func refreshUsageAndSessions(for accountID: String) async {
        let nextGen = (usageRefreshGenerationByAccount[accountID] ?? 0) &+ 1
        usageRefreshGenerationByAccount[accountID] = nextGen
        inFlightUsageRefreshAccounts.insert(accountID)
        usageRefreshPhase = .refreshing
        defer {
            if usageRefreshGenerationByAccount[accountID] == nextGen {
                inFlightUsageRefreshAccounts.remove(accountID)
                if inFlightUsageRefreshAccounts.isEmpty { usageRefreshPhase = .idle }
            }
        }
        var detectedOAuthRequired = false

        do {
            // Upgrade #1 + P0-2: Single-RTT warm `.control` worker `account_sync` refreshes CU usage, live sessions,
            // and 1h proxy tokens atomically without double-RTT overhead.
            let synced = try await backend.syncAccountUsageAndSessions(accountID: accountID)
            guard !Task.isCancelled, usageRefreshGenerationByAccount[accountID] == nextGen,
                  accounts.contains(where: { $0.id == accountID }) else { return }

            let usage = synced.usage
            let sessions = synced.sessions
            usageSnapshotByAccount[accountID] = usage
            for slot in slots where effectiveAccountID(for: slot) == accountID {
                slot.usageSnapshotBilledBaselineCU = slot.shouldKeepBillingMaintenanceAlive ? slot.telemetry.liveBilledCostCU : 0.0
            }
            recordUsageSampleForBurnRateCalibration(usage, accountID: accountID)
            if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].lastKnownBalanceCU = usage.balanceCU
                accounts[idx].lastSyncedAt = usage.fetchedAt
            }

            completedInitialSessionScanAccounts.insert(accountID)
            failedSessionScanAccounts.remove(accountID)
            serverSessionsByAccount[accountID] = sessions
            let isRecoverableManaged: (ColabServerSession) -> Bool = { session in
                session.origin == .managedByHimalaya
                    || (session.sessionName?.hasPrefix("himalaya-adopt-") == true)
                    || self.slots.contains(where: { $0.activeRunLease?.endpoint == session.endpoint })
            }
            for session in sessions where isRecoverableManaged(session) {
                managedSessionCacheByEndpoint[session.endpoint] = session
            }

            // P0-3 + Stability Upgrade #5 + Stability-R1 P1-1: Gate every auto-recovery candidate via
            // `coordinator.canAutoRecoverSession` AND exclude in-flight releasing rejected 40GB endpoints so
            // an idle sibling slot can NEVER hijack another slot's newly allocated or releasing GPU.
            let candidateRecoverables = sessions.filter { session in
                let sessionAcct = session.accountID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? accountID
                return isRecoverableManaged(session)
                    && coordinator.canAutoRecoverSession(sessionName: session.sessionName, endpoint: session.endpoint, accountID: sessionAcct)
                    && coordinator.canAutoRecoverSession(sessionName: session.sessionName, endpoint: session.endpoint, accountID: accountID)
                    && !detachedManagedEndpoints.contains(session.endpoint)
                    && !inFlightReleasingRejectedEndpoints.contains(session.endpoint)
            }
            var newlyRecovered: [(slot: ComputeSlotModel, session: ColabServerSession)] = []
            for managed in candidateRecoverables {
                if let targetSlot = slots.first(where: {
                    $0.pipelineMachine.state == .idle
                        && !$0.sniperMachine.state.isActive
                        && $0.activeRunLease == nil
                        && coordinator.slot(for: $0.id)?.endpoint == nil
                        && coordinator.pendingAllocation(for: $0.id) == nil
                        && (effectiveAccountID(for: $0) == accountID || ($0.boundAccountID == nil && activeAccount?.id == accountID))
                }) {
                    let attachResult = coordinator.attachEndpoint(
                        managed.endpoint,
                        to: targetSlot.id,
                        phase: .starting,
                        accountID: managed.accountID.isEmpty ? accountID : managed.accountID,
                        accelerator: managed.accelerator ?? targetSlot.draftConfig.accelerator
                    )
                    if case .success = attachResult {
                        newlyRecovered.append((targetSlot, managed))
                    }
                }
            }

            rebuildExternalSessionsAndOrphanBanner()

            for (targetSlot, managed) in newlyRecovered {
                targetSlot.activeRunAccountID = managed.accountID.isEmpty ? accountID : managed.accountID
                targetSlot.activeSessionName = managed.sessionName
                targetSlot.activeAllocationAccelerator = managed.accelerator ?? targetSlot.draftConfig.accelerator
                targetSlot.activeRuntimeRegion = managed.runtimeRegion
                targetSlot.pendingReattachForceClaim = false
                applyPipelineEffects(targetSlot.pipelineMachine.transition(.startReattach(endpoint: managed.endpoint, origin: .appRestartRecovery)), for: targetSlot)
            }
        } catch let err as ComputeBackendError where err == .oauthAuthorizationRequired {
            detectedOAuthRequired = true
            guard !Task.isCancelled, usageRefreshGenerationByAccount[accountID] == nextGen else { return }
            failedSessionScanAccounts.insert(accountID)
            rebuildExternalSessionsAndOrphanBanner()
            logCompute(.warning, "Account sync requires OAuth re-authorization for account \(accountID)")
        } catch {
            guard !Task.isCancelled, usageRefreshGenerationByAccount[accountID] == nextGen else { return }
            failedSessionScanAccounts.insert(accountID)
            rebuildExternalSessionsAndOrphanBanner()
            logCompute(.warning, "Account sync failed (fail-closed) for account \(accountID): \(error)")
        }

        if detectedOAuthRequired, !Task.isCancelled, usageRefreshGenerationByAccount[accountID] == nextGen {
            if let refreshed = try? await backend.listAccounts(), !Task.isCancelled, usageRefreshGenerationByAccount[accountID] == nextGen {
                accounts = refreshed
            } else if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].isExpired = true
            }
            invalidateCheckItem(.account)
        }
    }

    /// Recomputes `externalSessionsByEndpoint` and updates `orphanBannerMachine` by aggregating sessions across all
    /// signed-in accounts and excluding EVERY endpoint managed by ANY slot via `ComputeMultiSlotCoordinator`.
    private func rebuildExternalSessionsAndOrphanBanner() {
        let validAccountIDs = Set(accounts.map(\.id))
        failedSessionScanAccounts.formIntersection(validAccountIDs)
        var allSessions: [ColabServerSession] = []
        var seenEndpoints = Set<String>()
        for acct in accounts where validAccountIDs.contains(acct.id) {
            for session in serverSessionsByAccount[acct.id] ?? [] {
                if seenEndpoints.insert(session.endpoint).inserted {
                    allSessions.append(session)
                }
            }
        }
        let unmanaged = coordinator.filterUnmanagedExternalSessions(allSessions)
            .filter { !inFlightReleasingRejectedEndpoints.contains($0.endpoint) }
        let previousExternals = externalSessionsByEndpoint
        var map = Dictionary(uniqueKeysWithValues: unmanaged.map { ($0.endpoint, $0) })

        // CE #1: preserve metadata for any actively `.reattaching(.externalTakeover)` endpoint across ALL slots.
        for slot in slots {
            if case .reattaching(_, let ep, .externalTakeover) = slot.pipelineMachine.state, map[ep] == nil,
               let preserved = allSessions.first(where: { $0.endpoint == ep }) ?? previousExternals[ep] ?? slot.activeTakeoverOriginSession {
                map[ep] = preserved
            }
        }

        // Preserve metadata for detached managed sessions currently surfaced on the banner.
        for ep in detachedManagedEndpoints where !coordinator.managedEndpoints.contains(ep) {
            if map[ep] == nil, let cached = managedSessionCacheByEndpoint[ep] ?? previousExternals[ep] {
                map[ep] = cached
            }
        }

        externalSessionsByEndpoint = map
        let unmanagedEndpoints = unmanaged.map(\.endpoint)
        if !unmanagedEndpoints.isEmpty {
            applyOrphanEffects(orphanBannerMachine.transition(.sessionsRefreshed(endpoints: unmanagedEndpoints)))
        } else if !failedSessionScanAccounts.isEmpty {
            if !orphanBannerMachine.endpoints.isEmpty {
                tasks.cancel(.orphanSettledTimer)
                _ = orphanBannerMachine.transition(.sessionsRefreshed(endpoints: []))
            }
            applyOrphanEffects(orphanBannerMachine.transition(.scanFailed))
        } else {
            applyOrphanEffects(orphanBannerMachine.transition(.sessionsRefreshed(endpoints: [])))
        }
    }

    private func reconcileOrphanBannerWithManagedEndpoints() {
        guard !orphanBannerMachine.endpoints.isEmpty else { return }
        let filtered = coordinator.filterUnmanagedExternalEndpoints(orphanBannerMachine.endpoints)
        if filtered != orphanBannerMachine.endpoints {
            for ep in coordinator.managedEndpoints {
                let isAttachingTakeover = slots.contains {
                    if case .reattaching(_, let activeEP, .externalTakeover) = $0.pipelineMachine.state, activeEP == ep { return true }
                    return false
                }
                if !isAttachingTakeover {
                    externalSessionsByEndpoint.removeValue(forKey: ep)
                }
            }
            if filtered.isEmpty && !failedSessionScanAccounts.isEmpty {
                tasks.cancel(.orphanSettledTimer)
                _ = orphanBannerMachine.transition(.sessionsRefreshed(endpoints: []))
                applyOrphanEffects(orphanBannerMachine.transition(.scanFailed))
            } else {
                applyOrphanEffects(orphanBannerMachine.transition(.sessionsRefreshed(endpoints: filtered)))
            }
        }
    }

    /// Calibrates the displayed CU/h burn rate ONLY when `ComputeMultiSlotCoordinator` authorizes single-card
    /// calibration on `accountID` (strictly 1 active running slot on that account and `activeAssignments == 1`).
    public func recordUsageSampleForBurnRateCalibration(_ usage: ComputeUsageSnapshot, accountID: String) {
        let allowsCalibration = coordinator.shouldAllowSingleCardBurnRateCalibration(
            forAccount: accountID,
            observedActiveAssignments: usage.activeAssignments
        )
        guard allowsCalibration,
              let billingRecord = coordinator.activeBillingSlots(forAccount: accountID).first,
              let targetSlot = slot(for: billingRecord.id),
              targetSlot.pipelineMachine.isBilling || targetSlot.pipelineMachine.isRunning
        else {
            for s in slots where effectiveAccountID(for: s) == accountID {
                s.burnRateCalibrationBaseline = nil
            }
            return
        }
        let gpu = targetSlot.activeAllocationAccelerator ?? targetSlot.effectiveExecutionConfig.accelerator
        if let baseline = targetSlot.burnRateCalibrationBaseline, baseline.accountID == accountID, baseline.accelerator == gpu {
            if let calibrated = MeasuredBurnRateSnapshot.calibrate(accelerator: gpu, baseline: baseline.snapshot, current: usage) {
                targetSlot.measuredBurnRateSnapshot = calibrated
            }
            let elapsed = usage.fetchedAt.timeIntervalSince(baseline.snapshot.fetchedAt)
            if usage.balanceCU > baseline.snapshot.balanceCU || !elapsed.isFinite || elapsed > MeasuredBurnRateSnapshot.maximumSampleIntervalSeconds {
                targetSlot.burnRateCalibrationBaseline = (accountID, gpu, usage)
            }
        } else {
            targetSlot.burnRateCalibrationBaseline = (accountID, gpu, usage)
        }
    }

    // MARK: - Draft Editing (Slot-Scoped + CE #9 Sniper Invalidation)

    /// CE #9: Any VRAM/recipe/model/quant/account/preset mutation cancels armed/waiting sniper on THAT slot only.
    private func invalidateSniperOnDraftChange(for slot: ComputeSlotModel, resetUnknownVRAMConfirmation: Bool = true) {
        cancelSniper(for: slot.id)
        if resetUnknownVRAMConfirmation { slot.sniperConfirmedUnknownVRAM = false }
    }

    public var selectedRecipe: ComputeRecipe { get { selectedSlot.draftConfig.recipe } set { if newValue != selectedSlot.draftConfig.recipe { selectRecipe(newValue) } } }
    public var isBalancePopoverPresented: Bool {
        get { isBalanceHoverVisible }
        set { if !newValue && isBalanceHoverVisible { sendUXEvent(.dismissBalanceHover) } }
    }
    public var immediateAutoRetryToggle: Bool { get { immediateAutoRetryEnabled } set { setImmediateAutoRetryEnabled(newValue) } }
    public var draftRequire80GB: Bool { get { selectedSlot.draftConfig.require80GB } set { setRequire80GB(newValue) } }
    public var draftRequestHighMem: Bool { get { selectedSlot.draftConfig.requestHighMem } set { setRequestHighMem(newValue) } }
    public var draftQuantization: QuantizationPreset { get { selectedSlot.draftConfig.quantization } set { selectQuantization(newValue) } }
    public var draftContextLength: ComputeContextLengthOption { get { selectedSlot.draftConfig.effectiveContextLengthPreset } set { selectContextLength(newValue) } }
    /// Permits adjusting LLM context length and extra llama-server args when idle OR `.workloadFailed` (so OOM deploys can be dialed back and retried).
    public var canEditInferenceParameters: Bool { !pipelineMachine.isBusy || pipelineMachine.isWorkloadFailed }
    public var draftPortInput: String { get { selectedSlot.portInputDraft } set { updatePortInputDraft(newValue) } }
    public var draftCloudflareEnabled: Bool { get { selectedSlot.draftConfig.enableCloudflareTunnel } set { setCloudflareEnabled(newValue) } }
    public var draftCloudflareExposureMinutes: Int { get { selectedSlot.draftConfig.cloudflareExposureMinutes } set { setCloudflareExposureMinutes(newValue) } }

    public func selectRecipe(_ recipe: ComputeRecipe, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        // UX P1-6: Switching recipe while on a terminal card (.failed/.sessionLost/.receipt/.handedOff)
        // resets the slot cleanly to standby so the user never gets stuck on a stale error card.
        switch slot.pipelineMachine.state {
        case .failed, .sessionLost, .receipt, .handedOff:
            resetSlotFromTerminalState(slot.id)
        default:
            break
        }
        invalidateSniperOnDraftChange(for: slot)
        HimalayaHaptics.snap()
        var nextDraft = ComputeDraftConfig.defaultConfig(for: recipe, guards: guardsConfig)
        if case .success(let updatedRecord) = coordinator.updateIdleSlotConfiguration(
            slotID: slot.id,
            recipe: recipe,
            accelerator: nextDraft.accelerator,
            excludingPorts: runtimeExtraOccupiedPorts(excluding: slot.id)
        ) {
            nextDraft.localPort = updatedRecord.localPort
            slot.displayAlias = updatedRecord.displayAlias
            slot.portAutoAdjustedFrom = (updatedRecord.localPort != recipe.defaultLocalPort) ? recipe.defaultLocalPort : nil
        }
        let oldDraft = slot.draftConfig
        slot.draftConfig = nextDraft
        slot.portInputDraft = String(nextDraft.localPort)
        slot.footerNotice = .none
        slot.concurrencyLimit412Context = nil
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
        prefetchMissingCustomModelMetadata(for: recipe)
    }

    public func selectAccelerator(_ gpu: ColabAccelerator, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(for: slot, resetUnknownVRAMConfirmation: false)
        let oldDraft = slot.draftConfig
        slot.draftConfig.accelerator = gpu
        if !gpu.supports80GBStrictFilter { slot.draftConfig.require80GB = false }
        if !gpu.supportsHighMem { slot.draftConfig.requestHighMem = false }
        slot.footerNotice = .none
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
    }

    public func setRequire80GB(_ enabled: Bool, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(for: slot, resetUnknownVRAMConfirmation: false)
        let oldDraft = slot.draftConfig
        slot.draftConfig.require80GB = slot.draftConfig.accelerator.supports80GBStrictFilter && enabled
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
    }

    public func setRequestHighMem(_ enabled: Bool, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(for: slot, resetUnknownVRAMConfirmation: false)
        let oldDraft = slot.draftConfig
        slot.draftConfig.requestHighMem = slot.draftConfig.accelerator.effectiveHighMemFlag(requested: enabled)
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
    }

    public func setMountDrive(_ enabled: Bool, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let oldDraft = slot.draftConfig
        slot.draftConfig.mountDrive = enabled
        if !enabled { slot.draftConfig.saveBeforeShutdown = false }
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
    }

    public func selectBuiltInModel(_ model: ComputeModelSpec, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(for: slot)
        let oldDraft = slot.draftConfig
        slot.draftConfig.modelID = model.id
        slot.draftConfig.customModelRepoID = nil
        slot.footerNotice = .none
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
    }

    public func selectCustomModelRepo(_ repoID: String, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let normalized = CanonicalHFRepoID(trimmed)?.value ?? trimmed
        invalidateSniperOnDraftChange(for: slot)
        let oldDraft = slot.draftConfig
        slot.draftConfig.customModelRepoID = normalized
        if slot.draftConfig.recipe != .notebook,
           let entry = ComputeCustomModelEntry(recipe: slot.draftConfig.recipe, repoID: normalized),
           customModelEntry(repoID: entry.repoID, recipe: entry.recipe) == nil {
            savedCustomModels.insert(entry, at: 0)
            schedulePersistState()
        }
        slot.footerNotice = .none
        didMutateDraftConfig(on: slot, oldValue: oldDraft)
        fetchMetadataForCustomRepo(normalized, recipe: slot.draftConfig.recipe)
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
        let slot = selectedSlot
        let targetRecipe = recipe ?? slot.draftConfig.recipe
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
        if selectImmediately && !slot.pipelineMachine.isBusy && targetRecipe == slot.draftConfig.recipe {
            invalidateSniperOnDraftChange(for: slot)
            let old = slot.draftConfig
            slot.draftConfig.customModelRepoID = entry.repoID
            slot.footerNotice = .none
            didMutateDraftConfig(on: slot, oldValue: old)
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
        for slot in slots where !slot.pipelineMachine.isBusy && slot.draftConfig.recipe == recipe {
            if let draftRepo = slot.draftConfig.customModelRepoID,
               (CanonicalHFRepoID.cacheKey(draftRepo) ?? draftRepo.lowercased()) == normKey {
                invalidateSniperOnDraftChange(for: slot)
                let old = slot.draftConfig
                slot.draftConfig.customModelRepoID = nil
                didMutateDraftConfig(on: slot, oldValue: old)
            }
        }
        let stillReferenced = slots.contains { s in
            let inDraft = s.draftConfig.customModelRepoID.map { (CanonicalHFRepoID.cacheKey($0) ?? $0.lowercased()) == normKey } ?? false
            let inExec = s.activeExecutionConfig?.customModelRepoID.map { (CanonicalHFRepoID.cacheKey($0) ?? $0.lowercased()) == normKey } ?? false
            return inDraft || inExec
        }
        let stillSaved = savedCustomModels.contains { (CanonicalHFRepoID.cacheKey($0.repoID) ?? $0.repoID.lowercased()) == normKey }
        if !stillReferenced && !stillSaved {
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
        let targetRecipe = recipe ?? selectedSlot.draftConfig.recipe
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
        for s in slots {
            appendUnique(s.effectiveExecutionConfig.customModelRepoID)
            appendUnique(s.draftConfig.customModelRepoID)
        }
        let saved = savedCustomModels(for: targetRecipe)
        let favoriteEntries = saved.filter { isFavoriteCustomModel(repoID: $0.repoID, recipe: targetRecipe) }
        for e in favoriteEntries { appendUnique(e.repoID) }
        for e in saved { appendUnique(e.repoID) }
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
        let targetRecipe = recipe ?? selectedSlot.draftConfig.recipe, taskID = UUID()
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

    public func selectQuantization(_ preset: QuantizationPreset, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        invalidateSniperOnDraftChange(for: slot)
        let old = slot.draftConfig
        slot.draftConfig.quantization = preset
        didMutateDraftConfig(on: slot, oldValue: old)
    }

    public func selectContextLength(_ option: ComputeContextLengthOption, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy || slot.pipelineMachine.isWorkloadFailed else { return }
        if !slot.pipelineMachine.isBusy {
            invalidateSniperOnDraftChange(for: slot)
        }
        let old = slot.draftConfig
        if option != old.contextLength || old.extraLlamaContextOverride != nil {
            slot.draftConfig.extraLlamaArgs = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: slot.draftConfig.extraLlamaArgs)
        }
        slot.draftConfig.contextLength = option
        didMutateDraftConfig(on: slot, oldValue: old)
    }

    public func updateHFModelSearchQuery(_ rawQuery: String, recipe: ComputeRecipe? = nil, debounceMs: Int = 250, limit: Int = 6) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetRecipe = recipe ?? selectedSlot.draftConfig.recipe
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
        let slot = selectedSlot
        if isHotSwap {
            guard slot.canHotSwapModelInCurrentState, !slot.isModelHotSwapInFlight else { return }
        } else if slot.draftConfig.recipe == .notebook {
            sendUXEvent(.openPopover(.model))
            return
        }
        if activePopoverToken != nil {
            sendUXEvent(.closePopover)
        }
        let targetRecipe = isHotSwap ? slot.effectiveExecutionConfig.recipe : slot.draftConfig.recipe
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
        let targetRecipe = recipe ?? selectedSlot.draftConfig.recipe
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
        contextLength: ComputeContextLengthOption? = nil,
        knownGated: Bool = false
    ) -> (spec: ComputeModelSpec?, estimate: ComputeVRAMEstimate, missingHFToken: Bool) {
        var candidate = selectedSlot.draftConfig
        candidate.recipe = recipe
        candidate.modelID = modelID
        candidate.customModelRepoID = customRepoID
        if recipe == .llm {
            candidate.quantization = quantization
            if let contextLength {
                if contextLength != candidate.contextLength || contextLength != candidate.effectiveContextLengthPreset {
                    candidate.extraLlamaArgs = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: candidate.extraLlamaArgs)
                }
                candidate.contextLength = contextLength
            }
        }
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

    public func updatePortInputDraft(_ raw: String, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        slot.portInputDraft = raw
        slot.tasks.after(.portDebounce, ms: ComputeStageUXMachine.portInputDebounceMs) { [weak self, weak slot] in
            guard let self, let slot, self.isSlotLive(slot) else { return }
            self.commitPortDraft(for: slot.id)
        }
    }

    public func commitPortDraft(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        slot.tasks.cancel(.portDebounce)
        guard !slot.pipelineMachine.isBusy else { return }
        if let parsed = Int(slot.portInputDraft.trimmingCharacters(in: .whitespacesAndNewlines)),
           coordinator.validateLocalPort(parsed, for: slot.id, excluding: runtimeExtraOccupiedPorts(excluding: slot.id)) == nil {
            let old = slot.draftConfig
            slot.draftConfig.localPort = parsed
            slot.portAutoAdjustedFrom = nil
            didMutateDraftConfig(on: slot, oldValue: old)
        }
    }

    public func setCloudflareEnabled(_ enabled: Bool, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let old = slot.draftConfig; slot.draftConfig.enableCloudflareTunnel = enabled; didMutateDraftConfig(on: slot, oldValue: old)
    }
    public func setCloudflareExposureMinutes(_ minutes: Int, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let old = slot.draftConfig; slot.draftConfig.cloudflareExposureMinutes = minutes; didMutateDraftConfig(on: slot, oldValue: old)
    }
    public func setIdleShutdownMinutes(_ minutes: Int, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let old = slot.draftConfig; slot.draftConfig.idleShutdownMinutes = minutes; didMutateDraftConfig(on: slot, oldValue: old)
    }
    public func setSaveBeforeShutdown(_ enabled: Bool, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy else { return }
        let old = slot.draftConfig; slot.draftConfig.saveBeforeShutdown = slot.draftConfig.mountDrive && enabled; didMutateDraftConfig(on: slot, oldValue: old)
    }

    public func loadRecentRun(_ entry: ComputeRunHistoryEntry, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !slot.pipelineMachine.isBusy, entry.canLoadIntoComposer else { return }
        invalidateSniperOnDraftChange(for: slot)
        HimalayaHaptics.tap()
        let old = slot.draftConfig
        var nextDraft = entry.draftSnapshot
        if coordinator.validateLocalPort(nextDraft.localPort, for: slot.id, excluding: runtimeExtraOccupiedPorts(excluding: slot.id)) != nil,
           let freePort = coordinator.allocateLocalPort(preferred: nextDraft.localPort, excluding: runtimeExtraOccupiedPorts(excluding: slot.id), ignoringSlotID: slot.id) {
            slot.portAutoAdjustedFrom = nextDraft.localPort
            nextDraft.localPort = freePort
        } else {
            slot.portAutoAdjustedFrom = nil
        }
        slot.draftConfig = nextDraft
        slot.portInputDraft = String(nextDraft.localPort)
        slot.footerNotice = .none
        didMutateDraftConfig(on: slot, oldValue: old)
        if let customRepo = entry.draftSnapshot.customModelRepoID, !customRepo.isEmpty {
            ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: entry.draftSnapshot.recipe)
        }
        sendUXEvent(.triggerPresetLoadedFlash)
    }

    // MARK: - Primary Launch, Cancel, Stop & Reattach Lifecycle (Strictly Slot-Scoped)

    /// UX P0-1: Atomic unknown-VRAM confirmation that captures target slot + pending action BEFORE
    /// dismissing `.unknownVRAMConfirmation`, preventing `activeSheet.didSet` from resetting sniper actions to `.startRun`.
    public func confirmUnknownVRAMAndProceed() {
        let targetID = pendingUnknownVRAMSlotID ?? selectedSlotID
        let targetSlot = slot(for: targetID)
        let action = targetSlot?.pendingUnknownVRAMAction ?? .startRun
        targetSlot?.pendingUnknownVRAMAction = .startRun
        pendingUnknownVRAMSlotID = nil
        if activeSheet == .unknownVRAMConfirmation {
            activeSheet = nil
        }
        switch action {
        case .startRun:
            requestStartRun(for: targetID, confirmUnknownVRAM: true)
        case .startWindowedSniper:
            startWindowedSniper(for: targetID, confirmUnknownVRAM: true)
        case .startImmediateSniper:
            startImmediateSniper(for: targetID, confirmUnknownVRAM: true)
        }
    }

    public func requestStartRun(confirmUnknownVRAM: Bool = false) {
        let targetID = confirmUnknownVRAM ? (pendingUnknownVRAMSlotID ?? selectedSlotID) : selectedSlotID
        requestStartRun(for: targetID, confirmUnknownVRAM: confirmUnknownVRAM)
    }

    public func requestStartRun(for slotID: ComputeSlotID, confirmUnknownVRAM: Bool = false) {
        guard let slot = slot(for: slotID) else { return }
        requestStartRunInternal(for: slot, confirmUnknownVRAM: confirmUnknownVRAM, allowMetadataWait: true)
    }

    private func requestStartRunInternal(for slot: ComputeSlotModel, confirmUnknownVRAM: Bool, allowMetadataWait: Bool) {
        guard isSlotLive(slot) else { return }
        if confirmUnknownVRAM {
            pendingUnknownVRAMSlotID = nil
            switch slot.pendingUnknownVRAMAction {
            case .startWindowedSniper: slot.pendingUnknownVRAMAction = .startRun; startWindowedSniper(for: slot.id, confirmUnknownVRAM: true); return
            case .startImmediateSniper: slot.pendingUnknownVRAMAction = .startRun; startImmediateSniper(for: slot.id, confirmUnknownVRAM: true); return
            case .startRun: break
            }
        }
        guard !isTerminating, !slot.pipelineMachine.isBusy else { return }
        commitPortDraft(for: slot.id)
        if !slot.isSniperLaunchInFlight && slot.sniperMachine.state != .idle { cancelSniper(for: slot.id) }
        let execConfig = slot.effectiveExecutionConfig
        guard execConfig.isExtraLlamaArgsValid else {
            logCompute(.warning, "[\(slot.displayAlias)] Blocked launch: invalid extra llama-server args")
            return
        }
        let verdict = launchGateVerdict(for: execConfig, in: slot)
        switch verdict {
        case .blocked(let reason):
            guard slot.isSniperLaunchInFlight else { return }
            let isTransient: Bool = switch reason { case .balanceUnknown, .networkOffline: true; default: false }
            if !isTransient {
                slot.lastPreflightBlockedReason = reason
                if case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = slot._sniperMachine.state {
                    let cand = candidates.indices.contains(idx) ? candidates[idx] : candidates.first
                    let outcome = Self.sniperOutcome(forBlockedReason: reason)
                    let now = clockProvider()
                    recordSniperTelemetry(at: now, accelerator: cand?.accelerator ?? execConfig.accelerator, outcome: Self.telemetryOutcome(for: outcome))
                    applySniperEffects(transitionSniper(.probeOutcome(generation: gen, outcome: outcome, now: now, jitterUnit: jitterUnitProvider(), calendar: calendar), for: slot), for: slot)
                }
                return
            }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            if slot.isSniperLaunchInFlight {
                if case .probing(let gen, _, _, _, _, _, _, _, _, _, _, _, _) = slot._sniperMachine.state {
                    applySniperEffects(transitionSniper(.probeOutcome(generation: gen, outcome: .hardBlocked(.launchGateBlocked), now: clockProvider(), jitterUnit: jitterUnitProvider(), calendar: calendar), for: slot), for: slot)
                }
                return
            }
            if allowMetadataWait, let customRepo = execConfig.customModelRepoID, let key = CanonicalHFRepoID.cacheKey(customRepo),
               let lookupTask = customModelLookupTasks[key]?.task {
                guard !slot.isAwaitingMetadataBeforeLaunch else { return }
                slot.isAwaitingMetadataBeforeLaunch = true
                let timeout = metadataAwaitBeforeLaunchTimeout
                let opEpoch = slot.slotOperationEpoch
                slot.tasks.set(.metadataLaunchAwait, task: Task { [weak self, weak slot] in
                    guard let self, let slot else { return }
                    defer { slot.isAwaitingMetadataBeforeLaunch = false }
                    let waitTask = Task { await lookupTask.value }
                    let timeoutTask = Task { try? await Task.sleep(for: timeout); waitTask.cancel() }
                    await waitTask.value
                    timeoutTask.cancel()
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch, !slot.pipelineMachine.isBusy else { return }
                    self.requestStartRunInternal(for: slot, confirmUnknownVRAM: false, allowMetadataWait: false)
                })
                return
            }
            slot.pendingUnknownVRAMAction = .startRun
            pendingUnknownVRAMSlotID = slot.id
            presentSheet(.unknownVRAMConfirmation)
            return
        case .ready, .requiresUnknownVRAMConfirmation:
            slot.sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
        }

        if !slot.isSniperLaunchInFlight {
            slot.activeExecutionConfig = slot.draftConfig
            slot.activeRunMaxRunMinutesOverride = nil
            slot.activeRunInitialMaxRunMinutes = guardsConfig.maxRunMinutes
            slot.activeRunOriginatesFromSniper = false
            slot.wasAcquiredBySniper = false
        }
        let resolvedAcctID = slot.boundAccountID ?? activeAccount?.id
        slot.activeRunAccountID = resolvedAcctID
        slot.activeRemoteServingPort = nil
        slot.slotOperationEpoch &+= 1
        slot.usageSnapshotBilledBaselineCU = 0.0
        slot.isBalanceFloorWarningActive = false
        slot.localPortInUseRetryCount = 0
        slot.consecutiveSSH429Count = 0
        slot.needsRemoteSSHReapBeforeNextOpen = false
        slot.lastRemoteSSHReapAt = nil
        slot.pendingStopClearsCodingAgents = false

        slot.footerNotice = .none; slot.lastErrorDetails = nil; slot.lastSSHErrorDetails = nil; slot.lastCloudflareErrorDetails = nil
        slot.lastCloudflareFailureWasRateLimit = false; slot.cloudflareRateLimitCooldownUntil = nil
        slot.lastAllocationError = nil; slot.concurrencyLimit412Context = nil; slot.lastPreflightBlockedReason = nil
        slot.activeMeasuredVRAMGB = nil; slot.activeAllocationAccelerator = nil
        slot.activeRuntimeRegion = nil; slot.activeMeasuredTokPerSec = nil; slot.activeActualContextWindow = nil; slot.activeMMProjFile = nil
        slot.activeRemoteAuth = nil; slot.activeRemoteDisplayName = nil; slot.localOwnedLeaseEpoch = nil
        slot.burnRateCalibrationBaseline = nil; slot.pendingAllocationNotebookHash = nil
        slot.isActiveRunHimalayaManagedShuttle = false; slot.pendingAttachRemoteSwapdAlive = false; slot.pendingAttachRemoteSwapTarget = nil; slot.pendingReattachForceClaim = false
        slot.pendingColdStartReattach = nil; slot.pendingReattachWorkloadReconcileRunID = nil
        slot.activeTunnelHandle = nil; slot.activePublicExposure = nil; slot.activeDriveChallenge = nil; slot.activeTakeoverOriginSession = nil
        slot.isActiveRunExternalTakeover = false; slot.renewalPhase = .idle; slot.tasks.cancel(.renewalConfirm); slot.tasks.cancel(.extendWatchdog)
        let startedAt = clockProvider()
        slot.runStartedAt = startedAt; slot.diagnosticTimeline = []; slot.lastTimelineStageTimestamp = startedAt
        recordTimelineMilestone(for: slot, stage: "start_run", detail: "slot=\(slot.id.rawValue) recipe=\(execConfig.recipe.rawValue) gpu=\(execConfig.accelerator.cliFlagValue) port=\(execConfig.localPort) cf=\(execConfig.enableCloudflareTunnel) cfMin=\(execConfig.cloudflareExposureMinutes)")
        slot.billingStartedAt = nil; slot.watchdogDeadlineAt = nil; slot.lastSavedToDriveAt = nil
        slot.kernelHeartbeatPhase = .idle; slot.artifactSyncPhase = .idle; slot.activeArtifactSyncLocalDirectoryPath = nil
        slot.sessionSyncedArtifactsCount = 0; slot.sessionSyncedArtifactsBytes = 0; slot.lastPublishedCodingAgentDescriptor = nil
        abortModelSwapForPipelineExit(for: slot)
        slot.telemetry.resetForNewRun()
        if slot.id == selectedSlotID { sendUXEvent(.closePopover) }

        _ = coordinator.beginStarting(slotID: slot.id, accountID: resolvedAcctID, accelerator: execConfig.accelerator)
        applyPipelineEffects(slot.pipelineMachine.transition(.startNewRun), for: slot)
    }

    /// Switches a 412-failed slot to an alternate logged-in Google account and optionally retries immediately
    /// without touching any live sibling slot.
    public func switchSlotAccountAndRetryAfter412(slotID: ComputeSlotID, toAccountID: String, startImmediately: Bool = true) {
        guard let slot = slot(for: slotID), !slot.pipelineMachine.isBusy else { return }
        guard accounts.contains(where: { $0.id == toAccountID && !$0.isExpired }) else { return }
        cancelSniper(for: slotID)
        if case .failed = slot.pipelineMachine.state {
            resetSlotFromTerminalState(slotID)
        }
        guard case .success = setSlotAccount(slotID, accountID: toAccountID) else { return }
        HimalayaHaptics.tap()
        if startImmediately {
            requestStartRun(for: slotID)
        }
    }

    public func requestCancelActiveRun() {
        cancelSlot(selectedSlotID)
    }

    /// Scoped cancellation for `slotID` ONLY. Never cancels or affects sibling slots.
    public func cancelSlot(_ slotID: ComputeSlotID) {
        guard let slot = slot(for: slotID) else { return }
        if slot.canCancelWithoutStopConfirmation {
            cancelSniper(for: slotID)
            HimalayaHaptics.tap()
            slot.tasks.cancel(.pipeline); slot.tasks.cancel(.sshTunnel); slot.tasks.cancel(.cloudflareExposure)
            slot.tasks.cancel(.driveCountdown); slot.tasks.cancel(.backgroundTunnelReconnect)
            if slot.driveConsentMachine.isInFlight {
                applyDriveConsentEffects(transitionDriveConsent(.cancel, for: slot), for: slot)
            }
            if case .success(let outcome) = coordinator.beginStop(slotID: slot.id) {
                slot.pendingStopClearsCodingAgents = slot.pendingStopClearsCodingAgents || outcome.shouldClearGlobalCodingAgentConfig
                syncCoordinatorOwnershipToPublished()
            }
            applyPipelineEffects(slot.pipelineMachine.transition(.requestCancel), for: slot)
        } else if slot.sniperMachine.state.isActive {
            cancelSniper(for: slotID)
        }
    }

    public func presentStopConfirmation() {
        presentStopConfirmation(for: selectedSlotID)
    }

    public func presentStopConfirmation(for slotID: ComputeSlotID) {
        guard let slot = slot(for: slotID), !slot.pipelineMachine.isHandedOff, slot.pipelineMachine.isBilling else { return }
        pendingStopConfirmationSlotID = slotID
        presentSheet(.stopConfirmation)
    }

    /// The SOLE authorized GPU release entry point for active billed sessions (targets selected or specified slot).
    public func requestExplicitStop(token: UserReleaseToken, reason: ColabWindDownReason = .manualStop, saveToDrive: Bool? = nil) {
        let targetID: ComputeSlotID
        if let pendingID = pendingStopConfirmationSlotID,
           let pendingSlot = slot(for: pendingID),
           let ep = pendingSlot.pipelineMachine.activeEndpoint,
           token.authorizes(endpoint: ep) {
            targetID = pendingID
        } else if let ep = selectedSlot.pipelineMachine.activeEndpoint, token.authorizes(endpoint: ep) {
            targetID = selectedSlotID
        } else if let matching = slots.first(where: { s in
            guard let ep = s.pipelineMachine.activeEndpoint else { return false }
            return token.authorizes(endpoint: ep)
        }) {
            targetID = matching.id
        } else {
            return
        }
        stopSlot(targetID, token: token, reason: reason, saveToDrive: saveToDrive)
    }

    /// Strictly scoped explicit stop for `slotID` ONLY. Never disturbs sibling slots or another slot's Coding Agent binding.
    public func stopSlot(
        _ slotID: ComputeSlotID,
        token: UserReleaseToken,
        reason: ColabWindDownReason = .manualStop,
        saveToDrive: Bool? = nil
    ) {
        if activeSheet == .stopConfirmation, (pendingStopConfirmationSlotID == nil || pendingStopConfirmationSlotID == slotID) {
            dismissActiveSheet()
        }
        guard let slot = slot(for: slotID) else { return }
        let isGuardShutdown = (token.source == .explicitGuardShutdown)
            || reason == .idleTimeout || reason == .balanceFloorReached || reason == .maxRunLimitReached
        guard !isTerminating, !slot.pipelineMachine.isHandedOff, let endpoint = slot.pipelineMachine.activeEndpoint,
              token.authorizes(endpoint: endpoint) else { return }
        if isGuardShutdown {
            guard slot.pipelineMachine.state.allowsGuardShutdown else { return }
        } else {
            guard slot.pipelineMachine.isBilling || (slot.pipelineMachine.isParkedForShuttle && reason == .manualStop) else { return }
        }
        HimalayaHaptics.tap()
        slot.pendingReleaseToken = token
        let resolvedSave = saveToDrive ?? (slot.effectiveExecutionConfig.effectiveSaveBeforeShutdown && slot.driveConsentMachine.state == .mounted)
        if slot.driveConsentMachine.isInFlight {
            applyDriveConsentEffects(transitionDriveConsent(.cancel, for: slot), for: slot)
        }
        slot.tasks.cancel(.pipeline); slot.tasks.cancel(.backgroundTunnelReconnect)
        slot.tasks.cancel(.guardShutdownFence); slot.tasks.cancel(.wakeOwnerInspect); slot.tasks.cancel(.shuttleAction)
        if case .success(let outcome) = coordinator.beginStop(slotID: slot.id) {
            slot.pendingStopClearsCodingAgents = slot.pendingStopClearsCodingAgents || outcome.shouldClearGlobalCodingAgentConfig
            syncCoordinatorOwnershipToPublished()
        }
        applyPipelineEffects(slot.pipelineMachine.transition(.requestExplicitStop(token: token, reason: reason, saveToDrive: resolvedSave)), for: slot)
    }

    // MARK: - Mode A Cross-Machine GPU Shuttle (Slot-Scoped Non-Destructive Park / Handoff / Pull-Back)

    public func parkForShuttle(mode: ColabShuttleParkMode, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !isTerminating, isSlotLive(slot) else { return }
        let canPark: Bool = switch slot.pipelineMachine.state {
        case .ready, .channelUnavailable, .recoveringTunnel, .parkedForShuttle: true
        default: false
        }
        guard canPark, let endpoint = slot.pipelineMachine.activeEndpoint,
              let accountID = effectiveAccountID(for: slot),
              let sessionName = slot.activeSessionName, !sessionName.isEmpty else { return }
        HimalayaHaptics.tap()
        slot.shuttleOperationGeneration &+= 1
        let gen = slot.shuttleOperationGeneration
        let opEpoch = slot.slotOperationEpoch
        slot.isShuttleActionInFlight = true
        slot.tasks.cancel(.guardShutdownFence)
        slot.tasks.cancel(.wakeOwnerInspect)
        slot.tasks.cancel(.backgroundTunnelReconnect)
        let localDev = localDeviceIdentity
        let expectedEpoch = slot.localOwnedLeaseEpoch
        let claimMode: ColabShuttleClaimMode = (mode == .keepalive) ? .parkKeepalive : .parkOffline
        let graceSeconds: Int? = (mode == .offline) ? 7200 : nil

        slot.tasks.set(.shuttleAction, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer { if slot.shuttleOperationGeneration == gen { slot.isShuttleActionInFlight = false } }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: claimMode,
                    device: localDev,
                    expectedEpoch: expectedEpoch,
                    handoffGraceSeconds: graceSeconds
                )
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.shuttleOperationGeneration == gen,
                      slot.pipelineMachine.activeEndpoint == endpoint else { return }
                if truth.fencedOut || (truth.owner.map { !$0.isOwned(by: localDev.deviceID) } ?? false) {
                    self.logCompute(.info, "[\(slot.displayAlias)] Shuttle park fenced out by remote owner; yielding cleanly to .handedOff")
                    await self.handleFencedOutByRemoteOwner(for: slot, owner: truth.owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                    return
                }
                let nextEpoch = truth.owner?.leaseEpoch ?? max(1, (expectedEpoch ?? 0) + 1)
                slot.localOwnedLeaseEpoch = nextEpoch
                self.persistShuttleLeaseDisposition(
                    for: slot,
                    accountID: accountID,
                    endpoint: endpoint,
                    sessionName: sessionName,
                    shuttleState: (mode == .keepalive) ? .parkedKeepalive : .detachedOffline,
                    lastKnownLeaseEpoch: nextEpoch,
                    handedOffToDeviceName: nil
                )
                self.recordTimelineMilestone(for: slot, stage: "shuttle_park", detail: "mode=\(mode.rawValue) epoch=\(nextEpoch)")
                slot.consecutiveSSH429Count = 0
                slot.needsRemoteSSHReapBeforeNextOpen = false
                slot.lastRemoteSSHReapAt = nil
                let ownerCleared = self.releaseCoordinatorCodingAgentOnPark(for: slot, keepaliveActive: mode == .keepalive)
                self.applyPipelineEffects(
                    slot.pipelineMachine.transition(.parkForShuttle(keepaliveActive: mode == .keepalive, leaseEpoch: nextEpoch)),
                    for: slot,
                    deferShuttleRetainToCaller: true
                )
                if ownerCleared && self.agentPreferences.autoCleanupOnStop {
                    _ = await self.performAutomaticCodingAgentCleanup()
                }
                await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint)
                await self.backend.closeLocalTunnel(endpoint: endpoint)
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.shuttleOperationGeneration == gen else { return }
                if case .parkedForShuttle(let parkedEP, let keepaliveActive, let parkedEpoch) = slot.pipelineMachine.state, parkedEP == endpoint {
                    if keepaliveActive {
                        self.startShuttleKeepaliveHeartbeatLoop(for: slot, endpoint: parkedEP, expectedEpoch: parkedEpoch)
                    } else {
                        self.stopSessionMaintenanceLoops(for: slot)
                        slot.kernelHeartbeatPhase = .idle
                    }
                }
                self.reconcileSystemActivityAssertion()
                HimalayaHaptics.success()
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.shuttleOperationGeneration == gen,
                      slot.pipelineMachine.activeEndpoint == endpoint else { return }
                let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.shuttleOperationGeneration == gen,
                      slot.pipelineMachine.activeEndpoint == endpoint else { return }
                if case .confirmedGone = presence {
                    let runID = slot.pipelineMachine.activeRunID
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } else {
                    slot.lastErrorDetails = self.localizedBackendError(err)
                    self.rescheduleColdStartReattachIfStillPending(for: slot)
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.shuttleOperationGeneration == gen else { return }
                slot.lastErrorDetails = self.localizedBackendError(error)
                self.logCompute(.warning, "[\(slot.displayAlias)] Shuttle park failed (GPU preserved): \(error)")
                self.rescheduleColdStartReattachIfStillPending(for: slot)
            }
        })
    }

    private func releaseCoordinatorCodingAgentOnPark(for slot: ComputeSlotModel, keepaliveActive: Bool) -> Bool {
        if case .success(let change) = coordinator.parkSlotForShuttle(slotID: slot.id, keepaliveActive: keepaliveActive) {
            syncCoordinatorOwnershipToPublished()
            return change.shouldClearGlobalCodingAgentConfig
        }
        return false
    }

    public func resumeOrTakeoverFromShuttle(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !isTerminating, isSlotLive(slot) else { return }
        switch slot.pipelineMachine.state {
        case .parkedForShuttle(let ep, _, _):
            HimalayaHaptics.tap()
            slot.shuttleOperationGeneration &+= 1
            slot.tasks.cancel(.shuttleAction)
            stopSessionMaintenanceLoops(for: slot)
            slot.kernelHeartbeatPhase = .idle
            slot.consecutiveSSH429Count = 0; slot.needsRemoteSSHReapBeforeNextOpen = false; slot.lastRemoteSSHReapAt = nil
            slot.pendingReattachForceClaim = true
            slot.isActiveRunHimalayaManagedShuttle = true
            applyPipelineEffects(slot.pipelineMachine.transition(.resumeFromShuttle(endpoint: ep)), for: slot)
        case .handedOff(let ep, _, _):
            HimalayaHaptics.tap()
            slot.shuttleOperationGeneration &+= 1
            slot.tasks.cancel(.shuttleAction)
            stopSessionMaintenanceLoops(for: slot)
            slot.kernelHeartbeatPhase = .idle
            slot.consecutiveSSH429Count = 0; slot.needsRemoteSSHReapBeforeNextOpen = false; slot.lastRemoteSSHReapAt = nil
            slot.pendingReattachForceClaim = true
            slot.isActiveRunHimalayaManagedShuttle = true
            applyPipelineEffects(slot.pipelineMachine.transition(.takeoverFromShuttle(endpoint: ep)), for: slot)
        default:
            break
        }
    }

    private func handleFencedOutByRemoteOwner(
        for slot: ComputeSlotModel,
        owner: RemoteOwnerLease?,
        endpoint: String,
        accountID: String?,
        sessionName: String?
    ) async {
        guard !isTerminating, isSlotLive(slot) else { return }
        let rawName = owner?.ownerDeviceName.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let deviceName = rawName.isEmpty ? (owner?.ownerDeviceID ?? "") : rawName
        let remoteEpoch = owner?.leaseEpoch ?? max(1, (slot.localOwnedLeaseEpoch ?? 0) + 1)
        slot.localOwnedLeaseEpoch = nil
        slot.pendingColdStartReattach = nil
        slot.pendingReattachWorkloadReconcileRunID = nil
        slot.consecutiveSSH429Count = 0; slot.needsRemoteSSHReapBeforeNextOpen = false; slot.lastRemoteSSHReapAt = nil
        slot.tasks.cancel(.guardShutdownFence)
        slot.tasks.cancel(.wakeOwnerInspect)
        slot.tasks.cancel(.backgroundTunnelReconnect)
        slot.tasks.cancel(.sshTunnel)
        slot.tasks.cancel(.cloudflareExposure)
        slot.tasks.cancel(.reattachReconcile)
        stopMeterTimer(for: slot)
        slot.kernelHeartbeatPhase = .idle
        recordTimelineMilestone(for: slot, stage: "shuttle_yield_handed_off", detail: "owner=\(deviceName) epoch=\(remoteEpoch)")
        if let accountID, !accountID.isEmpty {
            persistShuttleLeaseDisposition(
                for: slot,
                accountID: accountID,
                endpoint: endpoint,
                sessionName: sessionName,
                shuttleState: owner?.state,
                lastKnownLeaseEpoch: remoteEpoch,
                handedOffToDeviceName: deviceName.isEmpty ? "another Mac" : deviceName
            )
        }
        let ownershipChange = coordinator.releaseCodingAgentOwnership(for: slot.id)
        syncCoordinatorOwnershipToPublished()
        applyPipelineEffects(
            slot.pipelineMachine.transition(.yieldToRemoteOwner(toDeviceName: deviceName, leaseEpoch: remoteEpoch)),
            for: slot,
            deferShuttleRetainToCaller: true
        )
        if ownershipChange.shouldClearGlobalCodingAgentConfig && agentPreferences.autoCleanupOnStop {
            _ = await performAutomaticCodingAgentCleanup()
        }
        await Task.detached(priority: .userInitiated) { [backend] in
            if let accountID, let sessionName, !sessionName.isEmpty {
                await backend.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint)
            }
            await backend.closeLocalTunnel(endpoint: endpoint)
        }.value
        reconcileSystemActivityAssertion()
    }

    private func startShuttleKeepaliveHeartbeatLoop(for slot: ComputeSlotModel, endpoint: String, expectedEpoch: Int?) {
        slot.kernelHeartbeatGeneration &+= 1
        let gen = slot.kernelHeartbeatGeneration
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.cancel(.kernelHeartbeat)
        slot.kernelHeartbeatRunID = 0
        guard let sessionName = slot.activeSessionName, !sessionName.isEmpty else {
            slot.kernelHeartbeatPhase = .idle
            return
        }
        if case .idle = slot.kernelHeartbeatPhase {
            slot.kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0)
        }
        let interval = kernelHeartbeatInterval
        slot.tasks.set(.kernelHeartbeat, task: Task { [weak self, weak slot] in
            defer { if let slot, slot.kernelHeartbeatGeneration == gen { slot.tasks.cancel(.kernelHeartbeat) } }
            guard let self, let slot, self.isSlotLive(slot), slot.kernelHeartbeatGeneration == gen else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.kernelHeartbeatGeneration == gen,
                      case .parkedForShuttle(let curEP, true, let curEpoch) = slot.pipelineMachine.state,
                      curEP == endpoint else { return }
                guard let accountID = self.effectiveAccountID(for: slot),
                      let currentSession = slot.activeSessionName, !currentSession.isEmpty else { return }
                let localDev = self.localDeviceIdentity
                let checkedEpoch = expectedEpoch ?? curEpoch
                do {
                    let owner = try await self.backend.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: currentSession)
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch, slot.kernelHeartbeatGeneration == gen,
                          case .parkedForShuttle(let latestEP, true, _) = slot.pipelineMachine.state,
                          latestEP == endpoint else { return }
                    if let owner, !owner.isOwned(by: localDev.deviceID) || owner.leaseEpoch > checkedEpoch {
                        self.logCompute(.info, "[\(slot.displayAlias)] Shuttle keepalive heartbeat detected takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); auto-yielding to .handedOff")
                        await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: currentSession)
                        return
                    }
                    let nextCount = slot.kernelHeartbeatPhase.beatCount + 1
                    slot.kernelHeartbeatPhase = .active(lastBeatAt: self.clockProvider(), beatCount: nextCount)
                } catch let err as ComputeBackendError where err == .sessionLost404 {
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.kernelHeartbeatGeneration == gen else { return }
                    let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.kernelHeartbeatGeneration == gen,
                          case .parkedForShuttle(let latestEP, true, _) = slot.pipelineMachine.state,
                          latestEP == endpoint else { return }
                    if case .confirmedGone = presence {
                        self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: 0, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                        return
                    }
                    slot.kernelHeartbeatPhase = .degraded(lastBeatAt: slot.kernelHeartbeatPhase.lastBeatAt, beatCount: slot.kernelHeartbeatPhase.beatCount, detail: self.localizedBackendError(err))
                } catch {
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.kernelHeartbeatGeneration == gen else { return }
                    slot.kernelHeartbeatPhase = .degraded(lastBeatAt: slot.kernelHeartbeatPhase.lastBeatAt, beatCount: slot.kernelHeartbeatPhase.beatCount, detail: self.localizedBackendError(error))
                }
            }
        })
    }

    public func confirmWindDownStop(reason: ColabWindDownReason = .manualStop) {
        let targetID = pendingStopConfirmationSlotID ?? selectedSlotID
        confirmWindDownStop(for: targetID, reason: reason)
    }

    public func confirmWindDownStop(for slotID: ComputeSlotID, reason: ColabWindDownReason = .manualStop) {
        guard let slot = slot(for: slotID) else { return }
        let source: UserReleaseToken.Source = (reason == .manualStop) ? .stopConfirmationSheet : .explicitGuardShutdown
        let token = UserReleaseToken(source: source, endpoint: slot.pipelineMachine.activeEndpoint)
        stopSlot(slotID, token: token, reason: reason)
    }

    public func retryFailedWorkload(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .workloadFailed(let runID, _, let reason, let afterBootstrap) = slot.pipelineMachine.state else { return }
        if reason != .driveMountTimedOut {
            guard slot.draftConfig.isExtraLlamaArgsValid else { return }
            if var exec = slot.activeExecutionConfig {
                exec.contextLength = slot.draftConfig.contextLength
                exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
                slot.activeExecutionConfig = exec
            }
        }
        slot.lastErrorDetails = nil
        HimalayaHaptics.tap()
        if reason == .driveMountTimedOut {
            logCompute(.info, "[\(slot.displayAlias)] Retrying Google Drive mount from workloadFailed (run=\(runID), afterBootstrap=\(afterBootstrap))")
            applyPipelineEffects(slot.pipelineMachine.transition(.retryDriveMount(runID: runID)), for: slot)
        } else {
            logCompute(.info, "[\(slot.displayAlias)] Retrying workload bootstrap from workloadFailed (run=\(runID))")
            applyPipelineEffects(slot.pipelineMachine.transition(.retryBootstrap(runID: runID)), for: slot)
        }
    }

    public func skipDriveAndRetryBootstrap(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .workloadFailed(let runID, _, let reason, let afterBootstrap) = slot.pipelineMachine.state else { return }
        if reason == .driveMountTimedOut {
            if !afterBootstrap {
                guard slot.draftConfig.isExtraLlamaArgsValid else { return }
                if var exec = slot.activeExecutionConfig {
                    exec.contextLength = slot.draftConfig.contextLength
                    exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
                    slot.activeExecutionConfig = exec
                }
            }
            slot.lastErrorDetails = nil
            slot.activeDriveChallenge = nil
            dismissSystemDriveConsentNotificationIfNeeded(for: slot)
            _ = transitionDriveConsent(.skipDrive, for: slot)
            HimalayaHaptics.tap()
            logCompute(.info, "[\(slot.displayAlias)] Skipping Google Drive after timeout (run=\(runID), afterBootstrap=\(afterBootstrap)) -> \(afterBootstrap ? "exposing" : "bootstrapping")")
            applyPipelineEffects(slot.pipelineMachine.transition(.driveMountSkipped(runID: runID)), for: slot)
            return
        }
        guard slot.draftConfig.isExtraLlamaArgsValid else { return }
        if var exec = slot.activeExecutionConfig {
            exec.contextLength = slot.draftConfig.contextLength
            exec.extraLlamaArgs = slot.draftConfig.extraLlamaArgs
            slot.activeExecutionConfig = exec
        }
        slot.lastErrorDetails = nil
        HimalayaHaptics.tap()
        logCompute(.info, "[\(slot.displayAlias)] Retrying workload bootstrap from workloadFailed (run=\(runID))")
        applyPipelineEffects(slot.pipelineMachine.transition(.retryBootstrap(runID: runID)), for: slot)
    }

    public func resetFromTerminalState() {
        resetSlotFromTerminalState(selectedSlotID)
    }

    public func resetSlotFromTerminalState(_ slotID: ComputeSlotID) {
        withDeferredProjectionRefresh {
            guard let slot = slot(for: slotID) else { return }
            switch slot.pipelineMachine.state {
            case .receipt, .sessionLost, .failed, .handedOff:
                break
            default:
                return
            }
            cancelSniper(for: slotID)
            if case .handedOff(let ep, _, _) = slot.pipelineMachine.state {
                if slot.activeRunLease?.endpoint == ep { clearActiveRunLease(for: slot) }
                detachedManagedEndpoints.insert(ep)
            }
            slot.slotOperationEpoch &+= 1
            applyPipelineEffects(slot.pipelineMachine.transition(.resetToIdle), for: slot)
            clearActiveAllocationTelemetry(for: slot)
            _ = coordinator.completeStop(slotID: slot.id)
            syncCoordinatorOwnershipToPublished()
            slot.footerNotice = .none; slot.lastErrorDetails = nil; slot.lastSSHErrorDetails = nil; slot.lastCloudflareErrorDetails = nil
            slot.lastCloudflareFailureWasRateLimit = false; slot.cloudflareRateLimitCooldownUntil = nil
            slot.lastAllocationError = nil; slot.concurrencyLimit412Context = nil; slot.lastPreflightBlockedReason = nil; slot.wasAcquiredBySniper = false
            slot.isActiveRunExternalTakeover = false; slot.kernelHeartbeatPhase = .idle; slot.artifactSyncPhase = .idle
            slot.activeArtifactSyncLocalDirectoryPath = nil; slot.sessionSyncedArtifactsCount = 0; slot.sessionSyncedArtifactsBytes = 0
            stopMeterTimer(for: slot)
            reconcileSystemActivityAssertion()
        }
    }

    // MARK: - Unified GPU Sniper (Per-Slot Isolated)

    public func setImmediateAutoRetryEnabled(_ enabled: Bool) {
        immediateAutoRetryEnabled = enabled
        if !enabled && selectedSlot.sniperMachine.state.isActive { cancelSniper(for: selectedSlotID) }
    }

    public func updateSniperScheduleConfig(_ updated: SniperScheduleConfig) {
        var sanitized = updated
        sanitized.maxWindowAttempts = SniperScheduleConfig.clampWindowAttempts(updated.maxWindowAttempts)
        let oldConfig = sniperScheduleConfig
        sniperScheduleConfig = sanitized
        for slot in slots where slot.sniperMachine.state.isActive {
            if sanitized.cadence != oldConfig.cadence {
                applySniperEffects(transitionSniper(.updateCadence(sanitized.cadence, now: clockProvider(), jitterUnit: jitterUnitProvider()), for: slot), for: slot)
            }
            if sanitized.keepMacAwakeInWindow != oldConfig.keepMacAwakeInWindow {
                applySniperEffects(transitionSniper(.updateKeepMacAwake(sanitized.keepMacAwakeInWindow), for: slot), for: slot)
            }
        }
    }

    public func updateSniperCadence(_ cadence: SniperCadence) {
        var next = sniperScheduleConfig; next.cadence = cadence; updateSniperScheduleConfig(next)
    }

    private func validateSniperLaunchGate(for slot: ComputeSlotModel, confirmUnknownVRAM: Bool, pendingAction: ComputePendingUnknownVRAMAction) -> Bool {
        guard slot.draftConfig.isExtraLlamaArgsValid else { return false }
        let verdict = launchGateVerdict(for: slot.draftConfig, in: slot)
        switch verdict {
        case .blocked(let reason):
            switch reason { case .balanceUnknown, .networkOffline: return true; default: return false }
        case .requiresUnknownVRAMConfirmation where !confirmUnknownVRAM:
            slot.pendingUnknownVRAMAction = pendingAction
            pendingUnknownVRAMSlotID = slot.id
            presentSheet(.unknownVRAMConfirmation)
            return false
        case .ready, .requiresUnknownVRAMConfirmation:
            slot.sniperConfirmedUnknownVRAM = confirmUnknownVRAM || verdict.requiresConfirmation
            return true
        }
    }

    public func startWindowedSniper(confirmUnknownVRAM: Bool = false) {
        let targetID = confirmUnknownVRAM ? (pendingUnknownVRAMSlotID ?? selectedSlotID) : selectedSlotID
        startWindowedSniper(for: targetID, confirmUnknownVRAM: confirmUnknownVRAM)
    }

    public func startWindowedSniper(for slotID: ComputeSlotID, confirmUnknownVRAM: Bool = false) {
        guard let slot = slot(for: slotID), !slot.pipelineMachine.isBusy else { return }
        commitPortDraft(for: slotID)
        guard validateSniperLaunchGate(for: slot, confirmUnknownVRAM: confirmUnknownVRAM, pendingAction: .startWindowedSniper) else { return }
        let candidates = compatibleSniperLadder(for: slotID)
        guard !candidates.isEmpty else { return }
        sniperScheduleConfig.enabled = true
        slot.lastErrorDetails = nil; slot.lastAllocationError = nil; slot.concurrencyLimit412Context = nil; slot.lastPreflightBlockedReason = nil
        slot.footerNotice = .none; slot.wasAcquiredBySniper = false
        if slot.id == selectedSlotID { sendUXEvent(.closePopover) }
        _ = coordinator.armSniper(slotID: slot.id, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow, accountID: effectiveAccountID(for: slot))
        applySniperEffects(transitionSniper(.startWindowed(
            schedule: sniperScheduleConfig.schedule, cadence: sniperScheduleConfig.cadence, candidates: candidates,
            maxAttempts: sniperScheduleConfig.maxWindowAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
            pipelineBusy: slot.pipelineMachine.isBusy, now: clockProvider(), calendar: calendar
        ), for: slot), for: slot)
        schedulePersistState()
        logCompute(.info, "[\(slot.displayAlias)] Armed scheduled GPU sniper window (\(sniperScheduleConfig.schedule.startMinute)-\(sniperScheduleConfig.schedule.endMinute), recurrence=\(sniperScheduleConfig.schedule.recurrence.rawValue), cadence=\(sniperScheduleConfig.cadence.rawValue), candidates=\(candidates.map(\.accelerator.cliFlagValue).joined(separator: "->")))")
    }

    public func startImmediateSniper(confirmUnknownVRAM: Bool = false) {
        let targetID = confirmUnknownVRAM ? (pendingUnknownVRAMSlotID ?? selectedSlotID) : selectedSlotID
        startImmediateSniper(for: targetID, confirmUnknownVRAM: confirmUnknownVRAM)
    }

    public func startImmediateSniper(for slotID: ComputeSlotID, confirmUnknownVRAM: Bool = false) {
        guard let slot = slot(for: slotID), !slot.pipelineMachine.isBusy else { return }
        // UX P0-2: Refuse immediate auto-sniper when failure is a likely single-account HTTP 412 concurrency cap.
        if slot.concurrencyLimit412Context?.isLikelyConcurrencyLimit == true { return }
        if case .failed(let reason) = slot.pipelineMachine.state, !reason.supportsAutoRetry { return }
        guard validateSniperLaunchGate(for: slot, confirmUnknownVRAM: confirmUnknownVRAM, pendingAction: .startImmediateSniper) else { return }
        immediateAutoRetryEnabled = true
        _ = coordinator.armSniper(slotID: slot.id, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow, accountID: effectiveAccountID(for: slot))
        applySniperEffects(transitionSniper(.startImmediate(
            cadence: sniperScheduleConfig.cadence, candidates: compatibleSniperLadder(for: slotID),
            maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow,
            now: clockProvider(), jitterUnit: jitterUnitProvider(), pipelineBusy: slot.pipelineMachine.isBusy
        ), for: slot), for: slot)
        logCompute(.info, "[\(slot.displayAlias)] Started immediate GPU sniper cadence=\(sniperScheduleConfig.cadence.rawValue) (max \(ComputeSniperMachine.defaultImmediateMaxAttempts) attempts)")
    }

    public func triggerSniperNow(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard slot.sniperMachine.state.isWaiting, !slot.pipelineMachine.isBusy else { return }
        logCompute(.info, "[\(slot.displayAlias)] Manual sniper probe requested (attempt=\(slot.sniperMachine.state.currentAttempt)/\(slot.sniperMachine.state.maxAttempts), remaining=\(slot.sniperMachine.state.remainingSeconds)s)")
        applySniperEffects(transitionSniper(.triggerNow(now: clockProvider(), pipelineBusy: slot.pipelineMachine.isBusy, calendar: calendar), for: slot), for: slot)
    }

    public func cancelSniper(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        slot.tasks.cancel(.sniperTick)
        slot.telemetry.sniperRemainingSeconds = 0
        if slot.sniperWaitTotalSeconds != 0 { slot.sniperWaitTotalSeconds = 0 }
        guard slot.sniperMachine.state != .idle else { return }
        let wasArmed = slot.sniperMachine.state.isArmed
        let wasProbing = slot.sniperMachine.state.isProbing
        applySniperEffects(transitionSniper(.cancel, for: slot), for: slot)
        if wasProbing && lastGlobalSniperProbeSlotID == slot.id {
            lastGlobalSniperProbeSettledAt = clockProvider()
        }
        if case .stopped = slot.sniperMachine.state {
            applySniperEffects(transitionSniper(.dismissToIdle, for: slot), for: slot)
        }
        _ = syncSlotIntoCoordinator(slot)
        reconcileSystemActivityAssertion()
        if wasArmed { schedulePersistState() }
    }

    public func dismissStoppedSniperToIdle(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .stopped = slot.sniperMachine.state else { return }
        applySniperEffects(transitionSniper(.dismissToIdle, for: slot), for: slot)
    }

    public func reconcileSniperClock(now: Date? = nil) {
        reconcileSniperClock(for: selectedSlotID, now: now)
    }

    public func reconcileSniperClock(for slotID: ComputeSlotID, now: Date? = nil) {
        guard let slot = slot(for: slotID), slot.sniperMachine.state.isActive else { return }
        let effectiveNow = now ?? clockProvider()
        let effectiveBusy = slot.pipelineMachine.isBusy || isOtherSlotHoldingGlobalSniperPace(excluding: slot.id, now: effectiveNow)
        applySniperEffects(transitionSniper(.reconcileClock(generation: nil, now: effectiveNow, pipelineBusy: effectiveBusy, calendar: calendar), for: slot), for: slot)
    }

    /// Serializes automatic Sniper probes across slots sharing the same host IP and enforces a
    /// quiet spacing window between different slots without affecting single-slot timing.
    private func isOtherSlotHoldingGlobalSniperPace(excluding slotID: ComputeSlotID, now: Date) -> Bool {
        if slots.contains(where: { $0.id != slotID && $0.sniperMachine.state.isProbing }) {
            return true
        }
        guard let lastSlotID = lastGlobalSniperProbeSlotID, lastSlotID != slotID else { return false }
        let minSpacing = Self.multiSlotSniperMinSpacingSeconds
        if let settled = lastGlobalSniperProbeSettledAt {
            let elapsed = now.timeIntervalSince(settled)
            if elapsed >= 0 && elapsed < minSpacing { return true }
        }
        if let started = lastGlobalSniperProbeStartedAt {
            let elapsed = now.timeIntervalSince(started)
            if elapsed >= 0 && elapsed < minSpacing { return true }
        }
        return false
    }

    // MARK: - Error Presentation & Channel Controls

    public func resolvedFailureErrorPresentation(for reason: ColabPipelineFailureReason, l10n: L10n) -> (summary: String, details: String?) {
        resolvedFailureErrorPresentation(for: reason, in: selectedSlot, l10n: l10n)
    }

    private func resolvedFailureErrorPresentation(for reason: ColabPipelineFailureReason, in slot: ComputeSlotModel, l10n: L10n) -> (summary: String, details: String?) {
        if case .stopUnverified = reason {
            let raw = slot.lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (l10n.computeStopUnverifiedSummary, (raw != nil && !raw!.isEmpty && raw != l10n.computeStopUnverifiedSummary) ? raw : nil)
        }
        guard let raw = slot.lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            if reason == .driveMountTimedOut {
                return (l10n.computeDriveTimedOutErrorSummary, nil)
            }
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
        for raw in [selectedSlot.lastSSHErrorDetails, selectedSlot.lastCloudflareErrorDetails].compactMap({ $0 }) {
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
        resolvedChannelUnavailableErrorDetails(for: selectedSlot, l10n: l10n)
    }

    private func resolvedChannelUnavailableErrorDetails(for slot: ComputeSlotModel, l10n: L10n) -> String? {
        var sections: [String] = []
        if let sshErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.lastSSHErrorDetails) { sections.append("[\(l10n.computeChannelSSHLabel)]\n\(sshErr)") }
        if let cfErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.lastCloudflareErrorDetails) { sections.append("[\(l10n.computeChannelCloudflareLabel)]\n\(cfErr)") }
        if sections.isEmpty, let fallback = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.lastErrorDetails) { sections.append(fallback) }
        return sections.isEmpty ? nil : ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(sections.joined(separator: "\n\n"))
    }

    public func resolvedSniperReasonShort(for reason: ColabPipelineFailureReason?, backoff: ComputeSniperMachine.BackoffReason?, l10n: L10n) -> String {
        if case .allocationCapacity503 = selectedSlot.lastAllocationError { return l10n.computeAutoRetryNoStockShort }
        if case .gatewayTimeout502_504 = selectedSlot.lastAllocationError { return l10n.computeAutoRetryNoStockShort }
        if let backoff { return l10n.computeSniperBackoffReasonLabel(backoff) }
        if let reason {
            let summary = resolvedFailureErrorPresentation(for: reason, in: selectedSlot, l10n: l10n).summary
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。.,，")))
            if !summary.isEmpty && summary != l10n.computeFailedTitle { return summary }
        }
        return l10n.computeAutoRetryNoStockShort
    }

    private func clearActiveAllocationTelemetry(for slot: ComputeSlotModel) {
        slot.activeAllocationAccelerator = nil; slot.activeMeasuredVRAMGB = nil; slot.activeExecutionConfig = nil
        slot.activeRuntimeRegion = nil; slot.activeMeasuredTokPerSec = nil; slot.activeActualContextWindow = nil; slot.activeMMProjFile = nil
        slot.activeRemoteAuth = nil; slot.activeRemoteDisplayName = nil; slot.localOwnedLeaseEpoch = nil
        slot.activeRemoteServingPort = nil
        slot.burnRateCalibrationBaseline = nil; slot.pendingAllocationNotebookHash = nil
        slot.isActiveRunHimalayaManagedShuttle = false; slot.pendingAttachRemoteSwapdAlive = false; slot.pendingAttachRemoteSwapTarget = nil; slot.pendingReattachForceClaim = false
        slot.pendingColdStartReattach = nil; slot.pendingReattachWorkloadReconcileRunID = nil
        slot.isShuttleActionInFlight = false
        slot.activeRunAccountID = nil; slot.pendingReleaseToken = nil; slot.pendingStopClearsCodingAgents = false
        slot.usageSnapshotBilledBaselineCU = 0.0
        slot.isBalanceFloorWarningActive = false; slot.localPortInUseRetryCount = 0
        slot.consecutiveSSH429Count = 0; slot.needsRemoteSSHReapBeforeNextOpen = false; slot.lastRemoteSSHReapAt = nil
        slot.activeRunMaxRunMinutesOverride = nil; slot.activeRunInitialMaxRunMinutes = nil; slot.activeRunOriginatesFromSniper = false
        slot.activeTakeoverOriginSession = nil; slot.lastPublishedCodingAgentDescriptor = nil; slot.inFlightCodingAgentDescriptor = nil
        slot.cancelledAllocationLateResult = nil
        slot.tasks.cancel(.backgroundTunnelReconnect); slot.tasks.cancel(.reattachReconcile)
        slot.tasks.cancel(.guardShutdownFence); slot.tasks.cancel(.shuttleAction); slot.tasks.cancel(.wakeOwnerInspect)
        slot.tasks.cancel(.verify404)
        slot.renewalPhase = .idle; slot.tasks.cancel(.renewalConfirm); slot.tasks.cancel(.extendWatchdog)
        slot.artifactSyncPhase = .idle; slot.isArtifactSyncInFlight = false
        abortModelSwapForPipelineExit(for: slot)
    }

    public func rerunAfterSessionLost(for slotID: ComputeSlotID? = nil) {
        let targetID = slotID ?? selectedSlotID
        resetSlotFromTerminalState(targetID)
        requestStartRun(for: targetID)
    }

    public func scanAndReattachAfterSessionLost(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .sessionLost = slot.pipelineMachine.state else { return }
        let preservedLease = slot.activeRunLease
        resetSlotFromTerminalState(slot.id)
        if let lease = preservedLease, lease.isValid {
            slot.activeRunLease = lease
            scheduleLeaseRecovery(for: slot, lease: lease)
        } else {
            refreshUsageAndSessions()
        }
    }

    private func openOrTransitionTunnel(
        for slot: ComputeSlotModel,
        endpoint: String,
        runID: UInt64,
        enableSSH: Bool,
        enableCF: Bool,
        whenActive: () -> [ColabTunnelMachine.Effect]
    ) {
        switch slot.tunnelMachine.state {
        case .active:
            applyTunnelEffects(whenActive(), for: slot, pipelineRunID: runID)
        case .disconnected, .lockedClosed, .sessionLost:
            applyTunnelEffects(slot.tunnelMachine.transition(.resetForNewSession), for: slot, pipelineRunID: runID)
            applyTunnelEffects(slot.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: enableSSH, enableCloudflare: enableCF)), for: slot, pipelineRunID: runID)
        }
    }

    public func forceReconnectNow(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !isTerminating, slot.pipelineMachine.activeRunID > 0, let endpoint = slot.pipelineMachine.activeEndpoint else { return }
        let runID = slot.pipelineMachine.activeRunID
        slot.lastSSHErrorDetails = nil; slot.lastErrorDetails = nil
        slot.localPortInUseRetryCount = 0
        if slot.consecutiveSSH429Count >= 1 || slot.needsRemoteSSHReapBeforeNextOpen {
            slot.needsRemoteSSHReapBeforeNextOpen = true
            slot.lastRemoteSSHReapAt = nil
        } else {
            slot.needsRemoteSSHReapBeforeNextOpen = false
        }
        slot.consecutiveSSH429Count = 0
        slot.tasks.cancel(.backgroundTunnelReconnect)
        recordTimelineMilestone(for: slot, stage: "user_force_reconnect", detail: "endpoint=\(endpoint)")
        let hasBusySibling = slots.contains { other in
            other.id != slot.id && (other.pipelineMachine.isBusy || other.sniperMachine.state.isActive)
        }
        if !hasBusySibling {
            Task { [backend] in await backend.resetAssignWorkerPool() }
        }
        _ = reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
        if case .ready = slot.pipelineMachine.state, slot.tunnelMachine.isCloudflareActive {
            openOrTransitionTunnel(for: slot, endpoint: endpoint, runID: runID, enableSSH: true, enableCF: false) {
                slot.tunnelMachine.transition(.forceReconnectNow)
            }
            return
        }
        if case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
           let coldStart = slot.pendingColdStartReattach,
           coldStart.matches(runID: curRun, endpoint: curEP)
        {
            slot.tasks.cancel(.wakeOwnerInspect)
            scheduleColdStartReattachBackgroundReconnect(
                for: slot,
                runID: curRun,
                endpoint: curEP,
                origin: coldStart.origin,
                forceClaim: coldStart.forceClaim,
                resolvedAccelerator: coldStart.resolvedAccelerator,
                persistedLease: coldStart.persistedLease,
                attempt: 1,
                immediate: true
            )
            return
        }
        switch slot.pipelineMachine.state {
        case .channelUnavailable, .recoveringTunnel, .ready, .exposing, .reattaching:
            applyPipelineEffects(slot.pipelineMachine.transition(.forceReconnectNow(runID: runID)), for: slot)
        default:
            break
        }
    }

    public func retrySSHChannel(for slotID: ComputeSlotID? = nil) {
        forceReconnectNow(for: slotID)
    }

    public func retryOrEnableCloudflareChannel(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !isTerminating, slot.pipelineMachine.isRunning, let endpoint = slot.pipelineMachine.activeEndpoint else { return }
        let cooldownRemaining = cloudflareRateLimitRemainingSeconds(for: slot)
        if cooldownRemaining > 0 {
            HimalayaToastCenter.shared.show(
                l10nProvider().computeCloudflare429CooldownToast(seconds: cooldownRemaining),
                tone: .warning,
                deduplicationKey: "compute.cf.429.cooldown"
            )
            HimalayaHaptics.tap()
            return
        }
        slot.lastCloudflareErrorDetails = nil
        slot.lastCloudflareFailureWasRateLimit = false
        slot.cloudflareRateLimitCooldownUntil = nil
        recordTimelineMilestone(for: slot, stage: "user_retry_cloudflare", detail: "endpoint=\(endpoint) mode=\(hasCFToken ? "named" : "quick")")
        openOrTransitionTunnel(for: slot, endpoint: endpoint, runID: slot.pipelineMachine.activeRunID, enableSSH: false, enableCF: true) {
            var combined: [ColabTunnelMachine.Effect] = []
            if case .active(_, _, let cf) = slot.tunnelMachine.state, cf == .active || cf == .starting {
                combined.append(contentsOf: slot.tunnelMachine.transition(.closeCloudflare))
            }
            combined.append(contentsOf: slot.tunnelMachine.transition(.requestCloudflareEnable))
            return combined
        }
    }

    public func retryAllChannels(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .channelUnavailable = slot.pipelineMachine.state else { return }
        let cfInCooldown = cloudflareRateLimitRemainingSeconds(for: slot) > 0
        let shouldRetryCF: Bool = switch slot.tunnelMachine.state.cloudflarePhase {
        case .failed, .expired: !cfInCooldown
        case .disabled: slot.effectiveExecutionConfig.enableCloudflareTunnel && !cfInCooldown
        case .starting, .active: false
        }
        if shouldRetryCF {
            slot.lastCloudflareErrorDetails = nil
            slot.lastCloudflareFailureWasRateLimit = false
            slot.cloudflareRateLimitCooldownUntil = nil
        }
        let isUnverifiedColdStart: Bool = if case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
            let pending = slot.pendingColdStartReattach, pending.matches(runID: curRun, endpoint: curEP) { true } else { false }
        forceReconnectNow(for: slot.id)
        if shouldRetryCF, !isUnverifiedColdStart,
           let endpoint = slot.pipelineMachine.activeEndpoint,
           slot.pipelineMachine.activeRunID > 0 {
            openOrTransitionTunnel(for: slot, endpoint: endpoint, runID: slot.pipelineMachine.activeRunID, enableSSH: false, enableCF: true) {
                slot.tunnelMachine.transition(.requestCloudflareEnable)
            }
        }
    }

    public func simulateTunnelDropForActiveRun(manual: Bool = false) {
        simulateTunnelDropForSlot(selectedSlotID, manual: manual)
    }

    public func simulateTunnelDropForSlot(_ slotID: ComputeSlotID, manual: Bool = false) {
        guard let slot = slot(for: slotID) else { return }
        let runID = slot.pipelineMachine.activeRunID
        guard runID != 0 else { return }
        if slot.tunnelMachine.isSSHConnected {
            let ev: ColabTunnelMachine.Event = manual ? .requestManualReconnect : .connectionDropped(generation: slot.tunnelMachine.activeGeneration)
            applyTunnelEffects(slot.tunnelMachine.transition(ev), for: slot, pipelineRunID: runID)
        } else if !slot.tunnelMachine.isCloudflareActive {
            applyPipelineEffects(slot.pipelineMachine.transition(.tunnelDropped(runID: runID, manual: manual)), for: slot)
        }
    }

    public func extendActiveSessionWatchdog(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard slot.pipelineMachine.isRunning, slot.watchdogDeadlineAt != nil, effectiveActiveMaxRunMinutes(for: slot) > 0,
              let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName, slot.renewalPhase != .renewing else { return }
        slot.renewalPhase = .renewing
        let expectedRunID = slot.pipelineMachine.activeRunID
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.extendWatchdog, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            do {
                try await self.backend.extendWatchdogDeadline(accountID: accountID, sessionName: sessionName, additionalSeconds: 7200)
                guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == expectedRunID else { return }
                slot.watchdogDeadlineAt = (slot.watchdogDeadlineAt ?? Date()).addingTimeInterval(7200)
                slot.renewalPhase = .confirmed
                HimalayaHaptics.success()
                slot.tasks.after(.renewalConfirm, ms: 1600) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == expectedRunID else { return }
                    slot.renewalPhase = .idle
                }
            } catch {
                guard self.isSlotLive(slot), slot.pipelineMachine.activeRunID == expectedRunID else { return }
                slot.renewalPhase = .idle
            }
        })
    }

    public func closeActivePublicExposure(expired: Bool = false, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        let accountID = effectiveAccountID(for: slot), sessionName = slot.activeSessionName
        let cfGen = slot.tunnelMachine.activeCloudflareGeneration
        let event: ColabTunnelMachine.Event = expired ? .cloudflareExpired(generation: cfGen > 0 ? cfGen : nil) : .closeCloudflare
        recordTimelineMilestone(for: slot, stage: expired ? "cloudflare_expired" : "user_close_cloudflare")
        let tunnelEffects = slot.tunnelMachine.transition(event)
        applyTunnelEffects(tunnelEffects, for: slot)
        slot.tasks.cancel(.cloudflareExposure)
        slot.activePublicExposure = nil
        if !tunnelEffects.contains(.closeCloudflareTunnel), let accountID, let sessionName {
            Task { [backend] in await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
        }
    }

    // MARK: - Drive Consent & External Billing Banner Actions

    public func openDriveAuthorizationURL() {
        guard let url = selectedSlot.activeDriveChallenge?.authorizationURL else { return }
        logCompute(.info, "[\(selectedSlot.displayAlias)] User opened Google Drive authorization page in browser")
        NSWorkspace.shared.open(url)
    }
    public func confirmDriveConsentAuthorized() { applyDriveConsentEffects(transitionDriveConsent(.userConfirmedConsent, for: selectedSlot), for: selectedSlot) }
    public func renewDriveConsentLink() { applyDriveConsentEffects(transitionDriveConsent(.renewAuthLink, for: selectedSlot), for: selectedSlot) }
    public func skipDriveConsentAndContinue() { applyDriveConsentEffects(transitionDriveConsent(.skipDrive, for: selectedSlot), for: selectedSlot) }
    public func toggleExternalBannerExpanded() { applyOrphanEffects(orphanBannerMachine.transition(.toggleExpanded)) }

    public func retryExternalSessionScan() {
        guard !accounts.isEmpty else { return }
        Task { [weak self] in await self?.refreshAllAccountsUsageAndSessions() }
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

    /// Takes over an unmanaged external Colab session.
    /// NEVER blocked by sibling `isPipelineBusy`: uses the selected slot if idle, or automatically allocates a new slot if busy.
    public func requestTakeoverExternalSession(endpoint: String) {
        guard coordinator.ownerSlotID(forEndpoint: endpoint) == nil else { return }
        let selectedIsCleanIdle = (selectedSlot.pipelineMachine.state == .idle
            && !selectedSlot.sniperMachine.state.isActive
            && selectedSlot.activeRunLease == nil
            && coordinator.slot(for: selectedSlotID)?.endpoint == nil)
        if !selectedIsCleanIdle {
            pendingExternalTakeoverForceNewSlotEndpoints.insert(endpoint)
        } else {
            pendingExternalTakeoverForceNewSlotEndpoints.remove(endpoint)
        }
        applyOrphanEffects(orphanBannerMachine.transition(.requestAttach(endpoint: endpoint, pipelineBusy: false)))
    }

    /// Explicitly takes over an unmanaged external Colab session as a dedicated new slot,
    /// NEVER blocked by sibling slots being busy/running.
    public func takeoverExternalSessionAsNewSlot(endpoint: String) {
        guard coordinator.ownerSlotID(forEndpoint: endpoint) == nil else { return }
        pendingExternalTakeoverForceNewSlotEndpoints.insert(endpoint)
        if orphanBannerMachine.rowPhase(for: endpoint) != nil {
            applyOrphanEffects(orphanBannerMachine.transition(.requestAttach(endpoint: endpoint, pipelineBusy: false)))
        } else {
            launchExternalTakeover(endpoint: endpoint, forceNewSlot: true)
        }
    }

    private func launchExternalTakeover(endpoint: String, forceNewSlot: Bool) {
        guard coordinator.ownerSlotID(forEndpoint: endpoint) == nil else { return }
        let extSession = externalSessionsByEndpoint[endpoint]
            ?? serverSessionsByAccount.values.joined().first(where: { $0.endpoint == endpoint })
            ?? managedSessionCacheByEndpoint[endpoint]
        let extAccountID = extSession?.accountID.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? activeAccount?.id
        let extAccelerator = extSession?.accelerator

        let targetSlot: ComputeSlotModel
        let selectedCanReuse = !forceNewSlot
            && selectedSlot.pipelineMachine.state == .idle
            && !selectedSlot.sniperMachine.state.isActive
            && selectedSlot.activeRunLease == nil
            && coordinator.slot(for: selectedSlotID)?.endpoint == nil

        if selectedCanReuse {
            targetSlot = selectedSlot
            if let extAccountID {
                _ = coordinator.updateIdleSlotConfiguration(
                    slotID: targetSlot.id,
                    accountID: .some(extAccountID),
                    excludingPorts: runtimeExtraOccupiedPorts(excluding: targetSlot.id)
                )
                targetSlot.boundAccountID = extAccountID
            }
        } else {
            switch createSlot(recipe: .llm, accelerator: extAccelerator, accountID: extAccountID, select: true) {
            case .success(let created):
                targetSlot = created
            case .failure(let err):
                logCompute(.warning, "Failed to allocate new slot for external takeover \(endpoint): \(err)")
                let gen = orphanBannerMachine.attachGeneration
                applyOrphanEffects(orphanBannerMachine.transition(.attachCancelledOrFailed(endpoint: endpoint, generation: gen > 0 ? gen : nil)))
                return
            }
        }

        targetSlot.activeRunAccountID = extAccountID
        targetSlot.activeTakeoverOriginSession = extSession
        if let extSession {
            externalSessionsByEndpoint[endpoint] = extSession
        }
        let attachResult = coordinator.attachEndpoint(
            endpoint,
            to: targetSlot.id,
            phase: .starting,
            accountID: extAccountID,
            accelerator: extAccelerator ?? targetSlot.draftConfig.accelerator
        )
        guard case .success = attachResult else {
            let gen = orphanBannerMachine.attachGeneration
            applyOrphanEffects(orphanBannerMachine.transition(.attachCancelledOrFailed(endpoint: endpoint, generation: gen > 0 ? gen : nil)))
            return
        }
        // P2-5(c): Once re-taken over, the endpoint is actively managed again and must not stay detached.
        detachedManagedEndpoints.remove(endpoint)
        applyPipelineEffects(targetSlot.pipelineMachine.transition(.startReattach(endpoint: endpoint, origin: .externalTakeover)), for: targetSlot)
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
        let ev: ComputePreflightCheckMachine.Event = preflightCheckMachine.isChecking ? .cancelCheckAll : .startCheckAll
        applyCheckEffects(preflightCheckMachine.transition(ev))
    }

    private func triggerConfigCheckRefreshIfIdle() {
        guard !preflightCheckMachine.isChecking else { return }
        applyCheckEffects(preflightCheckMachine.transition(.startCheckAll))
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

    /// UX P1-5: Switches the default Google account inline (no modal friction) with truth-backed hitstop,
    /// falling back to the confirmation sheet ONLY when unbound armed sniper slots would be cancelled.
    public func switchDefaultAccountInline(to accountID: String) {
        guard let account = accounts.first(where: { $0.id == accountID }) else { return }
        guard !account.isActive, switchingDefaultAccountID != account.id else { return }
        if !unboundArmedSniperSlotsAffectingDefaultSwitch().isEmpty {
            presentSheet(.switchAccount(account))
            return
        }
        defaultAccountInlineSwitchGeneration &+= 1
        let gen = defaultAccountInlineSwitchGeneration
        switchingDefaultAccountID = account.id
        defaultAccountSwitchConfirmedID = nil
        configCenterInlineError = nil
        let backendRef = backend
        tasks.set(.defaultAccountInlineSwitch, task: Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.defaultAccountInlineSwitchGeneration == gen {
                    self.switchingDefaultAccountID = nil
                }
            }
            do {
                try await backendRef.switchActiveAccount(accountID: account.id)
                let refreshed = try? await backendRef.listAccounts()
                guard !Task.isCancelled, self.defaultAccountInlineSwitchGeneration == gen else { return }
                if let refreshed { self.accounts = refreshed }
                self.completedInitialSessionScanAccounts.remove(account.id)
                self.failedSessionScanAccounts.remove(account.id)
                self.invalidateCheckItem(.account)
                HimalayaHaptics.success()
                self.defaultAccountSwitchConfirmedID = account.id
                self.tasks.after(.defaultAccountSwitchHitstop, ms: 1200) { [weak self] in
                    if self?.defaultAccountSwitchConfirmedID == account.id {
                        self?.defaultAccountSwitchConfirmedID = nil
                    }
                }
                await self.refreshUsageAndSessions(for: account.id)
                self.triggerConfigCheckRefreshIfIdle()
            } catch {
                guard !Task.isCancelled, self.defaultAccountInlineSwitchGeneration == gen else { return }
                self.configCenterInlineError = self.makeInlineError(for: error)
                self.logCompute(.warning, "Inline switch default account failed: \(error)")
            }
        })
    }

    private func clearDefaultAccountInlineSwitchState() {
        defaultAccountInlineSwitchGeneration &+= 1
        tasks.cancel(.defaultAccountInlineSwitch)
        tasks.cancel(.defaultAccountSwitchHitstop)
        if switchingDefaultAccountID != nil { switchingDefaultAccountID = nil }
        if defaultAccountSwitchConfirmedID != nil { defaultAccountSwitchConfirmedID = nil }
    }

    public func confirmSwitchAccount(_ account: ComputeAccountSummary) {
        clearDefaultAccountInlineSwitchState()
        // Multi-slot unlock: warm workers use isolated per-account `--account-id` slots, so switching the
        // global default account NEVER interrupts running slots or explicitly-bound slots' armed snipers.
        for slot in slots where !slot.pipelineMachine.isBusy && slot.boundAccountID == nil {
            if slot.sniperMachine.state.isActive || slot.id == selectedSlotID {
                invalidateSniperOnDraftChange(for: slot, resetUnknownVRAMConfirmation: false)
            }
        }
        let backendRef = backend
        runConfigSheetAction(logLabel: "Switch account", operation: {
            try await backendRef.switchActiveAccount(accountID: account.id); return try? await backendRef.listAccounts()
        }) { [weak self] refreshed in
            guard let self else { return }
            if let refreshed { self.accounts = refreshed }
            self.completedInitialSessionScanAccounts.remove(account.id)
            self.failedSessionScanAccounts.remove(account.id)
            self.invalidateCheckItem(.account)
            await self.refreshUsageAndSessions(for: account.id)
        }
    }

    public func confirmRemoveAccount(_ account: ComputeAccountSummary) {
        let hasBlockingSlot = hasActiveLeaseOrBillingSlot(forAccount: account.id) || !activeBlockingSlotTabs(forAccount: account.id).isEmpty
        guard !hasBlockingSlot else {
            configSheetActionPhase = .failed(summary: l10nProvider().computeAccountRemoveBusyError, details: nil)
            logCompute(.warning, "Rejected account removal while active slot or lease exists for account \(account.id)"); return
        }
        clearDefaultAccountInlineSwitchState()
        for slot in slots where !slot.pipelineMachine.isBusy
            && (slot.boundAccountID == account.id || (slot.boundAccountID == nil && (effectiveAccountID(for: slot) == account.id || slot.id == selectedSlotID)))
        {
            if slot.sniperMachine.state.isActive {
                invalidateSniperOnDraftChange(for: slot, resetUnknownVRAMConfirmation: false)
            }
        }
        let backendRef = backend
        let matchingLease = slots.compactMap(\.activeRunLease).first(where: { $0.accountID == account.id && $0.isValid })
        runConfigSheetAction(logLabel: "Remove account", operation: {
            try await backendRef.removeAccount(accountID: account.id, activeLease: matchingLease); return (try? await backendRef.listAccounts()) ?? []
        }) { [weak self] refreshed in
            guard let self else { return }
            self.accounts = refreshed
            self.usageSnapshotByAccount.removeValue(forKey: account.id)
            self.serverSessionsByAccount.removeValue(forKey: account.id)
            self.completedInitialSessionScanAccounts.remove(account.id)
            self.failedSessionScanAccounts.remove(account.id)
            for s in self.slots {
                if s.coordinatorPhase == .idle {
                    if s.boundAccountID == account.id {
                        s.boundAccountID = nil
                        _ = self.coordinator.updateIdleSlotConfiguration(slotID: s.id, accountID: .some(nil), excludingPorts: self.runtimeExtraOccupiedPorts(excluding: s.id))
                    }
                    if s.activeRunAccountID == account.id {
                        s.activeRunAccountID = nil
                    }
                }
                if let ctx = s.concurrencyLimit412Context {
                    if ctx.accountID == account.id {
                        s.concurrencyLimit412Context = nil
                    } else if ctx.suggestedAlternateAccounts.contains(where: { $0.id == account.id }) {
                        s.concurrencyLimit412Context = ComputeSlot412DiagnosticContext(
                            accountID: ctx.accountID,
                            observedActiveAssignments: ctx.observedActiveAssignments,
                            localActiveSlotCountOnAccount: ctx.localActiveSlotCountOnAccount,
                            isLikelyConcurrencyLimit: ctx.isLikelyConcurrencyLimit,
                            suggestedAlternateAccounts: ctx.suggestedAlternateAccounts.filter { $0.id != account.id }
                        )
                    }
                }
            }
            // P1-7: Persist cleared `boundAccountID` / `activeRunAccountID` bindings immediately.
            self.schedulePersistState()
            self.reconcileAccountLeaseKeepers()
            self.invalidateCheckItem(.account)
            if !self.accounts.isEmpty {
                await self.refreshAllAccountsUsageAndSessions()
            } else {
                self.externalSessionsByEndpoint.removeAll()
                self.applyOrphanEffects(self.orphanBannerMachine.transition(.accountSignedOut))
            }
        }
    }

    private static func checkItem(for kind: ComputeSecretKind) -> ComputeCheckItemID? {
        switch kind {
        case .huggingFace: return .hfToken
        case .cloudflareTunnel, .larkWebhookURL, .larkWebhookSecret: return nil
        }
    }

    // MARK: - Lark / Feishu Webhook Push Notifications

    public func updateLarkWebhookConfig(_ updated: ColabLarkWebhookConfig) {
        guard larkWebhookConfig != updated else { return }
        larkWebhookConfig = updated
    }

    public func searchHFModelsDirectly(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        try await backend.searchHFModels(query: query, limit: limit)
    }

    public func triggerLarkWebhookTest() {
        larkWebhookTestGeneration &+= 1
        let gen = larkWebhookTestGeneration
        larkWebhookDeliveryPhase = .sending
        tasks.set(.larkWebhookTest, task: Task { [weak self] in
            guard let self else { return }
            let result = await self.sendLarkWebhookTest()
            guard !Task.isCancelled, self.larkWebhookTestGeneration == gen else { return }
            let now = self.clockProvider()
            switch result {
            case .success:
                self.larkWebhookDeliveryPhase = .succeeded(now)
            case .failure(let err):
                self.larkWebhookDeliveryPhase = .failed(now, err.localizedDescription)
            }
        })
    }

    public func sendLarkWebhookTest() async -> Result<Void, ColabLarkWebhookError> {
        let slot = selectedSlot
        let execConfig = slot.effectiveExecutionConfig
        let accountEmail = accountSummary(for: slot.id)?.email
        let modelName = modelSpec(for: execConfig)?.displayName ?? execConfig.customModelRepoID ?? execConfig.modelID
        let event = ColabLarkWebhookEvent(
            kind: .test,
            runID: 0,
            slotAlias: slot.displayAlias,
            accountEmail: accountEmail,
            accelerator: execConfig.accelerator,
            measuredVRAMGB: slot.activeMeasuredVRAMGB,
            runtimeRegion: slot.activeRuntimeRegion?.code,
            recipe: execConfig.recipe,
            modelDisplayName: modelName,
            wasAcquiredBySniper: false,
            localAccessURL: "http://127.0.0.1:\(execConfig.localPort)",
            publicAccessURL: slot.activePublicExposure?.publicURL.absoluteString,
            timestamp: clockProvider()
        )
        let result = await larkWebhookNotifier.send(
            event: event,
            config: larkWebhookConfig,
            bypassEnabledCheck: true
        )
        let now = clockProvider()
        switch result {
        case .success:
            larkWebhookDeliveryPhase = .succeeded(now)
            logCompute(.info, "Compute webhook test notification delivered (\(larkWebhookConfig.provider.rawValue))")
        case .failure(let err):
            larkWebhookDeliveryPhase = .failed(now, err.localizedDescription)
            logCompute(.warning, "Compute webhook test notification failed (\(larkWebhookConfig.provider.rawValue)): \(err.localizedDescription)")
        }
        return result
    }

    private func dispatchLarkWebhookIfEligible(
        for slot: ComputeSlotModel,
        runID: UInt64,
        kind: ColabLarkWebhookEventKind,
        eventSummary: String? = nil,
        detailMessage: String? = nil,
        durationSeconds: Int? = nil,
        costCU: Double? = nil,
        dedupDetailKey: String = ""
    ) {
        guard !isTerminating else { return }
        let configSnapshot = larkWebhookConfig
        let wasSniper = slot.wasAcquiredBySniper || slot.activeRunOriginatesFromSniper
        guard configSnapshot.shouldNotify(eventKind: kind, wasAcquiredBySniper: wasSniper) else { return }

        let execConfig = slot.effectiveExecutionConfig
        let accelerator = slot.activeAllocationAccelerator ?? execConfig.accelerator
        let accountEmail = accountSummary(for: slot.id)?.email
        let modelName = slot.activeRemoteDisplayName
            ?? modelSpec(for: execConfig)?.displayName
            ?? execConfig.customModelRepoID
            ?? execConfig.modelID
        let localURL: String? = (kind == .runtimeReady) ? "http://127.0.0.1:\(execConfig.localPort)" : nil
        let publicURL: String? = (kind == .runtimeReady) ? slot.activePublicExposure?.publicURL.absoluteString : nil
        let effectiveRunID: UInt64 = runID > 0 ? runID : slot.lastKnownRunID

        let event = ColabLarkWebhookEvent(
            kind: kind,
            runID: effectiveRunID,
            slotAlias: slot.displayAlias,
            accountEmail: accountEmail,
            accelerator: accelerator,
            measuredVRAMGB: slot.activeMeasuredVRAMGB,
            runtimeRegion: slot.activeRuntimeRegion?.code,
            recipe: execConfig.recipe,
            modelDisplayName: modelName,
            wasAcquiredBySniper: wasSniper,
            localAccessURL: localURL,
            publicAccessURL: publicURL,
            eventSummary: eventSummary,
            detailMessage: detailMessage,
            durationSeconds: durationSeconds,
            costCU: costCU,
            dedupDetailKey: dedupDetailKey,
            timestamp: clockProvider()
        )
        let key = event.dedupKey
        let notifier = larkWebhookNotifier
        let providerLabel = configSnapshot.provider.rawValue
        tasks.setKeyed(.larkWebhookDelivery(key), task: Task { [weak self] in
            let result = await notifier.send(event: event, config: configSnapshot)
            guard let self, !self.isTerminating, !Task.isCancelled else { return }
            let now = self.clockProvider()
            switch result {
            case .success:
                self.larkWebhookDeliveryPhase = .succeeded(now)
                self.logCompute(.info, "[\(slot.displayAlias)] Compute webhook pushed (provider=\(providerLabel), kind=\(kind.rawValue), sniper=\(wasSniper))")
            case .failure(let err):
                self.larkWebhookDeliveryPhase = .failed(now, err.localizedDescription)
                self.logCompute(.warning, "[\(slot.displayAlias)] Compute webhook failed (provider=\(providerLabel), kind=\(kind.rawValue)): \(err.localizedDescription)")
            }
        })
    }

    private func dispatchWebhookErrorIfNeeded(for slot: ComputeSlotModel) {
        guard !isTerminating else { return }
        switch slot.pipelineMachine.state {
        case .workloadFailed(let runID, _, let reason, _):
            let key = "workload-\(runID)-\(reason)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            let summary = resolvedFailureErrorPresentation(for: reason, in: slot, l10n: l10nProvider()).summary
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: runID,
                kind: .runtimeError,
                eventSummary: "\(summary)（GPU 仍保留计费）",
                detailMessage: slot.lastErrorDetails,
                dedupDetailKey: key
            )
        case .channelUnavailable(let runID, let ep):
            let key = "channel-\(runID)-\(ep)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: runID,
                kind: .runtimeError,
                eventSummary: l10nProvider().computeChannelUnavailableBannerTitle,
                detailMessage: slot.lastErrorDetails ?? "endpoint=\(ep)",
                dedupDetailKey: key
            )
        case .failed(let reason):
            // Suppress routine Sniper capacity/throttle retries so groups are never spammed.
            if slot.sniperMachine.state.isActive { return }
            if case .stopped(let stopReason) = slot.sniperMachine.state {
                dispatchWebhookForSniperStoppedIfNeeded(for: slot, stopReason: stopReason)
                return
            }
            let key = "pipeline-failed-\(slot.lastKnownRunID)-\(reason)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            let summary = resolvedFailureErrorPresentation(for: reason, in: slot, l10n: l10nProvider()).summary
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: slot.lastKnownRunID,
                kind: .runtimeError,
                eventSummary: summary,
                detailMessage: slot.lastErrorDetails,
                dedupDetailKey: key
            )
        case .idle, .preflight, .allocating, .ready, .receipt, .sessionLost:
            slot.lastNotifiedWebhookErrorKey = nil
        default:
            break
        }
    }

    private func dispatchWebhookForSniperStoppedIfNeeded(
        for slot: ComputeSlotModel,
        stopReason: ComputeSniperMachine.StopReason
    ) {
        guard !isTerminating else { return }
        switch stopReason {
        case .acquired, .cancelled:
            return
        case .exhausted(let attempts):
            let key = "sniper-exhausted-\(slot.lastObservedSniperGeneration)-\(attempts)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: slot.lastKnownRunID,
                kind: .runtimeError,
                eventSummary: "Sniper 自动抢卡已终止：达到最大尝试次数（\(attempts) 次）",
                detailMessage: slot.lastErrorDetails,
                dedupDetailKey: key
            )
        case .windowExpired(let attempts):
            let key = "sniper-window-expired-\(slot.lastObservedSniperGeneration)-\(attempts)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: slot.lastKnownRunID,
                kind: .runtimeError,
                eventSummary: "Sniper 抢卡时间窗口结束，未抢到可用 GPU（共尝试 \(attempts) 次）",
                detailMessage: slot.lastErrorDetails,
                dedupDetailKey: key
            )
        case .hardBlocked(let blockReason):
            let key = "sniper-blocked-\(slot.lastObservedSniperGeneration)-\(blockReason)"
            guard slot.lastNotifiedWebhookErrorKey != key else { return }
            slot.lastNotifiedWebhookErrorKey = key
            dispatchLarkWebhookIfEligible(
                for: slot,
                runID: slot.lastKnownRunID,
                kind: .runtimeError,
                eventSummary: "Sniper 自动抢卡遇阻终止（\(blockReason)）",
                detailMessage: slot.lastErrorDetails,
                dedupDetailKey: key
            )
        }
    }

    private static func sessionLostWebhookSummary(for reason: ColabSessionLostReason) -> String {
        switch reason {
        case .remoteNotFound404:
            return "Colab 远端实例已被回收或释放 (404)"
        case .tunnelReconnectExhausted:
            return "隧道重连次数耗尽，会话失联"
        case .proxyGuardBlockedAssign:
            return "代理守卫触发，会话中断"
        }
    }

    private static func autoStopReclaimWebhookSummary(for reason: ColabWindDownReason) -> String? {
        switch reason {
        case .idleTimeout:
            return "闲置超时，已自动停机回收"
        case .balanceFloorReached:
            return "余额触底保护，已自动停机回收"
        case .maxRunLimitReached:
            return "达到最大运行时长上限，已自动停机回收"
        case .manualStop, .errorCleanup:
            return nil
        }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) {
        tasks.cancelKeyed(.secretRemove(kind))
        let secretGen = (secretMutationGeneration[kind] ?? 0) &+ 1; secretMutationGeneration[kind] = secretGen
        let normalizedValue = Self.normalizeSecretInput(kind: kind, rawValue: value)
        if kind == .huggingFace { invalidateModelBrowserCache() }
        let backendRef = backend
        runConfigSheetAction(logLabel: "Save secret", operation: { try await backendRef.saveSecret(kind: kind, value: normalizedValue) }) { [weak self] meta in
            guard let self, self.secretMutationGeneration[kind] == secretGen else { return }
            self.secretMetadata[kind] = meta
            if let item = Self.checkItem(for: kind) { self.invalidateCheckItem(item) }
            if kind == .huggingFace { self.invalidateModelBrowserCache() }
            if kind == .cloudflareTunnel {
                for slot in self.slots {
                    slot.cloudflareRateLimitCooldownUntil = nil
                    slot.lastCloudflareFailureWasRateLimit = false
                }
            }
            if kind == .larkWebhookURL {
                self.larkWebhookDeliveryPhase = .idle
                if let detected = meta.detectedWebhookProvider, self.larkWebhookConfig.provider != detected {
                    self.larkWebhookConfig.provider = detected
                }
            }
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
                if let item = Self.checkItem(for: kind) {
                    self.invalidateCheckItem(item); self.triggerConfigCheckRefreshIfIdle()
                }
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
        guard let url = selectedSlot.activePublicExposure?.publicURL else { return }
        copyWithToast(url.absoluteString, toast: l10nProvider().copiedToast, key: "compute.copy.public")
    }
    public func copyConfigurationSummary() {
        let draft = selectedSlot.draftConfig
        let model = currentModelSpec?.displayName ?? draft.modelID
        let idleSummary = draft.idleShutdownMinutes <= 0 ? "never" : "\(draft.idleShutdownMinutes)m"
        copyWithToast("Recipe=\(draft.recipe.rawValue) GPU=\(draft.accelerator.cliFlagValue) Require80GB=\(draft.effectiveRequire80GB) Drive=\(draft.mountDrive) Model=\(model) Quant=\(draft.quantization.rawValue) Port=\(draft.localPort) Idle=\(idleSummary)", toast: l10nProvider().computeSummaryCopiedToast, key: "compute.copy.summary")
    }
    private func copyWithToast(_ text: String, toast: String, key: String) {
        copyToPasteboard(text); HimalayaToastCenter.shared.show(toast, tone: .success, deduplicationKey: key); HimalayaHaptics.tap()
    }
    private func copyToPasteboard(_ text: String) { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string) }

    private func recordTimelineMilestone(for slot: ComputeSlotModel, stage: String, detail: String? = nil) {
        let now = clockProvider()
        slot.diagnosticTimeline.append(ComputeDiagnosticTimelineEntry(timestamp: now, stage: stage, durationSeconds: slot.lastTimelineStageTimestamp.map { max(0.0, now.timeIntervalSince($0)) }, detail: ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(detail)))
        if slot.diagnosticTimeline.count > 80 { slot.diagnosticTimeline.removeFirst(slot.diagnosticTimeline.count - 80) }
        slot.lastTimelineStageTimestamp = now
    }

    public func buildDiagnosticBundle(l10n: L10n? = nil, for slotID: ComputeSlotID? = nil) -> String {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        let activeL10n = l10n ?? l10nProvider(), cfg = proxyHub.config, exec = slot.effectiveExecutionConfig
        let gpu = slot.activeAllocationAccelerator ?? exec.accelerator
        let execSpec = modelSpec(for: exec)
        let modelName = execSpec?.displayName ?? exec.customModelRepoID ?? exec.modelID
        let vramEstimate = ComputeVRAMEstimator.estimate(config: exec, model: execSpec, actualMeasuredVRAMGB: slot.activeMeasuredVRAMGB)
        let vramSummary = slot.activeMeasuredVRAMGB.map { String(format: "%.1f GB measured", $0) }
            ?? vramEstimate.breakdown.map { String(format: "%.1f / %.0f GB estimated", $0.requiredGB, $0.capacityGB) }
            ?? String(format: "unknown (capacity %.0f GB)", vramEstimate.capacityGB)
        let sshStatusText: String = switch slot.tunnelMachine.state.sshPhase {
        case .disabled: "disabled"
        case .connecting: "connecting (port \(exec.localPort))"
        case .connected: "connected (\(slot.localSSHAccessURLString))"
        case .reconnecting(let a): "reconnecting (attempt \(a)/\(ColabTunnelMachine.maxReconnectAttempts), port \(exec.localPort))"
        case .failed: "failed (port \(exec.localPort))"
        }
        let life = exec.isCloudflareSessionLifetime ? "session-lifetime" : "\(exec.cloudflareExposureMinutes)m"
        let cfStatusText: String = switch slot.tunnelMachine.state.cloudflarePhase {
        case .disabled: "disabled (\(life))"; case .starting: "starting (\(life))"; case .failed: "failed (\(life))"; case .expired: "expired (\(life))"
        case .active: "active (\(slot.activePublicExposure?.publicURL.absoluteString ?? "active"), \((slot.activePublicExposure?.isSessionLifetime ?? true) ? "session-lifetime" : life))"
        }
        let recent = logCenter.snapshot().entries.filter { $0.category == .compute || $0.category == .proxy }.suffix(150)
        var detailParts = [resolvedChannelUnavailableErrorDetails(for: slot, l10n: activeL10n) ?? ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.lastErrorDetails)].compactMap { $0 }
        if let swapErr = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.modelSwapLastErrorDetails) {
            detailParts.append("\(diagnosticModelSwapSummary(for: slot).map { "[ModelHotSwap: \($0)]" } ?? "[ModelHotSwap]")\n\(swapErr)")
        }
        let errorSummary: String? = switch slot.pipelineMachine.state {
        case .failed(let r): resolvedFailureErrorPresentation(for: r, in: slot, l10n: activeL10n).summary
        case .workloadFailed(_, _, let r, _): resolvedFailureErrorPresentation(for: r, in: slot, l10n: activeL10n).summary
        case .channelUnavailable: activeL10n.computeChannelUnavailableBannerTitle
        case .sessionLost(_, let r, _): "\(activeL10n.computeSessionLostTitle) (\(r.rawValue))"
        default:
            if case .failed(_, _, let t, let r, _, _, _) = slot.modelSwapMachine.state { "\(activeL10n.computeHotSwapFailureSummary(r)) (\(t.displayName))" }
            else { slot.lastErrorDetails?.components(separatedBy: "\n\n").first.flatMap { $0.isEmpty ? nil : $0 } }
        }
        var extraSecrets: [String] = []
        for s in slots {
            if let pubURL = s.activePublicExposure?.publicURL {
                extraSecrets.append(pubURL.absoluteString)
                if let host = pubURL.host, !host.isEmpty { extraSecrets.append(host) }
            }
        }
        return ComputeDiagnosticBundleFormatter.format(ComputeDiagnosticBundleInput(
            generatedAt: clockProvider(), appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev",
            proxyMode: cfg.routingMode == .direct ? "direct" : "externalProxy (\(cfg.portMode.rawValue), host=\(cfg.normalizedHost))",
            proxyPort: cfg.routingMode == .direct ? nil : cfg.effectiveHttpPort,
            pipelineStage: Self.diagnosticStageLabel(for: slot.pipelineMachine.state), endpoint: slot.pipelineMachine.activeEndpoint,
            gpuSummary: "\(gpu.cliFlagValue) (strict80GB=\(exec.effectiveRequire80GB), highMem=\(exec.effectiveHighMem))",
            modelSummary: "\(exec.recipe.rawValue): \(modelName) (quant=\(exec.quantization.rawValue))\(diagnosticModelSwapSummary(for: slot).map { " | hotSwap=\($0)" } ?? "")",
            vramSummary: vramSummary, localSSHStatus: sshStatusText, cloudflareStatus: cfStatusText, timeline: slot.diagnosticTimeline,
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
        case .workloadFailed(let id, _, let r, let after): "workloadFailed (run=\(id), gpuPreserved=true, reason=\(r), afterBootstrap=\(after))"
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

    // MARK: - Single-Owner Coding Agent Integration (Unified Generation-Guarded Sync + CE #6)

    /// Explicitly claims global Coding Agent ownership for a running `.llm` slot via `ComputeMultiSlotCoordinator`.
    @discardableResult
    public func claimCodingAgentOwnership(for slotID: ComputeSlotID) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        claimCodingAgentOwnershipInternal(for: slotID, confirmOwnershipHitstopOnSuccess: false)
    }

    @discardableResult
    private func claimCodingAgentOwnershipInternal(
        for slotID: ComputeSlotID,
        confirmOwnershipHitstopOnSuccess: Bool
    ) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        guard let targetSlot = slot(for: slotID) else {
            return .failure(.slotNotFound(slotID))
        }
        _ = syncSlotIntoCoordinator(targetSlot)
        let result = coordinator.claimCodingAgentOwnership(for: slotID)
        switch result {
        case .failure(let err):
            return .failure(err)
        case .success(let change):
            syncCoordinatorOwnershipToPublished()
            pendingRestoredCodingAgentOwnerSlotID = nil
            codingAgentOwnershipErrorSlotID = nil
            codingAgentOwnershipErrorMessage = nil
            if confirmOwnershipHitstopOnSuccess || change.shouldRewriteGlobalCodingAgentConfig || targetSlot.lastPublishedCodingAgentDescriptor == nil {
                targetSlot.lastPublishedCodingAgentDescriptor = nil
                syncCodingAgentsForOwnerSlot(
                    targetSlot,
                    runID: targetSlot.pipelineMachine.activeRunID,
                    resetStopCount: false,
                    forceImportSelectedIfEnabled: agentPreferences.autoImportOnReady,
                    confirmOwnershipHitstopOnSuccess: confirmOwnershipHitstopOnSuccess
                )
            }
            schedulePersistState()
            return .success(change)
        }
    }

    /// Explicitly transfers global Coding Agent ownership to another running `.llm` slot.
    /// UX P1-8: Truth-backed hitstop — checkmark confirmation fires ONLY AFTER `importBindings` succeeds on disk!
    @discardableResult
    public func transferCodingAgentOwnership(to slotID: ComputeSlotID) -> Result<ComputeCodingAgentOwnershipChange, ComputeMultiSlotError> {
        tasks.cancel(.codingAgentOwnershipHitstop)
        if codingAgentOwnershipConfirmedSlotID != nil { codingAgentOwnershipConfirmedSlotID = nil }
        return claimCodingAgentOwnershipInternal(for: slotID, confirmOwnershipHitstopOnSuccess: true)
    }

    private func clearCodingAgentOwnershipFeedback(for slotID: ComputeSlotID? = nil) {
        if slotID == nil || codingAgentOwnershipErrorSlotID == slotID {
            if codingAgentOwnershipErrorSlotID != nil { codingAgentOwnershipErrorSlotID = nil }
            if codingAgentOwnershipErrorMessage != nil { codingAgentOwnershipErrorMessage = nil }
        }
        if slotID == nil || codingAgentOwnershipConfirmedSlotID == slotID {
            tasks.cancel(.codingAgentOwnershipHitstop)
            if codingAgentOwnershipConfirmedSlotID != nil { codingAgentOwnershipConfirmedSlotID = nil }
        }
    }

    /// Releases global Coding Agent ownership ONLY if `slotID` currently holds it.
    /// Non-owner slots are a strict no-op (`shouldClearGlobalCodingAgentConfig == false`).
    @discardableResult
    public func releaseCodingAgentOwnership(for slotID: ComputeSlotID) -> ComputeCodingAgentOwnershipChange {
        let change = coordinator.releaseCodingAgentOwnership(for: slotID)
        syncCoordinatorOwnershipToPublished()
        clearCodingAgentOwnershipFeedback(for: change.shouldClearGlobalCodingAgentConfig ? nil : slotID)
        if change.shouldClearGlobalCodingAgentConfig {
            if let s = slot(for: slotID) {
                s.lastPublishedCodingAgentDescriptor = nil
                s.inFlightCodingAgentDescriptor = nil
            }
            schedulePersistState()
        }
        return change
    }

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
        let autoSyncGenBefore = codingAgentAutoSyncGeneration
        let activeEndpoint = codingAgentOwnerSlot?.pipelineMachine.activeEndpoint
            ?? slots.first(where: { $0.pipelineMachine.isRunning && $0.effectiveExecutionConfig.recipe == .llm })?.pipelineMachine.activeEndpoint
        let statuses = await codingAgentManager.currentStatuses(activeEndpointID: activeEndpoint)
        guard codingAgentGeneration == gen else { return }
        if !allowAutoCleanup && codingAgentAutoSyncGeneration != autoSyncGenBefore {
            return
        }
        applyDetectedCodingAgentStatuses(statuses)
        if allowAutoCleanup && activeEndpoint == nil && !hasAnyActiveRunLease && agentPreferences.autoCleanupOnStop && statuses.values.contains(where: { $0.phase == .staleNeedsCleanup }) {
            let cleaned = await codingAgentManager.cleanupBindings(agents: nil)
            guard codingAgentGeneration == gen else { return }
            applyDetectedCodingAgentStatuses(cleaned)
        }
    }

    public func importSelectedCodingAgents(for slotID: ComputeSlotID? = nil) {
        let targetSlot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard let descriptor = activeCodingAgentDescriptor(for: targetSlot) else { return }
        _ = syncSlotIntoCoordinator(targetSlot)
        guard case .success = coordinator.claimCodingAgentOwnership(for: targetSlot.id) else { return }
        syncCoordinatorOwnershipToPublished()
        let selectedInstalled = agentPreferences.enabledAgents.filter { codingAgentStatuses[$0]?.isInstalled == true }
        let targets = selectedInstalled.isEmpty ? Set(installedCodingAgents) : selectedInstalled
        guard !targets.isEmpty else { return }
        clearCodingAgentOwnershipFeedback(for: nil)
        runCodingAgentAction(phase: .importing) { [codingAgentManager] in
            await codingAgentManager.importBindings(agents: targets, descriptor: descriptor)
        } onApplied: { [weak self, weak targetSlot] statuses in
            if let targetSlot { targetSlot.lastPublishedCodingAgentDescriptor = descriptor }
            let failedDetails = targets.compactMap { agent -> String? in
                guard let st = statuses[agent], st.phase == .failed else { return nil }
                return st.detailMessage ?? agent.displayName
            }
            if statuses.values.contains(where: { $0.phase == .imported }) && failedDetails.isEmpty {
                self?.clearCodingAgentOwnershipFeedback(for: nil)
                HimalayaHaptics.success()
            } else if !failedDetails.isEmpty, let targetSlot {
                self?.codingAgentOwnershipErrorSlotID = targetSlot.id
                self?.codingAgentOwnershipErrorMessage = failedDetails.joined(separator: ", ")
            }
            self?.schedulePersistState()
        }
    }

    public func cleanupCodingAgents(agents: Set<CodingAgentKind>? = nil) {
        clearCodingAgentOwnershipFeedback(for: nil)
        if agents == nil, let ownerID = coordinator.codingAgentOwnerSlotID {
            _ = releaseCodingAgentOwnership(for: ownerID)
        }
        runCodingAgentAction(phase: .cleaning) { [codingAgentManager] in
            await codingAgentManager.cleanupBindings(agents: agents)
        } onApplied: { [weak self] _ in
            self?.clearCodingAgentOwnershipFeedback(for: nil)
            HimalayaHaptics.success()
        }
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

    /// Ensures single-owner Coding Agent binding when an LLM slot becomes ready, then syncs global configs ONLY for the owner slot.
    private func claimOwnershipIfEligibleAndSyncCodingAgents(for slot: ComputeSlotModel, runID: UInt64, resetStopCount: Bool) {
        guard !isTerminating, isSlotLive(slot), slot.pipelineMachine.activeRunID == runID,
              slot.pipelineMachine.isRunning, slot.effectiveExecutionConfig.recipe == .llm else { return }
        _ = syncSlotIntoCoordinator(slot)
        if coordinator.codingAgentOwnerSlotID == nil {
            let shouldAutoClaim = (pendingRestoredCodingAgentOwnerSlotID == nil || pendingRestoredCodingAgentOwnerSlotID == slot.id)
            if shouldAutoClaim {
                if case .success = coordinator.claimCodingAgentOwnership(for: slot.id) {
                    syncCoordinatorOwnershipToPublished()
                    pendingRestoredCodingAgentOwnerSlotID = nil
                }
            }
        }
        guard coordinator.codingAgentOwnerSlotID == slot.id else { return }
        syncCodingAgentsForOwnerSlot(slot, runID: runID, resetStopCount: resetStopCount)
    }

    private func syncCodingAgentsForOwnerSlot(
        _ slot: ComputeSlotModel,
        runID: UInt64,
        resetStopCount: Bool,
        forceImportSelectedIfEnabled: Bool = false,
        confirmOwnershipHitstopOnSuccess: Bool = false
    ) {
        if resetStopCount { slot.lastStopCleanedAgentCount = 0 }
        guard !isTerminating, isSlotLive(slot), coordinator.codingAgentOwnerSlotID == slot.id,
              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.isRunning,
              !slot.modelSwapMachine.isBusy,
              slot.effectiveExecutionConfig.recipe == .llm,
              let requestedDescriptor = activeCodingAgentDescriptor(for: slot) else { return }
        codingAgentAutoSyncGeneration &+= 1
        let gen = codingAgentAutoSyncGeneration
        slot.inFlightCodingAgentDescriptor = requestedDescriptor
        tasks.set(.codingAgentAutoSync, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer {
                if self.codingAgentAutoSyncGeneration == gen {
                    slot.inFlightCodingAgentDescriptor = nil
                }
            }
            guard !self.isTerminating, self.isSlotLive(slot), self.coordinator.codingAgentOwnerSlotID == slot.id,
                  slot.pipelineMachine.activeRunID == runID, !slot.modelSwapMachine.isBusy,
                  let initialDescriptor = self.activeCodingAgentDescriptor(for: slot) else { return }
            let current = await self.codingAgentManager.currentStatuses(activeEndpointID: initialDescriptor.endpointID)
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  self.codingAgentAutoSyncGeneration == gen, self.coordinator.codingAgentOwnerSlotID == slot.id,
                  slot.pipelineMachine.activeRunID == runID, !slot.modelSwapMachine.isBusy,
                  let liveDescriptor = self.activeCodingAgentDescriptor(for: slot) else { return }
            slot.inFlightCodingAgentDescriptor = liveDescriptor
            self.applyDetectedCodingAgentStatuses(current)

            var targets = Set(current.values.filter { $0.phase == .imported || $0.phase == .staleNeedsCleanup }.map(\.agent))
            if forceImportSelectedIfEnabled || (self.agentPreferences.autoImportOnReady && (!slot.isActiveRunExternalTakeover || slot.isActiveRunHimalayaManagedShuttle)) {
                targets.formUnion(self.agentPreferences.enabledAgents.filter { current[$0]?.isInstalled == true })
            }
            guard !targets.isEmpty else {
                slot.lastPublishedCodingAgentDescriptor = liveDescriptor
                if confirmOwnershipHitstopOnSuccess {
                    // UX P1-8: Do NOT flash checkmark hitstop when auto-import is disabled / no agent bindings were written!
                    self.codingAgentOwnershipConfirmedSlotID = nil
                    self.codingAgentOwnershipErrorSlotID = slot.id
                    self.codingAgentOwnershipErrorMessage = self.l10nProvider().computeAgentsNoneImportedSummary
                }
                return
            }
            let updated = await self.codingAgentManager.importBindings(agents: targets, descriptor: liveDescriptor)
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  self.codingAgentAutoSyncGeneration == gen, self.coordinator.codingAgentOwnerSlotID == slot.id,
                  slot.pipelineMachine.activeRunID == runID else { return }
            slot.lastPublishedCodingAgentDescriptor = liveDescriptor
            self.applyDetectedCodingAgentStatuses(updated)
            if confirmOwnershipHitstopOnSuccess {
                let anyImported = targets.contains { updated[$0]?.phase == .imported }
                let failedDetails = targets.compactMap { agent -> String? in
                    guard let st = updated[agent], st.phase == .failed else { return nil }
                    return st.detailMessage ?? agent.displayName
                }
                if anyImported && failedDetails.isEmpty {
                    self.codingAgentOwnershipErrorSlotID = nil
                    self.codingAgentOwnershipErrorMessage = nil
                    HimalayaHaptics.success()
                    self.codingAgentOwnershipConfirmedSlotID = slot.id
                    self.tasks.after(.codingAgentOwnershipHitstop, ms: 1200) { [weak self] in
                        if self?.codingAgentOwnershipConfirmedSlotID == slot.id {
                            self?.codingAgentOwnershipConfirmedSlotID = nil
                        }
                    }
                } else {
                    self.codingAgentOwnershipConfirmedSlotID = nil
                    self.codingAgentOwnershipErrorSlotID = slot.id
                    self.codingAgentOwnershipErrorMessage = failedDetails.isEmpty
                        ? self.l10nProvider().computeAgentsNoneImportedSummary
                        : failedDetails.joined(separator: ", ")
                }
            }
            if let latest = self.activeCodingAgentDescriptor(for: slot), latest != liveDescriptor {
                self.syncCodingAgentsForOwnerSlot(
                    slot,
                    runID: runID,
                    resetStopCount: false,
                    forceImportSelectedIfEnabled: forceImportSelectedIfEnabled,
                    confirmOwnershipHitstopOnSuccess: confirmOwnershipHitstopOnSuccess
                )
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

    private func reconcileCodingAgentsForOwnerSlotIfReady(_ slot: ComputeSlotModel, runID: UInt64) {
        guard !isTerminating, isSlotLive(slot), coordinator.codingAgentOwnerSlotID == slot.id,
              case .ready(let activeID, _, _) = slot.pipelineMachine.state, activeID == runID,
              !slot.modelSwapMachine.isBusy,
              slot.effectiveExecutionConfig.recipe == .llm, slot.tunnelMachine.isAnyChannelUsable,
              let descriptor = activeCodingAgentDescriptor(for: slot) else { return }
        let alreadyPublishedAndNotInFlight = (slot.lastPublishedCodingAgentDescriptor == descriptor && slot.inFlightCodingAgentDescriptor == nil)
        let alreadyInFlightForSame = (slot.inFlightCodingAgentDescriptor == descriptor)
        guard !alreadyPublishedAndNotInFlight, !alreadyInFlightForSame else { return }
        syncCodingAgentsForOwnerSlot(slot, runID: runID, resetStopCount: false)
    }

    private func handleSessionLostCodingAgents(for slot: ComputeSlotModel, wasCodingAgentOwner: Bool) {
        slot.lastPublishedCodingAgentDescriptor = nil
        slot.inFlightCodingAgentDescriptor = nil
        // Non-owner slot losing its session MUST NEVER touch or clear global Coding Agent configs!
        guard wasCodingAgentOwner else { return }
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
        let slot = selectedSlot
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), activeRoute == .stage, activeSheet == nil, !slot.pipelineMachine.isBusy else { return false }
        if slot.sniperMachine.state.isWaiting {
            HimalayaHaptics.tap()
            triggerSniperNow(for: slot.id)
            return true
        }
        if slot.sniperMachine.state.isActive { return false }
        requestStartRun(for: slot.id); return true
    }

    @discardableResult
    public func handleEscape() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent() else { return false }
        if activeSheet != nil {
            if case .oauth = activeSheet { cancelOAuthFlow() } else { dismissActiveSheet() }
            return true
        }
        if activePopoverToken != nil { sendUXEvent(.closePopover); return true }
        if activeRoute == .configCenter { returnToStageFromConfigCenter(); return true }
        let slot = selectedSlot
        if slot.canCancelWithoutStopConfirmation { cancelSlot(slot.id); return true }
        if slot.sniperMachine.state.isActive {
            if case .failed = slot.pipelineMachine.state { resetSlotFromTerminalState(slot.id) } else { cancelSniper(for: slot.id) }
            return true
        }
        if slot.pipelineMachine.state == .idle, case .stopped = slot.sniperMachine.state { dismissStoppedSniperToIdle(for: slot.id); return true }
        return false
    }

    @discardableResult
    public func handleOpenConfigShortcut() -> Bool {
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), activeSheet == nil, activeRoute == .stage else { return false }
        openConfigCenter(); return true
    }

    public func updateContentWidth(_ width: CGFloat) { sendUXEvent(.widthZoneChanged(ComputeWidthZone.classify(Double(width)))) }
    public func sendUXEvent(_ event: ComputeStageUXMachine.Event) {
        var next = _stageUXMachine
        let effects = next.transition(event)
        _stageUXMachine = next
        if isCompactLayout != next.isCompactLayout {
            isCompactLayout = next.isCompactLayout
        }
        let nextToken = next.popoverPhase.activeToken
        if activePopoverToken != nextToken {
            activePopoverToken = nextToken
        }
        let nextBalanceHover = next.balanceHoverPhase.isVisible
        if isBalanceHoverVisible != nextBalanceHover {
            isBalanceHoverVisible = nextBalanceHover
        }
        if activeHitstopPhase != next.hitstopPhase {
            activeHitstopPhase = next.hitstopPhase
        }
        applyUXEffects(effects)
    }

    // MARK: - Host App Termination (Red Line 5 + Phase 0/3: ALL Slots Local-Only, Zero Remote Unassign / CF Close / Lease Wipe)

    /// Synchronous, idempotent termination gate called on line 1 of `applicationShouldTerminate` and `shutdownLocalSubprocessesOnAppTerminate`.
    /// Stops all local tasks across ALL slots, marks backend terminating, and dispatches `.prepareForAppTermination` on ALL slots
    /// so zero remote destructive calls can fire and ALL `activeRunLeases` are preserved on disk.
    public func markAppTerminating() {
        let hadAsyncWork = computeCurrentRequiresAsyncShutdown()
        for slot in slots {
            if let ep = slot.activeTunnelHandle?.endpoint, !ep.isEmpty {
                pendingTerminationLocalCloseEndpoints.insert(ep)
            }
            if let ep = slot.pipelineMachine.activeEndpoint, !ep.isEmpty {
                pendingTerminationLocalCloseEndpoints.insert(ep)
            }
        }
        if hadAsyncWork {
            pendingTerminationHadAsyncWork = true
        }
        guard !isTerminating else { return }
        isTerminating = true
        backend.markAppTerminating()
        cancelAllLocalTasks()
        for slot in slots {
            applyPipelineEffects(slot.pipelineMachine.transition(.prepareForAppTermination), for: slot)
        }
    }

    private func computeCurrentRequiresAsyncShutdown() -> Bool {
        for slot in slots {
            if slot.requiresAsyncShutdownOnAppTerminate() { return true }
        }
        if oauthPhase != .idle { return true }
        if case .oauth = activeSheet { return true }
        if codingAgentActionPhase != .idle { return true }
        if agentPreferences.autoCleanupOnStop && codingAgentStatuses.values.contains(where: { $0.phase == .imported || $0.phase == .staleNeedsCleanup }) { return true }
        return hasPendingPersist || persistenceQueue.hasPendingWork
    }

    public var requiresAsyncShutdownOnAppTerminate: Bool {
        if pendingTerminationHadAsyncWork || !pendingTerminationLocalCloseEndpoints.isEmpty { return true }
        return computeCurrentRequiresAsyncShutdown()
    }

    public func cancelLocalTasksForImmediateTermination() {
        markAppTerminating()
        for slot in slots {
            _ = slot.tunnelMachine.transition(.detachLocalOnly)
        }
    }

    public func handleApplicationWillTerminate() {
        markAppTerminating()
        Task { @MainActor [weak self] in await self?.shutdownLocalSubprocessesOnAppTerminate() }
    }

    public func shutdownLocalSubprocessesOnAppTerminate() async {
        markAppTerminating()
        cancelAllLocalTasks()
        await flushPendingPersistence()
        pendingTerminationLocalCloseEndpoints.removeAll()
        pendingTerminationHadAsyncWork = false
        for slot in slots {
            _ = slot.tunnelMachine.transition(.detachLocalOnly)
            slot.tasks.cancel(.cloudflareExposure)
            slot.tasks.cancel(.backgroundTunnelReconnect)
            slot.activePublicExposure = nil
        }
        // P0-5 + Stability Upgrade #3: Detach locally ONLY in parallel without a redundant serial closeLocalTunnel loop.
        // Wave A's `backend.shutdownLocalSubprocessesOnly()` tears down all active & in-flight tunnels, syncs, drives,
        // workers, and OAuth rollback concurrently in a single bounded TaskGroup (<600ms for 4+ slots).
        let shouldCleanAgents = agentPreferences.autoCleanupOnStop
        async let subprocessShutdown: Void = backend.shutdownLocalSubprocessesOnly()
        async let agentCleanup: Void = { @MainActor in
            if shouldCleanAgents { _ = await self.performAutomaticCodingAgentCleanup() }
        }()
        _ = await (subprocessShutdown, agentCleanup)
        if hasPendingPersist || persistenceQueue.hasPendingWork { await flushPendingPersistence() }
        logCompute(.info, "Closed local compute processes for \(slots.count) slot(s) and flushed persistence on app termination (remote VMs, Cloudflare & activeRunLeases preserved)")
    }

    private func invalidateCheckItem(_ item: ComputeCheckItemID) {
        tasks.cancelKeyed(.check(item))
        applyCheckEffects(preflightCheckMachine.transition(.invalidate(item: item)))
    }

    private func cancelAllLocalTasks() {
        codingAgentAutoSyncGeneration &+= 1
        tasks.cancelAll()
        for slot in slots {
            slot.cancelAllLocalTasksForTermination()
            _ = coordinator.updateSlotActivityMode(.none, for: slot.id)
        }
        for entry in customModelLookupTasks.values { entry.task.cancel() }
        customModelLookupTasks.removeAll()
        activeMetadataFetchKeys.removeAll()
        wakeObserverBox.invalidate(); networkPathObserverBox.invalidate(); toolchainActivationObserverBox.invalidate(); activeToolchainRun = nil
        activeSystemActivityMode = .none
        activityController.updateActivity(mode: .none, reason: "app_terminate")
        if usageRefreshPhase != .idle { usageRefreshPhase = .idle }
        inFlightUsageRefreshAccounts.removeAll()
        accountLeaseKeeperGenerationByAccount.removeAll()
        connectivityTopologyGeneration &+= 1
        inFlightReleasingRejectedEndpoints.removeAll()
        if codingAgentActionPhase != .idle { codingAgentActionPhase = .idle }
    }

    // MARK: - Aggregated System Activity Assertion (Max Severity Across ALL Slots)

    private func reconcileSystemActivityAssertion() {
        guard !isTerminating else {
            if activeSystemActivityMode != .none {
                activeSystemActivityMode = .none
                activityController.updateActivity(mode: .none, reason: "app_terminate")
            }
            return
        }
        for slot in slots {
            _ = coordinator.updateSlotActivityMode(slot.desiredActivityMode, for: slot.id)
        }
        let desired = coordinator.aggregatedSystemActivityMode
        let reason: String = switch desired {
        case .preventAppNapAndIdleSleep: "Himalaya GPU Sniper (preventAppNapAndIdleSleep)"
        case .preventAppNap: "Himalaya Active Colab Compute (preventAppNap)"
        case .none: "Himalaya Compute Idle"
        }
        if desired != activeSystemActivityMode {
            activeSystemActivityMode = desired
            activityController.updateActivity(mode: desired, reason: reason)
        }
    }

    // MARK: - Pipeline Effect Execution (Per-Slot Isolated)

    private func applyPipelineEffects(_ effects: [ColabPipelineMachine.Effect], for slot: ComputeSlotModel, deferShuttleRetainToCaller: Bool = false) {
        withDeferredProjectionRefresh {
            applyPipelineEffectsCore(effects, for: slot, deferShuttleRetainToCaller: deferShuttleRetainToCaller)
        }
    }

    private func applyPipelineEffectsCore(_ effects: [ColabPipelineMachine.Effect], for slot: ComputeSlotModel, deferShuttleRetainToCaller: Bool) {
        guard isSlotLive(slot) else { return }
        if slot.pipelineMachine.activeRunID > 0 {
            slot.lastKnownRunID = slot.pipelineMachine.activeRunID
        }
        for effect in effects {
            switch effect {
            case .detachLocalOnlyForTermination(let ep):
                if let ep, !ep.isEmpty { pendingTerminationLocalCloseEndpoints.insert(ep) }
                slot.tasks.cancel(.sshTunnel); slot.tasks.cancel(.cloudflareExposure); slot.tasks.cancel(.backgroundTunnelReconnect)
                _ = slot.tunnelMachine.transition(.detachLocalOnly)
                slot.activePublicExposure = nil
            case .clearReadyConfirmation:
                slot.tasks.cancel(.readyConfirmTimer)
            case .runPreflight(let id):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "preflight", detail: "run=\(id)")
                executePreflight(for: slot, runID: id)
            case .allocateSession(let id, let a):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "allocating", detail: "run=\(id) attempt=\(a)")
                executeAllocateSession(for: slot, runID: id, attempt: a)
            case .releaseRejectedEndpointAndRetryAllocate(let id, let ep, let next):
                guard !isTerminating else { continue }
                _ = coordinator.detachEndpoint(from: slot.id)
                syncCoordinatorOwnershipToPublished()
                recordTimelineMilestone(for: slot, stage: "release_40gb_retry", detail: "rejected=\(ep) nextAttempt=\(next)")
                executeReleaseAndRetryAllocate(for: slot, runID: id, rejectedEndpoint: ep, nextAttempt: next)
            case .releaseRejectedEndpoint(let ep):
                guard !isTerminating else { continue }
                _ = coordinator.detachEndpoint(from: slot.id)
                syncCoordinatorOwnershipToPublished()
                if let accountID = effectiveAccountID(for: slot) {
                    inFlightReleasingRejectedEndpoints.insert(ep)
                    let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: ep)
                    let rejectedSessionName = slot.activeSessionName
                    Task { @MainActor [weak self, backend] in
                        defer { self?.inFlightReleasingRejectedEndpoints.remove(ep) }
                        do {
                            let res = try await backend.stopAndVerifySession(
                                accountID: accountID,
                                endpoint: ep,
                                sessionName: rejectedSessionName,
                                saveToDrive: false,
                                releaseToken: token
                            )
                            if !res.verifiedStopped {
                                self?.surfaceUnverifiedRejectedEndpoint(ep, accountID: accountID, detail: self?.l10nProvider().computeStopUnverifiedSummary)
                            }
                        } catch {
                            self?.surfaceUnverifiedRejectedEndpoint(ep, accountID: accountID, detail: self?.localizedBackendError(error))
                        }
                    }
                }
            case .startDriveMount(_, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "mountingDrive", detail: "endpoint=\(ep)")
                applyDriveConsentEffects(transitionDriveConsent(.reset, for: slot), for: slot)
                applyDriveConsentEffects(transitionDriveConsent(.startConsent, for: slot), for: slot)
            case .startBootstrapWorkload(let id, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "bootstrapping", detail: "endpoint=\(ep)")
                executeBootstrapWorkload(for: slot, runID: id, endpoint: ep)
            case .openTunnel(let id, let ep):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "exposing", detail: "endpoint=\(ep) enableSSH=true enableCF=\(slot.effectiveExecutionConfig.enableCloudflareTunnel)")
                if slot.tunnelMachine.state == .lockedClosed || slot.tunnelMachine.isSessionLost {
                    applyTunnelEffects(slot.tunnelMachine.transition(.resetForNewSession), for: slot, pipelineRunID: id)
                }
                applyTunnelEffects(slot.tunnelMachine.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: slot.effectiveExecutionConfig.enableCloudflareTunnel)), for: slot, pipelineRunID: id)
            case .reattachTunnel(let id, let ep, let o):
                guard !isTerminating else { continue }
                recordTimelineMilestone(for: slot, stage: "reattaching", detail: "endpoint=\(ep) origin=\(o.rawValue)")
                executeReattachTunnel(for: slot, runID: id, endpoint: ep, origin: o)
            case .reconnectTunnel(let id, let ep, let a, let m):
                guard !isTerminating else { continue }
                if !slot.tunnelMachine.isAnyChannelInFlight || m {
                    executeReconnectTunnel(for: slot, runID: id, endpoint: ep, attempt: a, manual: m)
                }
            case .lockTunnelClosed(let ep):
                slot.pendingColdStartReattach = nil
                slot.pendingReattachWorkloadReconcileRunID = nil
                slot.tasks.cancel(.sshTunnel); slot.tasks.cancel(.cloudflareExposure); slot.tasks.cancel(.backgroundTunnelReconnect)
                let te = slot.tunnelMachine.transition(.lockForShutdown)
                applyTunnelEffects(te, for: slot, explicitCloseEndpoint: ep)
                if !te.contains(.terminateLocalSSHForward) { Task { [backend] in await backend.closeLocalTunnel(endpoint: ep) } }
            case .detachLocalTunnelForShuttle(let ep):
                slot.pendingColdStartReattach = nil
                slot.pendingReattachWorkloadReconcileRunID = nil
                slot.tasks.cancel(.sshTunnel); slot.tasks.cancel(.cloudflareExposure); slot.tasks.cancel(.backgroundTunnelReconnect)
                slot.tasks.cancel(.guardShutdownFence); slot.tasks.cancel(.wakeOwnerInspect); slot.tasks.cancel(.reattachReconcile)
                if coordinator.codingAgentOwnerSlotID == slot.id {
                    tasks.cancel(.codingAgentAutoSync)
                    codingAgentAutoSyncGeneration &+= 1
                }
                slot.lastPublishedCodingAgentDescriptor = nil
                slot.inFlightCodingAgentDescriptor = nil
                _ = slot.tunnelMachine.transition(.suspendForShuttle)
                slot.activeTunnelHandle = nil
                slot.activePublicExposure = nil
                slot.meterTimerGeneration &+= 1
                slot.tasks.cancel(.meterTimer)
                slot.tasks.cancel(.artifactSyncLoop)
                slot.tasks.cancel(.manualArtifactSync)
                slot.isArtifactSyncInFlight = false
                let keepHeartbeat: Bool = if case .parkedForShuttle(_, true, _) = slot.pipelineMachine.state { true } else { false }
                if !keepHeartbeat {
                    slot.kernelHeartbeatGeneration &+= 1
                    slot.kernelHeartbeatRunID = 0
                    slot.tasks.cancel(.kernelHeartbeat)
                    slot.kernelHeartbeatPhase = .idle
                }
                if !deferShuttleRetainToCaller {
                    let acctID = effectiveAccountID(for: slot)
                    let sessName = slot.activeSessionName
                    Task { [backend] in
                        if let acctID, let sessName, !sessName.isEmpty {
                            await backend.retainLocalSessionBinding(accountID: acctID, sessionName: sessName, endpoint: ep)
                        }
                        await backend.closeLocalTunnel(endpoint: ep)
                    }
                }
            case .scheduleReadyConfirmationHitstop(let id):
                guard !isTerminating else { continue }
                _ = syncSlotIntoCoordinator(slot)
                recordTimelineMilestone(for: slot, stage: "ready", detail: "ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
                startMeterTimer(for: slot); startSessionMaintenanceLoops(for: slot, runID: id); HimalayaHaptics.success()
                claimOwnershipIfEligibleAndSyncCodingAgents(for: slot, runID: id, resetStopCount: true)
                dispatchLarkWebhookIfEligible(for: slot, runID: id, kind: .runtimeReady)
                slot.tasks.after(.readyConfirmTimer, ms: 1600) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot) else { return }
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.readyConfirmationElapsed(runID: id)), for: slot)
                }
            case .markExternalSessionTakenOver(let ep):
                let gen = orphanBannerMachine.attachGeneration
                applyOrphanEffects(orphanBannerMachine.transition(.attachSucceeded(endpoint: ep, generation: gen > 0 ? gen : nil)))
            case .abortPreBillingLaunch(let id):
                slot.tasks.cancel(.pipeline); clearActiveAllocationTelemetry(for: slot); slot.footerNotice = .cancelledNoCharge
                _ = coordinator.completeStop(slotID: slot.id)
                syncCoordinatorOwnershipToPublished()
                applyPipelineEffects(slot.pipelineMachine.transition(.cancelVerified(runID: id, failureAfterCleanup: nil)), for: slot)
            case .abortAllocationAndReconcile(let id):
                guard !isTerminating else { continue }
                slot.tasks.cancel(.pipeline); executeAbortAllocationAndReconcile(for: slot, runID: id)
            case .detachReattachWithoutUnassign(let id, let ep, let o):
                slot.tasks.cancel(.pipeline); executeDetachReattach(for: slot, runID: id, endpoint: ep, origin: o)
            case .restoreExternalSessionAfterDetach(let ep, let origin, _):
                if origin == .externalTakeover, externalSessionsByEndpoint[ep] == nil, let saved = slot.activeTakeoverOriginSession, saved.endpoint == ep {
                    externalSessionsByEndpoint[ep] = saved
                }
                _ = coordinator.completeStop(slotID: slot.id)
                syncCoordinatorOwnershipToPublished()
                if slot.pipelineMachine.state == .idle {
                    slot.telemetry.liveBilledCostCU = 0.0
                    slot.footerNotice = .cancelledReattachDetached
                    clearActiveAllocationTelemetry(for: slot)
                }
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
                recordTimelineMilestone(for: slot, stage: "windingDown", detail: "reason=\(reason.rawValue) saveToDrive=\(save)")
                stopMeterTimer(for: slot)
                executeStopAndVerify(for: slot, runID: id, endpoint: ep, saveToDrive: save, reason: reason)
            case .scheduleReceiptHitstop(let ms):
                stopMeterTimer(for: slot)
                if slot.id == selectedSlotID { sendUXEvent(.triggerReceiptHold) }
                HimalayaHaptics.success()
                slot.tasks.after(.receiptTimer, ms: ms) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot) else { return }
                    self.clearActiveAllocationTelemetry(for: slot)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.receiptDismissed), for: slot)
                }
            case .recordSessionLost(let ep, let reason, let costCU):
                recordTimelineMilestone(for: slot, stage: "sessionLost", detail: "endpoint=\(ep) reason=\(reason.rawValue)")
                let lostDuration = slot.telemetry.liveElapsedSeconds
                dispatchLarkWebhookIfEligible(
                    for: slot,
                    runID: slot.lastKnownRunID,
                    kind: .sessionReclaimed,
                    eventSummary: Self.sessionLostWebhookSummary(for: reason),
                    detailMessage: "endpoint=\(ep)",
                    durationSeconds: lostDuration > 0 ? lostDuration : nil,
                    costCU: costCU > 0 ? costCU : nil,
                    dedupDetailKey: "session-lost-\(ep)-\(reason.rawValue)"
                )
                if reason == .remoteNotFound404, slot.activeRunLease?.endpoint == ep {
                    clearActiveRunLease(for: slot)
                }
                let wasOwner = slot.pendingStopClearsCodingAgents
                    || (coordinator.codingAgentOwnerSlotID == slot.id)
                if case .success(let stopOutcome) = coordinator.completeStop(slotID: slot.id) {
                    syncCoordinatorOwnershipToPublished()
                    let shouldClearAgents = wasOwner || stopOutcome.shouldClearGlobalCodingAgentConfig
                    stopMeterTimer(for: slot)
                    recordHistory(for: slot, outcome: .sessionLost, costCU: costCU)
                    clearActiveAllocationTelemetry(for: slot)
                    slot.lastErrorDetails = "endpoint=\(ep), reason=\(reason.rawValue)"
                    logCompute(.warning, "[\(slot.displayAlias)] Remote session lost: reason=\(reason.rawValue)")
                    handleSessionLostCodingAgents(for: slot, wasCodingAgentOwner: shouldClearAgents)
                } else {
                    stopMeterTimer(for: slot)
                    recordHistory(for: slot, outcome: .sessionLost, costCU: costCU)
                    clearActiveAllocationTelemetry(for: slot)
                    slot.lastErrorDetails = "endpoint=\(ep), reason=\(reason.rawValue)"
                    logCompute(.warning, "[\(slot.displayAlias)] Remote session lost: reason=\(reason.rawValue)")
                    handleSessionLostCodingAgents(for: slot, wasCodingAgentOwner: wasOwner)
                }
            }
        }
        if case .workloadFailed(let runID, let endpoint, _, _) = slot.pipelineMachine.state, !isTerminating {
            if !slot.tasks.has(.meterTimer) { startMeterTimer(for: slot) }
            ensureKernelHeartbeatRunning(for: slot, runID: runID, endpoint: endpoint)
        }
        if isTerminating {
            reconcileSystemActivityAssertion()
            return
        }
        _ = syncSlotIntoCoordinator(slot)
        switch slot.pipelineMachine.state {
        case .idle, .failed, .sessionLost, .receipt, .parkedForShuttle, .handedOff:
            clearPendingRestoredCodingAgentOwnerIfMatching(slot.id)
        default:
            break
        }
        reconcileSystemActivityAssertion()
        reconcileAccountLeaseKeepers()
        reconcileSniperWithPipelineState(for: slot)
        dispatchWebhookErrorIfNeeded(for: slot)
        reconcileModelSwapWithPipelineState(for: slot)
        if slot.id == selectedSlotID { reconcileActivePopoverWithState() }
    }

    private func surfaceUnverifiedRejectedEndpoint(_ endpoint: String, accountID: String, detail: String?) {
        guard !isTerminating else { return }
        logCompute(.error, "Rejected 40GB A100 endpoint \(endpoint) (account \(accountID)) could not be verified stopped (\(detail ?? "unverified")); surfacing to orphan banner")
        detachedManagedEndpoints.insert(endpoint)
        if externalSessionsByEndpoint[endpoint] == nil {
            externalSessionsByEndpoint[endpoint] = managedSessionCacheByEndpoint[endpoint] ?? ColabServerSession(
                endpoint: endpoint,
                sessionName: nil,
                accelerator: .a100,
                hardwareLabel: "A100",
                isHighMem: false,
                origin: .managedByHimalaya,
                estimatedCUPerHour: ColabAccelerator.a100.estimatedCUPerHour,
                ageMinutes: 0,
                accountID: accountID
            )
        }
        applyOrphanEffects(orphanBannerMachine.transition(.surfaceDetachedSession(endpoint: endpoint)))
    }

    // MARK: - In-Place Model Hot-Swap (Per-Slot Isolated)

    public func evaluateModelSwap(
        _ target: ComputeModelSwapTarget, confirmedUnknownVRAM: Bool = false, allowReloadCurrent: Bool = false, knownGated: Bool = false,
        for slotID: ComputeSlotID? = nil
    ) -> ComputeModelSwapVRAMVerdict {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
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
            target: target, activeConfig: slot.effectiveExecutionConfig, activeMeasuredVRAMGB: slot.activeMeasuredVRAMGB,
            hasHFToken: hasHFToken, confirmedUnknownVRAM: confirmedUnknownVRAM,
            targetModelSpec: resolvedSpec, activeAccelerator: slot.activeAllocationAccelerator,
            allowReloadCurrent: allowReloadCurrent
        )
    }

    @discardableResult
    public func startModelHotSwap(
        target: ComputeModelSwapTarget, confirmedUnknownVRAM: Bool = false, allowReloadCurrent: Bool = false, knownGated: Bool = false,
        for slotID: ComputeSlotID? = nil
    ) -> Bool {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard !isTerminating, slot.canHotSwapModelInCurrentState, !slot.modelSwapMachine.isBusy, slot.pipelineMachine.activeRunID > 0,
              evaluateModelSwap(target, confirmedUnknownVRAM: confirmedUnknownVRAM, allowReloadCurrent: allowReloadCurrent, knownGated: knownGated, for: slot.id).isAllowed else { return false }
        if slot.id == selectedSlotID {
            if activePopoverToken == .hotSwapModel { sendUXEvent(.closePopover) }
            if activeSheet == .modelBrowser(isHotSwap: true) { activeSheet = nil }
        }
        slot.telemetry.modelSwapProgress = nil; slot.modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(slot.modelSwapMachine.transition(.startSwap(
            runID: slot.pipelineMachine.activeRunID, target: target, previousConfig: slot.effectiveExecutionConfig, pipelineIsRunning: slot.pipelineMachine.isRunning
        )), for: slot)
        return slot.modelSwapMachine.isBusy
    }

    public func cancelModelHotSwap(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard slot.modelSwapMachine.isSwapping else { return }
        HimalayaHaptics.tap()
        applyModelSwapEffects(slot.modelSwapMachine.transition(.requestCancel), for: slot)
    }

    public func retryFailedModelSwap(confirmUnknownVRAM: Bool = false, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .failed(_, _, let target, let reason, _, _, _) = slot.modelSwapMachine.state, reason != .sessionLost404 else { return }
        let verdict = evaluateModelSwap(target, confirmedUnknownVRAM: confirmUnknownVRAM, allowReloadCurrent: true, for: slot.id)
        if case .requiresUnknownVRAMConfirmation = verdict, !confirmUnknownVRAM {
            if slot.id == selectedSlotID { sendUXEvent(.openPopover(.hotSwapModel)) }
            return
        }
        startModelHotSwap(target: target, confirmedUnknownVRAM: confirmUnknownVRAM, allowReloadCurrent: true, for: slot.id)
    }

    public func restorePreviousModelAfterSwapFailure(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard slot.canHotSwapModelInCurrentState, slot.modelSwapMachine.canRestorePreviousModel, slot.pipelineMachine.activeRunID > 0 else { return }
        if slot.id == selectedSlotID {
            if activePopoverToken == .hotSwapModel { sendUXEvent(.closePopover) }
            if activeSheet == .modelBrowser(isHotSwap: true) { activeSheet = nil }
        }
        slot.telemetry.modelSwapProgress = nil; slot.modelSwapLastErrorDetails = nil; HimalayaHaptics.tap()
        applyModelSwapEffects(slot.modelSwapMachine.transition(.restorePreviousModel(runID: slot.pipelineMachine.activeRunID, pipelineIsRunning: slot.pipelineMachine.isRunning)), for: slot)
    }

    public func dismissModelSwapFailure(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        applyModelSwapEffects(slot.modelSwapMachine.transition(.dismissFailure), for: slot)
        slot.telemetry.modelSwapProgress = nil; slot.modelSwapLastErrorDetails = nil
    }

    private func reconcileModelSwapWithPipelineState(for slot: ComputeSlotModel) {
        if !slot.pipelineMachine.isRunning { abortModelSwapForPipelineExit(for: slot) }
    }

    private func abortModelSwapForPipelineExit(for slot: ComputeSlotModel) {
        if slot.id == selectedSlotID { reconcileActivePopoverWithState() }
        if slot.modelSwapMachine.state != .idle { applyModelSwapEffects(slot.modelSwapMachine.transition(.abortForPipelineExit), for: slot) }
        slot.tasks.cancel(.activeModelSwap); slot.tasks.cancel(.modelSwapHitstop)
        slot.tasks.cancel(.modelSwapCancelTimeout); slot.tasks.cancel(.modelSwapReconcile)
        if slot.modelSwapMachine.state != .idle { _ = slot.modelSwapMachine.transition(.abortForPipelineExit) }
        slot.telemetry.modelSwapProgress = nil; slot.modelSwapLastErrorDetails = nil
    }

    private func reconcileActivePopoverWithState() {
        let slot = selectedSlot
        if !slot.pipelineMachine.isRunning, activeSheet == .modelBrowser(isHotSwap: true) {
            activeSheet = nil
        }
        guard let token = activePopoverToken else { return }
        let pipelineIsReadyOrRecovering: Bool = switch slot.pipelineMachine.state {
        case .ready, .recoveringTunnel: true
        default: false
        }
        switch token {
        case .connectionHealth, .codingAgents:
            if !pipelineIsReadyOrRecovering { sendUXEvent(.closePopover) }
        case .hotSwapModel:
            if !slot.pipelineMachine.isRunning { sendUXEvent(.closePopover) }
        case .sniperSchedule:
            let sniperState = slot.sniperMachine.state
            if slot.pipelineMachine.state != .idle || sniperState.isWaiting || sniperState.isProbing { sendUXEvent(.closePopover) }
        case .account:
            if slot.pipelineMachine.isBusy || slot.sniperMachine.state.isActive { sendUXEvent(.closePopover) }
        default: break
        }
    }

    private func applyModelSwapEffects(_ effects: [ColabModelSwapMachine.Effect], for slot: ComputeSlotModel) {
        guard isSlotLive(slot) else { return }
        for effect in effects {
            switch effect {
            case .executeModelSwap(let runID, let swapID, let target, let previousConfig):
                guard !isTerminating else { continue }
                executeModelSwap(for: slot, runID: runID, swapID: swapID, target: target, previousConfig: previousConfig)
            case .cancelSwapTask(let runID, let swapID):
                slot.tasks.cancel(.activeModelSwap)
                if !isTerminating, let accountID = effectiveAccountID(for: slot), let endpoint = slot.pipelineMachine.activeEndpoint, let sessionName = slot.activeSessionName {
                    recordTimelineMilestone(for: slot, stage: "model_swap_remote_cancel", detail: "run=\(runID) swap=\(swapID)")
                    Task { [backend] in try? await backend.requestCancelRemoteSwap(accountID: accountID, endpoint: endpoint, sessionName: sessionName) }
                }
            case .scheduleCancelTimeout(let runID, let swapID, let timeoutSeconds):
                guard !isTerminating else { continue }
                let delay = modelSwapCancelTimeoutOverride ?? .seconds(timeoutSeconds)
                let opEpoch = slot.slotOperationEpoch
                slot.tasks.set(.modelSwapCancelTimeout, task: Task { [weak self, weak slot] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch,
                          slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                    self.recordTimelineMilestone(for: slot, stage: "model_swap_cancel_timeout", detail: "swap=\(swapID)")
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.cancelTimedOut(runID: runID, swapID: swapID)), for: slot)
                })
            case .reconcileRemoteWorkload(let runID, let swapID):
                guard !isTerminating else { continue }
                slot.tasks.cancel(.modelSwapCancelTimeout)
                executeReconcileModelSwap(for: slot, runID: runID, swapID: swapID)
            case .commitSwappedConfig(let runID, let target):
                guard slot.pipelineMachine.activeRunID == runID else { continue }
                slot.tasks.cancel(.modelSwapCancelTimeout); slot.tasks.cancel(.modelSwapReconcile)
                let committedExec = target.applying(to: slot.effectiveExecutionConfig)
                slot.activeExecutionConfig = committedExec
                if let existingLease = slot.activeRunLease {
                    persistActiveRunLease(ActiveRunLease(
                        slotID: existingLease.slotID,
                        accountID: existingLease.accountID,
                        endpoint: existingLease.endpoint,
                        sessionName: existingLease.sessionName,
                        accelerator: existingLease.accelerator,
                        localPort: existingLease.localPort,
                        recipe: existingLease.recipe,
                        enableCloudflare: existingLease.enableCloudflare,
                        acquiredAt: existingLease.acquiredAt,
                        shuttleState: existingLease.shuttleState,
                        lastKnownLeaseEpoch: existingLease.lastKnownLeaseEpoch,
                        handedOffToDeviceName: existingLease.handedOffToDeviceName,
                        contextLength: committedExec.contextLength,
                        extraLlamaArgs: committedExec.extraLlamaArgs
                    ), for: slot)
                }
                if slot.draftConfig.recipe == target.recipe {
                    let old = slot.draftConfig
                    slot.draftConfig = target.applying(to: slot.draftConfig)
                    didMutateDraftConfig(on: slot, oldValue: old)
                } else { schedulePersistState() }
                if let customRepo = target.customModelRepoID, !customRepo.isEmpty { ensureCustomModelMetadataLoaded(repoID: customRepo, recipe: target.recipe) }
                slot.telemetry.modelSwapProgress = nil; slot.modelSwapLastErrorDetails = nil
                recordTimelineMilestone(for: slot, stage: "model_swap_succeeded", detail: "model=\(target.displayName) quant=\(target.quantization.rawValue) ctx=\(target.contextLength.rawValue)")
                logCompute(.info, "[\(slot.displayAlias)] Model hot-swap succeeded in place: \(target.displayName) (\(target.quantization.rawValue), ctx=\(target.contextLength.shortLabel))")
                HimalayaHaptics.success()
            case .rebindCodingAgents(let runID):
                syncCodingAgentsForOwnerSlot(slot, runID: runID, resetStopCount: false)
            case .scheduleSuccessHitstop(let runID, let swapID):
                slot.tasks.after(.modelSwapHitstop, ms: ColabModelSwapMachine.successHitstopMs) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot) else { return }
                    slot.telemetry.modelSwapProgress = nil
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.successHitstopElapsed(runID: runID, swapID: swapID)), for: slot)
                }
            }
        }
        if !slot.modelSwapMachine.isBusy, slot.pipelineMachine.activeRunID > 0 {
            reconcileCodingAgentsForOwnerSlotIfReady(slot, runID: slot.pipelineMachine.activeRunID)
        }
        if case .failed(let runID, let swapID, let target, let reason, let oldStillServing, let rolledBack, _) = slot.modelSwapMachine.state,
           reason != .sessionLost404 {
            let key = "swap-failed-\(runID)-\(swapID)-\(reason.rawValue)"
            if slot.lastNotifiedWebhookErrorKey != key {
                slot.lastNotifiedWebhookErrorKey = key
                let statusNote: String
                if rolledBack {
                    statusNote = "已自动回滚至原模型继续服务"
                } else if oldStillServing {
                    statusNote = "原模型仍在继续提供服务"
                } else {
                    statusNote = "原模型已停止，当前无推理服务运行"
                }
                let summary = "\(l10nProvider().computeHotSwapFailureSummary(reason))（\(target.displayName) · \(statusNote)）"
                dispatchLarkWebhookIfEligible(
                    for: slot,
                    runID: runID,
                    kind: .runtimeError,
                    eventSummary: summary,
                    detailMessage: slot.modelSwapLastErrorDetails,
                    dedupDetailKey: key
                )
            }
        }
    }

    private func executeModelSwap(for slot: ComputeSlotModel, runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig) {
        guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else {
            slot.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(localizedBackendError(ComputeBackendError.activeAccountNotAdopted))
            applyModelSwapEffects(slot.modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: .backendError, oldServerStopped: false)), for: slot)
            return
        }
        var targetConfig = target.applying(to: previousConfig)
        if let resolvedGPU = slot.activeAllocationAccelerator {
            targetConfig.accelerator = resolvedGPU
            if !resolvedGPU.supports80GBStrictFilter { targetConfig.require80GB = false }
        }
        // CF-1: Always target the remote VM's serving port (never a locally remapped multi-slot port),
        // leaving local `slot.activeExecutionConfig.localPort` untouched so SSH and trycloudflare stay aligned.
        targetConfig.localPort = slot.remoteServingPort
        let maxRunOverride = slot.activeRunMaxRunMinutesOverride ?? slot.activeRunInitialMaxRunMinutes
        let opEpoch = slot.slotOperationEpoch
        recordTimelineMilestone(for: slot, stage: "model_swap_start", detail: "swap=\(swapID) target=\(target.displayName) quant=\(target.quantization.rawValue) ctx=\(target.contextLength.rawValue)")
        logCompute(.info, "[\(slot.displayAlias)] Starting in-place model hot-swap (swap=\(swapID)): \(target.displayName)")
        let gate = ComputeProgressThrottleGate(initialOldServerStopped: !slot.modelSwapMachine.oldModelStillServing)
        slot.tasks.cancel(.modelSwapHitstop); slot.tasks.cancel(.modelSwapCancelTimeout); slot.tasks.cancel(.modelSwapReconcile)
        slot.tasks.set(.activeModelSwap, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            do {
                let readySnapshot = try await self.backend.bootstrapWorkload(
                    accountID: accountID, sessionName: sessionName, config: targetConfig,
                    maxRunMinutesOverride: maxRunOverride, preserveWatchdogDeadline: true
                ) { progress in
                    let mappedStage = Self.modelSwapStage(for: progress.stage)
                    let decision = gate.evaluate(progress: progress, trackOldStopped: true, mappedSwapStage: mappedStage)
                    guard decision.shouldForward else { return }
                    Task { @MainActor [weak self, weak slot] in
                        guard let self, let slot, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID, slot.modelSwapMachine.isBusy else { return }
                        if slot.modelSwapMachine.isSwapping { slot.telemetry.modelSwapProgress = progress }
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 { slot.activeMeasuredVRAMGB = measured }
                        self.applyModelSwapEffects(slot.modelSwapMachine.transition(.progressUpdated(runID: runID, swapID: swapID, stage: mappedStage, oldServerStopped: decision.oldStopped)), for: slot)
                    }
                }
                guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                      slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                slot.tasks.cancel(.modelSwapCancelTimeout)
                if let readySnapshot {
                    self.applyWorkloadSnapshotTelemetry(readySnapshot, for: slot)
                } else {
                    // Never carry stale per-model telemetry (old 64K / old tok/s / old mmproj / old display name)
                    // across a completed hot-swap when `bootstrapWorkload` returns no snapshot.
                    slot.activeActualContextWindow = nil
                    slot.activeMeasuredTokPerSec = nil
                    slot.activeMMProjFile = nil
                    slot.activeRemoteDisplayName = nil
                }
                self.applyModelSwapEffects(slot.modelSwapMachine.transition(.swapSucceeded(runID: runID, swapID: swapID)), for: slot)
            } catch {
                guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                      slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                let finalState = gate.snapshot()
                let isCancelError = Task.isCancelled || (error is CancellationError) || ((error as? ComputeBackendError) == .cancelled)
                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404,
                   let endpoint = slot.pipelineMachine.activeEndpoint {
                    self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "model_swap") { [weak self, weak slot] in
                        guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                        slot.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(computeErr))
                        slot.telemetry.modelSwapProgress = nil
                        self.recordTimelineMilestone(for: slot, stage: "model_swap_session_lost_404", detail: "swap=\(swapID)")
                        self.applyModelSwapEffects(slot.modelSwapMachine.transition(.sessionLost404(runID: runID)), for: slot)
                        self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                    } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                        guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                        slot.telemetry.modelSwapProgress = nil
                        self.applyModelSwapEffects(slot.modelSwapMachine.transition(.connectionLostOrTimedOut(runID: runID, swapID: swapID)), for: slot)
                    }
                    return
                }
                if slot.modelSwapMachine.isCanceling || (isCancelError && (Task.isCancelled || error is CancellationError)) {
                    let stillServing = slot.modelSwapMachine.oldModelStillServing && !finalState.oldServerStopped
                    slot.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(for: slot, stage: "model_swap_canceled_reconciling", detail: "swap=\(swapID)")
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.cancelCompleted(runID: runID, swapID: swapID, oldModelStillServing: stillServing)), for: slot)
                    return
                }
                if Self.isTransientSwapTransportError(error) {
                    slot.telemetry.modelSwapProgress = nil
                    self.recordTimelineMilestone(for: slot, stage: "model_swap_transport_reconciling", detail: "swap=\(swapID) err=\(self.localizedBackendError(error))")
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.connectionLostOrTimedOut(runID: runID, swapID: swapID)), for: slot)
                    return
                }
                let rolledBack = Self.errorIndicatesAutomaticRollback(error)
                let activeStage = slot.modelSwapMachine.activeStage ?? Self.modelSwapStage(for: finalState.stage ?? .pullingModel)
                let reason: ColabModelSwapMachine.FailureReason = isCancelError ? .backendError : Self.classifyModelSwapFailureReason(error: error, stage: activeStage, oldServerStopped: finalState.oldServerStopped)
                slot.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(error))
                slot.telemetry.modelSwapProgress = nil
                self.recordTimelineMilestone(for: slot, stage: "model_swap_failed", detail: "swap=\(swapID) reason=\(reason.rawValue) oldStopped=\(finalState.oldServerStopped) rolledBack=\(rolledBack)")
                let swapErrDetail = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(slot.modelSwapLastErrorDetails, maxCharacters: 600)
                    .map { $0.replacingOccurrences(of: "\n", with: " ") }
                    .map { ", detail=\($0)" } ?? ""
                self.logCompute(.warning, "[\(slot.displayAlias)] Model hot-swap failed (GPU preserved): reason=\(reason.rawValue), oldStopped=\(finalState.oldServerStopped), rolledBack=\(rolledBack)\(swapErrDetail)")
                self.applyModelSwapEffects(slot.modelSwapMachine.transition(.swapFailed(runID: runID, swapID: swapID, reason: reason, oldServerStopped: rolledBack ? false : finalState.oldServerStopped, rolledBack: rolledBack)), for: slot)
            }
        })
    }

    private func executeReconcileModelSwap(for slot: ComputeSlotModel, runID: UInt64, swapID: UInt64) {
        guard case .reconciling(let activeRun, let activeSwap, let target, let previousConfig, _) = slot.modelSwapMachine.state,
              activeRun == runID, activeSwap == swapID else { return }
        guard let accountID = effectiveAccountID(for: slot), let endpoint = slot.pipelineMachine.activeEndpoint, let sessionName = slot.activeSessionName else {
            applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)), for: slot)
            return
        }
        let opEpoch = slot.slotOperationEpoch
        recordTimelineMilestone(for: slot, stage: "model_swap_reconcile_start", detail: "swap=\(swapID) endpoint=\(endpoint)")
        slot.tasks.set(.modelSwapReconcile, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            let inFlightPhases: Set<String> = ["downloading", "switching", "starting", "restarting", "swapping", "installing_llama", "warming_up"]
            let maxPolls = 180
            do {
                for pollIndex in 0..<maxPolls {
                    let snapshot = try await self.backend.reconcileRemoteWorkload(accountID: accountID, endpoint: endpoint, sessionName: sessionName)
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                          slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                    if let snapshot {
                        if let measured = snapshot.measuredVRAMGB ?? snapshot.serving?.measuredVRAMGB, measured.isFinite, measured > 0 {
                            slot.activeMeasuredVRAMGB = measured
                        }
                        self.applyWorkloadSnapshotTelemetry(snapshot, for: slot)
                        if inFlightPhases.contains(snapshot.phase.lowercased()), !snapshot.rolledBack, pollIndex + 1 < maxPolls {
                            let mappedStage: ComputeWorkloadStage = switch snapshot.stage?.lowercased() {
                            case "starting_server", "restarting": .startingServer
                            case "health_checking", "warming_up": .healthChecking
                            default: .pullingModel
                            }
                            slot.telemetry.modelSwapProgress = ComputeWorkloadProgress(
                                stage: mappedStage,
                                fractionCompleted: snapshot.progress,
                                downloadedGB: snapshot.downloadedGB,
                                totalGB: snapshot.totalGB,
                                measuredVRAMGB: snapshot.measuredVRAMGB,
                                oldServerStopped: snapshot.oldServerStopped
                            )
                            let pollDelay: Duration = self.enableIO ? .seconds(2) : .milliseconds(25)
                            try? await Task.sleep(for: pollDelay)
                            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                                  slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                            continue
                        }
                        var outcome = snapshot.toModelSwapReconcileOutcome(target: target, previousConfig: previousConfig)
                        if case .previousModelLive = outcome {
                            if let serving = snapshot.serving {
                                self.applyRemoteServingInfoToActiveConfig(serving, for: slot, actualContextWindow: snapshot.actualContextWindow, measuredVRAMGB: snapshot.measuredVRAMGB)
                            } else {
                                slot.activeExecutionConfig = previousConfig
                            }
                        } else if case .targetLive(let resolvedTarget) = outcome, let serving = snapshot.serving {
                            self.applyRemoteServingInfoToActiveConfig(serving, for: slot, actualContextWindow: snapshot.actualContextWindow, measuredVRAMGB: snapshot.measuredVRAMGB)
                            // Passive recovery (`buildRemoteSwapTarget` when `candidate.contextWindow` is absent) can start with
                            // a stale fallback contextLength equal to `previousConfig`; carry forward the authoritative remote
                            // serving preset so `.commitSwappedConfig` does not clobber active/draft/lease context back down.
                            let syncedContext = slot.effectiveExecutionConfig.effectiveContextLengthPreset
                            if resolvedTarget.recipe == .llm,
                               resolvedTarget.contextLength == previousConfig.effectiveContextLengthPreset,
                               syncedContext != resolvedTarget.contextLength
                            {
                                outcome = .targetLive(ComputeModelSwapTarget(
                                    recipe: resolvedTarget.recipe,
                                    modelID: resolvedTarget.modelID,
                                    customModelRepoID: resolvedTarget.customModelRepoID,
                                    quantization: resolvedTarget.quantization,
                                    contextLength: syncedContext,
                                    displayName: resolvedTarget.displayName
                                ))
                            }
                        }
                        if let err = snapshot.error, !err.isEmpty {
                            slot.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(err)
                        }
                        self.recordTimelineMilestone(for: slot, stage: "model_swap_reconcile_done", detail: "phase=\(snapshot.phase) rolledBack=\(snapshot.rolledBack)")
                        self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: outcome)), for: slot)
                        return
                    }
                    if let fallbackOutcome = await self.probeLocalTunnelModelsForReconcile(for: slot, target: target, previousConfig: previousConfig) {
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                        self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: fallbackOutcome)), for: slot)
                        return
                    }
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                          slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)), for: slot)
                    return
                }
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "model_swap_reconcile") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileCompleted(runID: runID, swapID: swapID, outcome: .sessionLost404)), for: slot)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                    self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)), for: slot)
                }
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.pipelineMachine.activeRunID == runID, slot.modelSwapMachine.activeSwapID == swapID else { return }
                slot.modelSwapLastErrorDetails = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(self.localizedBackendError(error))
                self.applyModelSwapEffects(slot.modelSwapMachine.transition(.reconcileFailed(runID: runID, swapID: swapID, reason: .backendError)), for: slot)
            }
        })
    }

    private func probeLocalTunnelModelsForReconcile(for slot: ComputeSlotModel, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig) async -> ColabModelSwapMachine.ReconcileOutcome? {
        guard enableIO, slot.tunnelMachine.isSSHConnected, slot.effectiveExecutionConfig.recipe == .llm else { return nil }
        let port = slot.activeTunnelHandle?.localPort ?? slot.effectiveExecutionConfig.localPort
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

    private func adoptPreTunnelLocalPortInCoordinator(_ port: Int, for slot: ComputeSlotModel) -> Bool {
        guard slot.activeTunnelHandle == nil, let rec = coordinator.slot(for: slot.id) else { return false }
        if rec.localPort == port { return true }
        let extra = runtimeExtraOccupiedPorts(excluding: slot.id)
        guard coordinator.validateLocalPort(port, for: slot.id, excluding: extra) == nil else { return false }
        if rec.isIdle {
            return (try? coordinator.updateSlotLocalPort(port, for: slot.id, excluding: extra).get()) != nil
        }
        guard rec.phase == .starting else { return false }
        let savedEndpoint = rec.endpoint
        let savedAccount = rec.accountID
        let savedAccelerator = rec.accelerator
        let savedActivity = rec.activityMode
        _ = coordinator.completeStop(slotID: slot.id)
        let updated = coordinator.updateSlotLocalPort(port, for: slot.id, excluding: extra)
        if let savedEndpoint {
            _ = coordinator.attachEndpoint(savedEndpoint, to: slot.id, phase: .starting, accountID: savedAccount, accelerator: savedAccelerator)
        } else {
            _ = coordinator.beginStarting(slotID: slot.id, accountID: savedAccount, accelerator: savedAccelerator)
        }
        _ = coordinator.updateSlotActivityMode(savedActivity, for: slot.id)
        return (try? updated.get()) != nil
    }

    private func applyRemoteServingInfoToActiveConfig(
        _ serving: RemoteWorkloadServingInfo,
        for slot: ComputeSlotModel,
        actualContextWindow: Int? = nil,
        measuredVRAMGB: Double? = nil
    ) {
        if let measured = measuredVRAMGB ?? serving.measuredVRAMGB, measured.isFinite, measured > 0 {
            slot.activeMeasuredVRAMGB = measured
        }
        var cfg = slot.effectiveExecutionConfig
        if let recipeRaw = serving.recipe, let r = ComputeRecipe(rawValue: recipeRaw) { cfg.recipe = r }
        if let q = Self.parseQuantizationPreset(serving.quant) { cfg.quantization = q }
        if let port = serving.port, ComputeDraftConfig.validatePort(port) == nil {
            slot.activeRemoteServingPort = port
            // Adopt serving.port locally ONLY pre-tunnel AND if atomically reserved in `coordinator`
            // without colliding with sibling slots; once an SSH tunnel handle is open or running, keep localPort fixed.
            if slot.activeTunnelHandle == nil, adoptPreTunnelLocalPortInCoordinator(port, for: slot) {
                cfg.localPort = port
                if slot.draftConfig.localPort != port {
                    slot.draftConfig.localPort = port
                }
                slot.portInputDraft = String(port)
                slot.portAutoAdjustedFrom = nil
            }
        }
        if let builtIn = Self.matchBuiltInModel(recipe: cfg.recipe, alias: serving.alias, repo: serving.repo, modelID: nil) {
            cfg.modelID = builtIn.id
            cfg.customModelRepoID = nil
        } else if let repo = serving.repo, let canonical = CanonicalHFRepoID(repo) {
            cfg.customModelRepoID = canonical.value
            ensureCustomModelMetadataLoaded(repoID: canonical.value, recipe: cfg.recipe)
        }
        if cfg.recipe == .llm,
           let remoteCtx = actualContextWindow ?? serving.contextWindow, remoteCtx > 0,
           let matchedPreset = ComputeContextLengthOption.matching(tokenCount: remoteCtx)
        {
            if let override = cfg.extraLlamaContextOverride {
                // Only clear a conflicting positive `-c` override (e.g. stale local `-c 65536` when remote serves 256K).
                // Preserve matching overrides (`override == remoteCtx`) and native-max (`-c 0`).
                if override > 0 && override != remoteCtx {
                    cfg.extraLlamaArgs = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: cfg.extraLlamaArgs)
                    cfg.contextLength = matchedPreset
                }
            } else {
                let resolvedVRAM = slot.activeMeasuredVRAMGB ?? measuredVRAMGB ?? serving.measuredVRAMGB
                let autoCtx = CodingAgentEndpointDescriptor.recommendedContextWindow(
                    measuredVRAMGB: resolvedVRAM,
                    accelerator: cfg.accelerator
                )
                let modelMax = modelSpec(for: cfg)?.maxContextTokens
                let effectiveAutoCtx = modelMax.map { min($0, autoCtx) } ?? autoCtx
                if cfg.contextLength == .auto {
                    if remoteCtx != effectiveAutoCtx {
                        cfg.contextLength = matchedPreset
                    }
                } else if cfg.contextLength.tokenCount != remoteCtx {
                    cfg.contextLength = matchedPreset
                }
            }
        }
        slot.activeExecutionConfig = cfg
    }

    private func applyWorkloadSnapshotTelemetry(_ snapshot: RemoteWorkloadSnapshot, for slot: ComputeSlotModel) {
        let isAuthoritativeServing = (snapshot.phase.lowercased() == "ready") || (snapshot.rolledBack && snapshot.serving != nil)
        let previousContextWindow = slot.activeActualContextWindow

        if let measured = snapshot.measuredVRAMGB ?? snapshot.serving?.measuredVRAMGB, measured.isFinite, measured > 0 {
            slot.activeMeasuredVRAMGB = measured
        }
        if let tok = snapshot.measuredTokPerSec, tok.isFinite, tok > 0 {
            slot.activeMeasuredTokPerSec = tok
        } else if isAuthoritativeServing {
            slot.activeMeasuredTokPerSec = nil
        }
        if let ctx = snapshot.actualContextWindow ?? snapshot.serving?.contextWindow, ctx > 0 {
            slot.activeActualContextWindow = ctx
        } else if isAuthoritativeServing {
            slot.activeActualContextWindow = nil
        }
        if let mmproj = snapshot.mmprojFile, !mmproj.isEmpty {
            slot.activeMMProjFile = mmproj
        } else if isAuthoritativeServing {
            slot.activeMMProjFile = nil
        }
        if let display = snapshot.displayName, !display.isEmpty {
            slot.activeRemoteDisplayName = display
        } else if isAuthoritativeServing {
            slot.activeRemoteDisplayName = nil
        }

        if slot.activeActualContextWindow != previousContextWindow,
           case .ready(let activeRunID, _, _) = slot.pipelineMachine.state,
           !slot.modelSwapMachine.isBusy {
            reconcileCodingAgentsForOwnerSlotIfReady(slot, runID: activeRunID)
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

        let resolvedContext: ComputeContextLengthOption = {
            guard recipe == .llm else { return fallbackBase.effectiveContextLengthPreset }
            if let candCtx = wl.candidate?.contextWindow, candCtx > 0,
               let matchedPreset = ComputeContextLengthOption.matching(tokenCount: candCtx)
            {
                if fallbackBase.effectiveContextLengthPreset == .auto && fallbackBase.extraLlamaContextOverride == nil {
                    let resolvedVRAM = wl.measuredVRAMGB ?? wl.candidate?.measuredVRAMGB ?? wl.serving?.measuredVRAMGB
                    let autoCtx = CodingAgentEndpointDescriptor.recommendedContextWindow(
                        measuredVRAMGB: resolvedVRAM,
                        accelerator: fallbackBase.accelerator
                    )
                    let modelMax = resolveModelSpec(recipe: recipe, modelID: resolvedModelID, customRepoID: resolvedCustomRepo)?.maxContextTokens
                    let effectiveAutoCtx = modelMax.map { min($0, autoCtx) } ?? autoCtx
                    if candCtx == effectiveAutoCtx {
                        return .auto
                    }
                }
                return matchedPreset
            }
            return fallbackBase.effectiveContextLengthPreset
        }()

        return ComputeModelSwapTarget(
            recipe: recipe,
            modelID: resolvedModelID,
            customModelRepoID: resolvedCustomRepo,
            quantization: quant,
            contextLength: resolvedContext,
            displayName: wl.displayName ?? ""
        )
    }

    private func persistShuttleLeaseDisposition(
        for slot: ComputeSlotModel,
        accountID: String,
        endpoint: String,
        sessionName: String?,
        shuttleState: RemoteOwnerLeaseState?,
        lastKnownLeaseEpoch: Int?,
        handedOffToDeviceName: String?
    ) {
        let resolvedExec = slot.effectiveExecutionConfig
        let accelerator = slot.activeAllocationAccelerator ?? slot.activeRunLease?.accelerator ?? resolvedExec.accelerator
        let acquiredAt = slot.billingStartedAt
            ?? (slot.activeRunLease?.endpoint == endpoint ? (slot.activeRunLease?.acquiredAt ?? clockProvider()) : clockProvider())
        persistActiveRunLease(ActiveRunLease(
            slotID: slot.id,
            accountID: accountID,
            endpoint: endpoint,
            sessionName: sessionName ?? slot.activeSessionName ?? slot.activeRunLease?.sessionName,
            accelerator: accelerator,
            localPort: resolvedExec.localPort,
            recipe: resolvedExec.recipe,
            enableCloudflare: resolvedExec.enableCloudflareTunnel,
            acquiredAt: acquiredAt,
            shuttleState: shuttleState,
            lastKnownLeaseEpoch: lastKnownLeaseEpoch,
            handedOffToDeviceName: handedOffToDeviceName,
            contextLength: resolvedExec.contextLength,
            extraLlamaArgs: resolvedExec.extraLlamaArgs
        ), for: slot)
    }

    private func reconcileRemoteWorkloadAfterReattach(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) {
        guard !isTerminating, isSlotLive(slot), let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else { return }
        let hadRemoteSwapdAlive = slot.pendingAttachRemoteSwapdAlive
        let attachSwapTarget = slot.pendingAttachRemoteSwapTarget
        slot.pendingAttachRemoteSwapdAlive = false
        slot.pendingAttachRemoteSwapTarget = nil
        if hadRemoteSwapdAlive, slot.modelSwapMachine.state == .idle, slot.effectiveExecutionConfig.recipe.supportsModelHotSwap {
            let target = attachSwapTarget ?? ComputeModelSwapTarget.fromConfig(slot.effectiveExecutionConfig)
            applyModelSwapEffects(slot.modelSwapMachine.transition(.startReconcileAfterRestart(
                runID: runID, target: target, previousConfig: slot.effectiveExecutionConfig, pipelineIsRunning: slot.pipelineMachine.isRunning
            )), for: slot)
            return
        }
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.reattachReconcile, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            guard let snapshot = try? await self.backend.reconcileRemoteWorkload(accountID: accountID, endpoint: endpoint, sessionName: sessionName) else { return }
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                  slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
            if let serving = snapshot.serving {
                self.applyRemoteServingInfoToActiveConfig(serving, for: slot, actualContextWindow: snapshot.actualContextWindow, measuredVRAMGB: snapshot.measuredVRAMGB)
            }
            self.applyWorkloadSnapshotTelemetry(snapshot, for: slot)
            if Self.remoteSwapInFlightPhases.contains(snapshot.phase.lowercased()), slot.modelSwapMachine.state == .idle,
               slot.effectiveExecutionConfig.recipe.supportsModelHotSwap {
                let target = self.buildRemoteSwapTarget(from: snapshot, fallbackBase: slot.effectiveExecutionConfig)
                self.applyModelSwapEffects(slot.modelSwapMachine.transition(.startReconcileAfterRestart(
                    runID: runID, target: target, previousConfig: slot.effectiveExecutionConfig, pipelineIsRunning: slot.pipelineMachine.isRunning
                )), for: slot)
            } else {
                self.reconcileCodingAgentsForOwnerSlotIfReady(slot, runID: runID)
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
                if lower.contains("rolled_back=true") || lower.contains("oom") || lower.contains("exited_early") || lower.contains("disk_insufficient") || lower.contains("hf_auth") || lower.contains("incomplete_gguf_shards") {
                    return false
                }
                return ["connection", "broken_pipe", "eof", "network", "transport", "poll_timeout", "exec_timeout"].contains(where: lower.contains)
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
        if stage == .downloading || ["hf_not_found_404", "incomplete_gguf_shards", "disk_insufficient", "download", "hf_hub", "disk", "space"].contains(where: lower.contains) { return .downloadFailed }
        if stage == .restartingServer { return .serverStartOrOOMFailed }
        if stage == .healthChecking { return .healthCheckTimeout }
        return oldServerStopped ? .serverStartOrOOMFailed : .backendError
    }

    private func diagnosticModelSwapSummary(for slot: ComputeSlotModel) -> String? {
        switch slot.modelSwapMachine.state {
        case .idle: nil
        case .swapping(_, let id, let t, let s, let old, _): "swapping(id=\(id), target=\(t.displayName), stage=\(s.rawValue), oldStillServing=\(old))"
        case .canceling(_, let id, let t, let old, _): "canceling(id=\(id), target=\(t.displayName), oldStillServing=\(old))"
        case .reconciling(_, let id, let t, _, let trigger): "reconciling(id=\(id), target=\(t.displayName), trigger=\(trigger.rawValue))"
        case .succeeded(_, let id, let t): "succeeded(id=\(id), target=\(t.displayName))"
        case .failed(_, let id, let t, let r, let old, let rolledBack, _): "failed(id=\(id), target=\(t.displayName), reason=\(r.rawValue), oldStillServing=\(old), rolledBack=\(rolledBack))"
        }
    }

    // MARK: - Sniper FSM Execution (Per-Slot Isolated)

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

    private func transitionSniper(_ event: ComputeSniperMachine.Event, for slot: ComputeSlotModel) -> [ComputeSniperMachine.Effect] {
        let beforeArmed = slot.currentPersistedArmedSniperState()
        let oldPhase = SniperCoarsePhase(slot._sniperMachine.state)
        let effects = slot._sniperMachine.transition(event)
        let newPhase = SniperCoarsePhase(slot._sniperMachine.state)
        let newRemaining = slot._sniperMachine.state.remainingSeconds
        if slot.telemetry.sniperRemainingSeconds != newRemaining { slot.telemetry.sniperRemainingSeconds = newRemaining }
        if oldPhase != newPhase {
            if case .waiting(_, _, _, _, _, let attempt, _, _, _, _, _, _, _, let rem, let backoff) = slot._sniperMachine.state {
                let isSameWaitRound: Bool = if case .waiting(_, _, let oldAttempt, _, _, let oldBackoff) = oldPhase,
                    oldAttempt == attempt, oldBackoff == backoff, slot.sniperWaitTotalSeconds > 0 { true } else { false }
                if isSameWaitRound && backoff != .capacity503 && backoff != .acceleratorFallback400 {
                    slot.sniperWaitTotalSeconds = max(slot.sniperWaitTotalSeconds, rem)
                } else {
                    slot.sniperWaitTotalSeconds = max(1, rem)
                }
            } else if slot.sniperWaitTotalSeconds != 0 {
                slot.sniperWaitTotalSeconds = 0
            }
            slot.sniperPhaseRevision &+= 1
            if slot.id == selectedSlotID { reconcileActivePopoverWithState() }
        } else if slot._sniperMachine.state.isWaiting && newRemaining > slot.sniperWaitTotalSeconds {
            slot.sniperWaitTotalSeconds = newRemaining
        }
        if beforeArmed != slot.currentPersistedArmedSniperState() { schedulePersistState() }
        return effects
    }

    private func applySniperEffects(_ effects: [ComputeSniperMachine.Effect], for slot: ComputeSlotModel) {
        guard isSlotLive(slot) else { return }
        if let gen = slot._sniperMachine.state.activeGeneration {
            slot.lastObservedSniperGeneration = gen
        }
        for effect in effects {
            switch effect {
            case .cancelTickTimer:
                slot.tasks.cancel(.sniperTick)
            case .startTickTimer(let generation):
                let tickDuration = sniperTickDuration
                slot.tasks.set(.sniperTick, task: Task { [weak self, weak slot] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: tickDuration)
                        guard !Task.isCancelled, let self, let slot, self.isSlotLive(slot),
                              slot._sniperMachine.state.activeGeneration == generation else { return }
                        let tickNow = self.clockProvider()
                        let effectiveBusy = slot.pipelineMachine.isBusy || self.isOtherSlotHoldingGlobalSniperPace(excluding: slot.id, now: tickNow)
                        self.applySniperEffects(
                            self.transitionSniper(.reconcileClock(generation: generation, now: tickNow, pipelineBusy: effectiveBusy, calendar: self.calendar), for: slot),
                            for: slot
                        )
                    }
                })
            case .updateActivityMode(let mode):
                slot.sniperRequestedActivityMode = mode
                _ = syncSlotIntoCoordinator(slot)
                reconcileSystemActivityAssertion()
            case .launchProbe(let generation, let candidate, let attempt):
                guard !slot.pipelineMachine.isBusy else { continue }
                var execConfig = slot.draftConfig
                execConfig.accelerator = candidate.accelerator
                execConfig.requestHighMem = candidate.requestHighMem
                execConfig.require80GB = candidate.require80GB
                let isWindowed: Bool = if case .probing(_, .windowed, _, _, _, _, _, _, _, _, _, _, _) = slot._sniperMachine.state { true } else { false }
                slot.activeRunInitialMaxRunMinutes = guardsConfig.maxRunMinutes
                if isWindowed && sniperScheduleConfig.extendIdleGuardOnGrab {
                    if execConfig.idleShutdownMinutes > 0 { execConfig.idleShutdownMinutes = ComputeGuardsConfig.maxIdleMinutes }
                    slot.activeRunMaxRunMinutesOverride = guardsConfig.maxRunMinutes > 0 ? ComputeGuardsConfig.maxRunMinutesLimit : nil
                } else {
                    slot.activeRunMaxRunMinutesOverride = nil
                }
                slot.activeExecutionConfig = execConfig
                slot.activeRunOriginatesFromSniper = true
                slot.wasAcquiredBySniper = false
                lastGlobalSniperProbeSlotID = slot.id
                lastGlobalSniperProbeStartedAt = clockProvider()
                logCompute(.info, "[\(slot.displayAlias)] Sniper launching GPU allocation attempt \(attempt)/\(slot._sniperMachine.state.maxAttempts) (\(candidate.accelerator.cliFlagValue), highMem=\(candidate.requestHighMem), require80GB=\(candidate.require80GB), gen=\(generation))")
                slot.isSniperLaunchInFlight = true
                requestStartRun(for: slot.id, confirmUnknownVRAM: slot.sniperConfirmedUnknownVRAM)
                slot.isSniperLaunchInFlight = false
            }
        }
        _ = syncSlotIntoCoordinator(slot)
        reconcileSystemActivityAssertion()
        if case .stopped(let stopReason) = slot._sniperMachine.state {
            dispatchWebhookForSniperStoppedIfNeeded(for: slot, stopReason: stopReason)
        }
    }

    private func activeSniperProbeContext(for slot: ComputeSlotModel) -> (gen: UInt64, accelerator: ColabAccelerator?)? {
        guard case .probing(let gen, _, _, let candidates, let idx, _, _, _, _, _, _, _, _) = slot._sniperMachine.state else { return nil }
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

    private func reconcileSniperWithPipelineState(for slot: ComputeSlotModel) {
        switch slot.pipelineMachine.state {
        case .mountingDrive, .bootstrapping, .workloadFailed, .exposing, .channelUnavailable, .ready, .recoveringTunnel, .reattaching:
            if let probe = activeSniperProbeContext(for: slot) {
                let now = clockProvider()
                if lastGlobalSniperProbeSlotID == slot.id { lastGlobalSniperProbeSettledAt = now }
                if let gpu = slot.activeAllocationAccelerator ?? probe.accelerator { recordSniperTelemetry(at: now, accelerator: gpu, outcome: .acquired) }
                slot.wasAcquiredBySniper = true; logCompute(.info, "[\(slot.displayAlias)] GPU allocated; sniper acquired resource cleanly")
                applySniperEffects(transitionSniper(.probeSucceeded(generation: probe.gen), for: slot), for: slot)
            } else if slot._sniperMachine.state.isActive { cancelSniper(for: slot.id) }
        case .failed(let reason):
            if let probe = activeSniperProbeContext(for: slot) {
                let outcome: SniperProbeOutcome = (reason == .preflightRejected && slot.lastPreflightBlockedReason != nil)
                    ? Self.sniperOutcome(forBlockedReason: slot.lastPreflightBlockedReason!) : SniperProbeOutcome.fromPipelineFailureReason(reason)
                let now = clockProvider(), prevAttempt = slot._sniperMachine.state.currentAttempt
                if lastGlobalSniperProbeSlotID == slot.id { lastGlobalSniperProbeSettledAt = now }
                if let gpu = probe.accelerator ?? slot.activeExecutionConfig?.accelerator { recordSniperTelemetry(at: now, accelerator: gpu, outcome: Self.telemetryOutcome(for: outcome)) }
                applySniperEffects(transitionSniper(.probeOutcome(generation: probe.gen, outcome: outcome, now: now, jitterUnit: jitterUnitProvider(), calendar: calendar), for: slot), for: slot)
                switch slot._sniperMachine.state {
                case .stopped(let r): logCompute(.warning, "[\(slot.displayAlias)] Sniper halted after attempt \(prevAttempt): \(r)")
                case .waiting(_, _, _, _, _, let nextA, let maxA, _, _, _, _, _, _, let rem, let b):
                    let streakSuffix = (b == .capacity503 && slot._sniperMachine.consecutiveCapacity503 > 0) ? ", streak=\(slot._sniperMachine.consecutiveCapacity503)" : ""
                    logCompute(.info, "[\(slot.displayAlias)] Sniper attempt \(prevAttempt) settled (\(b)\(streakSuffix)); next \(nextA)/\(maxA) in \(rem)s")
                case .armed: logCompute(.info, "[\(slot.displayAlias)] Sniper window ended on attempt \(prevAttempt); rolled over to next daily window")
                case .idle, .probing: break
                }
            } else if immediateAutoRetryEnabled
                && slot.sniperMachine.state == .idle
                && reason.supportsAutoRetry
                && slot.concurrencyLimit412Context?.isLikelyConcurrencyLimit != true
            {
                applySniperEffects(transitionSniper(.startImmediate(cadence: sniperScheduleConfig.cadence, candidates: compatibleSniperLadder(for: slot.id), maxAttempts: ComputeSniperMachine.defaultImmediateMaxAttempts, keepMacAwake: sniperScheduleConfig.keepMacAwakeInWindow, now: clockProvider(), jitterUnit: jitterUnitProvider(), pipelineBusy: slot.pipelineMachine.isBusy), for: slot), for: slot)
                logCompute(.info, "[\(slot.displayAlias)] GPU capacity unavailable; immediate sniper armed (cadence=\(sniperScheduleConfig.cadence.rawValue))")
            }
        case .preflight, .allocating, .canceling: break
        case .parkedForShuttle, .handedOff:
            if slot._sniperMachine.state.isActive { cancelSniper(for: slot.id) }
        case .idle, .sessionLost, .windingDown, .receipt:
            if slot._sniperMachine.state.isProbing { cancelSniper(for: slot.id) }
            else if slot.pipelineMachine.state == .idle, case .stopped(.acquired) = slot._sniperMachine.state {
                applySniperEffects(transitionSniper(.dismissToIdle, for: slot), for: slot)
            }
        }
    }

    // MARK: - Pipeline Step Executors (Per-Slot Isolated + 412 Concurrency Guidance)

    private func executePreflight(for slot: ComputeSlotModel, runID: UInt64) {
        slot.lastPreflightBlockedReason = nil
        let isSniper = slot.activeRunOriginatesFromSniper, configToValidate = slot.effectiveExecutionConfig
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            if self.toolchainReport == nil {
                self.toolchainReport = try? await self.backend.inspectToolchain(requiresPySocks: self.requiresPySocksForProxy)
            }
            guard self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
            var verdict = self.launchGateVerdict(for: configToValidate, in: slot)
            if isSniper, case .blocked(.balanceUnknown) = verdict, let accountID = self.effectiveAccountID(for: slot) {
                await self.refreshUsageAndSessions(for: accountID)
                guard self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                verdict = self.launchGateVerdict(for: configToValidate, in: slot)
            }
            if !configToValidate.isExtraLlamaArgsValid {
                self.applyPipelineEffects(slot.pipelineMachine.transition(.preflightFailed(runID: runID)), for: slot)
                return
            }
            if case .blocked(let reason) = verdict {
                slot.lastPreflightBlockedReason = reason
                self.applyPipelineEffects(slot.pipelineMachine.transition(.preflightFailed(runID: runID)), for: slot)
                return
            }
            self.applyPipelineEffects(slot.pipelineMachine.transition(.preflightPassed(runID: runID)), for: slot)
        })
    }

    private func makeUniqueSessionName(for slot: ComputeSlotModel, recipe: ComputeRecipe, runID: UInt64) -> String {
        nextAllocationSessionSequence &+= 1
        let deviceTag = Self.shortDeviceTag(from: localDeviceIdentity.deviceID)
        if slot.id.isPrimary {
            return "himalaya-\(recipe.rawValue)-\(deviceTag)-\(nextAllocationSessionSequence)"
        }
        let slotTag = Self.shortSlotTag(from: slot.id.rawValue)
        return "himalaya-\(recipe.rawValue)-\(deviceTag)-\(slotTag)-\(nextAllocationSessionSequence)"
    }

    private func executeAllocateSession(for slot: ComputeSlotModel, runID: UInt64, attempt: Int) {
        guard let accountID = effectiveAccountID(for: slot) else {
            slot.lastAllocationError = .activeAccountNotAdopted
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)), for: slot)
            return
        }
        let execConfig = slot.effectiveExecutionConfig
        let sessionName = makeUniqueSessionName(for: slot, recipe: execConfig.recipe, runID: runID)
        let opEpoch = slot.slotOperationEpoch
        slot.pendingAllocationSessionName = sessionName
        slot.pendingAllocationNotebookHash = UUID().uuidString.lowercased()
        slot.preAllocationKnownEndpoints = Set(externalSessionsByEndpoint.keys)
            .union(managedSessionCacheByEndpoint.keys)
            .union(orphanBannerMachine.endpoints)
            .union(coordinator.managedEndpoints)
        slot.preAllocationHadBaselineSessionScan = completedInitialSessionScanAccounts.contains(accountID)
        slot.pendingAllocationAccelerator = execConfig.accelerator
        // P0-3 + Stability Upgrade #5: Register PendingAllocationReservation BEFORE starting `allocateSession`
        // so concurrent account refreshes can NEVER auto-recover this slot's newly allocated GPU onto an idle sibling.
        _ = syncSlotIntoCoordinator(slot)
        _ = coordinator.reservePendingAllocation(slotID: slot.id, accountID: accountID, sessionName: sessionName)
        refreshCachedProjectionSnapshots()
        let request = ComputeAllocationRequest(
            accountID: accountID, sessionName: sessionName, accelerator: execConfig.accelerator,
            requestHighMem: execConfig.requestHighMem, require80GB: execConfig.effectiveRequire80GB
        )
        let allocateTask = Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer {
                if slot.slotOperationEpoch == opEpoch, slot.pendingAllocationSessionName == sessionName {
                    slot.activeAllocationTask = nil
                }
            }
            let allocStartedAt = self.clockProvider()
            do {
                let result = try await self.backend.allocateSession(request: request)
                if slot.pendingAllocationSessionName == sessionName {
                    slot.pendingAllocationSessionName = nil
                    slot.pendingAllocationAccelerator = nil
                }
                guard !self.isTerminating else {
                    self.coordinator.clearPendingAllocation(slotID: slot.id)
                    // Phase 0/3: App is terminating while allocation landed — persist lease for restart recovery, NEVER unassign!
                    let lease = ActiveRunLease(
                        slotID: slot.id,
                        accountID: accountID, endpoint: result.endpoint, sessionName: result.sessionName,
                        accelerator: result.accelerator, localPort: execConfig.localPort, recipe: execConfig.recipe,
                        enableCloudflare: execConfig.enableCloudflareTunnel, acquiredAt: self.clockProvider(),
                        contextLength: execConfig.contextLength, extraLlamaArgs: execConfig.extraLlamaArgs
                    )
                    self.persistActiveRunLease(lease, for: slot)
                    return
                }
                guard self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch else {
                    if self.coordinator.slot(for: slot.id)?.phase != .stopping {
                        self.coordinator.clearPendingAllocation(slotID: slot.id)
                    }
                    return
                }
                // Stability-R1 P0-1: If cancellation raced right as `backend.allocateSession` returned a result,
                // NEVER call `attachEndpoint`, NEVER overwrite `lastErrorDetails` with `endpoint_already_owned`,
                // and NEVER tear down `PendingAllocationReservation` while `.stopping` cancel reconcile is running.
                if Task.isCancelled || slot.pipelineMachine.isCanceling {
                    if slot.pipelineMachine.isCanceling {
                        self.inFlightReleasingRejectedEndpoints.insert(result.endpoint)
                        slot.cancelledAllocationLateResult = (endpoint: result.endpoint, sessionName: result.sessionName)
                    } else {
                        self.coordinator.clearPendingAllocation(slotID: slot.id)
                        let ep = result.endpoint
                        let sn = result.sessionName
                        self.inFlightReleasingRejectedEndpoints.insert(ep)
                        let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: ep)
                        Task { @MainActor [weak self, backend = self.backend] in
                            defer { self?.inFlightReleasingRejectedEndpoints.remove(ep) }
                            do {
                                let res = try await backend.stopAndVerifySession(
                                    accountID: accountID,
                                    endpoint: ep,
                                    sessionName: sn,
                                    saveToDrive: false,
                                    releaseToken: token
                                )
                                if !res.verifiedStopped {
                                    self?.surfaceUnverifiedRejectedEndpoint(ep, accountID: accountID, detail: self?.l10nProvider().computeStopUnverifiedSummary)
                                }
                            } catch {
                                self?.surfaceUnverifiedRejectedEndpoint(ep, accountID: accountID, detail: self?.localizedBackendError(error))
                            }
                        }
                    }
                    return
                }
                if slot.pipelineMachine.activeRunID != runID {
                    self.coordinator.clearPendingAllocation(slotID: slot.id)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationSucceeded(runID: runID, endpoint: result.endpoint, requiresDriveMount: false, deferDriveMountAfterBootstrap: false)), for: slot)
                    return
                }
                if execConfig.effectiveRequire80GB && result.measuredVRAMGB > 0 && result.measuredVRAMGB < 70.0 {
                    // Stability-R1 P1-1: Isolate rejected 40GB endpoint across the entire 1-12s stop window AND keep
                    // `PendingAllocationReservation` intact on retry attempts (and across `.stopping` on final attempt)
                    // so concurrent refreshes can NEVER hijack the releasing 40GB GPU onto an idle sibling slot!
                    self.inFlightReleasingRejectedEndpoints.insert(result.endpoint)
                    slot.activeSessionName = result.sessionName
                    if attempt >= ColabPipelineMachine.maxAllocationAttempts {
                        slot.activeRunAccountID = accountID
                        slot.pendingReleaseToken = UserReleaseToken(source: .explicitGuardShutdown, endpoint: result.endpoint)
                    }
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationInsufficientVRAM(runID: runID, rejectedEndpoint: result.endpoint)), for: slot)
                    return
                }
                // Enforce strict 1-to-1 endpoint ownership via coordinator before attaching (auto-clears pending reservation).
                guard case .success = self.coordinator.attachEndpoint(
                    result.endpoint,
                    to: slot.id,
                    phase: .starting,
                    accountID: accountID,
                    accelerator: result.accelerator
                ) else {
                    self.coordinator.clearPendingAllocation(slotID: slot.id)
                    slot.lastErrorDetails = self.localizedBackendError(ComputeBackendError.backendFailure(code: "endpoint_already_owned"))
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationCapacity503)), for: slot)
                    return
                }
                self.reconcileOrphanBannerWithManagedEndpoints()
                let acquiredAt = self.clockProvider()
                slot.activeRunAccountID = accountID
                slot.activeSessionName = result.sessionName
                slot.activeMeasuredVRAMGB = result.measuredVRAMGB
                slot.activeAllocationAccelerator = result.accelerator
                slot.activeRuntimeRegion = result.runtimeRegion
                slot.lastAllocationError = nil
                slot.concurrencyLimit412Context = nil
                slot.billingStartedAt = acquiredAt
                let effectiveMaxRun = self.effectiveActiveMaxRunMinutes(for: slot)
                slot.watchdogDeadlineAt = effectiveMaxRun > 0 ? acquiredAt.addingTimeInterval(TimeInterval(effectiveMaxRun * 60)) : nil
                // Phase 0/3: Persist ActiveRunLease atomically the instant endpoint is obtained (LeaseBeforeBootstrap).
                self.persistActiveRunLease(ActiveRunLease(
                    slotID: slot.id,
                    accountID: accountID, endpoint: result.endpoint, sessionName: result.sessionName,
                    accelerator: result.accelerator, localPort: execConfig.localPort, recipe: execConfig.recipe,
                    enableCloudflare: execConfig.enableCloudflareTunnel, acquiredAt: acquiredAt,
                    contextLength: execConfig.contextLength, extraLlamaArgs: execConfig.extraLlamaArgs
                ), for: slot)
                self.logCompute(.info, "[\(slot.displayAlias)] Allocated GPU \(result.accelerator.cliFlagValue) (\(Int(result.measuredVRAMGB)) GB) attempt=\(attempt)")
                self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationSucceeded(
                    runID: runID, endpoint: result.endpoint, requiresDriveMount: execConfig.mountDrive,
                    deferDriveMountAfterBootstrap: execConfig.recipe != .comfyui
                )), for: slot)
                self.dispatchLarkWebhookIfEligible(for: slot, runID: runID, kind: .gpuAcquired)
            } catch {
                if slot.pendingAllocationSessionName == sessionName {
                    slot.pendingAllocationSessionName = nil
                    slot.pendingAllocationAccelerator = nil
                }
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else {
                    // Preserve pending reservation across `.stopping` (`canceling(.inFlightAllocation)`) until
                    // `executeAbortAllocationAndReconcile` finishes and calls `coordinator.completeStop`.
                    if self.coordinator.slot(for: slot.id)?.phase != .stopping {
                        self.coordinator.clearPendingAllocation(slotID: slot.id)
                    }
                    return
                }
                self.coordinator.clearPendingAllocation(slotID: slot.id)
                let backendError = error as? ComputeBackendError
                slot.lastAllocationError = backendError
                slot.lastErrorDetails = self.localizedBackendError(error)
                if backendError == .oauthAuthorizationRequired { self.invalidateCheckItem(.account) }

                // Populate structured HTTP 412 concurrency-limit diagnostic context (NEVER touches live sibling slots!).
                if let backendError {
                    switch backendError {
                    case .precondition412(let reportedActive):
                        slot.concurrencyLimit412Context = self.make412DiagnosticContext(accountID: accountID, reportedActiveAssignments: reportedActive)
                    case .allocationRefused412:
                        slot.concurrencyLimit412Context = self.make412DiagnosticContext(accountID: accountID, reportedActiveAssignments: nil)
                    default:
                        slot.concurrencyLimit412Context = nil
                    }
                } else {
                    slot.concurrencyLimit412Context = nil
                }

                // Fail-closed: never fold unknown non-ComputeBackendError exceptions into retryable `.allocationCapacity503`.
                let reason = backendError.map(ColabPipelineFailureReason.fromAllocationError) ?? .preflightRejected
                let elapsedMs = max(0, Int((self.clockProvider().timeIntervalSince(allocStartedAt) * 1000.0).rounded()))
                let errorTag = backendError.map { String(describing: $0) } ?? String(describing: type(of: error))
                self.logCompute(.warning, "[\(slot.displayAlias)] GPU allocation failed after \(elapsedMs)ms (acc=\(execConfig.accelerator.cliFlagValue), reason=\(reason), error=\(errorTag))")
                self.recordTimelineMilestone(for: slot, stage: "allocation_failed", detail: slot.lastErrorDetails)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationFailed(runID: runID, reason: reason)), for: slot)
            }
        }
        slot.activeAllocationTask = allocateTask
        slot.tasks.set(.pipeline, task: allocateTask)
    }

    private func make412DiagnosticContext(accountID: String, reportedActiveAssignments: Int?) -> ComputeSlot412DiagnosticContext {
        let localActive = coordinator.activeBillingSlotCount(forAccount: accountID)
        let externalOnAccount = externalSessionsByEndpoint.values.reduce(0) { acc, session in
            acc + (session.accountID == accountID ? 1 : 0)
        }
        let observed = reportedActiveAssignments ?? usageSnapshotByAccount[accountID]?.activeAssignments
        let isLikelyCap = ((observed ?? 0) > 0) || (localActive > 0) || (externalOnAccount > 0)
        let rankedAlternates = rankAlternateAccountsForLaunch(
            accountLoadProfiles(),
            excludingAccountID: accountID,
            includeExpired: false
        )
        let accountByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        let alternates = rankedAlternates.compactMap { accountByID[$0.accountID] }
        return ComputeSlot412DiagnosticContext(
            accountID: accountID,
            observedActiveAssignments: observed,
            localActiveSlotCountOnAccount: localActive,
            isLikelyConcurrencyLimit: isLikelyCap,
            suggestedAlternateAccounts: alternates
        )
    }

    private func executeReleaseAndRetryAllocate(for slot: ComputeSlotModel, runID: UInt64, rejectedEndpoint: String, nextAttempt: Int) {
        guard !isTerminating, isSlotLive(slot) else {
            inFlightReleasingRejectedEndpoints.remove(rejectedEndpoint)
            return
        }
        guard let accountID = effectiveAccountID(for: slot) else {
            inFlightReleasingRejectedEndpoints.remove(rejectedEndpoint)
            coordinator.clearPendingAllocation(slotID: slot.id)
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(.allocationFailed(runID: runID, reason: .allocationAuthRequired)), for: slot)
            return
        }
        let opEpoch = slot.slotOperationEpoch
        let rejectedSessionName = slot.activeSessionName
        let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: rejectedEndpoint)
        inFlightReleasingRejectedEndpoints.insert(rejectedEndpoint)
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer { self.inFlightReleasingRejectedEndpoints.remove(rejectedEndpoint) }
            guard !self.isTerminating else { return }
            // P2-2: Verify rejected 40GB A100 is actually stopped before spinning up a second GPU.
            let stopVerified: Bool
            var stopFailureDetail: String?
            do {
                let result = try await self.backend.stopAndVerifySession(
                    accountID: accountID,
                    endpoint: rejectedEndpoint,
                    sessionName: rejectedSessionName,
                    saveToDrive: false,
                    releaseToken: token
                )
                stopVerified = result.verifiedStopped
                if !stopVerified {
                    stopFailureDetail = self.l10nProvider().computeStopUnverifiedSummary
                }
            } catch {
                stopVerified = false
                stopFailureDetail = self.localizedBackendError(error)
            }
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else {
                if self.coordinator.slot(for: slot.id)?.phase != .stopping {
                    self.coordinator.clearPendingAllocation(slotID: slot.id)
                }
                return
            }
            guard stopVerified else {
                self.coordinator.clearPendingAllocation(slotID: slot.id)
                self.surfaceUnverifiedRejectedEndpoint(rejectedEndpoint, accountID: accountID, detail: stopFailureDetail)
                slot.lastErrorDetails = stopFailureDetail ?? self.l10nProvider().computeStopUnverifiedSummary
                self.recordTimelineMilestone(for: slot, stage: "release_40gb_unverified", detail: rejectedEndpoint)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.allocationFailed(runID: runID, reason: .stopUnverified(endpoint: rejectedEndpoint))), for: slot)
                return
            }
            self.executeAllocateSession(for: slot, runID: runID, attempt: nextAttempt)
        })
    }

    private func executeBootstrapWorkload(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) {
        guard !isTerminating, isSlotLive(slot) else { return }
        guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else {
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(.bootstrapFailed(runID: runID)), for: slot)
            return
        }
        var configSnapshot = slot.effectiveExecutionConfig
        configSnapshot.localPort = slot.remoteServingPort
        let maxRunOverride = slot.activeRunMaxRunMinutesOverride
        let opEpoch = slot.slotOperationEpoch
        let gate = ComputeProgressThrottleGate()
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            do {
                let readySnapshot = try await self.backend.bootstrapWorkload(
                    accountID: accountID, sessionName: sessionName, config: configSnapshot, maxRunMinutesOverride: maxRunOverride
                ) { progress in
                    guard gate.evaluate(progress: progress).shouldForward else { return }
                    Task { @MainActor [weak self, weak slot] in
                        guard let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                              slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                        slot.telemetry.workloadProgress = progress
                        if let measured = progress.measuredVRAMGB, measured.isFinite, measured > 0 { slot.activeMeasuredVRAMGB = measured }
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                if let readySnapshot {
                    self.applyWorkloadSnapshotTelemetry(readySnapshot, for: slot)
                }
                let localDev = self.localDeviceIdentity
                if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .claimActive,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                ) {
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                    if let owner = truth.owner, owner.isOwned(by: localDev.deviceID) {
                        slot.localOwnedLeaseEpoch = owner.leaseEpoch
                        self.persistShuttleLeaseDisposition(
                            for: slot,
                            accountID: accountID,
                            endpoint: endpoint,
                            sessionName: sessionName,
                            shuttleState: .active,
                            lastKnownLeaseEpoch: owner.leaseEpoch,
                            handedOffToDeviceName: nil
                        )
                    }
                    if let wl = truth.workload, (readySnapshot == nil || wl.epoch >= (readySnapshot?.epoch ?? 0)) {
                        self.applyWorkloadSnapshotTelemetry(wl, for: slot)
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                self.applyPipelineEffects(slot.pipelineMachine.transition(.bootstrapSucceeded(runID: runID)), for: slot)
            } catch {
                if Task.isCancelled || self.isTerminating || (error is CancellationError) || ((error as? ComputeBackendError) == .cancelled) {
                    return
                }
                guard self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                if let computeErr = error as? ComputeBackendError, computeErr == .sessionLost404 {
                    self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "bootstrap") { [weak self, weak slot] in
                        guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                        slot.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(computeErr))"
                        self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                    } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                        guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                        slot.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                        self.recordTimelineMilestone(for: slot, stage: "bootstrap_failed", detail: slot.lastErrorDetails)
                        self.applyPipelineEffects(slot.pipelineMachine.transition(.bootstrapFailed(runID: runID)), for: slot)
                    }
                    return
                }
                slot.lastErrorDetails = "\(endpoint): \(self.localizedBackendError(error))"
                self.recordTimelineMilestone(for: slot, stage: "bootstrap_failed", detail: slot.lastErrorDetails)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.bootstrapFailed(runID: runID)), for: slot)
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

    private nonisolated static func shortSlotTag(from slotRawValue: String) -> String {
        let stripped = slotRawValue.hasPrefix("slot-") ? String(slotRawValue.dropFirst(5)) : slotRawValue
        let clean = stripped.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.lowercased()
        if clean.isEmpty { return "s" }
        return String(clean.prefix(6))
    }

    private func applyRemoteShuttleTruth(
        _ truth: RemoteShuttleTruthSnapshot,
        for slot: ComputeSlotModel,
        endpoint: String,
        origin: ColabReattachOrigin
    ) -> Bool {
        let localDev = localDeviceIdentity
        if let owner = truth.owner, owner.isOwned(by: localDev.deviceID) {
            slot.localOwnedLeaseEpoch = owner.leaseEpoch
            slot.isActiveRunHimalayaManagedShuttle = true
        }
        if let session = slot.activeTakeoverOriginSession ?? managedSessionCacheByEndpoint[endpoint] ?? externalSessionsByEndpoint[endpoint] {
            if let region = session.runtimeRegion { slot.activeRuntimeRegion = region }
            if session.origin == .managedByHimalaya || (session.sessionName?.hasPrefix("himalaya-") == true) {
                slot.isActiveRunHimalayaManagedShuttle = true
            }
        }
        if origin == .appRestartRecovery {
            slot.isActiveRunHimalayaManagedShuttle = true
        }

        let now = clockProvider()
        let serverNow = truth.owner?.serverNowEpoch ?? now.timeIntervalSince1970

        let isSwapInFlight = (truth.swapd?.isAlive == true)
            || (truth.workload.map { Self.remoteSwapInFlightPhases.contains($0.phase.lowercased()) } ?? false)
        if let wl = truth.workload {
            slot.isActiveRunHimalayaManagedShuttle = true
            if let serving = wl.serving {
                applyRemoteServingInfoToActiveConfig(serving, for: slot, actualContextWindow: wl.actualContextWindow, measuredVRAMGB: wl.measuredVRAMGB)
            }
            applyWorkloadSnapshotTelemetry(wl, for: slot)
            if isSwapInFlight {
                slot.pendingAttachRemoteSwapTarget = buildRemoteSwapTarget(from: wl, fallbackBase: slot.effectiveExecutionConfig)
                slot.pendingAttachRemoteSwapdAlive = true
            } else {
                var cfg = slot.effectiveExecutionConfig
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
                slot.activeExecutionConfig = cfg
            }
        } else if truth.swapd?.isAlive == true {
            slot.pendingAttachRemoteSwapdAlive = true
        }

        slot.activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
        if let wd = truth.watchdog {
            if wd.unlimited {
                slot.watchdogDeadlineAt = nil
                slot.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
            } else if let remoteDeadline = wd.deadlineEpoch {
                let remaining = remoteDeadline - serverNow
                slot.watchdogDeadlineAt = now.addingTimeInterval(remaining)
                slot.activeRunMaxRunMinutesOverride = nil
            } else {
                slot.watchdogDeadlineAt = nil
                slot.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
            }
        } else {
            slot.watchdogDeadlineAt = nil
            slot.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
        }

        if let drive = truth.drive, drive.isVerifiedMounted {
            var cfg = slot.effectiveExecutionConfig
            cfg.mountDrive = true
            slot.activeExecutionConfig = cfg
            if slot._driveConsentMachine.state != .mounted {
                slot._driveConsentMachine = ColabDriveConsentMachine(state: .mounted, nextGeneration: slot._driveConsentMachine.nextGeneration)
                slot.driveConsentPhaseRevision &+= 1
            }
        }

        if let auth = truth.auth {
            slot.activeRemoteAuth = auth
        }

        if let billingEpoch = truth.billingStartedAtEpoch ?? truth.workload?.billingStartedAtEpoch ?? truth.vmBootAtEpoch ?? truth.workload?.vmBootAtEpoch {
            let ageSeconds = max(0, serverNow - billingEpoch)
            let remoteStartedAt = now.addingTimeInterval(-ageSeconds)
            slot.billingStartedAt = remoteStartedAt
            slot.runStartedAt = remoteStartedAt
        }

        var hasLiveRemoteCloudflare = false
        if let cf = truth.cloudflare, cf.active, let urlStr = cf.publicURL, let url = URL(string: urlStr) {
            let portMatches = (cf.remotePort == nil) || (cf.remotePort == slot.remoteServingPort)
            if portMatches {
                let expiresAt: Date? = cf.expiresAtEpoch.map { now.addingTimeInterval($0 - serverNow) }
                slot.activePublicExposure = ComputePublicExposureHandle(
                    publicURL: url,
                    expiresAt: expiresAt
                )
                var cfg = slot.effectiveExecutionConfig
                cfg.enableCloudflareTunnel = true
                slot.activeExecutionConfig = cfg
                hasLiveRemoteCloudflare = true
            } else {
                logCompute(.warning, "[\(slot.displayAlias)] Ignoring remote Cloudflare tunnel on mismatched port \(cf.remotePort ?? -1) (serving port=\(slot.remoteServingPort))")
                slot.activePublicExposure = nil
            }
        }
        return hasLiveRemoteCloudflare
    }

    /// CF-3: Reconciles remote Cloudflare truth from `.inspectOnly` probes during wake, liveness patrol, and background reconnect
    /// so a dead or port-mismatched remote `cloudflared` transitions out of false-green `.active` via `.cloudflareFailed(generation:)`.
    private func reconcileRemoteCloudflareTruth(_ truth: RemoteShuttleTruthSnapshot, for slot: ComputeSlotModel, runID: UInt64) {
        guard !isTerminating, isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
        guard let cf = truth.cloudflare else { return }
        if !cf.active {
            if slot.tunnelMachine.isCloudflareActive {
                let cfGen = slot.tunnelMachine.activeCloudflareGeneration
                if cfGen != 0 {
                    slot.lastCloudflareErrorDetails = "Remote cloudflared process is no longer active on the Colab VM."
                    logCompute(.warning, "[\(slot.displayAlias)] Remote inspect detected inactive cloudflared; clearing false-green Cloudflare state")
                    recordTimelineMilestone(for: slot, stage: "cloudflare_patrol_dead", detail: "gen=\(cfGen)")
                    applyTunnelEffects(
                        slot.tunnelMachine.transition(.cloudflareFailed(generation: cfGen)),
                        for: slot,
                        pipelineRunID: runID
                    )
                }
            }
            return
        }
        if let remotePort = cf.remotePort, remotePort != slot.remoteServingPort {
            if slot.tunnelMachine.isCloudflareActive {
                let cfGen = slot.tunnelMachine.activeCloudflareGeneration
                if cfGen != 0 {
                    slot.lastCloudflareErrorDetails = "Remote cloudflared targets port \(remotePort), expected serving port \(slot.remoteServingPort)."
                    logCompute(.warning, "[\(slot.displayAlias)] Remote cloudflared port mismatch (cf=\(remotePort) != serving=\(slot.remoteServingPort)); marking Cloudflare failed")
                    recordTimelineMilestone(for: slot, stage: "cloudflare_port_mismatch", detail: "cf=\(remotePort) serving=\(slot.remoteServingPort)")
                    applyTunnelEffects(
                        slot.tunnelMachine.transition(.cloudflareFailed(generation: cfGen)),
                        for: slot,
                        pipelineRunID: runID
                    )
                }
            }
            return
        }
        if slot.tunnelMachine.isCloudflareActive, let urlStr = cf.publicURL, let url = URL(string: urlStr) {
            let now = clockProvider()
            let serverNow = truth.owner?.serverNowEpoch ?? now.timeIntervalSince1970
            let expiresAt: Date? = cf.expiresAtEpoch.map { now.addingTimeInterval($0 - serverNow) }
            if slot.activePublicExposure?.publicURL != url {
                slot.activePublicExposure = ComputePublicExposureHandle(publicURL: url, expiresAt: expiresAt)
                reconcileCodingAgentsForOwnerSlotIfReady(slot, runID: runID)
            }
        }
    }

    private func executeReattachTunnel(for slot: ComputeSlotModel, runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        guard !isTerminating, isSlotLive(slot) else { return }
        guard let accountID = effectiveAccountID(for: slot) else {
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)), for: slot)
            return
        }
        slot.activeRunAccountID = accountID
        if slot.activeTakeoverOriginSession == nil {
            slot.activeTakeoverOriginSession = externalSessionsByEndpoint[endpoint]
        }
        slot.isActiveRunExternalTakeover = (origin == .externalTakeover)
        slot.lastPublishedCodingAgentDescriptor = nil
        slot.inFlightCodingAgentDescriptor = nil
        let forceClaim = slot.pendingReattachForceClaim || (origin == .externalTakeover)
        let persistedLease = (slot.activeRunLease?.endpoint == endpoint) ? slot.activeRunLease : nil
        slot.pendingReattachForceClaim = false
        slot.pendingColdStartReattach = nil
        slot.pendingReattachWorkloadReconcileRunID = nil
        slot.pendingAttachRemoteSwapdAlive = false
        slot.pendingAttachRemoteSwapTarget = nil
        if origin == .appRestartRecovery {
            slot.isActiveRunHimalayaManagedShuttle = true
        } else {
            let extOrigin = slot.activeTakeoverOriginSession?.origin
            let extName = slot.activeTakeoverOriginSession?.sessionName
            slot.isActiveRunHimalayaManagedShuttle = (extOrigin == .managedByHimalaya) || (extName?.hasPrefix("himalaya-") == true)
        }
        let resolvedAccelerator: ColabAccelerator = if origin == .appRestartRecovery {
            slot.activeAllocationAccelerator ?? slot.activeRunLease?.accelerator ?? managedSessionCacheByEndpoint[endpoint]?.accelerator ?? slot.draftConfig.accelerator
        } else {
            slot.activeTakeoverOriginSession?.accelerator ?? slot.draftConfig.accelerator
        }
        slot.activeAllocationAccelerator = resolvedAccelerator
        if let resolvedRegion = slot.activeTakeoverOriginSession?.runtimeRegion ?? managedSessionCacheByEndpoint[endpoint]?.runtimeRegion ?? externalSessionsByEndpoint[endpoint]?.runtimeRegion {
            slot.activeRuntimeRegion = resolvedRegion
        }
        var reattachedExec = slot.activeExecutionConfig ?? slot.draftConfig
        reattachedExec.accelerator = resolvedAccelerator
        if !resolvedAccelerator.supports80GBStrictFilter { reattachedExec.require80GB = false }
        slot.activeExecutionConfig = reattachedExec
        slot.activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
        slot.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
        slot.watchdogDeadlineAt = nil
        slot.localPortInUseRetryCount = 0
        let localDev = localDeviceIdentity
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            do {
                let adoptedName: String
                if origin == .externalTakeover {
                    adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                } else {
                    await self.backend.unlockEndpointForReattach(endpoint)
                    let knownName = slot.activeSessionName
                        ?? slot.activeRunLease?.sessionName
                        ?? self.managedSessionCacheByEndpoint[endpoint]?.sessionName
                    if let knownName, !knownName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        adoptedName = knownName
                    } else {
                        adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                slot.activeSessionName = adoptedName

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
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                              slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                        if let owner = inspected.owner {
                            if !owner.isOwned(by: localDev.deviceID) {
                                self.logCompute(.info, "[\(slot.displayAlias)] Cold-start recovery detected VM \(endpoint) owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (state=\(owner.state.rawValue)); yielding to .handedOff without claimActive/SSH")
                                _ = self.applyRemoteShuttleTruth(inspected, for: slot, endpoint: endpoint, origin: origin)
                                await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                                return
                            }
                            if owner.state != .active {
                                let keepaliveActive = (owner.state == .parkedKeepalive)
                                self.logCompute(.info, "[\(slot.displayAlias)] Cold-start recovery faithfully restoring local parked state (\(owner.state.rawValue), epoch=\(owner.leaseEpoch)) for \(endpoint) with 0 claimActive and 0 SSH")
                                _ = self.applyRemoteShuttleTruth(inspected, for: slot, endpoint: endpoint, origin: origin)
                                slot.localOwnedLeaseEpoch = owner.leaseEpoch
                                self.persistShuttleLeaseDisposition(
                                    for: slot,
                                    accountID: accountID,
                                    endpoint: endpoint,
                                    sessionName: adoptedName,
                                    shuttleState: owner.state,
                                    lastKnownLeaseEpoch: owner.leaseEpoch,
                                    handedOffToDeviceName: nil
                                )
                                _ = self.releaseCoordinatorCodingAgentOnPark(for: slot, keepaliveActive: keepaliveActive)
                                self.applyPipelineEffects(
                                    slot.pipelineMachine.transition(.parkForShuttle(keepaliveActive: keepaliveActive, leaseEpoch: owner.leaseEpoch)),
                                    for: slot,
                                    deferShuttleRetainToCaller: true
                                )
                                await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: adoptedName, endpoint: endpoint)
                                await self.backend.closeLocalTunnel(endpoint: endpoint)
                                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot) else { return }
                                if case .parkedForShuttle(let parkedEP, true, let parkedEpoch) = slot.pipelineMachine.state, parkedEP == endpoint {
                                    self.startShuttleKeepaliveHeartbeatLoop(for: slot, endpoint: parkedEP, expectedEpoch: parkedEpoch)
                                } else {
                                    self.stopSessionMaintenanceLoops(for: slot)
                                    slot.kernelHeartbeatPhase = .idle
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
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                              slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                        if let handedOffTo = persistedLease?.handedOffToDeviceName, !handedOffTo.isEmpty {
                            self.logCompute(.warning, "[\(slot.displayAlias)] Cold-start inspect failed transiently (\(error)); restoring persisted .handedOff(\(handedOffTo)) with 0 claimActive and 0 SSH")
                            let persistedOwner = RemoteOwnerLease(
                                ownerDeviceID: "remote-persisted",
                                ownerDeviceName: handedOffTo,
                                leaseEpoch: persistedLease?.lastKnownLeaseEpoch ?? 1,
                                state: .active,
                                updatedAtEpoch: 0,
                                serverNowEpoch: 0
                            )
                            await self.handleFencedOutByRemoteOwner(for: slot, owner: persistedOwner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                            return
                        }
                        if let persistedState = persistedLease?.shuttleState, persistedState != .active {
                            let keepaliveActive = (persistedState == .parkedKeepalive)
                            let restoredEpoch = persistedLease?.lastKnownLeaseEpoch ?? 1
                            self.logCompute(.warning, "[\(slot.displayAlias)] Cold-start inspect failed transiently (\(error)); restoring persisted .parkedForShuttle(\(persistedState.rawValue)) with 0 claimActive and 0 SSH")
                            slot.localOwnedLeaseEpoch = restoredEpoch
                            _ = self.releaseCoordinatorCodingAgentOnPark(for: slot, keepaliveActive: keepaliveActive)
                            self.applyPipelineEffects(
                                slot.pipelineMachine.transition(.parkForShuttle(keepaliveActive: keepaliveActive, leaseEpoch: restoredEpoch)),
                                for: slot,
                                deferShuttleRetainToCaller: true
                            )
                            await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: adoptedName, endpoint: endpoint)
                            await self.backend.closeLocalTunnel(endpoint: endpoint)
                            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot) else { return }
                            if case .parkedForShuttle(let parkedEP, true, let parkedEpoch) = slot.pipelineMachine.state, parkedEP == endpoint {
                                self.startShuttleKeepaliveHeartbeatLoop(for: slot, endpoint: parkedEP, expectedEpoch: parkedEpoch)
                            } else {
                                self.stopSessionMaintenanceLoops(for: slot)
                                slot.kernelHeartbeatPhase = .idle
                            }
                            self.reconcileSystemActivityAssertion()
                            return
                        }
                        self.logCompute(.warning, "[\(slot.displayAlias)] Cold-start shuttle inspect failed transiently (fail-closed: refusing blind claimActive): \(error)")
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
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                    if claimed.fencedOut, let owner = claimed.owner, !owner.isOwned(by: localDev.deviceID) {
                        await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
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
                        self.logCompute(.warning, "[\(slot.displayAlias)] Cold-start shuttle claimActive failed (fail-closed): \(error)")
                        throw error
                    }
                    self.logCompute(.warning, "[\(slot.displayAlias)] Remote shuttle claimActive failed transiently (continuing with tunnel open): \(error)")
                }

                let hasLiveRemoteCF: Bool
                if let remoteTruth {
                    hasLiveRemoteCF = self.applyRemoteShuttleTruth(remoteTruth, for: slot, endpoint: endpoint, origin: origin)
                } else {
                    hasLiveRemoteCF = false
                }

                let resolvedExecAfterTruth = slot.effectiveExecutionConfig
                let leaseAcquiredAt = slot.billingStartedAt
                    ?? (slot.activeRunLease?.endpoint == endpoint ? (slot.activeRunLease?.acquiredAt ?? self.clockProvider()) : self.clockProvider())
                self.persistActiveRunLease(ActiveRunLease(
                    slotID: slot.id,
                    accountID: accountID, endpoint: endpoint, sessionName: adoptedName,
                    accelerator: resolvedAccelerator, localPort: resolvedExecAfterTruth.localPort,
                    recipe: resolvedExecAfterTruth.recipe, enableCloudflare: resolvedExecAfterTruth.enableCloudflareTunnel,
                    acquiredAt: leaseAcquiredAt,
                    shuttleState: .active,
                    lastKnownLeaseEpoch: slot.localOwnedLeaseEpoch,
                    handedOffToDeviceName: nil,
                    contextLength: resolvedExecAfterTruth.contextLength,
                    extraLlamaArgs: resolvedExecAfterTruth.extraLlamaArgs
                ), for: slot)

                let restoredPublicExposure = hasLiveRemoteCF ? slot.activePublicExposure : nil
                let resetEffects = slot.tunnelMachine.transition(.resetForNewSession).filter { effect in
                    if hasLiveRemoteCF, case .closeCloudflareTunnel = effect { return false }
                    return true
                }
                self.applyTunnelEffects(resetEffects, for: slot, pipelineRunID: runID)
                if let restoredPublicExposure {
                    slot.activePublicExposure = restoredPublicExposure
                }
                if hasLiveRemoteCF {
                    let openEffects = slot.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: true))
                    let filteredOpenEffects = openEffects.filter { effect in
                        if case .startCloudflareTunnel = effect { return false }
                        return true
                    }
                    self.applyTunnelEffects(filteredOpenEffects, for: slot, pipelineRunID: runID)
                    let cfGen = slot.tunnelMachine.activeCloudflareGeneration
                    if cfGen != 0 {
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareReady(generation: cfGen)), for: slot, pipelineRunID: runID)
                        _ = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                    }
                } else {
                    self.applyTunnelEffects(slot.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false)), for: slot, pipelineRunID: runID)
                }
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "reattach") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    slot.lastErrorDetails = self.localizedBackendError(err)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: true)), for: slot)
                } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    slot.lastErrorDetails = self.localizedBackendError(err)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)), for: slot)
                    self.handleColdStartReattachChannelUnavailable(
                        for: slot, runID: runID, endpoint: endpoint, origin: origin,
                        forceClaim: forceClaim, resolvedAccelerator: resolvedAccelerator, persistedLease: persistedLease
                    )
                }
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                slot.lastErrorDetails = self.localizedBackendError(err)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                slot.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)), for: slot)
                self.handleColdStartReattachChannelUnavailable(
                    for: slot, runID: runID, endpoint: endpoint, origin: origin,
                    forceClaim: forceClaim, resolvedAccelerator: resolvedAccelerator, persistedLease: persistedLease
                )
            }
        })
    }

    /// P1-3: Closes the cold-start silent liveness gap when `executeReattachTunnel` fails transiently into
    /// `.channelUnavailable` before `tunnelMachine.open` was ever reached (`tunnelMachine.state == .disconnected`).
    /// Preserves Carbon P0-1C fail-closed shuttle ownership verification (never blind-claims or opens SSH while
    /// `inspectOnly` fails or detects another Mac / parked state).
    private func handleColdStartReattachChannelUnavailable(
        for slot: ComputeSlotModel,
        runID: UInt64,
        endpoint: String,
        origin: ColabReattachOrigin,
        forceClaim: Bool,
        resolvedAccelerator: ColabAccelerator,
        persistedLease: ActiveRunLease?
    ) {
        guard !isTerminating, isSlotLive(slot),
              case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
              curRun == runID, curEP == endpoint else { return }
        if case .active = slot.tunnelMachine.state { return }
        slot.pendingColdStartReattach = PendingColdStartReattachContext(
            runID: runID,
            endpoint: endpoint,
            origin: origin,
            forceClaim: forceClaim,
            resolvedAccelerator: resolvedAccelerator,
            persistedLease: persistedLease
        )
        scheduleColdStartReattachBackgroundReconnect(
            for: slot,
            runID: runID,
            endpoint: endpoint,
            origin: origin,
            forceClaim: forceClaim,
            resolvedAccelerator: resolvedAccelerator,
            persistedLease: persistedLease,
            attempt: 1,
            immediate: false
        )
    }

    private func rescheduleColdStartReattachIfStillPending(for slot: ComputeSlotModel) {
        guard !isTerminating, isSlotLive(slot),
              case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
              let coldStart = slot.pendingColdStartReattach,
              coldStart.matches(runID: curRun, endpoint: curEP),
              !slot.tasks.has(.backgroundTunnelReconnect) else { return }
        scheduleColdStartReattachBackgroundReconnect(
            for: slot,
            runID: curRun,
            endpoint: curEP,
            origin: coldStart.origin,
            forceClaim: coldStart.forceClaim,
            resolvedAccelerator: coldStart.resolvedAccelerator,
            persistedLease: coldStart.persistedLease,
            attempt: 1,
            immediate: false
        )
    }

    private func scheduleColdStartReattachBackgroundReconnect(
        for slot: ComputeSlotModel,
        runID: UInt64,
        endpoint: String,
        origin: ColabReattachOrigin,
        forceClaim: Bool,
        resolvedAccelerator: ColabAccelerator,
        persistedLease: ActiveRunLease?,
        attempt: Int,
        immediate: Bool = false
    ) {
        guard !isTerminating, isSlotLive(slot),
              case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
              curRun == runID, curEP == endpoint else { return }
        slot.pendingColdStartReattach = PendingColdStartReattachContext(
            runID: runID,
            endpoint: endpoint,
            origin: origin,
            forceClaim: forceClaim,
            resolvedAccelerator: resolvedAccelerator,
            persistedLease: persistedLease
        )
        let clampedAttempt = min(max(attempt, 1), ColabTunnelMachine.backgroundReconnectBackoffSeconds.count)
        let delaySeconds = immediate ? 0.0 : ColabTunnelMachine.backgroundReconnectDelaySeconds(forAttempt: clampedAttempt)
        let jitterFactor = 0.85 + 0.30 * min(1.0, max(0.0, jitterUnitProvider()))
        let delay: Duration = immediate
            ? .zero
            : (backgroundReconnectDelayOverride ?? .milliseconds(max(100, Int(delaySeconds * jitterFactor * 1_000))))
        let opEpoch = slot.slotOperationEpoch
        let localDev = localDeviceIdentity
        recordTimelineMilestone(
            for: slot,
            stage: "background_reconnect_scheduled",
            detail: "attempt=\(clampedAttempt) delay=\(Int(delaySeconds))s source=cold_start_reattach"
        )
        slot.tasks.set(.backgroundTunnelReconnect, task: Task { [weak self, weak slot] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled, let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                  slot.slotOperationEpoch == opEpoch,
                  case .channelUnavailable(let activeRun, let activeEP) = slot.pipelineMachine.state,
                  activeRun == runID, activeEP == endpoint else { return }
            if case .active = slot.tunnelMachine.state { return }

            let nextAttempt = min(clampedAttempt + 1, ColabTunnelMachine.backgroundReconnectBackoffSeconds.count)
            guard let accountID = self.effectiveAccountID(for: slot) else {
                self.scheduleColdStartReattachBackgroundReconnect(
                    for: slot, runID: runID, endpoint: endpoint, origin: origin,
                    forceClaim: forceClaim, resolvedAccelerator: resolvedAccelerator,
                    persistedLease: persistedLease, attempt: nextAttempt
                )
                return
            }
            self.recordTimelineMilestone(
                for: slot,
                stage: "background_reconnect_tick",
                detail: "attempt=\(clampedAttempt) endpoint=\(endpoint) source=cold_start_reattach"
            )
            do {
                let adoptedName: String
                if let existing = slot.activeSessionName?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
                    adoptedName = existing
                } else if origin == .externalTakeover {
                    adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                } else {
                    await self.backend.unlockEndpointForReattach(endpoint)
                    let knownName = slot.activeRunLease?.sessionName
                        ?? self.managedSessionCacheByEndpoint[endpoint]?.sessionName
                    if let knownName, !knownName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        adoptedName = knownName
                    } else {
                        adoptedName = try await self.backend.adoptExternalSession(accountID: accountID, endpoint: endpoint)
                    }
                }
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch,
                      case .channelUnavailable(let postAdoptRun, let postAdoptEP) = slot.pipelineMachine.state,
                      postAdoptRun == runID, postAdoptEP == endpoint else { return }
                slot.activeSessionName = adoptedName

                var remoteTruth: RemoteShuttleTruthSnapshot?
                var passiveClaimExpectedEpoch: Int? = nil
                if !forceClaim {
                    let inspected = try await self.backend.claimOrInspectRemoteShuttle(
                        accountID: accountID,
                        sessionName: adoptedName,
                        mode: .inspectOnly,
                        device: localDev,
                        expectedEpoch: nil,
                        handoffGraceSeconds: nil
                    )
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch,
                          case .channelUnavailable(let postInspectRun, let postInspectEP) = slot.pipelineMachine.state,
                          postInspectRun == runID, postInspectEP == endpoint else { return }
                    if let owner = inspected.owner {
                        if !owner.isOwned(by: localDev.deviceID) {
                            self.logCompute(.info, "[\(slot.displayAlias)] Cold-start background recovery detected VM \(endpoint) owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (state=\(owner.state.rawValue)); yielding to .handedOff with 0 claimActive and 0 SSH")
                            _ = self.applyRemoteShuttleTruth(inspected, for: slot, endpoint: endpoint, origin: origin)
                            await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
                            return
                        }
                        if owner.state != .active {
                            let keepaliveActive = (owner.state == .parkedKeepalive)
                            self.logCompute(.info, "[\(slot.displayAlias)] Cold-start background recovery restoring local parked state (\(owner.state.rawValue), epoch=\(owner.leaseEpoch)) for \(endpoint) with 0 claimActive and 0 SSH")
                            _ = self.applyRemoteShuttleTruth(inspected, for: slot, endpoint: endpoint, origin: origin)
                            slot.localOwnedLeaseEpoch = owner.leaseEpoch
                            self.persistShuttleLeaseDisposition(
                                for: slot, accountID: accountID, endpoint: endpoint, sessionName: adoptedName,
                                shuttleState: owner.state, lastKnownLeaseEpoch: owner.leaseEpoch, handedOffToDeviceName: nil
                            )
                            _ = self.releaseCoordinatorCodingAgentOnPark(for: slot, keepaliveActive: keepaliveActive)
                            self.applyPipelineEffects(
                                slot.pipelineMachine.transition(.parkForShuttle(keepaliveActive: keepaliveActive, leaseEpoch: owner.leaseEpoch)),
                                for: slot,
                                deferShuttleRetainToCaller: true
                            )
                            await self.backend.retainLocalSessionBinding(accountID: accountID, sessionName: adoptedName, endpoint: endpoint)
                            await self.backend.closeLocalTunnel(endpoint: endpoint)
                            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot) else { return }
                            if case .parkedForShuttle(let parkedEP, true, let parkedEpoch) = slot.pipelineMachine.state, parkedEP == endpoint {
                                self.startShuttleKeepaliveHeartbeatLoop(for: slot, endpoint: parkedEP, expectedEpoch: parkedEpoch)
                            } else {
                                self.stopSessionMaintenanceLoops(for: slot)
                                slot.kernelHeartbeatPhase = .idle
                            }
                            self.reconcileSystemActivityAssertion()
                            return
                        }
                        passiveClaimExpectedEpoch = owner.leaseEpoch
                    } else {
                        passiveClaimExpectedEpoch = 0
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
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch,
                          case .channelUnavailable(let postClaimRun, let postClaimEP) = slot.pipelineMachine.state,
                          postClaimRun == runID, postClaimEP == endpoint else { return }
                    if claimed.fencedOut, let owner = claimed.owner, !owner.isOwned(by: localDev.deviceID) {
                        await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: adoptedName)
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
                        self.logCompute(.warning, "[\(slot.displayAlias)] Cold-start background recovery claimActive failed (fail-closed): \(error)")
                        throw error
                    }
                    self.logCompute(.warning, "[\(slot.displayAlias)] Background recovery claimActive failed transiently (continuing with tunnel open): \(error)")
                }

                let hasLiveRemoteCF: Bool
                if let remoteTruth {
                    hasLiveRemoteCF = self.applyRemoteShuttleTruth(remoteTruth, for: slot, endpoint: endpoint, origin: origin)
                } else {
                    hasLiveRemoteCF = false
                }
                slot.pendingColdStartReattach = nil
                slot.pendingReattachWorkloadReconcileRunID = runID
                slot.lastErrorDetails = nil
                slot.lastSSHErrorDetails = nil

                let resolvedExecAfterTruth = slot.effectiveExecutionConfig
                let leaseAcquiredAt = slot.billingStartedAt
                    ?? (persistedLease?.endpoint == endpoint ? (persistedLease?.acquiredAt ?? self.clockProvider()) : self.clockProvider())
                if slot.billingStartedAt == nil {
                    slot.billingStartedAt = leaseAcquiredAt
                }
                self.persistActiveRunLease(ActiveRunLease(
                    slotID: slot.id,
                    accountID: accountID, endpoint: endpoint, sessionName: adoptedName,
                    accelerator: resolvedAccelerator, localPort: resolvedExecAfterTruth.localPort,
                    recipe: resolvedExecAfterTruth.recipe, enableCloudflare: resolvedExecAfterTruth.enableCloudflareTunnel,
                    acquiredAt: leaseAcquiredAt,
                    shuttleState: .active,
                    lastKnownLeaseEpoch: slot.localOwnedLeaseEpoch,
                    handedOffToDeviceName: nil,
                    contextLength: resolvedExecAfterTruth.contextLength,
                    extraLlamaArgs: resolvedExecAfterTruth.extraLlamaArgs
                ), for: slot)

                let restoredPublicExposure = hasLiveRemoteCF ? slot.activePublicExposure : nil
                let resetEffects = slot.tunnelMachine.transition(.resetForNewSession).filter { effect in
                    if hasLiveRemoteCF, case .closeCloudflareTunnel = effect { return false }
                    return true
                }
                self.applyTunnelEffects(resetEffects, for: slot, pipelineRunID: runID)
                if let restoredPublicExposure {
                    slot.activePublicExposure = restoredPublicExposure
                }
                if hasLiveRemoteCF {
                    let openEffects = slot.tunnelMachine.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: true))
                    let filteredOpenEffects = openEffects.filter { effect in
                        if case .startCloudflareTunnel = effect { return false }
                        return true
                    }
                    self.applyTunnelEffects(filteredOpenEffects, for: slot, pipelineRunID: runID)
                    let cfGen = slot.tunnelMachine.activeCloudflareGeneration
                    if cfGen != 0 {
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareReady(generation: cfGen)), for: slot, pipelineRunID: runID)
                        _ = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                    }
                } else if case .channelUnavailable(let curRun, _) = slot.pipelineMachine.state, curRun == runID {
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.backgroundReconnectTick(runID: runID)), for: slot)
                }
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch,
                      case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
                      curRun == runID, curEP == endpoint else { return }
                self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "cold_start_background_reconnect") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    slot.pendingColdStartReattach = nil
                    slot.lastErrorDetails = self.localizedBackendError(err)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                    guard let self, let slot, self.isSlotLive(slot),
                          case .channelUnavailable(let latestRun, let latestEP) = slot.pipelineMachine.state,
                          latestRun == runID, latestEP == endpoint else { return }
                    slot.lastErrorDetails = self.localizedBackendError(err)
                    self.scheduleColdStartReattachBackgroundReconnect(
                        for: slot, runID: runID, endpoint: endpoint, origin: origin,
                        forceClaim: forceClaim, resolvedAccelerator: resolvedAccelerator,
                        persistedLease: persistedLease, attempt: nextAttempt
                    )
                }
            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch,
                      case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
                      curRun == runID, curEP == endpoint else { return }
                slot.pendingColdStartReattach = nil
                slot.lastErrorDetails = self.localizedBackendError(err)
                self.applyPipelineEffects(slot.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
            } catch {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch,
                      case .channelUnavailable(let curRun, let curEP) = slot.pipelineMachine.state,
                      curRun == runID, curEP == endpoint else { return }
                slot.lastErrorDetails = self.localizedBackendError(error)
                self.scheduleColdStartReattachBackgroundReconnect(
                    for: slot, runID: runID, endpoint: endpoint, origin: origin,
                    forceClaim: forceClaim, resolvedAccelerator: resolvedAccelerator,
                    persistedLease: persistedLease, attempt: nextAttempt
                )
            }
        })
    }

    private func executeReconnectTunnel(for slot: ComputeSlotModel, runID: UInt64, endpoint: String, attempt: Int, manual: Bool) {
        _ = attempt
        guard !isTerminating, isSlotLive(slot) else { return }
        guard effectiveAccountID(for: slot) != nil else {
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(.tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
            return
        }
        openOrTransitionTunnel(for: slot, endpoint: endpoint, runID: runID, enableSSH: true, enableCF: false) {
            if manual {
                return slot.tunnelMachine.transition(.forceReconnectNow)
            }
            if slot.tunnelMachine.isSSHConnected {
                return slot.tunnelMachine.transition(.connectionDropped(generation: slot.tunnelMachine.activeGeneration))
            }
            if slot.tunnelMachine.state.sshPhase == .failed {
                return slot.tunnelMachine.transition(.backgroundReconnectTick)
            }
            return slot.tunnelMachine.transition(.forceReconnectNow)
        }
    }

    /// Carbon P0-4 + Phase 3 isolation: Fail-closed in-flight allocation cancel — NEVER touches any endpoint owned by
    /// a live sibling slot, NEVER swallows `listServerSessions` errors, and ONLY stops orphans strictly matching
    /// this slot's unique `pendingAllocationSessionName` / `pendingAllocationNotebookHash`.
    private func executeAbortAllocationAndReconcile(for slot: ComputeSlotModel, runID: UInt64) {
        guard !isTerminating, isSlotLive(slot) else { return }
        let opEpoch = slot.slotOperationEpoch
        func failCancel(_ detail: String, event: ColabPipelineMachine.Event) {
            clearActiveAllocationTelemetry(for: slot)
            _ = coordinator.completeStop(slotID: slot.id)
            syncCoordinatorOwnershipToPublished()
            slot.lastErrorDetails = detail
            applyPipelineEffects(slot.pipelineMachine.transition(event), for: slot)
        }
        guard let accountID = effectiveAccountID(for: slot) else {
            failCancel(localizedBackendError(ComputeBackendError.activeAccountNotAdopted), event: .cancelUnverified(runID: runID)); return
        }
        let pendingName = slot.pendingAllocationSessionName ?? coordinator.pendingAllocation(for: slot.id)?.sessionName
        let pendingHash = slot.pendingAllocationNotebookHash
        let pendingAcc = slot.pendingAllocationAccelerator
        let knownBefore = slot.preAllocationKnownEndpoints
        let hadBaselineScan = slot.preAllocationHadBaselineSessionScan
        let inFlightAllocateTask = slot.activeAllocationTask
        slot.activeAllocationTask = nil
        slot.pendingAllocationSessionName = nil; slot.pendingAllocationNotebookHash = nil; slot.pendingAllocationAccelerator = nil; slot.preAllocationHadBaselineSessionScan = false
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot, !self.isTerminating else { return }
            // P2-3: Await the cancelled in-flight `allocateSession` task FIRST so Infra's `reconcileAndUnassignOnCancel`
            // (which holds the real `notebookHash` for `assign(persist:false)`) completes before we scan sessions!
            if let inFlightAllocateTask {
                inFlightAllocateTask.cancel()
                await withTaskCancellationHandler {
                    await inFlightAllocateTask.value
                } onCancel: {
                    inFlightAllocateTask.cancel()
                }
            }
            // Stability-R1 P0-1: Harvest any late-landed allocation endpoint returned right across the cancel boundary
            // BEFORE the guard so `inFlightReleasingRejectedEndpoints` always cleans up cleanly and the zombie GPU
            // is ALWAYS stopped even if `listServerSessions` returns [] or fails transiently.
            let lateAllocationResult = slot.cancelledAllocationLateResult
            slot.cancelledAllocationLateResult = nil
            defer {
                if let lateEP = lateAllocationResult?.endpoint {
                    self.inFlightReleasingRejectedEndpoints.remove(lateEP)
                }
            }
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }

            var liveSessions: [ColabServerSession] = []
            var listError: (any Error)?
            do {
                liveSessions = try await self.backend.listServerSessions(accountID: accountID)
            } catch {
                listError = error
            }
            guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }

            // Strictly exclude ALL endpoints owned by sibling slots!
            let siblingManagedEndpoints = Set(self.coordinator.slots.filter { $0.id != slot.id }.compactMap(\.endpoint))
            let isOwnedAllocationMatch: (ColabServerSession) -> Bool = { s in
                guard !siblingManagedEndpoints.contains(s.endpoint) else { return false }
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
            var orphans = liveSessions.filter(isOwnedAllocationMatch)
            if let late = lateAllocationResult,
               !late.endpoint.isEmpty,
               !siblingManagedEndpoints.contains(late.endpoint),
               !orphans.contains(where: { $0.endpoint == late.endpoint }) {
                orphans.append(ColabServerSession(
                    endpoint: late.endpoint,
                    sessionName: late.sessionName ?? pendingName,
                    accelerator: pendingAcc,
                    hardwareLabel: pendingAcc?.cliFlagValue ?? "GPU",
                    isHighMem: false,
                    origin: .managedByHimalaya,
                    estimatedCUPerHour: pendingAcc?.estimatedCUPerHour ?? 0,
                    ageMinutes: 0,
                    accountID: accountID
                ))
            }
            for orphan in orphans {
                guard !self.isTerminating else { return }
                do {
                    let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: orphan.endpoint)
                    let res = try await self.backend.stopAndVerifySession(accountID: accountID, endpoint: orphan.endpoint, sessionName: orphan.sessionName, saveToDrive: false, releaseToken: token)
                    guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                    if !res.verifiedStopped {
                        failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                    }
                } catch {
                    guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                    failCancel(self.localizedBackendError(error), event: .cancelVerified(runID: runID, failureAfterCleanup: .stopUnverified(endpoint: orphan.endpoint))); return
                }
            }
            if let listError {
                failCancel(self.localizedBackendError(listError), event: .cancelUnverified(runID: runID))
                return
            }
            let nonOwnedSessions = liveSessions.filter { !isOwnedAllocationMatch($0) && !siblingManagedEndpoints.contains($0.endpoint) }
            // Preserve Carbon P0-4 / P1-1A/B contract: never misattribute or blind-kill unrelated browser VMs when a
            // baseline scan exists, while failing closed if no baseline scan was ever obtained.
            let unexplainedWithoutBaseline: [ColabServerSession] = hadBaselineScan
                ? []
                : nonOwnedSessions.filter { !knownBefore.contains($0.endpoint) }
            if !unexplainedWithoutBaseline.isEmpty {
                self.completedInitialSessionScanAccounts.insert(accountID)
                self.serverSessionsByAccount[accountID] = liveSessions
                self.rebuildExternalSessionsAndOrphanBanner()
                failCancel(self.l10nProvider().computeStopUnverifiedSummary, event: .cancelUnverified(runID: runID))
                return
            }
            // Clear pending reservation cleanly on completion, then refresh account state so remaining sessions are synced.
            self.clearActiveAllocationTelemetry(for: slot)
            _ = self.coordinator.completeStop(slotID: slot.id)
            self.syncCoordinatorOwnershipToPublished()
            await self.refreshUsageAndSessions(for: accountID)
            guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
            slot.footerNotice = .cancelledNoCharge
            self.applyPipelineEffects(slot.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)), for: slot)
        })
    }

    private func executeDetachReattach(for slot: ComputeSlotModel, runID: UInt64, endpoint: String, origin: ColabReattachOrigin) {
        let accountID = effectiveAccountID(for: slot)
        let opEpoch = slot.slotOperationEpoch
        let wasCodingAgentOwner = slot.pendingStopClearsCodingAgents || (coordinator.codingAgentOwnerSlotID == slot.id)
        if case .success(let outcome) = coordinator.completeStop(slotID: slot.id) {
            syncCoordinatorOwnershipToPublished()
            if outcome.shouldClearGlobalCodingAgentConfig { slot.pendingStopClearsCodingAgents = true }
        }
        let shouldCleanAgents = wasCodingAgentOwner || slot.pendingStopClearsCodingAgents
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            await self.backend.closeLocalTunnel(endpoint: endpoint)
            if origin == .externalTakeover, let accountID {
                await self.backend.releaseAdoptedExternalBinding(accountID: accountID, endpoint: endpoint)
            }
            slot.isActiveRunExternalTakeover = false
            // Only touch global Coding Agent configs if THIS slot was the single owner!
            if shouldCleanAgents {
                if self.agentPreferences.autoCleanupOnStop {
                    _ = await self.performAutomaticCodingAgentCleanup()
                } else {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
            }
            guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
            self.applyPipelineEffects(slot.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)), for: slot)
        })
    }

    private func executeStopAndVerify(for slot: ComputeSlotModel, runID: UInt64, endpoint: String, saveToDrive: Bool, reason: ColabWindDownReason) {
        guard !isTerminating, isSlotLive(slot) else {
            inFlightReleasingRejectedEndpoints.remove(endpoint)
            return
        }
        let isCanceling: Bool = if case .canceling = slot.pipelineMachine.state { true } else { false }
        let unverifiedEvent: ColabPipelineMachine.Event = isCanceling ? .cancelUnverified(runID: runID) : .windDownUnverified(runID: runID)
        guard let accountID = effectiveAccountID(for: slot) else {
            inFlightReleasingRejectedEndpoints.remove(endpoint)
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
            applyPipelineEffects(slot.pipelineMachine.transition(unverifiedEvent), for: slot)
            return
        }
        guard let releaseToken = slot.pendingReleaseToken else {
            inFlightReleasingRejectedEndpoints.remove(endpoint)
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.backendFailure(code: "missing_user_release_token"))
            applyPipelineEffects(slot.pipelineMachine.transition(unverifiedEvent), for: slot)
            return
        }
        slot.pendingReleaseToken = nil
        guard releaseToken.authorizes(endpoint: endpoint) else {
            inFlightReleasingRejectedEndpoints.remove(endpoint)
            slot.lastErrorDetails = localizedBackendError(ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch"))
            applyPipelineEffects(slot.pipelineMachine.transition(unverifiedEvent), for: slot)
            return
        }
        let sessionName = slot.activeSessionName, duration = slot.telemetry.liveElapsedSeconds, cost = slot.telemetry.liveBilledCostCU
        let opEpoch = slot.slotOperationEpoch
        let wasCodingAgentOwner = slot.pendingStopClearsCodingAgents || (coordinator.codingAgentOwnerSlotID == slot.id)
        if coordinator.codingAgentOwnerSlotID == slot.id {
            _ = coordinator.releaseCodingAgentOwnership(for: slot.id)
            syncCoordinatorOwnershipToPublished()
        }
        slot.tasks.set(.pipeline, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer { self.inFlightReleasingRejectedEndpoints.remove(endpoint) }
            guard !self.isTerminating else { return }
            // Single-owner Coding Agent protection: stopping a non-owner slot (Notebook/ComfyUI/secondary LLM)
            // NEVER invokes `cleanupBindings` or mutates global Coding Agent configs!
            let cleanedAgentCount = (wasCodingAgentOwner && self.agentPreferences.autoCleanupOnStop)
                ? await self.performAutomaticCodingAgentCleanup()
                : 0
            if !isCanceling {
                await self.performFinalBestEffortArtifactSyncBeforeStop(for: slot, accountID: accountID, endpoint: endpoint, sessionName: sessionName)
            }
            guard !self.isTerminating else { return }
            do {
                let result = try await self.backend.stopAndVerifySession(
                    accountID: accountID, endpoint: endpoint, sessionName: sessionName,
                    saveToDrive: saveToDrive, releaseToken: releaseToken
                )
                guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                if wasCodingAgentOwner && !self.agentPreferences.autoCleanupOnStop {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
                guard result.verifiedStopped else {
                    slot.lastErrorDetails = self.l10nProvider().computeStopUnverifiedSummary
                    self.applyPipelineEffects(slot.pipelineMachine.transition(unverifiedEvent), for: slot)
                    return
                }
                if slot.activeRunLease?.endpoint == endpoint {
                    self.clearActiveRunLease(for: slot)
                }
                _ = self.coordinator.completeStop(slotID: slot.id)
                self.syncCoordinatorOwnershipToPublished()
                slot.lastStopCleanedAgentCount = cleanedAgentCount
                if saveToDrive { slot.lastSavedToDriveAt = Date() }
                if isCanceling {
                    self.recordHistory(for: slot, outcome: .cancelled, costCU: cost)
                    self.clearActiveAllocationTelemetry(for: slot)
                    slot.footerNotice = .none
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.cancelVerified(runID: runID, failureAfterCleanup: nil)), for: slot)
                } else {
                    let outcome: ComputeRunOutcome = switch reason {
                    case .manualStop: saveToDrive ? .stoppedAndSaved : .stoppedWithoutSaving
                    case .idleTimeout: saveToDrive ? .idleAutoStoppedAndSaved : .idleAutoStoppedWithoutSaving
                    case .balanceFloorReached: .balanceFloorStopped
                    case .maxRunLimitReached: .maxRunLimitStopped
                    case .errorCleanup: .cancelled
                    }
                    self.recordHistory(for: slot, outcome: outcome, costCU: cost)
                    if let reclaimSummary = Self.autoStopReclaimWebhookSummary(for: reason) {
                        self.dispatchLarkWebhookIfEligible(
                            for: slot,
                            runID: runID,
                            kind: .sessionReclaimed,
                            eventSummary: reclaimSummary,
                            detailMessage: saveToDrive ? "已尝试同步数据至 Google Drive" : nil,
                            durationSeconds: duration > 0 ? duration : nil,
                            costCU: cost > 0 ? cost : nil,
                            dedupDetailKey: "auto-stop-\(reason.rawValue)"
                        )
                    }
                    self.clearActiveAllocationTelemetry(for: slot)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.windDownVerified(runID: runID, durationSeconds: duration, costCU: cost)), for: slot)
                }
                await self.refreshUsageAndSessions(for: accountID)
            } catch {
                guard !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.pipelineMachine.activeRunID == runID else { return }
                if wasCodingAgentOwner && !self.agentPreferences.autoCleanupOnStop {
                    await self.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
                }
                slot.lastErrorDetails = self.localizedBackendError(error)
                self.applyPipelineEffects(slot.pipelineMachine.transition(unverifiedEvent), for: slot)
            }
        })
    }

    // MARK: - Authoritative 404 Double Verification (Per-Slot Scoped)

    private func verifySessionLost404Authoritatively(
        for slot: ComputeSlotModel,
        runID: UInt64,
        endpoint: String,
        source: String,
        onConfirmedGone: @escaping @MainActor () -> Void,
        onStillPresentOrInconclusive: @escaping @MainActor (ComputeEndpointPresenceResult) -> Void
    ) {
        guard !isTerminating, isSlotLive(slot), let accountID = effectiveAccountID(for: slot) else {
            onStillPresentOrInconclusive(.inconclusive(reason: "no_account_or_terminating"))
            return
        }
        let opEpoch = slot.slotOperationEpoch
        slot.verify404Generation &+= 1
        let gen = slot.verify404Generation
        slot.tasks.set(.verify404, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            let presence = await self.backend.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint)
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  slot.slotOperationEpoch == opEpoch, slot.verify404Generation == gen,
                  slot.pipelineMachine.activeRunID == runID,
                  slot.pipelineMachine.activeEndpoint == endpoint else { return }
            switch presence {
            case .confirmedGone:
                self.logCompute(.warning, "[\(slot.displayAlias)] Authoritative double-check confirmed endpoint \(endpoint) gone (source=\(source))")
                onConfirmedGone()
            case .present, .inconclusive:
                self.logCompute(.info, "[\(slot.displayAlias)] Suppressed unconfirmed 404 from \(source) for \(endpoint): \(presence); preserving GPU & retrying")
                self.recordTimelineMilestone(for: slot, stage: "suppressed_false_404", detail: "source=\(source) presence=\(presence)")
                onStillPresentOrInconclusive(presence)
            }
        })
    }

    // MARK: - Tunnel Effect Execution (Per-Slot Isolated + Per-Slot SSH 429 Zombie Reaper)

    private func handleTunnelChannelError(_ error: any Error, for slot: ComputeSlotModel, channel: ColabTunnelChannel, runID: UInt64, generation: UInt64, attempt: Int) {
        let genMatches = (channel == .ssh) ? (slot.tunnelMachine.activeGeneration == generation) : (slot.tunnelMachine.activeCloudflareGeneration == generation)
        guard !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, genMatches else { return }
        let msg = localizedBackendError(error)
        let prefix = (channel == .ssh) ? "ssh" : "cloudflare"
        if channel == .ssh { slot.lastSSHErrorDetails = msg } else { slot.lastCloudflareErrorDetails = msg }
        if channel == .ssh, (error as? ComputeBackendError) != .sshConcurrencyLimit429 {
            slot.consecutiveSSH429Count = 0
            slot.needsRemoteSSHReapBeforeNextOpen = false
        }

        if let err = error as? ComputeBackendError {
            switch err {
            case .sessionLost404:
                guard let endpoint = slot.pipelineMachine.activeEndpoint else { return }
                verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "\(prefix)_tunnel") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    let stillMatches = (channel == .ssh) ? (slot.tunnelMachine.activeGeneration == generation) : (slot.tunnelMachine.activeCloudflareGeneration == generation)
                    guard stillMatches else { return }
                    slot.lastErrorDetails = msg
                    self.recordTimelineMilestone(for: slot, stage: "\(prefix)_error_404_confirmed", detail: msg)
                    self.applyTunnelEffects(slot.tunnelMachine.transition(.remoteNotFound404(generation: generation, channel: channel)), for: slot, pipelineRunID: runID)
                } onStillPresentOrInconclusive: { [weak self, weak slot] _ in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    let stillMatches = (channel == .ssh) ? (slot.tunnelMachine.activeGeneration == generation) : (slot.tunnelMachine.activeCloudflareGeneration == generation)
                    guard stillMatches else { return }
                    let otherUsable = (channel == .ssh) ? slot.tunnelMachine.isCloudflareActive : slot.tunnelMachine.isSSHConnected
                    if !otherUsable { slot.lastErrorDetails = msg }
                    if channel == .ssh {
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), for: slot, pipelineRunID: runID)
                    } else {
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareFailed(generation: generation)), for: slot, pipelineRunID: runID)
                    }
                }
                return
            case .proxyGuardBlockedAssign:
                slot.lastErrorDetails = msg
                recordTimelineMilestone(for: slot, stage: "\(prefix)_proxy_guard_blocked", detail: msg)
                applyTunnelEffects(slot.tunnelMachine.transition(.proxyGuardBlockedAssign(generation: generation, channel: channel)), for: slot, pipelineRunID: runID)
                return
            case .oauthAuthorizationRequired:
                slot.lastErrorDetails = msg
                invalidateCheckItem(.account)
                recordTimelineMilestone(for: slot, stage: "\(prefix)_oauth_required", detail: msg)
                if channel == .ssh {
                    applyTunnelEffects(slot.tunnelMachine.transition(.sshFailed(generation: generation)), for: slot, pipelineRunID: runID)
                } else {
                    applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareFailed(generation: generation)), for: slot, pipelineRunID: runID)
                }
                return
            case .keyringUnavailable:
                slot.lastErrorDetails = msg
                invalidateCheckItem(.keyring)
                recordTimelineMilestone(for: slot, stage: "\(prefix)_keyring_unavailable", detail: msg)
                if channel == .ssh {
                    applyTunnelEffects(slot.tunnelMachine.transition(.sshFailed(generation: generation)), for: slot, pipelineRunID: runID)
                } else {
                    applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareFailed(generation: generation)), for: slot, pipelineRunID: runID)
                }
                return
            case .localPortInUse where channel == .ssh:
                slot.localPortInUseRetryCount += 1
                slot.lastErrorDetails = msg
                recordTimelineMilestone(for: slot, stage: "ssh_port_in_use", detail: "retry=\(slot.localPortInUseRetryCount) \(msg)")
                if slot.localPortInUseRetryCount <= 2 {
                    applyTunnelEffects(slot.tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), for: slot, pipelineRunID: runID)
                } else {
                    applyTunnelEffects(slot.tunnelMachine.transition(.sshFailed(generation: generation)), for: slot, pipelineRunID: runID)
                }
                return
            case .sshConcurrencyLimit429 where channel == .ssh:
                slot.consecutiveSSH429Count += 1
                if slot.consecutiveSSH429Count >= 2 || slot.tunnelMachine.backgroundReconnectAttempt > 0 {
                    slot.needsRemoteSSHReapBeforeNextOpen = true
                }
            default: break
            }
        }
        let otherUsable = (channel == .ssh) ? slot.tunnelMachine.isCloudflareActive : slot.tunnelMachine.isSSHConnected
        if !otherUsable { slot.lastErrorDetails = msg }
        if channel == .ssh {
            recordTimelineMilestone(for: slot, stage: "ssh_attempt_failed", detail: "attempt=\(attempt) \(msg)")
            applyTunnelEffects(slot.tunnelMachine.transition(.reconnectAttemptFailed(generation: generation, isHTTP404: false)), for: slot, pipelineRunID: runID)
        } else {
            if case .cloudflareRateLimited429 = (error as? ComputeBackendError) {
                slot.lastCloudflareFailureWasRateLimit = true
                if !hasCFToken {
                    let cooldownSec = cloudflare429CooldownOverrideSeconds ?? Self.cloudflareQuickTunnel429CooldownSeconds
                    if cooldownSec > 0 {
                        slot.cloudflareRateLimitCooldownUntil = clockProvider().addingTimeInterval(cooldownSec)
                    }
                }
            } else {
                slot.lastCloudflareFailureWasRateLimit = false
                slot.cloudflareRateLimitCooldownUntil = nil
            }
            let timelineDetail: String = {
                let parsed = parseBackendError(error)
                if let detail = parsed.detail, !detail.isEmpty {
                    let tailLine = detail.components(separatedBy: .newlines).last(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) ?? detail
                    return "\(parsed.summary) | \(tailLine)"
                }
                return parsed.summary
            }()
            recordTimelineMilestone(for: slot, stage: "cloudflare_failed", detail: timelineDetail)
            applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareFailed(generation: generation)), for: slot, pipelineRunID: runID)
        }
    }

    @discardableResult
    private func reconcilePipelineWhenChannelUsable(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) -> Bool {
        guard !isTerminating, isSlotLive(slot), slot.tunnelMachine.isAnyChannelUsable else { return false }
        if let tunnelEP = slot.tunnelMachine.state.endpoint, tunnelEP != endpoint { return false }
        switch slot.pipelineMachine.state {
        case .exposing(let activeID, _) where activeID == runID,
             .channelUnavailable(let activeID, _) where activeID == runID:
            slot.pendingColdStartReattach = nil
            slot.tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(for: slot, stage: "channel_ready", detail: "ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(slot.pipelineMachine.transition(.exposeSucceeded(runID: runID)), for: slot)
            if slot.pendingReattachWorkloadReconcileRunID == runID {
                slot.pendingReattachWorkloadReconcileRunID = nil
                reconcileRemoteWorkloadAfterReattach(for: slot, runID: runID, endpoint: endpoint)
            }
            return true
        case .recoveringTunnel(let activeID, let ep, _) where activeID == runID:
            slot.pendingColdStartReattach = nil
            slot.tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(for: slot, stage: "channel_ready", detail: "ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(slot.pipelineMachine.transition(.tunnelRecovered(runID: runID)), for: slot)
            if !slot.tasks.has(.meterTimer) { startMeterTimer(for: slot) }
            ensureKernelHeartbeatRunning(for: slot, runID: runID, endpoint: ep)
            if slot.pendingReattachWorkloadReconcileRunID == runID {
                slot.pendingReattachWorkloadReconcileRunID = nil
                reconcileRemoteWorkloadAfterReattach(for: slot, runID: runID, endpoint: ep)
            }
            syncCodingAgentsForOwnerSlot(slot, runID: runID, resetStopCount: false)
            return true
        case .reattaching(let activeID, _, _) where activeID == runID:
            slot.tasks.cancel(.backgroundTunnelReconnect)
            recordTimelineMilestone(for: slot, stage: "channel_ready", detail: "ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
            applyPipelineEffects(slot.pipelineMachine.transition(.reattachSucceeded(runID: runID)), for: slot)
            reconcileRemoteWorkloadAfterReattach(for: slot, runID: runID, endpoint: endpoint)
            return true
        default:
            return false
        }
    }

    private func applyTunnelEffects(
        _ effects: [ColabTunnelMachine.Effect],
        for slot: ComputeSlotModel,
        pipelineRunID: UInt64? = nil,
        explicitCloseEndpoint: String? = nil,
        suppressReconnectSpawn: Bool = false,
        deferLocalTunnelClose: Bool = false
    ) {
        guard isSlotLive(slot) else { return }
        let runID = pipelineRunID ?? slot.pipelineMachine.activeRunID
        let opEpoch = slot.slotOperationEpoch
        let hasPendingSSHSpawn = !suppressReconnectSpawn && effects.contains { if case .spawnLocalSSHForward = $0 { return true }; return false }
        let hasPendingCFStart = effects.contains { if case .startCloudflareTunnel = $0 { return true }; return false }

        for effect in effects {
            switch effect {
            case .spawnLocalSSHForward(let generation, let endpoint, let attempt):
                guard !suppressReconnectSpawn, !isTerminating else { continue }
                guard let accountID = effectiveAccountID(for: slot) else {
                    let msg = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    slot.lastSSHErrorDetails = msg; slot.lastErrorDetails = msg
                    applyTunnelEffects(slot.tunnelMachine.transition(.sshFailed(generation: generation)), for: slot, pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let localPort = slot.effectiveExecutionConfig.localPort
                let remotePort = slot.remoteServingPort
                let sessionName = slot.activeSessionName
                slot.tasks.set(.sshTunnel, task: Task { [weak self, weak slot] in
                    guard let self, let slot, !self.isTerminating else { return }
                    if attempt > 0 {
                        await self.backend.closeLocalTunnel(endpoint: endpoint)
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                        if let overrideDelay = self.fastReconnectDelayOverride {
                            try? await Task.sleep(for: overrideDelay)
                        } else if self.enableIO {
                            let delaySec = ColabTunnelMachine.fastReconnectDelaySeconds(forAttempt: attempt)
                            try? await Task.sleep(for: .milliseconds(Int(delaySec * 1_000)))
                        }
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                    }
                    if slot.needsRemoteSSHReapBeforeNextOpen,
                       let activeSession = sessionName, !activeSession.isEmpty {
                        let now = self.clockProvider()
                        let cooldownElapsed = slot.lastRemoteSSHReapAt.map { now.timeIntervalSince($0) >= self.ssh429ReapCooldownSeconds } ?? true
                        if cooldownElapsed {
                            if attempt == 0 {
                                await self.backend.closeLocalTunnel(endpoint: endpoint)
                                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                                      slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                            }
                            do {
                                let reap = try await self.backend.reapStaleRemoteSSHSessions(
                                    accountID: accountID,
                                    sessionName: activeSession,
                                    endpoint: endpoint,
                                    device: self.localDeviceIdentity,
                                    expectedEpoch: slot.localOwnedLeaseEpoch
                                )
                                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                                      slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                                slot.needsRemoteSSHReapBeforeNextOpen = false
                                slot.lastRemoteSSHReapAt = self.clockProvider()
                                switch reap.outcome {
                                case .fencedOut:
                                    if let owner = reap.remoteOwner {
                                        self.logCompute(.warning, "[\(slot.displayAlias)] Remote SSH 429 zombie reap fenced out by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch)); yielding without interrupting active SSH")
                                    } else {
                                        self.logCompute(.warning, "[\(slot.displayAlias)] Remote SSH 429 zombie reap fenced out without owner metadata; yielding to .handedOff fail-closed")
                                    }
                                    await self.handleFencedOutByRemoteOwner(for: slot, owner: reap.remoteOwner, endpoint: endpoint, accountID: accountID, sessionName: activeSession)
                                    return
                                case .reaped:
                                    slot.consecutiveSSH429Count = 0
                                    let pidList = reap.reapedPIDs.map(String.init).joined(separator: ",")
                                    self.logCompute(.info, "[\(slot.displayAlias)] Reaped stale remote sshd session(s) on \(endpoint) (pids=[\(pidList)], listenerAlive=\(reap.listenerAlive)) before SSH reconnect")
                                    self.recordTimelineMilestone(for: slot, stage: "ssh_zombie_reaped", detail: "pids=\(pidList) listenerAlive=\(reap.listenerAlive)")
                                case .noZombieFound:
                                    self.logCompute(.info, "[\(slot.displayAlias)] Remote SSH 429 zombie scan found no orphaned sshd session on \(endpoint) (listenerAlive=\(reap.listenerAlive))")
                                case .unsupported:
                                    break
                                }
                            } catch is CancellationError {
                                return
                            } catch ComputeBackendError.cancelled {
                                return
                            } catch let err as ComputeBackendError where err == .proxyGuardBlockedAssign || err == .oauthAuthorizationRequired || err == .keyringUnavailable || err == .sessionLost404 {
                                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                                      slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                                slot.needsRemoteSSHReapBeforeNextOpen = false
                                slot.lastRemoteSSHReapAt = self.clockProvider()
                                self.handleTunnelChannelError(err, for: slot, channel: .ssh, runID: runID, generation: generation, attempt: attempt)
                                return
                            } catch {
                                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                                      slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else { return }
                                slot.needsRemoteSSHReapBeforeNextOpen = false
                                slot.lastRemoteSSHReapAt = self.clockProvider()
                                self.logCompute(.warning, "[\(slot.displayAlias)] Remote SSH 429 zombie reap failed transiently (continuing SSH reconnect): \(error)")
                            }
                        }
                    }
                    do {
                        let handle = try await self.backend.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: localPort, remotePort: remotePort)
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeGeneration == generation else {
                            await self.backend.closeLocalTunnel(endpoint: endpoint); return
                        }
                        slot.activeTunnelHandle = handle
                        slot.lastSSHErrorDetails = nil
                        slot.localPortInUseRetryCount = 0
                        slot.consecutiveSSH429Count = 0
                        slot.needsRemoteSSHReapBeforeNextOpen = false
                        if case .reattaching = slot.pipelineMachine.state {
                            let now = self.clockProvider()
                            if slot.billingStartedAt == nil {
                                slot.billingStartedAt = slot.activeRunLease?.endpoint == endpoint ? (slot.activeRunLease?.acquiredAt ?? now) : now
                            }
                        }
                        self.recordTimelineMilestone(for: slot, stage: "ssh_connected", detail: "port=\(handle.localPort) attempt=\(attempt)")
                        let wasAlreadyReady: Bool = if case .ready(let activeID, _, _) = slot.pipelineMachine.state, activeID == runID { true } else { false }
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.connectionEstablished(generation: generation)), for: slot, pipelineRunID: runID)
                        let reconciled = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                        if !reconciled, wasAlreadyReady, case .ready(let activeID, _, _) = slot.pipelineMachine.state, activeID == runID, slot.tunnelMachine.isSSHConnected {
                            self.syncCodingAgentsForOwnerSlot(slot, runID: runID, resetStopCount: false)
                        }
                    } catch {
                        self.handleTunnelChannelError(error, for: slot, channel: .ssh, runID: runID, generation: generation, attempt: attempt)
                    }
                })

            case .terminateLocalSSHForward:
                slot.tasks.cancel(.sshTunnel)
                // P1-4: Capture activeTunnelHandle endpoint BEFORE clearing `slot.activeTunnelHandle = nil`!
                let handleEndpoint = slot.activeTunnelHandle?.endpoint
                if !slot.tunnelMachine.isSSHConnected { slot.activeTunnelHandle = nil }
                guard !deferLocalTunnelClose && !hasPendingSSHSpawn else { continue }
                if let ep = explicitCloseEndpoint ?? handleEndpoint ?? slot.pipelineMachine.activeEndpoint {
                    Task { [backend] in await backend.closeLocalTunnel(endpoint: ep) }
                }

            case .startCloudflareTunnel(let generation, let endpoint):
                guard !isTerminating else { continue }
                guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else {
                    slot.lastCloudflareErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareFailed(generation: generation)), for: slot, pipelineRunID: runID, suppressReconnectSpawn: true)
                    continue
                }
                let remotePort = slot.remoteServingPort, minutes = slot.effectiveExecutionConfig.cloudflareExposureMinutes
                slot.tasks.set(.cloudflareExposure, task: Task { [weak self, weak slot] in
                    guard let self, let slot, !self.isTerminating else { return }
                    do {
                        let pub = try await self.backend.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: remotePort, exposureMinutes: minutes)
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot.pipelineMachine.activeRunID == runID, slot.tunnelMachine.activeCloudflareGeneration == generation else {
                            let isShuttlePreservingState: Bool = switch slot.pipelineMachine.state {
                            case .parkedForShuttle, .handedOff: true
                            default: false
                            }
                            if !self.isTerminating, !isShuttlePreservingState,
                               (!self.isSlotLive(slot) || slot.tunnelMachine.activeCloudflareGeneration == 0) {
                                // Spawn an uncancelled Task so caller cancellation never aborts orphan remote `cloudflared` teardown.
                                let backend = self.backend
                                Task {
                                    await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
                                }
                            }
                            return
                        }
                        slot.activePublicExposure = pub; slot.lastCloudflareErrorDetails = nil
                        slot.lastCloudflareFailureWasRateLimit = false; slot.cloudflareRateLimitCooldownUntil = nil
                        self.recordTimelineMilestone(for: slot, stage: "cloudflare_active", detail: "sessionLifetime=\(pub.isSessionLifetime) port=\(remotePort)")
                        self.applyTunnelEffects(slot.tunnelMachine.transition(.cloudflareReady(generation: generation)), for: slot, pipelineRunID: runID)
                        _ = self.reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint)
                    } catch {
                        self.handleTunnelChannelError(error, for: slot, channel: .cloudflare, runID: runID, generation: generation, attempt: 0)
                    }
                })

            case .closeCloudflareTunnel:
                slot.tasks.cancel(.cloudflareExposure)
                slot.activePublicExposure = nil
                guard !hasPendingCFStart, !isTerminating else { continue }
                if let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName {
                    Task { [backend] in await backend.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
                }

            case .scheduleBackgroundReconnect(let endpoint, let attempt, let delaySeconds):
                guard !isTerminating else { continue }
                let jitterFactor = 0.85 + 0.30 * min(1.0, max(0.0, jitterUnitProvider()))
                let delay: Duration = backgroundReconnectDelayOverride ?? .milliseconds(max(100, Int(delaySeconds * jitterFactor * 1_000)))
                recordTimelineMilestone(for: slot, stage: "background_reconnect_scheduled", detail: "attempt=\(attempt) delay=\(Int(delaySeconds))s")
                slot.tasks.set(.backgroundTunnelReconnect, task: Task { [weak self, weak slot] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch,
                          slot.pipelineMachine.state.allowsAutoTunnelReconnect,
                          slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                    if let accountID = self.effectiveAccountID(for: slot), let sessionName = slot.activeSessionName, !sessionName.isEmpty {
                        let localDev = self.localDeviceIdentity
                        let expectedEpoch = slot.localOwnedLeaseEpoch
                        if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                            accountID: accountID,
                            sessionName: sessionName,
                            mode: .inspectOnly,
                            device: localDev,
                            expectedEpoch: nil,
                            handoffGraceSeconds: nil
                        ) {
                            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                                  slot.slotOperationEpoch == opEpoch,
                                  slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                            if let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                                await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                                return
                            }
                            self.reconcileRemoteCloudflareTruth(truth, for: slot, runID: runID)
                        }
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                              slot.pipelineMachine.state.allowsAutoTunnelReconnect,
                              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                    }
                    self.recordTimelineMilestone(for: slot, stage: "background_reconnect_tick", detail: "attempt=\(attempt) endpoint=\(endpoint)")
                    self.applyTunnelEffects(slot.tunnelMachine.transition(.backgroundReconnectTick), for: slot, pipelineRunID: runID)
                    if case .channelUnavailable(let curRun, _) = slot.pipelineMachine.state, curRun == runID {
                        self.applyPipelineEffects(slot.pipelineMachine.transition(.backgroundReconnectTick(runID: runID)), for: slot)
                    }
                })

            case .cancelBackgroundReconnect:
                slot.tasks.cancel(.backgroundTunnelReconnect)

            case .notifyTunnelReady(let endpoint):
                slot.tasks.cancel(.backgroundTunnelReconnect)
                if !reconcilePipelineWhenChannelUsable(for: slot, runID: runID, endpoint: endpoint) {
                    recordTimelineMilestone(for: slot, stage: "channel_ready", detail: "ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
                }

            case .notifyAllChannelsRecovering:
                recordTimelineMilestone(for: slot, stage: "channels_recovering")
                switch slot.pipelineMachine.state {
                case .ready(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(slot.pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)), for: slot)
                case .channelUnavailable(let activeID, _) where activeID == runID:
                    if slot.tunnelMachine.state.sshPhase.isInFlight {
                        applyPipelineEffects(slot.pipelineMachine.transition(.tunnelDropped(runID: runID, manual: false)), for: slot)
                    }
                default:
                    break
                }

            case .notifyAllChannelsUnavailable(let endpoint):
                guard !slot.tunnelMachine.isAnyChannelUsable else { continue }
                recordTimelineMilestone(for: slot, stage: "channelUnavailable", detail: "gpuPreserved=true ssh=\(slot.tunnelMachine.state.sshPhase) cf=\(slot.tunnelMachine.state.cloudflarePhase.rawValue)")
                switch slot.pipelineMachine.state {
                case .exposing(let activeID, _) where activeID == runID,
                     .ready(let activeID, _, _) where activeID == runID,
                     .recoveringTunnel(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(slot.pipelineMachine.transition(.exposeFailed(runID: runID)), for: slot)
                    if slot.pipelineMachine.isChannelUnavailable {
                        if !slot.tasks.has(.meterTimer) { startMeterTimer(for: slot) }
                        ensureKernelHeartbeatRunning(for: slot, runID: runID, endpoint: endpoint)
                    }
                case .reattaching(let activeID, _, _) where activeID == runID:
                    applyPipelineEffects(slot.pipelineMachine.transition(.reattachFailed(runID: runID, isNotFound404: false)), for: slot)
                    if slot.pipelineMachine.isChannelUnavailable {
                        if !slot.tasks.has(.meterTimer) { startMeterTimer(for: slot) }
                        ensureKernelHeartbeatRunning(for: slot, runID: runID, endpoint: endpoint)
                    }
                default: break
                }

            case .notifySessionLost(_, let reason):
                let ev: ColabPipelineMachine.Event = switch reason {
                case .http404NotFound: .remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)
                case .proxyGuardBlockedAssign: .proxyGuardBlockedAssign(runID: runID, costCU: slot.telemetry.liveBilledCostCU)
                case .reconnectAttemptsExhausted: .tunnelReconnectFailed(runID: runID, isNotFound404: false, costCU: slot.telemetry.liveBilledCostCU)
                }
                applyPipelineEffects(slot.pipelineMachine.transition(ev), for: slot)
            }
        }
        reconcileCodingAgentsForOwnerSlotIfReady(slot, runID: runID)
    }

    // MARK: - Drive Consent Effect Execution (Per-Slot Isolated)

    private static func driveConsentCoarseKey(_ state: ColabDriveConsentMachine.State) -> (Int, UInt64) {
        let tag: Int = switch state {
        case .idle: 0; case .waitingForAuthLink: 1; case .awaitingUserConsent: 2; case .linkExpired: 3
        case .verifyingMount: 4; case .mounted: 5; case .skipped: 6; case .timedOut: 7; case .cancelled: 8
        }
        return (tag, state.activeGeneration)
    }

    private func transitionDriveConsent(_ event: ColabDriveConsentMachine.Event, for slot: ComputeSlotModel) -> [ColabDriveConsentMachine.Effect] {
        let before = Self.driveConsentCoarseKey(slot._driveConsentMachine.state)
        let effects = slot._driveConsentMachine.transition(event)
        let nextRem = slot._driveConsentMachine.remainingSeconds
        if slot.telemetry.driveRemainingSeconds != nextRem { slot.telemetry.driveRemainingSeconds = nextRem }
        if before != Self.driveConsentCoarseKey(slot._driveConsentMachine.state) {
            slot.driveConsentPhaseRevision &+= 1
            refreshCachedProjectionSnapshots()
        }
        return effects
    }

    private func cancelDriveTasks(for slot: ComputeSlotModel, abortRemote: Bool = false) {
        slot.tasks.cancel(.driveCountdown); slot.tasks.cancel(.driveRequest)
        slot.activeDriveChallenge = nil
        dismissSystemDriveConsentNotificationIfNeeded(for: slot)
        if abortRemote, !isTerminating, let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName {
            let previousCancel = slot.pendingDriveCancelTask
            slot.driveCancelSequence &+= 1
            let seq = slot.driveCancelSequence
            slot.pendingDriveCancelTask = Task { [weak self, weak slot, backend] in
                await previousCancel?.value
                await backend.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
                await MainActor.run {
                    guard let self, let slot, self.isSlotLive(slot), slot.driveCancelSequence == seq else { return }
                    slot.pendingDriveCancelTask = nil
                }
            }
        }
    }

    private func dismissSystemDriveConsentNotificationIfNeeded(for slot: ComputeSlotModel) {
        guard enableIO, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let notifID = "himalaya.drive.consent.\(slot.id.rawValue)"
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [notifID])
    }

    private func notifyDriveConsentAttentionNeeded(for slot: ComputeSlotModel, authURL: URL?) {
        let gpuLabel = (slot.activeAllocationAccelerator ?? slot.effectiveExecutionConfig.accelerator).cliFlagValue
        let slotAlias = slot.displayAlias
        if let hook = onDriveConsentAttentionNeeded {
            hook(slotAlias, gpuLabel, authURL)
            return
        }
        guard enableIO, !isTerminating, Bundle.main.bundleURL.pathExtension == "app" else { return }
        if let app = NSApp, !app.isActive {
            app.requestUserAttention(.informationalRequest)
        }
        let l10n = l10nProvider()
        let title = l10n.computeDriveNotificationTitle
        let body = l10n.computeDriveNotificationBody(slotAlias: slotAlias, gpu: gpuLabel)
        let notifID = "himalaya.drive.consent.\(slot.id.rawValue)"
        Self.deliverSystemDriveConsentNotification(identifier: notifID, title: title, body: body)
    }

    private nonisolated static func deliverSystemDriveConsentNotification(
        identifier: String,
        title: String,
        body: String
    ) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let deliver: @Sendable () -> Void = {
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
                UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
            }
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                deliver()
            case .notDetermined:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { deliver() }
                }
            default:
                break
            }
        }
    }

    private func applyDriveConsentEffects(_ effects: [ColabDriveConsentMachine.Effect], for slot: ComputeSlotModel) {
        guard isSlotLive(slot) else { return }
        let runID = slot.pipelineMachine.activeRunID
        let opEpoch = slot.slotOperationEpoch
        let willRequestNewAuthLink = effects.contains {
            if case .requestDriveAuthLink = $0 { return true }
            return false
        }
        for effect in effects {
            switch effect {
            case .requestDriveAuthLink(let generation):
                slot.activeDriveChallenge = nil
                slot.lastErrorDetails = nil
                slot.tasks.set(.driveCountdown, task: Task { [weak self, weak slot] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        guard !Task.isCancelled, let self, let slot, self.isSlotLive(slot),
                              slot._driveConsentMachine.activeGeneration == generation else { return }
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.tickSecondForGeneration(generation: generation), for: slot), for: slot)
                    }
                })
                guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else {
                    logCompute(.warning, "[\(slot.displayAlias)] Google Drive auth link request aborted: missing active account or session (gen=\(generation))")
                    slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyDriveConsentEffects(transitionDriveConsent(.authLinkExpired(generation: generation), for: slot), for: slot); return
                }
                let priorCancelTask = slot.pendingDriveCancelTask
                logCompute(.info, "[\(slot.displayAlias)] Requesting Google Drive mount auth link (gen=\(generation), session=\(sessionName), cancelPrior=\(priorCancelTask != nil))")
                slot.tasks.set(.driveRequest, task: Task { [weak self, weak slot] in
                    guard let self, let slot else { return }
                    if let priorCancelTask {
                        await priorCancelTask.value
                    }
                    guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                          slot._driveConsentMachine.activeGeneration == generation else { return }
                    do {
                        let challenge = try await self.backend.requestDriveMount(accountID: accountID, sessionName: sessionName)
                        guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot._driveConsentMachine.activeGeneration == generation else { return }
                        if challenge.completedImmediately {
                            slot.activeDriveChallenge = nil
                            slot.lastErrorDetails = nil
                            self.logCompute(.info, "[\(slot.displayAlias)] Google Drive mount completed immediately without OAuth popup; verifying /proc/mounts (gen=\(generation))")
                            self.applyDriveConsentEffects(self.transitionDriveConsent(.authCompletedImmediately(generation: generation), for: slot), for: slot)
                        } else if let authURL = challenge.authorizationURL {
                            slot.activeDriveChallenge = challenge
                            slot.lastErrorDetails = nil
                            self.logCompute(.info, "[\(slot.displayAlias)] Received Google Drive OAuth link; awaiting user consent (gen=\(generation))")
                            self.applyDriveConsentEffects(self.transitionDriveConsent(.authLinkReceived(generation: generation), for: slot), for: slot)
                            self.notifyDriveConsentAttentionNeeded(for: slot, authURL: authURL)
                        } else {
                            slot.activeDriveChallenge = nil
                            slot.lastErrorDetails = self.localizedBackendError(ComputeBackendError.driveMountUnverified)
                            self.logCompute(.warning, "[\(slot.displayAlias)] Google Drive auth link response missing authorization URL (gen=\(generation))")
                            self.applyDriveConsentEffects(self.transitionDriveConsent(.authLinkExpired(generation: generation), for: slot), for: slot)
                        }
                    } catch {
                        guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot._driveConsentMachine.activeGeneration == generation else { return }
                        self.logCompute(.warning, "[\(slot.displayAlias)] Google Drive auth link request failed (gen=\(generation)): \(error)")
                        slot.lastErrorDetails = self.localizedBackendError(error)
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.authLinkExpired(generation: generation), for: slot), for: slot)
                    }
                })
            case .verifyProcMountsFuseDrive(let generation):
                slot.lastErrorDetails = nil
                guard let accountID = effectiveAccountID(for: slot), let sessionName = slot.activeSessionName else {
                    logCompute(.warning, "[\(slot.displayAlias)] Google Drive mount verification aborted: missing active account or session (gen=\(generation))")
                    slot.lastErrorDetails = localizedBackendError(ComputeBackendError.activeAccountNotAdopted)
                    applyDriveConsentEffects(transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false), for: slot), for: slot); return
                }
                logCompute(.info, "[\(slot.displayAlias)] Verifying Google Drive mount via /proc/mounts & MyDrive (gen=\(generation), session=\(sessionName))")
                slot.tasks.set(.driveRequest, task: Task { [weak self, weak slot] in
                    guard let self, let slot else { return }
                    do {
                        let r = try await self.backend.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName)
                        guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot._driveConsentMachine.activeGeneration == generation else { return }
                        self.logCompute(
                            r.isMounted ? .info : .warning,
                            "[\(slot.displayAlias)] Google Drive verification completed (gen=\(generation), mounted=\(r.isMounted), fuse=\(r.verifiedViaProcMounts), myDrive=\(r.hasMyDriveDirectory))"
                        )
                        slot.activeDriveChallenge = nil
                        if !(r.verifiedViaProcMounts && r.hasMyDriveDirectory) {
                            slot.lastErrorDetails = self.l10nProvider().computeDriveNotDetectedDetail(
                                hasFuse: r.verifiedViaProcMounts,
                                hasMyDrive: r.hasMyDriveDirectory
                            )
                        }
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: r.verifiedViaProcMounts, hasMyDriveDirectory: r.hasMyDriveDirectory), for: slot), for: slot)
                    } catch {
                        guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch,
                              slot._driveConsentMachine.activeGeneration == generation else { return }
                        slot.activeDriveChallenge = nil
                        self.logCompute(.warning, "[\(slot.displayAlias)] Google Drive verification failed (gen=\(generation)): \(error)")
                        slot.lastErrorDetails = self.localizedBackendError(error)
                        self.applyDriveConsentEffects(self.transitionDriveConsent(.mountVerificationCompleted(generation: generation, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false), for: slot), for: slot)
                    }
                })
            case .notifyDriveMounted:
                slot.lastErrorDetails = nil
                logCompute(.info, "[\(slot.displayAlias)] Google Drive mount verified and active (run=\(runID))")
                cancelDriveTasks(for: slot); applyPipelineEffects(slot.pipelineMachine.transition(.driveMountVerified(runID: runID)), for: slot)
            case .abortDriveMountProcess:
                logCompute(.info, "[\(slot.displayAlias)] Aborting pending Google Drive mount helper (run=\(runID), renew=\(willRequestNewAuthLink))")
                // Always chain remote cancellation onto `slot.pendingDriveCancelTask`; subsequent `.requestDriveAuthLink` awaits it before issuing `requestDriveMount`.
                cancelDriveTasks(for: slot, abortRemote: true)
            case .continuePipelineWithoutDrive:
                slot.lastErrorDetails = nil
                logCompute(.info, "[\(slot.displayAlias)] User skipped Google Drive mount; continuing pipeline (run=\(runID))")
                cancelDriveTasks(for: slot); applyPipelineEffects(slot.pipelineMachine.transition(.driveMountSkipped(runID: runID)), for: slot)
            case .abortDriveMountAndCancelPipeline:
                logCompute(.warning, "[\(slot.displayAlias)] Google Drive consent timed out after \(ColabDriveConsentMachine.consentTimeoutSeconds)s; preserving live GPU in workloadFailed (run=\(runID))")
                cancelDriveTasks(for: slot, abortRemote: true); applyPipelineEffects(slot.pipelineMachine.transition(.driveMountTimedOut(runID: runID)), for: slot)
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
                let accountID = effectiveAccountID(for: selectedSlot) ?? activeAccount?.id, needsPySocks = requiresPySocksForProxy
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
                        for s in self.slots where s.activeRunLease?.endpoint == endpoint {
                            self.clearActiveRunLease(for: s)
                        }
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.stopVerified(endpoint: endpoint, generation: stopGen)))
                        try? await Task.sleep(for: .milliseconds(900))
                        guard !Task.isCancelled else { return }
                        if stopGen == nil || self.orphanBannerMachine.activeStopGeneration(for: endpoint) == stopGen {
                            self.externalSessionsByEndpoint.removeValue(forKey: endpoint)
                            if var list = self.serverSessionsByAccount[accountID] {
                                list.removeAll { $0.endpoint == endpoint }
                                self.serverSessionsByAccount[accountID] = list
                            }
                        }
                        self.tasks.removeKeyedWithoutCancel(.orphanStop(endpoint))
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.removeStoppedRow(endpoint: endpoint, generation: stopGen)))
                    } else {
                        self.tasks.removeKeyedWithoutCancel(.orphanStop(endpoint))
                        self.applyOrphanEffects(self.orphanBannerMachine.transition(.stopUnverified(endpoint: endpoint, generation: stopGen)))
                    }
                })
            case .startPipelineExternalTakeover(let endpoint):
                let forceNew = pendingExternalTakeoverForceNewSlotEndpoints.remove(endpoint) != nil
                launchExternalTakeover(endpoint: endpoint, forceNewSlot: forceNew)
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

    // MARK: - 1Hz Running Meter, Aggregated Account Cost Guards & Testing Hooks

    private func startMeterTimer(for slot: ComputeSlotModel) {
        slot.meterTimerGeneration &+= 1
        let gen = slot.meterTimerGeneration, tickInterval = meterTickInterval
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.meterTimer, task: Task { [weak self, weak slot] in
            defer { if let slot, slot.meterTimerGeneration == gen { slot.tasks.clearWithoutCancel(.meterTimer) } }
            var patrolTicks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: tickInterval)
                guard !Task.isCancelled, let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.meterTimerGeneration == gen, slot.shouldKeepBillingMaintenanceAlive else { return }
                let now = self.clockProvider()
                let elapsed = max(0, Int(now.timeIntervalSince(slot.billingStartedAt ?? slot.runStartedAt ?? now)))
                slot.telemetry.liveElapsedSeconds = elapsed
                slot.telemetry.liveBilledCostCU = (Double(elapsed) / 3600.0) * self.currentRateCUPerHour(for: slot)
                if let pub = slot.activePublicExposure, let expiresAt = pub.expiresAt, now >= expiresAt { self.closeActivePublicExposure(expired: true, for: slot.id) }
                _ = self.evaluateRunningCostGuards(for: slot.id, now: now)
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.meterTimerGeneration == gen, slot.shouldKeepBillingMaintenanceAlive else { return }
                // P1-1: Decouple tunnel liveness patrol asynchronously from the 1Hz billing/guard loop so
                // 1Hz metering and cost guards are NEVER blocked awaiting tunnel/owner checks.
                patrolTicks += 1
                if patrolTicks % 2 == 0,
                   !slot.tasks.has(.tunnelLivenessPatrol),
                   slot.pipelineMachine.state.allowsAutoTunnelReconnect,
                   slot.tunnelMachine.isSSHConnected,
                   case .ready(let runID, let endpoint, _) = slot.pipelineMachine.state {
                    self.scheduleDecoupledTunnelLivenessPatrol(for: slot, runID: runID, endpoint: endpoint, opEpoch: opEpoch, meterGen: gen)
                }
            }
        })
    }

    private func scheduleDecoupledTunnelLivenessPatrol(
        for slot: ComputeSlotModel,
        runID: UInt64,
        endpoint: String,
        opEpoch: UInt64,
        meterGen: UInt64
    ) {
        let expectedSSHGen = slot.tunnelMachine.activeGeneration
        slot.tunnelLivenessPatrolGeneration &+= 1
        let patrolGen = slot.tunnelLivenessPatrolGeneration
        slot.tasks.set(.tunnelLivenessPatrol, task: Task { @MainActor [weak self, weak slot] in
            defer {
                if let slot, slot.tunnelLivenessPatrolGeneration == patrolGen {
                    slot.tasks.clearWithoutCancel(.tunnelLivenessPatrol)
                }
            }
            guard let self, let slot, !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot) else { return }
            let invalidated = await self.backend.consumeTunnelInvalidationSignal(endpoint: endpoint)
            let alive = invalidated ? false : await self.backend.isLocalTunnelAlive(endpoint: endpoint)
            guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                  slot.slotOperationEpoch == opEpoch, slot.meterTimerGeneration == meterGen,
                  slot.tunnelLivenessPatrolGeneration == patrolGen,
                  slot.pipelineMachine.state.allowsAutoTunnelReconnect else { return }
            if !alive, slot.tunnelMachine.isSSHConnected, slot.tunnelMachine.activeGeneration == expectedSSHGen,
               case .ready(let curRun, let curEP, _) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint {
                if let accountID = self.effectiveAccountID(for: slot), let sessionName = slot.activeSessionName, !sessionName.isEmpty {
                    let localDev = self.localDeviceIdentity
                    let expectedEpoch = slot.localOwnedLeaseEpoch
                    if let truth = try? await self.backend.claimOrInspectRemoteShuttle(
                        accountID: accountID,
                        sessionName: sessionName,
                        mode: .inspectOnly,
                        device: localDev,
                        expectedEpoch: nil,
                        handoffGraceSeconds: nil
                    ) {
                        guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                              slot.slotOperationEpoch == opEpoch, slot.meterTimerGeneration == meterGen,
                              slot.tunnelLivenessPatrolGeneration == patrolGen,
                              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                        if let owner = truth.owner, self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                            self.logCompute(.info, "[\(slot.displayAlias)] SSH liveness patrol detected takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName); yielding to .handedOff without reconnecting")
                            await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                            return
                        }
                        self.reconcileRemoteCloudflareTruth(truth, for: slot, runID: runID)
                    }
                    guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                          slot.slotOperationEpoch == opEpoch, slot.meterTimerGeneration == meterGen,
                          slot.tunnelLivenessPatrolGeneration == patrolGen,
                          slot.pipelineMachine.state.allowsAutoTunnelReconnect,
                          slot.tunnelMachine.isSSHConnected, slot.tunnelMachine.activeGeneration == expectedSSHGen,
                          case .ready(let latestRun, let latestEP, _) = slot.pipelineMachine.state, latestRun == runID, latestEP == endpoint else { return }
                }
                self.logCompute(.warning, "[\(slot.displayAlias)] \(invalidated ? "ControlMaster tunnel invalidation signal received; rebuilding SSH tunnel" : "Local SSH tunnel liveness check failed; entering automatic SSH reconnect")")
                self.recordTimelineMilestone(for: slot, stage: invalidated ? "ssh_mux_invalidated" : "ssh_patrol_drop", detail: "endpoint=\(endpoint)")
                self.applyTunnelEffects(slot.tunnelMachine.transition(.connectionDropped(generation: expectedSSHGen)), for: slot, pipelineRunID: runID)
            }
        })
    }

    internal func setActivePublicExposureForTesting(_ exposure: ComputePublicExposureHandle?, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        slot.activePublicExposure = exposure
    }

    @discardableResult
    public func evaluateRunningCostGuards(now: Date = Date()) -> Bool {
        evaluateRunningCostGuards(for: selectedSlotID, now: now)
    }

    @discardableResult
    public func evaluateRunningCostGuards(for slotID: ComputeSlotID, now: Date = Date()) -> Bool {
        guard let slot = slot(for: slotID), !isTerminating,
              slot.pipelineMachine.state.allowsGuardShutdown, slot.shouldKeepBillingMaintenanceAlive else { return false }
        var deadlineReached = false
        if let deadline = slot.watchdogDeadlineAt {
            if now >= deadline {
                deadlineReached = true
            }
        } else {
            let effectiveMaxRunMinutes = effectiveActiveMaxRunMinutes(for: slot)
            if effectiveMaxRunMinutes > 0, slot.telemetry.liveElapsedSeconds >= effectiveMaxRunMinutes * 60 {
                deadlineReached = true
            }
        }
        if deadlineReached {
            if !slot.tasks.has(.guardShutdownFence) {
                initiateFencedGuardShutdown(for: slot, reason: .maxRunLimitReached)
            }
            return true
        }
        // Per-account aggregated balance floor protection via ComputeMultiSlotCoordinator:
        // sums incremental CU across ALL active slots sharing `accountID` and alerts without silently killing GPUs.
        if guardsConfig.balanceFloorCU > 0, let acctID = effectiveAccountID(for: slot) {
            let aggregate = accountBillingAggregate(for: acctID)
            let triggered: Bool
            if !aggregate.activeBillingSlotIDs.isEmpty {
                triggered = aggregate.isBalanceFloorAlertTriggered
            } else if let base = usageSnapshotByAccount[acctID]?.balanceCU ?? accounts.first(where: { $0.id == acctID })?.lastKnownBalanceCU {
                triggered = (base - slot.currentIncrementalCostCU) <= guardsConfig.balanceFloorCU
            } else {
                triggered = false
            }
            if triggered {
                if !slot.isBalanceFloorWarningActive {
                    slot.isBalanceFloorWarningActive = true
                    logCompute(.warning, "[\(slot.displayAlias)] Estimated remaining balance for account \(acctID) reached guard floor (\(guardsConfig.balanceFloorCU) CU); alerting user without auto-stopping GPU")
                    HimalayaToastCenter.shared.show(
                        l10nProvider().computeBalanceFloorAlertToast(floor: guardsConfig.balanceFloorCU),
                        tone: .warning,
                        deduplicationKey: "compute.balance.floor.\(acctID)"
                    )
                }
            } else if slot.isBalanceFloorWarningActive {
                slot.isBalanceFloorWarningActive = false
            }
        }
        return false
    }

    private func initiateFencedGuardShutdown(for slot: ComputeSlotModel, reason: ColabWindDownReason) {
        guard !isTerminating, isSlotLive(slot), slot.pipelineMachine.state.allowsGuardShutdown,
              let endpoint = slot.pipelineMachine.activeEndpoint else { return }
        let runID = slot.pipelineMachine.activeRunID
        guard let accountID = effectiveAccountID(for: slot),
              let sessionName = slot.activeSessionName, !sessionName.isEmpty else {
            logCompute(.warning, "[\(slot.displayAlias)] Carbon P0-2 guard fence aborted: missing accountID or sessionName; preserving live GPU \(endpoint)")
            return
        }
        let localDev = localDeviceIdentity
        let expectedEpoch = slot.localOwnedLeaseEpoch
        let opEpoch = slot.slotOperationEpoch
        slot.guardFenceGeneration &+= 1
        let gen = slot.guardFenceGeneration

        slot.tasks.set(.guardShutdownFence, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            defer { if slot.guardFenceGeneration == gen { slot.tasks.cancel(.guardShutdownFence) } }
            do {
                let truth = try await self.backend.claimOrInspectRemoteShuttle(
                    accountID: accountID,
                    sessionName: sessionName,
                    mode: .inspectOnly,
                    device: localDev,
                    expectedEpoch: nil,
                    handoffGraceSeconds: nil
                )
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, slot.guardFenceGeneration == gen,
                      slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint,
                      slot.pipelineMachine.state.allowsGuardShutdown else { return }

                if let owner = truth.owner {
                    if self.isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                        self.logCompute(.warning, "[\(slot.displayAlias)] Carbon P0-1/P0-2 guard fence blocked remote shutdown: VM \(endpoint) now owned by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName) (epoch \(owner.leaseEpoch))")
                        await self.handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: sessionName)
                        return
                    }
                } else if let expectedEpoch {
                    self.logCompute(.warning, "[\(slot.displayAlias)] Carbon P0-2 guard fence aborted: expected lease epoch \(expectedEpoch) but remote owner.json is missing; preserving live GPU \(endpoint)")
                    return
                }

                guard let wd = truth.watchdog else {
                    self.logCompute(.warning, "[\(slot.displayAlias)] Carbon P0-2 guard fence aborted: remote watchdog snapshot unavailable (nil); preserving live GPU \(endpoint)")
                    return
                }
                if wd.unlimited || wd.deadlineEpoch == nil {
                    slot.watchdogDeadlineAt = nil
                    slot.activeRunMaxRunMinutesOverride = ComputeGuardsConfig.unlimitedMaxRunMinutes
                    slot.activeRunInitialMaxRunMinutes = ComputeGuardsConfig.unlimitedMaxRunMinutes
                    self.logCompute(.info, "[\(slot.displayAlias)] Carbon P0-2 guard fence blocked shutdown: remote watchdog has no finite deadline (unlimited=\(wd.unlimited)); synced local deadline to nil")
                    return
                }
                let serverNow = truth.owner?.serverNowEpoch ?? self.clockProvider().timeIntervalSince1970
                guard let remoteDeadline = wd.deadlineEpoch, remoteDeadline <= serverNow else {
                    if let remoteDeadline = wd.deadlineEpoch {
                        let synced = self.clockProvider().addingTimeInterval(remoteDeadline - serverNow)
                        slot.watchdogDeadlineAt = synced
                        self.logCompute(.info, "[\(slot.displayAlias)] Carbon P0-2 guard fence blocked shutdown: remote watchdog deadline is in the future (+\(Int(remoteDeadline - serverNow))s); synced local deadline")
                    }
                    return
                }

                self.logCompute(.warning, "[\(slot.displayAlias)] Explicit max run duration guard positively verified by remote fence; winding down with guard token")
                let token = UserReleaseToken(source: .explicitGuardShutdown, endpoint: endpoint)
                self.stopSlot(slot.id, token: token, reason: reason)
            } catch let err as ComputeBackendError where err == .sessionLost404 {
                guard !Task.isCancelled, !self.isTerminating, self.isSlotLive(slot),
                      slot.guardFenceGeneration == gen,
                      slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return }
                self.verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: "guard_fence") { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } onStillPresentOrInconclusive: { _ in }
            } catch {
                self.logCompute(.warning, "[\(slot.displayAlias)] Carbon P0-2 guard fence inspect failed transiently (aborting automated stop to protect live GPU): \(error)")
            }
        })
    }

    internal func setMeterTelemetryForTesting(elapsedSeconds: Int, billedCostCU: Double, deadline: Date? = nil, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        slot.telemetry.liveElapsedSeconds = elapsedSeconds; slot.telemetry.liveBilledCostCU = billedCostCU
        if let deadline { slot.watchdogDeadlineAt = deadline }
    }

    internal func setWorkloadProgressForTesting(_ progress: ComputeWorkloadProgress?, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        slot.telemetry.workloadProgress = progress
        if let m = progress?.measuredVRAMGB, m.isFinite, m > 0 { slot.activeMeasuredVRAMGB = m }
    }

    internal func backfillMeasuredVRAM(fromProgressLine line: String, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard let range = line.range(of: "HIMALAYA_VRAM_MIB:"),
              let mib = Double(String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)),
              mib.isFinite, mib > 0 else { return }
        let gib = (mib / 1024.0 * 10.0).rounded() / 10.0
        if gib > 0 { slot.activeMeasuredVRAMGB = gib }
    }

    internal func applyDriveConsentEventForTesting(_ event: ColabDriveConsentMachine.Event, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        applyDriveConsentEffects(transitionDriveConsent(event, for: slot), for: slot)
    }

    internal func applyPipelineEventForTesting(_ event: ColabPipelineMachine.Event, applyEffects: Bool = false, for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        let effects = slot.pipelineMachine.transition(event)
        if applyEffects {
            applyPipelineEffects(effects, for: slot)
        } else {
            _ = syncSlotIntoCoordinator(slot)
        }
    }

    internal func applyTunnelEffectsForTesting(_ effects: [ColabTunnelMachine.Effect], for slot: ComputeSlotModel) {
        applyTunnelEffects(effects, for: slot)
    }

    private func stopMeterTimer(for slot: ComputeSlotModel) {
        slot.meterTimerGeneration &+= 1
        slot.tunnelLivenessPatrolGeneration &+= 1
        slot.tasks.cancel(.meterTimer)
        slot.tasks.cancel(.tunnelLivenessPatrol)
        stopSessionMaintenanceLoops(for: slot)
    }

    // MARK: - Guarded 8-Minute Kernel Heartbeat & Continuous Local Artifact Sync (Per-Slot Isolated)

    public var activeArtifactSyncRemoteDirectory: String? { selectedSlot.activeArtifactSyncRemoteDirectory }
    public var supportsArtifactSyncForActiveRecipe: Bool { selectedSlot.supportsArtifactSyncForActiveRecipe }
    public var resolvedArtifactSyncBaseDirectoryURL: URL { artifactSyncConfig.resolvedBaseDirectoryURL() }

    public var resolvedArtifactSyncBaseDirectoryDisplayPath: String {
        access(keyPath: \.artifactSyncConfig)
        if let cached = cachedArtifactBaseDisplayPath { return cached }
        let value = (resolvedArtifactSyncBaseDirectoryURL.path as NSString).abbreviatingWithTildeInPath
        cachedArtifactBaseDisplayPath = value
        return value
    }

    public var activeArtifactSyncLocalDirectoryURL: URL {
        if let activePath = selectedSlot.activeArtifactSyncLocalDirectoryPath, !activePath.isEmpty {
            return URL(fileURLWithPath: activePath, isDirectory: true)
        }
        return resolvedArtifactSyncBaseDirectoryURL
    }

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

    public func triggerManualArtifactSync(for slotID: ComputeSlotID? = nil) {
        let slot = slotID.flatMap { self.slot(for: $0) } ?? selectedSlot
        guard case .ready(let runID, let endpoint, _) = slot.pipelineMachine.state,
              let accountID = effectiveAccountID(for: slot), let remoteDir = slot.activeArtifactSyncRemoteDirectory, !slot.isArtifactSyncInFlight else { return }
        let request = makeArtifactSyncRequest(for: slot, accountID: accountID, endpoint: endpoint, remoteDir: remoteDir)
        slot.tasks.set(.manualArtifactSync, task: Task { [weak self, weak slot] in
            guard let self, let slot else { return }
            await self.runSingleArtifactSyncPass(for: slot, runID: runID, request: request, isManual: true)
            slot.tasks.cancel(.manualArtifactSync)
        })
    }

    private func makeArtifactSyncRequest(for slot: ComputeSlotModel, accountID: String, endpoint: String, remoteDir: String, minFileAgeSeconds: Double = 2.0, timeoutSeconds: Int = 45) -> ComputeArtifactSyncRequest {
        ComputeArtifactSyncRequest(
            accountID: accountID, sessionName: slot.activeSessionName, endpoint: endpoint, remoteDirectory: remoteDir,
            localDirectoryPath: ensureActiveArtifactSyncLocalDirectoryPath(for: slot, endpoint: endpoint, sessionName: slot.activeSessionName),
            excludedDirectories: ComputeArtifactSyncConfig.defaultExcludedDirectories(for: slot.effectiveExecutionConfig.recipe),
            minFileAgeSeconds: minFileAgeSeconds, timeoutSeconds: timeoutSeconds
        )
    }

    private func ensureActiveArtifactSyncLocalDirectoryPath(for slot: ComputeSlotModel, endpoint: String, sessionName: String?) -> String {
        if let existing = slot.activeArtifactSyncLocalDirectoryPath, !existing.isEmpty { return existing }
        let folder = ComputeArtifactSyncConfig.sessionFolderName(recipe: slot.effectiveExecutionConfig.recipe, sessionName: sessionName, endpoint: endpoint)
        let path = resolvedArtifactSyncBaseDirectoryURL.appendingPathComponent(folder, isDirectory: true).path
        slot.activeArtifactSyncLocalDirectoryPath = path
        return path
    }

    private func startSessionMaintenanceLoops(for slot: ComputeSlotModel, runID: UInt64) {
        guard slot.pipelineMachine.isRunning, slot.pipelineMachine.activeRunID == runID, let endpoint = slot.pipelineMachine.activeEndpoint else { return }
        ensureKernelHeartbeatRunning(for: slot, runID: runID, endpoint: endpoint)
        if case .ready = slot.pipelineMachine.state { startArtifactSyncLoopIfEligible(for: slot, runID: runID, endpoint: endpoint) }
    }

    private func ensureKernelHeartbeatRunning(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) {
        if slot.tasks.has(.kernelHeartbeat), slot.kernelHeartbeatRunID == runID, slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint { return }
        startKernelHeartbeatLoop(for: slot, runID: runID, endpoint: endpoint)
    }

    private func stopSessionMaintenanceLoops(for slot: ComputeSlotModel) {
        slot.kernelHeartbeatGeneration &+= 1; slot.kernelHeartbeatRunID = 0; slot.isArtifactSyncInFlight = false
        slot.tasks.cancel(.kernelHeartbeat); slot.tasks.cancel(.artifactSyncLoop); slot.tasks.cancel(.manualArtifactSync)
    }

    private func reconcileArtifactSyncLoopWithConfigChange() {
        for slot in slots {
            guard case .ready(let runID, let endpoint, _) = slot.pipelineMachine.state else { continue }
            if artifactSyncConfig.enabled { startArtifactSyncLoopIfEligible(for: slot, runID: runID, endpoint: endpoint) }
            else { slot.tasks.cancel(.artifactSyncLoop) }
        }
    }

    private func handleMaintenanceBackendError(
        _ error: any Error, for slot: ComputeSlotModel, runID: UInt64, endpoint: String, logPrefix: String,
        onCancelled: () -> Void = {}, onTerminal: @escaping @MainActor (String) -> Void = { _ in }, onTransient: @escaping @MainActor (String) -> Void
    ) -> Bool {
        guard !Task.isCancelled, !isTerminating, isSlotLive(slot),
              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else {
            onCancelled(); return false
        }
        if let err = error as? ComputeBackendError {
            switch err {
            case .cancelled:
                onCancelled(); return false
            case .proxyGuardBlockedAssign:
                logCompute(.error, "[\(slot.displayAlias)] \(logPrefix) blocked forbidden Client.assign; marking session lost")
                onTerminal(localizedBackendError(err))
                applyPipelineEffects(slot.pipelineMachine.transition(.proxyGuardBlockedAssign(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                return false
            case .sessionLost404:
                let detail = localizedBackendError(err)
                verifySessionLost404Authoritatively(for: slot, runID: runID, endpoint: endpoint, source: logPrefix) { [weak self, weak slot] in
                    guard let self, let slot, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID else { return }
                    self.logCompute(.warning, "[\(slot.displayAlias)] \(logPrefix) confirmed reclaimed remote runtime (404)")
                    onTerminal(detail)
                    self.applyPipelineEffects(slot.pipelineMachine.transition(.remoteSessionLost404(runID: runID, costCU: slot.telemetry.liveBilledCostCU)), for: slot)
                } onStillPresentOrInconclusive: { _ in
                    onTransient(detail)
                }
                return true
            default:
                let detail = localizedBackendError(err)
                onTransient(detail)
                logCompute(.warning, "[\(slot.displayAlias)] \(logPrefix) transient failure: \(detail)")
                return true
            }
        }
        let detail = error.localizedDescription
        onTransient(detail)
        logCompute(.warning, "[\(slot.displayAlias)] \(logPrefix) transient error: \(detail)")
        return true
    }

    private func startKernelHeartbeatLoop(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) {
        slot.kernelHeartbeatGeneration &+= 1
        let gen = slot.kernelHeartbeatGeneration
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.cancel(.kernelHeartbeat); slot.kernelHeartbeatRunID = 0
        guard let sessionName = slot.activeSessionName, !sessionName.isEmpty else { slot.kernelHeartbeatPhase = .idle; return }
        slot.kernelHeartbeatRunID = runID
        if case .idle = slot.kernelHeartbeatPhase { slot.kernelHeartbeatPhase = .active(lastBeatAt: nil, beatCount: 0) }
        let interval = kernelHeartbeatInterval
        slot.tasks.set(.kernelHeartbeat, task: Task { [weak self, weak slot] in
            defer { if let slot, slot.kernelHeartbeatGeneration == gen { slot.tasks.cancel(.kernelHeartbeat); slot.kernelHeartbeatRunID = 0 } }
            guard let self, let slot, self.isSlotLive(slot), slot.kernelHeartbeatGeneration == gen else { return }
            guard await self.performSingleKernelHeartbeat(for: slot, runID: runID, endpoint: endpoint, interval: interval) else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, self.isSlotLive(slot), slot.slotOperationEpoch == opEpoch, slot.kernelHeartbeatGeneration == gen else { return }
                if !(await self.performSingleKernelHeartbeat(for: slot, runID: runID, endpoint: endpoint, interval: interval)) { return }
            }
        })
    }

    private func performSingleKernelHeartbeat(for slot: ComputeSlotModel, runID: UInt64, endpoint: String, interval: Duration) async -> Bool {
        guard !isTerminating, isSlotLive(slot), slot.shouldKeepBillingMaintenanceAlive,
              slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint,
              let accountID = effectiveAccountID(for: slot), let currentSession = slot.activeSessionName, !currentSession.isEmpty else {
            return !isTerminating && isSlotLive(slot) && slot.shouldKeepBillingMaintenanceAlive && slot.pipelineMachine.activeRunID == runID
        }
        let localDev = localDeviceIdentity
        let expectedEpoch = slot.localOwnedLeaseEpoch
        do {
            let owner = try await backend.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: currentSession)
            guard !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == endpoint else { return false }
            if let owner, isFencedOutByRemoteOwner(owner, localDevice: localDev, expectedEpoch: expectedEpoch) {
                logCompute(.info, "[\(slot.displayAlias)] Active kernel heartbeat detected remote takeover by \(owner.ownerDeviceName.isEmpty ? owner.ownerDeviceID : owner.ownerDeviceName); yielding to .handedOff")
                await handleFencedOutByRemoteOwner(for: slot, owner: owner, endpoint: endpoint, accountID: accountID, sessionName: currentSession)
                return false
            }
            let nextCount = slot.kernelHeartbeatPhase.beatCount + 1
            slot.kernelHeartbeatPhase = .active(lastBeatAt: clockProvider(), beatCount: nextCount)
            if nextCount == 1 { logCompute(.info, "[\(slot.displayAlias)] Guarded Colab kernel heartbeat verified (interval \(interval))") }
            return true
        } catch {
            return handleMaintenanceBackendError(error, for: slot, runID: runID, endpoint: endpoint, logPrefix: "Kernel heartbeat") { detail in
                slot.kernelHeartbeatPhase = .degraded(lastBeatAt: slot.kernelHeartbeatPhase.lastBeatAt, beatCount: slot.kernelHeartbeatPhase.beatCount, detail: detail)
            }
        }
    }

    private func startArtifactSyncLoopIfEligible(for slot: ComputeSlotModel, runID: UInt64, endpoint: String) {
        slot.tasks.cancel(.artifactSyncLoop)
        guard artifactSyncConfig.enabled, slot.activeArtifactSyncRemoteDirectory != nil else { return }
        _ = ensureActiveArtifactSyncLocalDirectoryPath(for: slot, endpoint: endpoint, sessionName: slot.activeSessionName)
        let interval = artifactSyncIntervalOverride ?? .seconds(artifactSyncConfig.intervalSeconds)
        let opEpoch = slot.slotOperationEpoch
        slot.tasks.set(.artifactSyncLoop, task: Task { [weak self, weak slot] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, let slot, !self.isTerminating, self.isSlotLive(slot),
                      slot.slotOperationEpoch == opEpoch, self.artifactSyncConfig.enabled else { return }
                guard case .ready(let curRun, let curEP, _) = slot.pipelineMachine.state, curRun == runID, curEP == endpoint,
                      let accountID = self.effectiveAccountID(for: slot), let remoteDir = slot.activeArtifactSyncRemoteDirectory else {
                    if !slot.pipelineMachine.isRunning || slot.pipelineMachine.activeRunID != runID { return }
                    continue
                }
                let req = self.makeArtifactSyncRequest(for: slot, accountID: accountID, endpoint: endpoint, remoteDir: remoteDir)
                if !(await self.runSingleArtifactSyncPass(for: slot, runID: runID, request: req, isManual: false)) { return }
            }
        })
    }

    private func recordSyncedArtifacts(_ result: ComputeArtifactSyncResult, for slot: ComputeSlotModel, logMessage: (Int, Int64) -> String) {
        if result.downloadedFiles > 0 {
            slot.sessionSyncedArtifactsCount += result.downloadedFiles
            slot.sessionSyncedArtifactsBytes += result.downloadedBytes
            logCompute(.info, "[\(slot.displayAlias)] \(logMessage(result.downloadedFiles, result.downloadedBytes))")
        }
    }

    @discardableResult
    private func runSingleArtifactSyncPass(for slot: ComputeSlotModel, runID: UInt64, request: ComputeArtifactSyncRequest, isManual: Bool) async -> Bool {
        guard !slot.isArtifactSyncInFlight else { return true }
        slot.isArtifactSyncInFlight = true; let previousPhase = slot.artifactSyncPhase; slot.artifactSyncPhase = .syncing
        defer { slot.isArtifactSyncInFlight = false }
        let checkInvalidation: @MainActor () async -> Void = {
            guard !self.isTerminating, self.isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == request.endpoint else { return }
            if await self.backend.consumeTunnelInvalidationSignal(endpoint: request.endpoint),
               slot.tunnelMachine.isSSHConnected,
               case .ready(let curRun, let curEP, _) = slot.pipelineMachine.state, curRun == runID, curEP == request.endpoint {
                self.logCompute(.warning, "[\(slot.displayAlias)] Artifact sync detected dead ControlMaster socket; triggering primary SSH tunnel rebuild")
                self.recordTimelineMilestone(for: slot, stage: "artifact_sync_mux_invalidated", detail: "endpoint=\(request.endpoint)")
                self.applyTunnelEffects(slot.tunnelMachine.transition(.connectionDropped(generation: slot.tunnelMachine.activeGeneration)), for: slot, pipelineRunID: runID)
            }
        }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            guard !Task.isCancelled, !isTerminating, isSlotLive(slot), slot.pipelineMachine.activeRunID == runID, slot.pipelineMachine.activeEndpoint == request.endpoint else {
                slot.artifactSyncPhase = previousPhase; return false
            }
            recordSyncedArtifacts(result, for: slot) { "Synced \($0) artifact(s) (\(Self.formatByteCount($1))) to local directory" }
            if result.downloadedFiles == 0 && isManual {
                logCompute(.info, "[\(slot.displayAlias)] Manual artifact sync complete (all \(result.skippedUpToDateFiles) files up to date)")
            }
            slot.artifactSyncPhase = .synced(lastResult: result)
            await checkInvalidation()
            return true
        } catch {
            let keepGoing = handleMaintenanceBackendError(error, for: slot, runID: runID, endpoint: request.endpoint, logPrefix: "Artifact sync", onCancelled: { slot.artifactSyncPhase = previousPhase }, onTerminal: { slot.artifactSyncPhase = .failed(detail: $0) }, onTransient: { slot.artifactSyncPhase = .failed(detail: $0) })
            await checkInvalidation()
            return keepGoing
        }
    }

    private func performFinalBestEffortArtifactSyncBeforeStop(for slot: ComputeSlotModel, accountID: String, endpoint: String, sessionName: String?) async {
        guard artifactSyncConfig.enabled, let remoteDir = slot.activeArtifactSyncRemoteDirectory, !slot.isArtifactSyncInFlight else { return }
        let request = makeArtifactSyncRequest(for: slot, accountID: accountID, endpoint: endpoint, remoteDir: remoteDir, minFileAgeSeconds: 0.5, timeoutSeconds: 12)
        slot.isArtifactSyncInFlight = true; slot.artifactSyncPhase = .syncing; defer { slot.isArtifactSyncInFlight = false }
        do {
            let result = try await backend.syncRemoteArtifacts(request: request)
            recordSyncedArtifacts(result, for: slot) { count, _ in "Final pre-stop artifact sync pulled \(count) file(s) before VM teardown" }
            slot.artifactSyncPhase = .synced(lastResult: result)
        } catch {
            slot.artifactSyncPhase = .failed(detail: localizedBackendError(error))
            logCompute(.warning, "[\(slot.displayAlias)] Final pre-stop artifact sync skipped/failed (proceeding with teardown): \(error)")
        }
    }

    private func recordHistory(for slot: ComputeSlotModel, outcome: ComputeRunOutcome, costCU: Double) {
        let execConfig = slot.effectiveExecutionConfig
        let execSpec = modelSpec(for: execConfig)
        let modelName = execSpec?.displayName ?? execConfig.customModelRepoID ?? execConfig.modelID
        let entry = ComputeRunHistoryEntry(
            title: "\((slot.activeAllocationAccelerator ?? execConfig.accelerator).cliFlagValue) · \(modelName)",
            startedAt: slot.runStartedAt ?? Date(), durationSeconds: slot.telemetry.liveElapsedSeconds, estimatedCostCU: costCU,
            outcome: outcome, recipe: execConfig.recipe, draftSnapshot: execConfig,
            wasExternalTakeover: slot.activeTakeoverOriginSession != nil, externalEndpoint: slot.activeTakeoverOriginSession?.endpoint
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
        case .tunnelStartupTimedOut(_, let detail), .sshTunnelFailed(_, let detail), .cloudflareTunnelFailed(let detail), .cloudflareRateLimited429(let detail):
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

    public static func formatByteCount(_ bytes: Int64) -> String {
        let value = max(0, bytes)
        if value < 1_000 { return "\(value) B" }
        if value < 1_000_000 { return String(format: "%.1f KB", Double(value) / 1_000.0) }
        if value < 1_000_000_000 { return String(format: "%.1f MB", Double(value) / 1_000_000.0) }
        return String(format: "%.2f GB", Double(value) / 1_000_000_000.0)
    }
}

// MARK: - Colab Toolchain Lifecycle (All-Slot Mutation Gate)

extension ComputeViewModel {
    public var isToolchainMutationInProgress: Bool {
        if isToolchainLaunching { return true }
        switch toolchainMachine.canvas {
        case .running: return true
        case .confirmUninstall(_, _, let purging, _, _): return purging
        default: return false
        }
    }

    public var isToolchainDegradedToStageFooter: Bool {
        if case .running(_, _, _, _, _, true, _, _) = toolchainMachine.canvas { return true }
        return false
    }

    public var isFirstRunToolchainMissing: Bool {
        toolchainReport?.compatibility == .notInstalled && !isToolchainMutationInProgress
    }

    public var toolchainCanvasShowsRoute: Bool {
        switch toolchainMachine.canvas {
        case .install, .needsAction: true
        case .failed(let op, _, _): op.requiresNetwork
        default: false
        }
    }

    public var toolchainUsesMirror: Bool { if case .directBlocked(true) = toolchainRoute { true } else { false } }

    public var toolchainManualInstallCommand: String? {
        try? ColabToolchainInstallerService.buildManualCopyCommand(
            operation: .install, proxyConfig: proxyHub.config, hasExplicitProxyConfig: proxyHub.hasExplicitConfig, useChinaMirror: toolchainUsesMirror
        )
    }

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

    public func returnToolchainToOverview() {
        toolchainMutationBlockReason = nil
        guard let report = toolchainReport else { return }
        let showedRoute = toolchainCanvasShowsRoute
        toolchainMachine.returnToOverview(report: report, now: clockProvider())
        if activeSheet == .toolchainManager, toolchainCanvasShowsRoute, !showedRoute { refreshToolchainRoute() }
    }

    public func finishToolchainAndBeginSignIn() {
        returnToolchainToOverview()
        beginOAuthAccountFlow(reauthorizingAccountID: nil)
    }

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

    private func inspectToolchainAndSyncCustomPath(forceRefresh: Bool) async -> ComputeToolchainReport? {
        let report = try? await backend.inspectToolchain(requiresPySocks: requiresPySocksForProxy, forceRefresh: forceRefresh)
        let effective = await backend.currentCustomColabPath()
        if effective != customColabPath { customColabPath = effective }
        return report
    }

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

    private func toolchainBlockReason(for operation: ColabToolchainOperationKind) -> ComputeToolchainMutationBlockReason? {
        for slot in slots {
            let drive = slot.driveConsentMachine.state
            if let reason = ComputeToolchainMutationGate.blockReason(
                pipelineState: slot.pipelineMachine.state,
                isSniperActive: slot.sniperMachine.state.isActive,
                isModelSwapBusy: slot.modelSwapMachine.isBusy,
                isOAuthActive: oauthPhase != .idle,
                isDriveConsentActive: drive != .idle && !drive.isTerminal,
                operation: operation
            ) {
                return reason
            }
        }
        return nil
    }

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
                if self.toolchainMachine.tick(now: self.clockProvider()) { self.settleToolchainRunIfEnded(); return }
                iteration &+= 1
                if iteration % 2 == 0 { await self.pollToolchainRun(runID: runID) }
            }
        })
    }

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
            if activeSheet == nil { presentSheet(.toolchainManager) }
        default: break
        }
    }

    public func invalidateAndRefreshToolchainAndAccounts(didPurgeAccounts: Bool) async {
        await backend.invalidateToolchainCache()
        if didPurgeAccounts { clearAccountStateAfterPurge() } else { await refreshAccountsAfterToolchainChange() }
        if let report = await inspectToolchainAndSyncCustomPath(forceRefresh: true) {
            toolchainReport = report
            if case .failed = toolchainMachine.canvas {
            } else {
                toolchainMachine.refresh(report: report, now: clockProvider())
            }
        }
        invalidateCheckItem(.cliToolchain); invalidateCheckItem(.keyring); invalidateCheckItem(.account)
        if !accounts.isEmpty { await refreshAllAccountsUsageAndSessions() }
    }

    private func refreshAccountsAfterToolchainChange() async {
        guard var loaded = try? await backend.listAccounts() else { return }
        if loaded.isEmpty, let adopted = try? await backend.adoptActiveKeyringAccount() {
            loaded = (try? await backend.listAccounts()) ?? [adopted]
        }
        accounts = loaded
    }

    private func clearAccountStateAfterPurge() {
        accounts = []
        usageSnapshotByAccount = [:]
        serverSessionsByAccount = [:]
        externalSessionsByEndpoint = [:]
        managedSessionCacheByEndpoint = [:]
        completedInitialSessionScanAccounts.removeAll()
        failedSessionScanAccounts.removeAll()
        applyOrphanEffects(orphanBannerMachine.transition(.accountSignedOut))
    }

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

private extension ColabPipelineMachine.State {
    var isTerminalForClose: Bool {
        switch self {
        case .idle, .receipt, .sessionLost, .failed: true
        default: false
        }
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
