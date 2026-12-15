import Foundation
import HimalayaCore
import os

/// Deterministic, cancellation-safe concurrency barrier for multi-slot & async tests (zero wall-clock sleep flakes).
public actor AsyncTestBarrier {
    private let expectedCount: Int
    private var arrivedCount: Int = 0
    private var isReleased: Bool = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var arrivalObservers: [UUID: (target: Int, continuation: CheckedContinuation<Void, Never>)] = [:]

    /// Creates a barrier that automatically releases all waiters once `expectedCount` callers arrive
    /// (or when `open()` is called explicitly). Use `expectedCount: Int.max` for a manual gate.
    public init(expectedCount: Int = Int.max) {
        self.expectedCount = max(1, expectedCount)
    }

    public func currentArrivedCount() -> Int { arrivedCount }

    /// Marks an arrival and suspends until the barrier releases (or the calling task is cancelled).
    public func arriveAndWait() async {
        arrivedCount += 1
        notifyArrivalObservers()
        if arrivedCount >= expectedCount {
            isReleased = true
            releaseAllWaiters()
            return
        }
        if isReleased { return }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if isReleased || Task.isCancelled {
                    continuation.resume()
                } else {
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    /// Suspends until at least `count` callers have arrived at this barrier (or task cancelled).
    public func waitUntilArrived(atLeast count: Int = 1) async {
        let target = max(1, count)
        if arrivedCount >= target || isReleased { return }
        let observerID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if arrivedCount >= target || isReleased || Task.isCancelled {
                    continuation.resume()
                } else {
                    arrivalObservers[observerID] = (target: target, continuation: continuation)
                }
            }
        } onCancel: {
            Task { await self.cancelArrivalObserver(id: observerID) }
        }
    }

    /// Releases all current and future waiters immediately.
    public func open() {
        isReleased = true
        releaseAllWaiters()
        for (_, obs) in arrivalObservers {
            obs.continuation.resume()
        }
        arrivalObservers.removeAll()
    }

    private func notifyArrivalObservers() {
        let readyIDs = arrivalObservers.compactMap { $0.value.target <= arrivedCount ? $0.key : nil }
        for id in readyIDs {
            if let obs = arrivalObservers.removeValue(forKey: id) {
                obs.continuation.resume()
            }
        }
    }

    private func releaseAllWaiters() {
        let pending = waiters
        waiters.removeAll()
        for (_, cont) in pending {
            cont.resume()
        }
    }

    private func cancelWaiter(id: UUID) {
        if let cont = waiters.removeValue(forKey: id) {
            cont.resume()
        }
    }

    private func cancelArrivalObserver(id: UUID) {
        if let obs = arrivalObservers.removeValue(forKey: id) {
            obs.continuation.resume()
        }
    }
}

/// Test-only in-memory `ComputeBackendService` with spy recorders and fault-injection queues.
/// Used exclusively by unit/property tests (`ComputeViewModelTests`, `CodingAgentBindingTests`).
public actor MockComputeBackendService: ComputeBackendService {
    private let terminatingLock = OSAllocatedUnfairLock(initialState: false)
    public nonisolated var isAppTerminating: Bool { terminatingLock.withLock { $0 } }
    public nonisolated func markAppTerminating() { terminatingLock.withLock { $0 = true } }
    public nonisolated func resetAppTerminatingForTesting() { terminatingLock.withLock { $0 = false } }
    public struct BootstrapCallRecord: Sendable, Equatable {
        public let accountID: String
        public let sessionName: String
        public let config: ComputeDraftConfig
        public let maxRunMinutesOverride: Int?
        public let preserveWatchdogDeadline: Bool
    }

    public struct ShuttleClaimCallRecord: Sendable, Equatable {
        public let accountID: String
        public let sessionName: String
        public let mode: ColabShuttleClaimMode
        public let device: ColabDeviceIdentity
        public let expectedEpoch: Int?
        public let handoffGraceSeconds: Int?
    }

    public struct RetainedBindingRecord: Sendable, Equatable {
        public let accountID: String
        public let sessionName: String
        public let endpoint: String
    }

    public struct TunnelOpenRecord: Sendable, Equatable {
        public let endpoint: String
        public let localPort: Int
        public let remotePort: Int
    }

    public enum SimulatedBootstrapPlan: Sendable {
        case succeed(steps: [ComputeWorkloadProgress]? = nil, stepDelayMs: Int? = nil)
        case succeedAfterDelayIgnoringCancel(steps: [ComputeWorkloadProgress], finalDelayMs: Int)
        case fail(stepsBeforeFailure: [ComputeWorkloadProgress], error: ComputeBackendError, stepDelayMs: Int? = nil)
        case hangUntilCancelled(stepsBeforeHang: [ComputeWorkloadProgress])
    }

    private var accounts: [ComputeAccountSummary]
    private var sessions: [ColabServerSession]
    private var secrets: [ComputeSecretKind: ComputeSecretMetadata]
    private var sshKeyStatus: ComputeSSHKeyStatus
    private var isKeyringAvailable: Bool
    private var isToolchainAvailable: Bool
    private var hasPySocks: Bool
    private var simulatedDelayMs: Int
    private var simulatedTunnelAlive = true
    private var shouldFailTunnelOpen = false
    private var shouldFailCloudflareExposure = false
    private var sshTunnelErrorQueue: [ComputeBackendError?] = []
    private var cloudflareExposureErrorQueue: [ComputeBackendError?] = []
    private var cloudflarePublicURLQueue: [URL] = []
    private var bootstrapSnapshotQueue: [RemoteWorkloadSnapshot?] = []
    private var sshTunnelDelayMs: Int?
    private var cloudflareDelayMs: Int?
    private var cloudflareIgnoreCancelDuringDelay = false
    private var tunnelOpenAttempts = 0
    private var cloudflareOpenAttempts = 0
    private var lastCloudflareExposureMinutes: Int?
    private var stoppedEndpoints: [String] = []
    private var closedTunnels: [String] = []
    private var activeMockTunnelEndpoints: Set<String> = []
    private var unlockedEndpoints: [String] = []
    private var cancelledDriveMounts: [String] = []
    private var shutdownLocalSubprocessesCount = 0
    private var stopVerificationShouldSucceed = true
    private var landOrphanOnAllocateStart = false
    private var customOrphanSessionOnAllocateStart: ColabServerSession?
    private var simulatedHFSearchResults: [ComputeHFModelSearchItem] = [
        ComputeHFModelSearchItem(repoID: "Qwen/Qwen3-32B-GGUF", downloads: 128_400, likes: 1_920, isGated: false),
        ComputeHFModelSearchItem(repoID: "bartowski/Qwen2.5-14B-Instruct-GGUF", downloads: 94_200, likes: 840, isGated: false),
        ComputeHFModelSearchItem(repoID: "bartowski/Llama-3.3-70B-Instruct-GGUF", downloads: 76_100, likes: 1_150, isGated: true),
        ComputeHFModelSearchItem(repoID: "unsloth/DeepSeek-R1-Distill-Qwen-32B-GGUF", downloads: 61_500, likes: 730, isGated: false)
    ]
    private var hfSearchDelayMsByQuery: [String: Int] = [:]
    private var hfSearchErrorToThrow: ComputeBackendError?
    public struct HFBrowseCallRecord: Sendable, Equatable {
        public let recipe: ComputeRecipe
        public let category: HFModelCatalogCategory
        public let sort: HFModelCatalogSort
        public let query: String
        public let limit: Int
    }
    private var simulatedHFBrowseResultsByCategory: [HFModelCatalogCategory: [ComputeHFModelSearchItem]] = [:]
    private var hfBrowseDelayMsByCategory: [HFModelCatalogCategory: Int] = [:]
    private var hfBrowseDelayMsByQuery: [String: Int] = [:]
    private var hfBrowseErrorToThrow: ComputeBackendError?
    private var hfBrowseCalls: [HFBrowseCallRecord] = []
    private var saveSecretErrorToThrow: ComputeBackendError?
    private var removeSecretDelayMs: Int?
    private var allocateDelayMs: Int?
    private var switchAccountErrorToThrow: ComputeBackendError?
    private var removeAccountErrorToThrow: ComputeBackendError?
    private var fetchUsageErrorToThrow: ComputeBackendError?
    private var listSessionsErrorToThrow: ComputeBackendError?
    private var listSessionsErrorQueue: [ComputeBackendError?] = []
    private var allocateErrorQueue: [ComputeBackendError?] = []
    private var allocateRequests: [ComputeAllocationRequest] = []
    private var simulatedAllocationVRAMGBByAccelerator: [ColabAccelerator: Double] = [:]
    private var simulatedBootstrapMeasuredVRAMGB: Double?
    private var lastBootstrapMaxRunMinutesOverride: Int?
    private var bootstrapCalls: [BootstrapCallRecord] = []
    private var bootstrapPlanQueue: [SimulatedBootstrapPlan] = []
    private var checkItemDelayMs: Int?
    private var inFlightCheckItems = 0
    private var maxConcurrentCheckItems = 0
    private var removeSecretCallCount = 0
    private var hfMetadataStartCountsByRepo: [String: Int] = [:]
    private var inspectToolchainCount = 0
    private var switchAccountCallCount = 0
    private var removeAccountCallCount = 0
    private var closedCloudflareCount = 0
    private var usageFetchCount = 0
    private var kernelHeartbeatCallCount = 0
    private var artifactSyncCallCount = 0
    private var extendWatchdogDeadlineCallCount = 0
    private var kernelHeartbeatErrorQueue: [ComputeBackendError?] = []
    private var artifactSyncErrorQueue: [ComputeBackendError?] = []
    private var simulatedArtifactSyncDownloadedFiles = 1
    private var simulatedArtifactSyncDownloadedBytes: Int64 = 1_048_576
    private var lastArtifactSyncRequest: ComputeArtifactSyncRequest?
    private var lifecycleOrder: [String] = []
    private var simulatedHFMetadataByRepo: [String: ComputeHFModelMetadata] = [:]
    private var hfMetadataFetchCountsByRepo: [String: Int] = [:]
    private var hfMetadataDelayMsByRepo: [String: Int] = [:]
    public var shutdownLocalSubprocessesDelayMs = 0

    // HA Phase 0-3 spies / fault injection.
    private var recordedReleaseTokens: [UserReleaseToken] = []
    private var activeLeaseChecker: (@Sendable (String) async -> Bool)?
    private var endpointPresenceOverride: ComputeEndpointPresenceResult?
    private var endpointPresenceQueue: [ComputeEndpointPresenceResult] = []
    private var verifyEndpointAbsentTwiceCallCount = 0
    private var recoverManagedSessionCallCount = 0
    private var recoverManagedSessionErrorQueue: [ComputeBackendError?] = []
    private var recoverManagedSessionOverride: ColabServerSession?
    private var resetAssignWorkerPoolCallCount = 0
    private var reconcileRemoteWorkloadQueue: [Result<RemoteWorkloadSnapshot?, ComputeBackendError>] = []
    private var reconcileRemoteWorkloadOverride: RemoteWorkloadSnapshot?
    private var reconcileRemoteWorkloadCallCount = 0
    private var requestCancelRemoteSwapCallCount = 0
    private var tunnelInvalidationEndpoints: Set<String> = []
    private var removeAccountActiveLeases: [ActiveRunLease?] = []
    private var driveMountErrorQueue: [ComputeBackendError?] = []
    private var driveMountConfirmErrorQueue: [ComputeBackendError?] = []
    private var driveMountImmediateCompletionQueue: [ComputeDriveMountResult?] = []
    private var driveMountConfirmResultQueue: [ComputeDriveMountResult] = []
    private var cancelDriveMountDelayMs: Int = 0
    private var driveOperationTrace: [String] = []

    // Toolchain lifecycle spies / fault injection (Wave 4).
    private var customColabPath: String?
    private var updateCustomColabPathCalls: [String?] = []
    private var invalidateToolchainCacheCount = 0
    private var purgeAllAccountsCallCount = 0
    private var purgeAllAccountsError: ComputeBackendError?
    private var purgeAllAccountsDelayMs: Int?
    private var prepareToolchainMutationCount = 0
    private var inspectForceRefreshCount = 0
    private var inspectRequiresPySocksHistory: [Bool] = []
    private var toolchainReportQueue: [ComputeToolchainReport] = []
    private var toolchainReportOverride: ComputeToolchainReport?
    private var toolchainInspectDelayMs: Int?
    private var toolchainEventLog: [String] = []

    // Mode A cross-machine shuttle spies / handlers.
    private let deviceIdentity: ColabDeviceIdentity
    private var shuttleClaimCalls: [ShuttleClaimCallRecord] = []
    private var shuttleClaimHandler: (@Sendable (String, String, ColabShuttleClaimMode, ColabDeviceIdentity, Int?, Int?) async throws -> RemoteShuttleTruthSnapshot)?
    private var shuttleTruthQueue: [Result<RemoteShuttleTruthSnapshot, ComputeBackendError>] = []
    private var shuttleTruthOverride: RemoteShuttleTruthSnapshot?
    private var heartbeatOwnerQueue: [Result<RemoteOwnerLease?, ComputeBackendError>] = []
    private var heartbeatOwnerOverride: RemoteOwnerLease?
    private var heartbeatOwnerHandler: (@Sendable (String, String) async throws -> RemoteOwnerLease?)?
    private var heartbeatCheckingOwnerCallCount = 0
    private var retainedSessionBindings: [RetainedBindingRecord] = []
    private var releasedAdoptedExternalBindings: [String] = []
    private var tunnelOpenRecords: [TunnelOpenRecord] = []

    // Multi-slot & per-account test fault-injection hooks (Phase 3).
    private var allocationCountByAccelerator: [ColabAccelerator: Int] = [:]
    private var allocateErrorQueueByAccount: [String: [ComputeBackendError?]] = [:]
    private var allocateDelayMsByAccount: [String: Int] = [:]
    private var sshTunnelErrorQueueByEndpoint: [String: [ComputeBackendError?]] = [:]
    private var reapCalledEndpoints: [String] = []
    private var reapResultByEndpoint: [String: RemoteSSHReapResult] = [:]
    private var usageFetchAccounts: [String] = []
    private var usageSnapshotOverrideByAccount: [String: ComputeUsageSnapshot] = [:]
    private var closedCloudflareSessions: [String] = []
    private var listSessionsErrorByAccount: [String: ComputeBackendError] = [:]
    private var listSessionsDelayMsByAccount: [String: Int] = [:]
    private var recoverDelayMsByEndpoint: [String: Int] = [:]
    private var inFlightRecoverCalls = 0
    private var maxConcurrentRecoverCalls = 0

    // Wave B1 deterministic barriers & spies.
    private var syncAccountUsageAndSessionsCount = 0
    private var syncAccountUsageAndSessionsAccounts: [String] = []
    private var isLocalTunnelAliveCallCount = 0
    private var isLocalTunnelAliveBarrier: AsyncTestBarrier?
    private var recoverBarrier: AsyncTestBarrier?
    private var recoverBarrierByEndpoint: [String: AsyncTestBarrier] = [:]
    private var allocateBarrier: AsyncTestBarrier?
    private var allocateBarrierByAccount: [String: AsyncTestBarrier] = [:]
    private var listSessionsBarrierByAccount: [String: AsyncTestBarrier] = [:]
    private var toolchainInspectBarrier: AsyncTestBarrier?
    private var resetAssignWorkerPoolBarrier: AsyncTestBarrier?
    private var topologyEventLog: [String] = []
    private var allocateCancelHandler: (@Sendable (ComputeAllocationRequest) async -> Void)?
    private var stopVerificationQueueByEndpoint: [String: [Bool]] = [:]
    private var stopErrorByEndpoint: [String: ComputeBackendError] = [:]
    private var stopBarrierByEndpoint: [String: AsyncTestBarrier] = [:]
    private var allocateReturnEndpointIgnoringCancel: String?
    private var simulatedAllocationVRAMQueueByAccelerator: [ColabAccelerator: [Double]] = [:]
    private var registerAllocatedSessionInServerList = false

    public init(
        accounts: [ComputeAccountSummary]? = nil,
        sessions: [ColabServerSession] = [],
        sshKeyStatus: ComputeSSHKeyStatus = .ed25519Ready,
        isKeyringAvailable: Bool = true,
        isToolchainAvailable: Bool = true,
        hasPySocks: Bool = true,
        hasHFToken: Bool = true,
        simulatedDelayMs: Int = 20,
        deviceIdentity: ColabDeviceIdentity = ColabDeviceIdentity(deviceID: "dev-mock00000001", deviceName: "Mock Mac")
    ) {
        self.deviceIdentity = deviceIdentity
        self.accounts = accounts ?? [
            ComputeAccountSummary(
                id: "preview-acct-1", email: "researcher@example.com",
                isActive: true, isExpired: false,
                lastKnownBalanceCU: 92.4, lastSyncedAt: Date().addingTimeInterval(-120)
            )
        ]
        self.sessions = sessions
        self.sshKeyStatus = sshKeyStatus
        self.isKeyringAvailable = isKeyringAvailable
        self.isToolchainAvailable = isToolchainAvailable
        self.hasPySocks = hasPySocks
        self.simulatedDelayMs = max(0, simulatedDelayMs)
        self.secrets = [
            .huggingFace: ComputeSecretMetadata(kind: .huggingFace, isPresent: hasHFToken, maskedPreview: hasHFToken ? "hf_••••9a2f" : nil),
            .cloudflareTunnel: ComputeSecretMetadata(kind: .cloudflareTunnel, isPresent: false, maskedPreview: nil)
        ]
    }

    // MARK: - Spy & Fault-Injection Helpers
    public func recordedStoppedEndpoints() -> [String] { stoppedEndpoints }
    public func recordedClosedTunnels() -> [String] { closedTunnels }
    public func recordedUnlockedEndpoints() -> [String] { unlockedEndpoints }
    public func recordedCancelledDriveMounts() -> [String] { cancelledDriveMounts }
    public func recordedShutdownLocalSubprocessesCount() -> Int { shutdownLocalSubprocessesCount }
    public func recordedInspectToolchainCount() -> Int { inspectToolchainCount }
    public func recordedSwitchAccountCallCount() -> Int { switchAccountCallCount }
    public func recordedRemoveAccountCallCount() -> Int { removeAccountCallCount }
    public func recordedClosedCloudflareCount() -> Int { closedCloudflareCount }
    public func recordedUsageFetchCount() -> Int { usageFetchCount }
    public func recordedKernelHeartbeatCallCount() -> Int { kernelHeartbeatCallCount }
    public func recordedArtifactSyncCallCount() -> Int { artifactSyncCallCount }
    public func recordedExtendWatchdogDeadlineCallCount() -> Int { extendWatchdogDeadlineCallCount }
    public func recordedLastArtifactSyncRequest() -> ComputeArtifactSyncRequest? { lastArtifactSyncRequest }
    public func recordedLifecycleOrder() -> [String] { lifecycleOrder }
    public func resetRecordedLifecycleOrder() { lifecycleOrder.removeAll() }
    public func recordedAllocateRequests() -> [ComputeAllocationRequest] { allocateRequests }
    public func recordedLastBootstrapMaxRunMinutesOverride() -> Int? { lastBootstrapMaxRunMinutesOverride }
    public func recordedBootstrapCalls() -> [BootstrapCallRecord] { bootstrapCalls }
    public func recordedTunnelOpenAttempts() -> Int { tunnelOpenAttempts }
    public func recordedTunnelOpenRecords() -> [TunnelOpenRecord] { tunnelOpenRecords }
    public func recordedUsageFetchAccounts() -> [String] { usageFetchAccounts }
    public func recordedReapCalledEndpoints() -> [String] { reapCalledEndpoints }
    public func recordedClosedCloudflareSessions() -> [String] { closedCloudflareSessions }
    public func setAllocateErrorQueue(_ queue: [ComputeBackendError?], forAccount accountID: String) { allocateErrorQueueByAccount[accountID] = queue }
    public func setAllocateDelayMs(_ delayMs: Int?, forAccount accountID: String) { allocateDelayMsByAccount[accountID] = delayMs.map { max(0, $0) } }
    public func setSSHTunnelErrorQueue(_ queue: [ComputeBackendError?], forEndpoint endpoint: String) { sshTunnelErrorQueueByEndpoint[endpoint] = queue }
    public func setReapResult(_ result: RemoteSSHReapResult?, forEndpoint endpoint: String) { reapResultByEndpoint[endpoint] = result }
    public func setUsageSnapshotOverride(_ snapshot: ComputeUsageSnapshot?, forAccount accountID: String) { usageSnapshotOverrideByAccount[accountID] = snapshot }
    public func setListSessionsError(_ error: ComputeBackendError?, forAccount accountID: String) { listSessionsErrorByAccount[accountID] = error }
    public func setListSessionsDelayMs(_ delayMs: Int?, forAccount accountID: String) { listSessionsDelayMsByAccount[accountID] = delayMs.map { max(0, $0) } }
    public func setRecoverDelayMs(_ delayMs: Int?, forEndpoint endpoint: String) { recoverDelayMsByEndpoint[endpoint] = delayMs.map { max(0, $0) } }
    public func recordedMaxConcurrentRecoverCalls() -> Int { maxConcurrentRecoverCalls }
    public func recordedSyncAccountUsageAndSessionsCount() -> Int { syncAccountUsageAndSessionsCount }
    public func recordedSyncAccountUsageAndSessionsAccounts() -> [String] { syncAccountUsageAndSessionsAccounts }
    public func recordedIsLocalTunnelAliveCallCount() -> Int { isLocalTunnelAliveCallCount }
    public func setIsLocalTunnelAliveBarrier(_ barrier: AsyncTestBarrier?) { isLocalTunnelAliveBarrier = barrier }
    public func setRecoverBarrier(_ barrier: AsyncTestBarrier?) { recoverBarrier = barrier }
    public func setRecoverBarrier(_ barrier: AsyncTestBarrier?, forEndpoint endpoint: String) { recoverBarrierByEndpoint[endpoint] = barrier }
    public func setAllocateBarrier(_ barrier: AsyncTestBarrier?) { allocateBarrier = barrier }
    public func setAllocateBarrier(_ barrier: AsyncTestBarrier?, forAccount accountID: String) { allocateBarrierByAccount[accountID] = barrier }
    public func setListSessionsBarrier(_ barrier: AsyncTestBarrier?, forAccount accountID: String) { listSessionsBarrierByAccount[accountID] = barrier }
    public func setToolchainInspectBarrier(_ barrier: AsyncTestBarrier?) { toolchainInspectBarrier = barrier }
    public func setResetAssignWorkerPoolBarrier(_ barrier: AsyncTestBarrier?) { resetAssignWorkerPoolBarrier = barrier }
    public func recordedTopologyEventLog() -> [String] { topologyEventLog }
    public func resetRecordedTopologyEventLog() { topologyEventLog.removeAll() }
    public func setAllocateCancelHandler(_ handler: (@Sendable (ComputeAllocationRequest) async -> Void)?) { allocateCancelHandler = handler }
    public func setStopVerificationQueue(_ queue: [Bool], forEndpoint endpoint: String) { stopVerificationQueueByEndpoint[endpoint] = queue }
    public func setStopError(_ error: ComputeBackendError?, forEndpoint endpoint: String) { stopErrorByEndpoint[endpoint] = error }
    public func setStopBarrier(_ barrier: AsyncTestBarrier?, forEndpoint endpoint: String) { stopBarrierByEndpoint[endpoint] = barrier }
    public func setAllocateReturnEndpointIgnoringCancel(_ endpoint: String?) { allocateReturnEndpointIgnoringCancel = endpoint }
    public func setSimulatedAllocationVRAMQueue(_ queue: [Double], for accelerator: ColabAccelerator) {
        simulatedAllocationVRAMQueueByAccelerator[accelerator] = queue
    }
    public func setRegisterAllocatedSessionInServerList(_ enabled: Bool) { registerAllocatedSessionInServerList = enabled }
    public func checkActiveLeaseChecker(forAccount accountID: String) async -> Bool {
        guard let checker = activeLeaseChecker else { return false }
        return await checker(accountID)
    }
    public func recordedShuttleClaimCalls() -> [ShuttleClaimCallRecord] { shuttleClaimCalls }
    public func recordedHeartbeatCheckingOwnerCallCount() -> Int { heartbeatCheckingOwnerCallCount }
    public func recordedRetainedSessionBindings() -> [RetainedBindingRecord] { retainedSessionBindings }
    public func recordedReleasedAdoptedExternalBindings() -> [String] { releasedAdoptedExternalBindings }
    public func setShuttleClaimHandler(_ handler: (@Sendable (String, String, ColabShuttleClaimMode, ColabDeviceIdentity, Int?, Int?) async throws -> RemoteShuttleTruthSnapshot)?) {
        shuttleClaimHandler = handler
    }
    public func setShuttleTruthQueue(_ queue: [Result<RemoteShuttleTruthSnapshot, ComputeBackendError>]) { shuttleTruthQueue = queue }
    public func setShuttleTruthOverride(_ snapshot: RemoteShuttleTruthSnapshot?) { shuttleTruthOverride = snapshot }
    public func setHeartbeatOwnerQueue(_ queue: [Result<RemoteOwnerLease?, ComputeBackendError>]) { heartbeatOwnerQueue = queue }
    public func setHeartbeatOwnerOverride(_ owner: RemoteOwnerLease?) { heartbeatOwnerOverride = owner }
    public func setHeartbeatOwnerHandler(_ handler: (@Sendable (String, String) async throws -> RemoteOwnerLease?)?) {
        heartbeatOwnerHandler = handler
    }
    public func recordedCloudflareOpenAttempts() -> Int { cloudflareOpenAttempts }
    public func recordedLastCloudflareExposureMinutes() -> Int? { lastCloudflareExposureMinutes }
    public func recordedHFMetadataFetchCount(for repoID: String) -> Int {
        let key = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.lowercased()
        return hfMetadataFetchCountsByRepo[key, default: 0]
    }
    public func recordedHFMetadataStartCount(for repoID: String) -> Int {
        let key = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.lowercased()
        return hfMetadataStartCountsByRepo[key, default: 0]
    }
    public func recordedReleaseTokensUsed() -> [UserReleaseToken] { recordedReleaseTokens }
    public func recordedVerifyEndpointAbsentTwiceCallCount() -> Int { verifyEndpointAbsentTwiceCallCount }
    public func recordedRecoverManagedSessionCallCount() -> Int { recoverManagedSessionCallCount }
    public func recordedResetAssignWorkerPoolCallCount() -> Int { resetAssignWorkerPoolCallCount }
    public func recordedReconcileRemoteWorkloadCallCount() -> Int { reconcileRemoteWorkloadCallCount }
    public func recordedRequestCancelRemoteSwapCallCount() -> Int { requestCancelRemoteSwapCallCount }
    public func recordedRemoveAccountActiveLeases() -> [ActiveRunLease?] { removeAccountActiveLeases }

    public func setEndpointPresenceOverride(_ result: ComputeEndpointPresenceResult?) { endpointPresenceOverride = result }
    public func setEndpointPresenceQueue(_ queue: [ComputeEndpointPresenceResult]) { endpointPresenceQueue = queue }
    public func setRecoverManagedSessionErrorQueue(_ queue: [ComputeBackendError?]) { recoverManagedSessionErrorQueue = queue }
    public func setRecoverManagedSessionOverride(_ session: ColabServerSession?) { recoverManagedSessionOverride = session }
    public func setReconcileRemoteWorkloadQueue(_ queue: [Result<RemoteWorkloadSnapshot?, ComputeBackendError>]) { reconcileRemoteWorkloadQueue = queue }
    public func setReconcileRemoteWorkloadOverride(_ snapshot: RemoteWorkloadSnapshot?) { reconcileRemoteWorkloadOverride = snapshot }
    public func signalTunnelInvalidated(endpoint: String) { tunnelInvalidationEndpoints.insert(endpoint) }
    public func setAccountBalance(_ balanceCU: Double, for accountID: String) {
        if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
            let old = accounts[idx]
            accounts[idx] = ComputeAccountSummary(
                id: old.id, email: old.email, isActive: old.isActive, isExpired: old.isExpired,
                lastKnownBalanceCU: balanceCU, lastSyncedAt: Date()
            )
        }
    }
    public func setDriveMountErrorQueue(_ queue: [ComputeBackendError?]) { driveMountErrorQueue = queue }
    public func setDriveMountConfirmErrorQueue(_ queue: [ComputeBackendError?]) { driveMountConfirmErrorQueue = queue }
    public func setDriveMountImmediateCompletionQueue(_ queue: [ComputeDriveMountResult?]) { driveMountImmediateCompletionQueue = queue }
    public func setDriveMountConfirmResultQueue(_ queue: [ComputeDriveMountResult]) { driveMountConfirmResultQueue = queue }
    public func setCancelDriveMountDelayMs(_ ms: Int) { cancelDriveMountDelayMs = max(0, ms) }
    public func recordedDriveOperationTrace() -> [String] { driveOperationTrace }
    public func recordedRemoveSecretCallCount() -> Int { removeSecretCallCount }
    public func recordedMaxConcurrentCheckItems() -> Int { maxConcurrentCheckItems }

    public func recordedUpdateCustomColabPathCalls() -> [String?] { updateCustomColabPathCalls }
    public func recordedInvalidateToolchainCacheCount() -> Int { invalidateToolchainCacheCount }
    public func recordedPurgeAllAccountsCallCount() -> Int { purgeAllAccountsCallCount }
    public func recordedPrepareToolchainMutationCount() -> Int { prepareToolchainMutationCount }
    public func recordedInspectForceRefreshCount() -> Int { inspectForceRefreshCount }
    public func recordedInspectRequiresPySocksHistory() -> [Bool] { inspectRequiresPySocksHistory }
    /// Ordered `inspect` / `invalidate` / `prepare` / `purge` / `updatePath` events for sequencing assertions.
    public func recordedToolchainEvents() -> [String] { toolchainEventLog }
    public func resetRecordedToolchainEvents() { toolchainEventLog.removeAll() }
    /// Lets a test (e.g. an injected terminal opener) put its own marker into the same ordered log.
    public func recordExternalToolchainEvent(_ name: String) { toolchainEventLog.append(name) }

    public func setCustomColabPath(_ path: String?) { customColabPath = path }
    public func setPurgeAllAccountsError(_ error: ComputeBackendError?) { purgeAllAccountsError = error }
    public func setPurgeAllAccountsDelayMs(_ delayMs: Int?) { purgeAllAccountsDelayMs = delayMs.map { max(0, $0) } }
    /// Reports returned (FIFO) by `inspectToolchain`; once drained the last one keeps being returned.
    public func setToolchainReportQueue(_ reports: [ComputeToolchainReport]) { toolchainReportQueue = reports; toolchainReportOverride = reports.last }
    public func setToolchainReportOverride(_ report: ComputeToolchainReport?) { toolchainReportOverride = report; toolchainReportQueue = [] }
    public func setToolchainInspectDelayMs(_ delayMs: Int?) { toolchainInspectDelayMs = delayMs.map { max(0, $0) } }
    public func setKernelHeartbeatErrorQueue(_ queue: [ComputeBackendError?]) { kernelHeartbeatErrorQueue = queue }
    public func setArtifactSyncErrorQueue(_ queue: [ComputeBackendError?]) { artifactSyncErrorQueue = queue }
    public func setSimulatedArtifactSyncResult(downloadedFiles: Int, downloadedBytes: Int64) {
        simulatedArtifactSyncDownloadedFiles = max(0, downloadedFiles)
        simulatedArtifactSyncDownloadedBytes = max(0, downloadedBytes)
    }
    public func setStopVerificationShouldSucceed(_ value: Bool) { stopVerificationShouldSucceed = value }
    public func setLandOrphanOnAllocateStart(_ value: Bool) { landOrphanOnAllocateStart = value }
    public func setCustomOrphanSessionOnAllocateStart(_ session: ColabServerSession?) { customOrphanSessionOnAllocateStart = session }
    public func setSimulatedHFSearchResults(_ items: [ComputeHFModelSearchItem]) { simulatedHFSearchResults = items }
    public func setHFSearchDelayMs(_ delayMs: Int, forQuery query: String) {
        hfSearchDelayMsByQuery[query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = max(0, delayMs)
    }
    public func setHFSearchError(_ error: ComputeBackendError?) { hfSearchErrorToThrow = error }
    public func setSimulatedHFBrowseResults(_ items: [ComputeHFModelSearchItem], for category: HFModelCatalogCategory) {
        simulatedHFBrowseResultsByCategory[category] = items
    }
    public func setHFBrowseDelayMs(_ delayMs: Int, forCategory category: HFModelCatalogCategory) {
        hfBrowseDelayMsByCategory[category] = max(0, delayMs)
    }
    public func setHFBrowseDelayMs(_ delayMs: Int, forQuery query: String) {
        hfBrowseDelayMsByQuery[query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = max(0, delayMs)
    }
    public func setHFBrowseError(_ error: ComputeBackendError?) { hfBrowseErrorToThrow = error }
    public func recordedHFBrowseCalls() -> [HFBrowseCallRecord] { hfBrowseCalls }
    public func setSaveSecretError(_ error: ComputeBackendError?) { saveSecretErrorToThrow = error }
    public func setRemoveSecretDelayMs(_ delayMs: Int?) { removeSecretDelayMs = delayMs.map { max(0, $0) } }
    public func setAllocateDelayMs(_ delayMs: Int?) { allocateDelayMs = delayMs.map { max(0, $0) } }
    public func setSwitchAccountError(_ error: ComputeBackendError?) { switchAccountErrorToThrow = error }
    public func setRemoveAccountError(_ error: ComputeBackendError?) { removeAccountErrorToThrow = error }
    public func setFetchUsageError(_ error: ComputeBackendError?) { fetchUsageErrorToThrow = error }
    public func setListSessionsError(_ error: ComputeBackendError?) { listSessionsErrorToThrow = error }
    public func setListSessionsErrorQueue(_ queue: [ComputeBackendError?]) { listSessionsErrorQueue = queue }
    public func setSessions(_ updated: [ColabServerSession]) { sessions = updated }
    public func setAllocateErrorQueue(_ queue: [ComputeBackendError?]) { allocateErrorQueue = queue }
    public func setSimulatedAllocationVRAMGB(_ vramGB: Double?, for accelerator: ColabAccelerator) {
        simulatedAllocationVRAMGBByAccelerator[accelerator] = vramGB
    }
    public func setSimulatedBootstrapMeasuredVRAMGB(_ vramGB: Double?) { simulatedBootstrapMeasuredVRAMGB = vramGB }
    public func setBootstrapPlanQueue(_ plans: [SimulatedBootstrapPlan]) { bootstrapPlanQueue = plans }
    public func setCheckItemDelayMs(_ delayMs: Int?) { checkItemDelayMs = delayMs.map { max(0, $0) } }
    public func setAccounts(_ updated: [ComputeAccountSummary]) { accounts = updated }
    public func setSimulatedTunnelAlive(_ alive: Bool) { simulatedTunnelAlive = alive }
    public func setShouldFailTunnelOpen(_ shouldFail: Bool) { shouldFailTunnelOpen = shouldFail }
    public func setSSHTunnelErrorQueue(_ queue: [ComputeBackendError?]) { sshTunnelErrorQueue = queue }
    public func setShouldFailCloudflareExposure(_ shouldFail: Bool) { shouldFailCloudflareExposure = shouldFail }
    public func setCloudflareExposureErrorQueue(_ queue: [ComputeBackendError?]) { cloudflareExposureErrorQueue = queue }
    public func setCloudflarePublicURLQueue(_ urls: [URL]) { cloudflarePublicURLQueue = urls }
    public func setSSHTunnelDelayMs(_ delayMs: Int?) { sshTunnelDelayMs = delayMs.map { max(0, $0) } }
    public func setCloudflareDelayMs(_ delayMs: Int?) { cloudflareDelayMs = delayMs.map { max(0, $0) } }
    public func setCloudflareIgnoreCancelDuringDelay(_ ignore: Bool) { cloudflareIgnoreCancelDuringDelay = ignore }
    public func setShutdownLocalSubprocessesDelayMs(_ delayMs: Int) { shutdownLocalSubprocessesDelayMs = max(0, delayMs) }
    public func setSimulatedHFMetadata(_ metadata: ComputeHFModelMetadata?, for repoID: String) {
        let key = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.lowercased()
        simulatedHFMetadataByRepo[key] = metadata
    }
    public func setHFMetadataDelayMs(_ delayMs: Int?, for repoID: String) {
        let key = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.lowercased()
        hfMetadataDelayMsByRepo[key] = delayMs.map { max(0, $0) }
    }

    private func pace() async throws {
        if simulatedDelayMs > 0 { try await Task.sleep(for: .milliseconds(simulatedDelayMs)) }
    }

    // MARK: - ComputeBackendService
    public func listAccounts() async throws -> [ComputeAccountSummary] {
        try await pace()
        return accounts
    }

    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? {
        try await pace()
        return accounts.first(where: \.isActive)
    }

    public func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult {
        try await pace()
        return ComputeOAuthBeginResult(
            authorizationURL: URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=preview")!,
            sessionToken: "preview-oauth-\(reauthorizingAccountID ?? "new")"
        )
    }

    public func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary {
        try await pace()
        guard !authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ComputeBackendError.oauthRejected }
        if let existingID = reauthorizingAccountID, let idx = accounts.firstIndex(where: { $0.id == existingID }) {
            accounts[idx].isExpired = false
            accounts[idx].lastSyncedAt = Date()
            return accounts[idx]
        }
        for idx in accounts.indices { accounts[idx].isActive = false }
        let nextNum = accounts.count + 1
        let created = ComputeAccountSummary(
            id: "preview-acct-\(nextNum)", email: "colab-user-\(nextNum)@example.com",
            isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date()
        )
        accounts.append(created)
        return created
    }

    public func cancelAccountAuthorization() async {}

    public func switchActiveAccount(accountID: String) async throws {
        try await pace()
        switchAccountCallCount += 1
        if let err = switchAccountErrorToThrow { throw err }
        guard accounts.contains(where: { $0.id == accountID }) else { throw ComputeBackendError.activeAccountNotAdopted }
        for idx in accounts.indices { accounts[idx].isActive = (accounts[idx].id == accountID) }
    }

    public func removeAccount(accountID: String) async throws {
        try await removeAccount(accountID: accountID, activeLease: nil)
    }

    public func removeAccount(accountID: String, activeLease: ActiveRunLease?) async throws {
        try await pace()
        removeAccountCallCount += 1
        removeAccountActiveLeases.append(activeLease)
        if let err = removeAccountErrorToThrow { throw err }
        if let activeLease, activeLease.accountID == accountID, activeLease.isValid {
            throw ComputeBackendError.backendFailure(code: "active_run_lease_blocks_account_removal")
        }
        if let checker = activeLeaseChecker, await checker(accountID) {
            throw ComputeBackendError.backendFailure(code: "active_run_lease_blocks_account_removal")
        }
        accounts.removeAll { $0.id == accountID }
        if !accounts.isEmpty && !accounts.contains(where: \.isActive) { accounts[0].isActive = true }
    }

    public func setActiveLeaseChecker(_ checker: (@Sendable (String) async -> Bool)?) async {
        activeLeaseChecker = checker
    }

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        usageFetchCount += 1
        usageFetchAccounts.append(accountID)
        try await pace()
        if let err = fetchUsageErrorToThrow { throw err }
        if let override = usageSnapshotOverrideByAccount[accountID] { return override }
        let balance = accounts.first(where: { $0.id == accountID })?.lastKnownBalanceCU ?? 92.4
        let acctSessions = sessions.filter { $0.accountID == accountID }
        return ComputeUsageSnapshot(
            balanceCU: balance,
            usageRateCUPerHour: acctSessions.reduce(0.0) { $0 + $1.estimatedCUPerHour },
            activeAssignments: acctSessions.count,
            fetchedAt: Date()
        )
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        if let barrier = listSessionsBarrierByAccount[accountID] {
            await barrier.arriveAndWait()
        }
        if let acctDelay = listSessionsDelayMsByAccount[accountID] {
            if acctDelay > 0 { try await Task.sleep(for: .milliseconds(acctDelay)) }
        } else {
            try await pace()
        }
        if let acctErr = listSessionsErrorByAccount[accountID] {
            throw acctErr
        }
        if !listSessionsErrorQueue.isEmpty {
            if let err = listSessionsErrorQueue.removeFirst() { throw err }
        } else if let err = listSessionsErrorToThrow {
            throw err
        }
        return sessions.filter { $0.accountID == accountID }
    }

    public func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        syncAccountUsageAndSessionsCount += 1
        syncAccountUsageAndSessionsAccounts.append(accountID)
        let usage = try await fetchUsage(accountID: accountID)
        let sessions = try await listServerSessions(accountID: accountID)
        return (usage: usage, sessions: sessions)
    }

    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        lifecycleOrder.append("allocate")
        allocateRequests.append(request)
        if let customOrphan = customOrphanSessionOnAllocateStart {
            sessions.append(customOrphan)
        } else if landOrphanOnAllocateStart {
            sessions.append(ColabServerSession(
                endpoint: "m-s-orphan-\(request.sessionName)", sessionName: request.sessionName,
                accelerator: request.accelerator, hardwareLabel: request.accelerator.cliFlagValue,
                isHighMem: request.requestHighMem, origin: .managedByHimalaya,
                estimatedCUPerHour: request.accelerator.estimatedCUPerHour, ageMinutes: 0, accountID: request.accountID
            ))
        }
        do {
            if let acctBarrier = allocateBarrierByAccount[request.accountID] {
                await acctBarrier.arriveAndWait()
                try Task.checkCancellation()
            } else if let barrier = allocateBarrier {
                await barrier.arriveAndWait()
                try Task.checkCancellation()
            }
            if let acctDelay = allocateDelayMsByAccount[request.accountID] {
                if acctDelay > 0 { try await Task.sleep(for: .milliseconds(acctDelay)) }
            } else if let delay = allocateDelayMs {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            } else {
                try await pace()
            }
        } catch is CancellationError {
            if let handler = allocateCancelHandler {
                await handler(request)
            }
            if let forcedEndpoint = allocateReturnEndpointIgnoringCancel {
                allocateReturnEndpointIgnoringCancel = nil
                let vram = simulatedAllocationVRAMGBByAccelerator[request.accelerator]
                    ?? (request.require80GB ? 80.0 : request.accelerator.nominalVRAMGB)
                return ComputeAllocationResult(
                    endpoint: forcedEndpoint,
                    sessionName: request.sessionName,
                    accelerator: request.accelerator,
                    measuredVRAMGB: vram,
                    isHighMem: request.requestHighMem
                )
            }
            throw ComputeBackendError.cancelled
        }
        if var acctQueue = allocateErrorQueueByAccount[request.accountID], !acctQueue.isEmpty {
            let nextErr = acctQueue.removeFirst()
            allocateErrorQueueByAccount[request.accountID] = acctQueue
            if let nextErr { throw nextErr }
        } else if !allocateErrorQueue.isEmpty, let nextError = allocateErrorQueue.removeFirst() {
            throw nextError
        }
        let nextSeq = (allocationCountByAccelerator[request.accelerator] ?? 0) + 1
        allocationCountByAccelerator[request.accelerator] = nextSeq
        let endpoint = nextSeq == 1 ? "m-s-preview-\(request.accelerator.rawValue)" : "m-s-preview-\(request.accelerator.rawValue)-\(nextSeq)"
        var vramFromQueue: Double?
        if var q = simulatedAllocationVRAMQueueByAccelerator[request.accelerator], !q.isEmpty {
            vramFromQueue = q.removeFirst()
            simulatedAllocationVRAMQueueByAccelerator[request.accelerator] = q
        }
        let vram = vramFromQueue
            ?? simulatedAllocationVRAMGBByAccelerator[request.accelerator]
            ?? (request.require80GB ? 80.0 : (request.requiresBlockingVRAMProbe ? request.accelerator.nominalVRAMGB : request.accelerator.conservativeWorstCaseVRAMGB))
        if registerAllocatedSessionInServerList {
            sessions.removeAll { $0.endpoint == endpoint }
            sessions.append(ColabServerSession(
                endpoint: endpoint,
                sessionName: request.sessionName,
                accelerator: request.accelerator,
                hardwareLabel: request.accelerator.cliFlagValue,
                isHighMem: request.requestHighMem,
                origin: .managedByHimalaya,
                estimatedCUPerHour: request.accelerator.estimatedCUPerHour,
                ageMinutes: 0,
                accountID: request.accountID
            ))
        }
        return ComputeAllocationResult(
            endpoint: endpoint, sessionName: request.sessionName,
            accelerator: request.accelerator, measuredVRAMGB: vram, isHighMem: request.requestHighMem
        )
    }

    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String {
        try await pace()
        return "adopted-\(endpoint)"
    }

    public func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async {
        releasedAdoptedExternalBindings.append(endpoint)
    }

    public func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        retainedSessionBindings.append(RetainedBindingRecord(accountID: accountID, sessionName: sessionName, endpoint: endpoint))
        await closeLocalTunnel(endpoint: endpoint)
    }

    public nonisolated func localDeviceIdentity() -> ColabDeviceIdentity {
        deviceIdentity
    }

    public func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        shuttleClaimCalls.append(ShuttleClaimCallRecord(
            accountID: accountID,
            sessionName: sessionName,
            mode: mode,
            device: device,
            expectedEpoch: expectedEpoch,
            handoffGraceSeconds: handoffGraceSeconds
        ))
        topologyEventLog.append("shuttle:\(mode.rawValue):\(sessionName)")
        try await pace()
        if let handler = shuttleClaimHandler {
            return try await handler(accountID, sessionName, mode, device, expectedEpoch, handoffGraceSeconds)
        }
        if !shuttleTruthQueue.isEmpty {
            return try shuttleTruthQueue.removeFirst().get()
        }
        if let override = shuttleTruthOverride {
            return override
        }
        return RemoteShuttleTruthSnapshot()
    }

    public func unlockEndpointForReattach(_ endpoint: String) async {
        unlockedEndpoints.append(endpoint)
        lifecycleOrder.append("unlock:\(endpoint)")
    }

    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else {
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        if let stopBarrier = stopBarrierByEndpoint[endpoint] {
            await stopBarrier.arriveAndWait()
        }
        try await pace()
        stoppedEndpoints.append(endpoint)
        if let err = stopErrorByEndpoint[endpoint] {
            throw err
        }
        if var q = stopVerificationQueueByEndpoint[endpoint], !q.isEmpty {
            let ok = q.removeFirst()
            stopVerificationQueueByEndpoint[endpoint] = q
            if ok { sessions.removeAll { $0.endpoint == endpoint } }
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: ok)
        }
        if stopVerificationShouldSucceed {
            sessions.removeAll { $0.endpoint == endpoint }
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
        }
        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
    }

    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else {
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        recordedReleaseTokens.append(releaseToken)
        return try await stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }

    public func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult {
        verifyEndpointAbsentTwiceCallCount += 1
        if !endpointPresenceQueue.isEmpty { return endpointPresenceQueue.removeFirst() }
        if let override = endpointPresenceOverride { return override }
        return sessions.contains(where: { $0.accountID == accountID && $0.endpoint == endpoint }) ? .present : .confirmedGone
    }

    public func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? {
        topologyEventLog.append("recover:\(lease.endpoint)")
        recoverManagedSessionCallCount += 1
        inFlightRecoverCalls += 1
        if inFlightRecoverCalls > maxConcurrentRecoverCalls { maxConcurrentRecoverCalls = inFlightRecoverCalls }
        defer { inFlightRecoverCalls -= 1 }
        if let epBarrier = recoverBarrierByEndpoint[lease.endpoint] {
            await epBarrier.arriveAndWait()
            try Task.checkCancellation()
        } else if let barrier = recoverBarrier {
            await barrier.arriveAndWait()
            try Task.checkCancellation()
        }
        if let delayMs = recoverDelayMsByEndpoint[lease.endpoint] {
            if delayMs > 0 { try await Task.sleep(for: .milliseconds(delayMs)) }
        } else {
            try await pace()
        }
        if !recoverManagedSessionErrorQueue.isEmpty {
            if let err = recoverManagedSessionErrorQueue.removeFirst() { throw err }
        }
        if let override = recoverManagedSessionOverride { return override }
        return sessions.first(where: { $0.accountID == lease.accountID && $0.endpoint == lease.endpoint })
    }

    public func resetAssignWorkerPool() async {
        topologyEventLog.append("resetPool:start")
        if let barrier = resetAssignWorkerPoolBarrier {
            await barrier.arriveAndWait()
        }
        resetAssignWorkerPoolCallCount += 1
        topologyEventLog.append("resetPool:done")
    }

    public func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? {
        reconcileRemoteWorkloadCallCount += 1
        try await pace()
        if !reconcileRemoteWorkloadQueue.isEmpty {
            return try reconcileRemoteWorkloadQueue.removeFirst().get()
        }
        return reconcileRemoteWorkloadOverride
    }

    public func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws {
        requestCancelRemoteSwapCallCount += 1
        try await pace()
    }

    public func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool {
        tunnelInvalidationEndpoints.remove(endpoint) != nil
    }

    public func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
        lifecycleOrder.append("requestDriveMount")
        driveOperationTrace.append("request:start")
        defer { driveOperationTrace.append("request:end") }
        try await pace()
        if !driveMountErrorQueue.isEmpty, let err = driveMountErrorQueue.removeFirst() {
            throw err
        }
        if !driveMountImmediateCompletionQueue.isEmpty {
            let immediate = driveMountImmediateCompletionQueue.removeFirst()
            if let immediate {
                return ComputeDriveMountChallenge(
                    authorizationURL: nil,
                    expiresAt: Date().addingTimeInterval(120),
                    completedImmediately: true,
                    immediateResult: immediate
                )
            }
        }
        return ComputeDriveMountChallenge(
            authorizationURL: URL(string: "https://accounts.google.com/o/oauth2/auth?scope=drive.preview")!,
            expiresAt: Date().addingTimeInterval(120)
        )
    }

    public func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
        lifecycleOrder.append("confirmDriveMount")
        driveOperationTrace.append("confirm:start")
        defer { driveOperationTrace.append("confirm:end") }
        try await pace()
        if !driveMountConfirmErrorQueue.isEmpty, let err = driveMountConfirmErrorQueue.removeFirst() {
            throw err
        }
        if !driveMountConfirmResultQueue.isEmpty {
            return driveMountConfirmResultQueue.removeFirst()
        }
        return ComputeDriveMountResult(isMounted: true, mountPoint: "/content/drive", verifiedViaProcMounts: true, hasMyDriveDirectory: true)
    }

    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {
        driveOperationTrace.append("cancel:start")
        if cancelDriveMountDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(cancelDriveMountDelayMs))
        }
        cancelledDriveMounts.append("\(accountID):\(sessionName)")
        driveOperationTrace.append("cancel:end")
    }

    @discardableResult
    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        preserveWatchdogDeadline: Bool,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws -> RemoteWorkloadSnapshot? {
        lastBootstrapMaxRunMinutesOverride = maxRunMinutesOverride
        bootstrapCalls.append(BootstrapCallRecord(
            accountID: accountID, sessionName: sessionName, config: config,
            maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: preserveWatchdogDeadline
        ))
        lifecycleOrder.append(preserveWatchdogDeadline ? "hotSwapBootstrap" : "bootstrap")
        let nextSnapshot: RemoteWorkloadSnapshot? = bootstrapSnapshotQueue.isEmpty ? nil : bootstrapSnapshotQueue.removeFirst()

        if !bootstrapPlanQueue.isEmpty {
            switch bootstrapPlanQueue.removeFirst() {
            case .succeed(let steps, let stepDelayMs):
                let sequence = steps ?? [
                    ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.45, downloadedGB: 9.2, totalGB: 19.8, measuredVRAMGB: simulatedBootstrapMeasuredVRAMGB, oldServerStopped: false),
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.80, oldServerStopped: true),
                    ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: true)
                ]
                for step in sequence {
                    try Task.checkCancellation()
                    onProgress(step)
                    if let d = stepDelayMs { if d > 0 { try await Task.sleep(for: .milliseconds(d)) } } else { try await pace() }
                }
                try Task.checkCancellation()
                return nextSnapshot
            case .succeedAfterDelayIgnoringCancel(let steps, let finalDelayMs):
                for step in steps { onProgress(step) }
                if finalDelayMs > 0 { try? await Task.sleep(for: .milliseconds(finalDelayMs)) }
                return nextSnapshot
            case .fail(let stepsBeforeFailure, let error, let stepDelayMs):
                for step in stepsBeforeFailure {
                    try Task.checkCancellation()
                    onProgress(step)
                    if let d = stepDelayMs { if d > 0 { try await Task.sleep(for: .milliseconds(d)) } } else { try await pace() }
                }
                throw error
            case .hangUntilCancelled(let stepsBeforeHang):
                for step in stepsBeforeHang {
                    try Task.checkCancellation()
                    onProgress(step)
                }
                while !Task.isCancelled { try await Task.sleep(for: .milliseconds(25)) }
                throw CancellationError()
            }
        }

        onProgress(ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.15, measuredVRAMGB: simulatedBootstrapMeasuredVRAMGB, oldServerStopped: false))
        try await pace()
        onProgress(ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.55, downloadedGB: 11.2, totalGB: 20.4, oldServerStopped: false))
        try await pace()
        onProgress(ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.85, oldServerStopped: preserveWatchdogDeadline))
        try await pace()
        onProgress(ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: preserveWatchdogDeadline))
        return nextSnapshot
    }

    public func setBootstrapSnapshotQueue(_ queue: [RemoteWorkloadSnapshot?]) {
        bootstrapSnapshotQueue = queue
    }

    public func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {
        extendWatchdogDeadlineCallCount += 1
        try await pace()
    }

    public func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult {
        try await pace()
        kernelHeartbeatCallCount += 1
        if !kernelHeartbeatErrorQueue.isEmpty, let injected = kernelHeartbeatErrorQueue.removeFirst() { throw injected }
        return ComputeKernelHeartbeatResult(endpoint: endpoint, timestamp: Date())
    }

    public func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        try await pace()
        kernelHeartbeatCallCount += 1
        heartbeatCheckingOwnerCallCount += 1
        if !kernelHeartbeatErrorQueue.isEmpty, let injected = kernelHeartbeatErrorQueue.removeFirst() { throw injected }
        if let handler = heartbeatOwnerHandler {
            return try await handler(accountID, sessionName)
        }
        if !heartbeatOwnerQueue.isEmpty {
            return try heartbeatOwnerQueue.removeFirst().get()
        }
        return heartbeatOwnerOverride
    }

    public func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult {
        try await pace()
        artifactSyncCallCount += 1
        lastArtifactSyncRequest = request
        if !artifactSyncErrorQueue.isEmpty, let injected = artifactSyncErrorQueue.removeFirst() { throw injected }
        return ComputeArtifactSyncResult(
            remoteDirectory: request.remoteDirectory, localDirectoryPath: request.localDirectoryPath,
            scannedFiles: max(simulatedArtifactSyncDownloadedFiles, 1),
            downloadedFiles: simulatedArtifactSyncDownloadedFiles,
            skippedUpToDateFiles: 0, skippedActiveFiles: 0, skippedOversizeFiles: 0,
            downloadedBytes: simulatedArtifactSyncDownloadedBytes,
            remoteDirectoryMissing: false, completedAt: Date()
        )
    }

    public func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
        lifecycleOrder.append("openTunnel")
        tunnelOpenAttempts += 1
        tunnelOpenRecords.append(TunnelOpenRecord(endpoint: endpoint, localPort: localPort, remotePort: remotePort))
        if let customDelay = sshTunnelDelayMs {
            if customDelay > 0 { try await Task.sleep(for: .milliseconds(customDelay)) }
        } else {
            try await pace()
        }
        if var epQueue = sshTunnelErrorQueueByEndpoint[endpoint], !epQueue.isEmpty {
            let injected = epQueue.removeFirst()
            sshTunnelErrorQueueByEndpoint[endpoint] = epQueue
            if let injected { throw injected }
        } else if !sshTunnelErrorQueue.isEmpty {
            if let injected = sshTunnelErrorQueue.removeFirst() { throw injected }
        } else if shouldFailTunnelOpen {
            throw ComputeBackendError.sshTunnelFailed(exitCode: 255, detail: "simulated_tunnel_open_failed")
        }
        simulatedTunnelAlive = true
        activeMockTunnelEndpoints.insert(endpoint)
        return ComputeTunnelHandle(
            endpoint: endpoint, localPort: localPort, remotePort: remotePort,
            localURL: URL(string: "http://127.0.0.1:\(localPort)")!,
            publicURL: nil, publicExpiresAt: nil, tunnelPID: 0
        )
    }

    public func reapStaleRemoteSSHSessions(
        accountID: String,
        sessionName: String,
        endpoint: String,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?
    ) async throws -> RemoteSSHReapResult {
        reapCalledEndpoints.append(endpoint)
        try await pace()
        return reapResultByEndpoint[endpoint] ?? RemoteSSHReapResult(outcome: .reaped, reapedPIDs: [4242], listenerAlive: true)
    }

    public func closeLocalTunnel(endpoint: String) async {
        activeMockTunnelEndpoints.remove(endpoint)
        closedTunnels.append(endpoint)
    }
    public func isLocalTunnelAlive(endpoint: String) async -> Bool {
        isLocalTunnelAliveCallCount += 1
        if let barrier = isLocalTunnelAliveBarrier {
            await barrier.arriveAndWait()
        }
        return simulatedTunnelAlive
    }

    public func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
        cloudflareOpenAttempts += 1
        lastCloudflareExposureMinutes = exposureMinutes
        if let customDelay = cloudflareDelayMs {
            if customDelay > 0 {
                if cloudflareIgnoreCancelDuringDelay {
                    try? await Task.sleep(for: .milliseconds(customDelay))
                } else {
                    try await Task.sleep(for: .milliseconds(customDelay))
                }
            }
        } else {
            try await pace()
        }
        if !cloudflareExposureErrorQueue.isEmpty {
            if let injected = cloudflareExposureErrorQueue.removeFirst() { throw injected }
        } else if shouldFailCloudflareExposure {
            throw ComputeBackendError.cloudflareTunnelFailed(detail: "simulated_cloudflare_open_failed")
        }
        let url = cloudflarePublicURLQueue.isEmpty ? URL(string: "https://preview-tunnel.trycloudflare.com")! : cloudflarePublicURLQueue.removeFirst()
        let expiresAt: Date? = exposureMinutes <= 0 ? nil : Date().addingTimeInterval(TimeInterval(exposureMinutes * 60))
        return ComputePublicExposureHandle(publicURL: url, expiresAt: expiresAt)
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        closedCloudflareCount += 1
        closedCloudflareSessions.append("\(accountID):\(sessionName)")
    }

    public func shutdownLocalSubprocessesOnly() async {
        if shutdownLocalSubprocessesDelayMs > 0 { try? await Task.sleep(for: .milliseconds(shutdownLocalSubprocessesDelayMs)) }
        let remaining = activeMockTunnelEndpoints.sorted()
        activeMockTunnelEndpoints.removeAll()
        for ep in remaining {
            closedTunnels.append(ep)
        }
        shutdownLocalSubprocessesCount += 1
    }

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        try await pace()
        return ComputeSecretKind.allCases.compactMap { secrets[$0] }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
        try await pace()
        if let err = saveSecretErrorToThrow { throw err }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmed.count >= 8 ? "\(trimmed.prefix(3))••••\(trimmed.suffix(4))" : "••••"
        let meta = ComputeSecretMetadata(kind: kind, isPresent: !trimmed.isEmpty, maskedPreview: preview)
        secrets[kind] = meta
        return meta
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        removeSecretCallCount += 1
        if let d = removeSecretDelayMs {
            if d > 0 { try await Task.sleep(for: .milliseconds(d)) }
        } else {
            try await pace()
        }
        secrets[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        try await pace()
        sshKeyStatus = .ed25519Ready
        return sshKeyStatus
    }

    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        let key = CanonicalHFRepoID.cacheKey(repoID) ?? repoID.lowercased()
        hfMetadataStartCountsByRepo[key, default: 0] += 1
        if let d = hfMetadataDelayMsByRepo[key] {
            if d > 0 { try await Task.sleep(for: .milliseconds(d)) }
        } else {
            try await pace()
        }
        hfMetadataFetchCountsByRepo[key, default: 0] += 1
        return simulatedHFMetadataByRepo[key] ?? ComputeHFModelMetadata(repoID: repoID, isGated: false, weightsGBByQuant: nil, kvCacheGB: nil)
    }

    public func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let key = trimmed.lowercased()
        if let customDelay = hfSearchDelayMsByQuery[key] {
            if customDelay > 0 { try await Task.sleep(for: .milliseconds(customDelay)) }
        } else {
            try await pace()
        }
        try Task.checkCancellation()
        if let err = hfSearchErrorToThrow { throw err }
        let clampedLimit = max(1, min(limit, 50))
        return Array(simulatedHFSearchResults.filter { $0.repoID.localizedCaseInsensitiveContains(trimmed) }.prefix(clampedLimit))
    }

    public func browseHFModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) async throws -> [ComputeHFModelSearchItem] {
        guard recipe != .notebook, !category.isLocalOnly else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let clampedLimit = max(1, min(limit, 24))
        hfBrowseCalls.append(HFBrowseCallRecord(recipe: recipe, category: category, sort: sort, query: trimmed, limit: clampedLimit))
        let qKey = trimmed.lowercased()
        if let qDelay = hfBrowseDelayMsByQuery[qKey] {
            if qDelay > 0 { try await Task.sleep(for: .milliseconds(qDelay)) }
        } else if let catDelay = hfBrowseDelayMsByCategory[category] {
            if catDelay > 0 { try await Task.sleep(for: .milliseconds(catDelay)) }
        } else {
            try await pace()
        }
        try Task.checkCancellation()
        if let err = hfBrowseErrorToThrow { throw err }
        let pool = simulatedHFBrowseResultsByCategory[category] ?? simulatedHFSearchResults
        let filtered = trimmed.isEmpty ? pool : pool.filter { $0.repoID.localizedCaseInsensitiveContains(trimmed) }
        return Array(filtered.prefix(clampedLimit))
    }

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        try await inspectToolchain(requiresPySocks: requiresPySocks, forceRefresh: false)
    }

    public func inspectToolchain(requiresPySocks: Bool, forceRefresh: Bool) async throws -> ComputeToolchainReport {
        inspectToolchainCount += 1
        if forceRefresh { inspectForceRefreshCount += 1 }
        inspectRequiresPySocksHistory.append(requiresPySocks)
        toolchainEventLog.append("inspect")
        if let barrier = toolchainInspectBarrier {
            await barrier.arriveAndWait()
            try Task.checkCancellation()
        }
        if let d = toolchainInspectDelayMs { if d > 0 { try await Task.sleep(for: .milliseconds(d)) } } else { try await pace() }
        if !toolchainReportQueue.isEmpty { return toolchainReportQueue.removeFirst() }
        if let override = toolchainReportOverride { return override }
        return ComputeToolchainReport(
            colabExecutablePath: isToolchainAvailable ? "/usr/local/bin/colab" : nil,
            cliPythonPath: isToolchainAvailable ? "/usr/local/bin/python3" : nil,
            colabVersion: isToolchainAvailable ? "0.8.0-preview" : nil,
            hasPySocks: hasPySocks, cloudflaredPath: nil,
            sshKeyStatus: sshKeyStatus, isKeyringAvailable: isKeyringAvailable
        )
    }

    public func invalidateToolchainCache() async {
        invalidateToolchainCacheCount += 1
        toolchainEventLog.append("invalidate")
    }

    public func currentCustomColabPath() async -> String? { customColabPath }

    public func updateCustomColabPath(_ path: String?) async {
        customColabPath = path
        updateCustomColabPathCalls.append(path)
        toolchainEventLog.append("updatePath")
    }

    public func purgeAllAccountsAndKeychain() async throws {
        purgeAllAccountsCallCount += 1
        toolchainEventLog.append("purge")
        if let d = purgeAllAccountsDelayMs, d > 0 { try await Task.sleep(for: .milliseconds(d)) }
        if let err = purgeAllAccountsError { throw err }
        accounts.removeAll()
    }

    public func prepareToolchainMutation() async {
        prepareToolchainMutationCount += 1
        toolchainEventLog.append("prepare")
    }

    public func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus {
        inFlightCheckItems += 1
        if inFlightCheckItems > maxConcurrentCheckItems { maxConcurrentCheckItems = inFlightCheckItems }
        defer { inFlightCheckItems -= 1 }
        if let delayMs = checkItemDelayMs {
            if delayMs > 0 { try? await Task.sleep(for: .milliseconds(delayMs)) }
        } else {
            try? await pace()
        }
        switch item {
        case .account:
            guard let acct = accounts.first(where: { $0.id == accountID }) ?? accounts.first(where: \.isActive) else { return .failed(.missing) }
            return acct.isExpired ? .failed(.expired) : .passed
        case .hfToken: return (secrets[.huggingFace]?.isPresent == true) ? .passed : .failed(.missing)
        case .sshKey:
            switch sshKeyStatus {
            case .ed25519Ready, .ecdsaReady: return .passed
            case .rsaOnly: return .failed(.rsaOnlyKey)
            case .missing: return .failed(.missing)
            }
        case .proxy: return (requiresPySocks && !hasPySocks) ? .failed(.missingPySocks) : .passed
        case .cliToolchain: return isToolchainAvailable ? .passed : .failed(.unavailable)
        case .keyring: return isKeyringAvailable ? .passed : .failed(.locked)
        }
    }
}

/// Test-only in-memory `CodingAgentBindingManaging` with spy recorders and failure injection.
public actor MockCodingAgentBindingManager: CodingAgentBindingManaging {
    private var installedAgents: [CodingAgentKind: String]
    private var bindings: [CodingAgentKind: CodingAgentEndpointDescriptor]
    private var importedCallCount = 0
    private var cleanupCallCount = 0
    private var failingAgents: Set<CodingAgentKind> = []
    private var userModifiedOnCleanup: Set<CodingAgentKind> = []
    private var importBindingsBarrier: AsyncTestBarrier?

    public init(
        installedAgents: [CodingAgentKind: String] = [
            .pi: "/usr/local/bin/pi", .opencode: "/usr/local/bin/opencode",
            .codex: "/usr/local/bin/codex", .claudeCode: "/usr/local/bin/claude"
        ],
        initialBindings: [CodingAgentKind: CodingAgentEndpointDescriptor] = [:]
    ) {
        self.installedAgents = installedAgents
        self.bindings = initialBindings
    }

    public func recordedImportCallCount() -> Int { importedCallCount }
    public func recordedCleanupCallCount() -> Int { cleanupCallCount }
    public func activeBindingSnapshot() -> [CodingAgentKind: CodingAgentEndpointDescriptor] { bindings }
    public func setFailingAgents(_ set: Set<CodingAgentKind>) { failingAgents = set }
    public func setUserModifiedOnCleanup(_ set: Set<CodingAgentKind>) { userModifiedOnCleanup = set }
    public func setImportBindingsBarrier(_ barrier: AsyncTestBarrier?) { importBindingsBarrier = barrier }

    public func detectInstalledAgents() async -> [CodingAgentKind: String] { installedAgents }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        var result: [CodingAgentKind: CodingAgentBindingState] = [:]
        for agent in CodingAgentKind.allCases {
            let execPath = installedAgents[agent]
            if let bound = bindings[agent] {
                let matches = (activeEndpointID != nil && bound.endpointID == activeEndpointID)
                result[agent] = CodingAgentBindingState(
                    agent: agent, isInstalled: execPath != nil, executablePath: execPath,
                    phase: matches ? .imported : .staleNeedsCleanup,
                    activeEndpointID: bound.endpointID, modelAlias: bound.modelAlias
                )
            } else {
                result[agent] = CodingAgentBindingState(
                    agent: agent, isInstalled: execPath != nil, executablePath: execPath,
                    phase: execPath != nil ? .readyToImport : .notInstalled
                )
            }
        }
        return result
    }

    public func importBindings(agents: Set<CodingAgentKind>, descriptor: CodingAgentEndpointDescriptor) async -> [CodingAgentKind: CodingAgentBindingState] {
        if let barrier = importBindingsBarrier {
            await barrier.arriveAndWait()
        }
        importedCallCount += 1
        var overrides: [CodingAgentKind: CodingAgentBindingPhase] = [:]
        for agent in CodingAgentKind.allCases where agents.contains(agent) {
            if failingAgents.contains(agent) { overrides[agent] = .failed } else { bindings[agent] = descriptor }
        }
        var statuses = await currentStatuses(activeEndpointID: descriptor.endpointID)
        for (agent, phase) in overrides {
            statuses[agent] = CodingAgentBindingState(
                agent: agent, isInstalled: installedAgents[agent] != nil, executablePath: installedAgents[agent],
                phase: phase, activeEndpointID: bindings[agent]?.endpointID,
                modelAlias: bindings[agent]?.modelAlias, detailMessage: "preview_failed"
            )
        }
        return statuses
    }

    public func binding(for agent: CodingAgentKind) -> CodingAgentEndpointDescriptor? { bindings[agent] }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        cleanupCallCount += 1
        var modified: Set<CodingAgentKind> = []
        for agent in (agents ?? Set(bindings.keys)) {
            if bindings.removeValue(forKey: agent) != nil, userModifiedOnCleanup.contains(agent) { modified.insert(agent) }
        }
        var statuses = await currentStatuses(activeEndpointID: nil)
        for agent in modified {
            statuses[agent] = CodingAgentBindingState(
                agent: agent, isInstalled: installedAgents[agent] != nil, executablePath: installedAgents[agent],
                phase: .modifiedByUser, detailMessage: "user_modified"
            )
        }
        return statuses
    }
}
