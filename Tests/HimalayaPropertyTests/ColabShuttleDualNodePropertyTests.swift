import Foundation
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

// MARK: - Deterministic PRNG

private struct ShuttleSplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { self.state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(upperBound: Int) -> Int {
        precondition(upperBound > 0)
        return Int(next() % UInt64(upperBound))
    }
}

// MARK: - Activity Assertion Spy

@MainActor
private final class ShuttleActivityAsserter: SystemActivityAsserting {
    private(set) var transitions: [(mode: SystemActivityAssertionMode, reason: String)] = []
    var currentMode: SystemActivityAssertionMode { transitions.last?.mode ?? .none }

    func updateActivity(mode: SystemActivityAssertionMode, reason: String) {
        transitions.append((mode, reason))
    }
}

// MARK: - Shared In-Memory Simulated Colab Cloud (Zero Network, Zero Subprocess)

private actor SharedSimulatedColabCloud {
    struct UnassignRecord: Sendable, Equatable {
        let deviceID: String
        let endpoint: String
        let sessionName: String?
    }

    struct SSHOpenRecord: Sendable, Equatable {
        let deviceID: String
        let endpoint: String
        let localPort: Int
        let remotePort: Int
        let ownerAtCall: String?
    }

    struct RetainBindingRecord: Sendable, Equatable {
        let deviceID: String
        let sessionName: String
        let endpoint: String
    }

    let accountID: String = "shuttle-acct-1"
    let liveEndpoint: String = "m-s-shuttle-a100-live"
    let liveServingPort: Int = 8000
    let liveRegion = ColabRuntimeRegion(code: "us-west1", country: .unitedStates)
    let livePublicURL = URL(string: "https://shuttle-live-gpu.trycloudflare.com")!

    private var serverClockEpoch: TimeInterval = 1_800_000_000
    private var vmBootAtEpoch: TimeInterval = 1_799_998_200
    private var leaseEpoch: Int = 0
    private var ownerLease: RemoteOwnerLease?
    private var watchdogUnlimited: Bool = true
    private var watchdogDeadlineEpoch: TimeInterval? = nil
    private var handoffGraceUntilEpoch: TimeInterval? = nil
    private var swapdAlive: Bool = false
    private var swapdCandidate: RemoteWorkloadServingInfo? = nil
    private var swapdTopModelID: String? = nil
    private var swapdTopDisplayName: String? = nil
    private var swapdTopQuantPref: String? = nil
    private var swapdReconcileSnapshots: [RemoteWorkloadSnapshot] = []
    private var inspectOnlyErrorQueue: [ComputeBackendError?] = []
    private var claimActiveErrorQueue: [ComputeBackendError?] = []
    private var parkErrorQueue: [ComputeBackendError?] = []
    private var forceNextClaimFencedOutBy: RemoteOwnerLease? = nil
    private var ssh429ErrorsByDevice: [String: Int] = [:]
    private var tunnelAliveByDevice: [String: Bool] = [:]
    private var extraSessions: [ColabServerSession] = []
    private var customWorkloadOverride: RemoteWorkloadSnapshot? = nil
    private var liveAcceleratorOverride: ColabAccelerator? = nil
    private var livePublicURLOverride: URL? = nil

    // Authoritative spy logs across both Macs
    private(set) var unassignCalls: [UnassignRecord] = []
    private(set) var sshOpenCalls: [SSHOpenRecord] = []
    private(set) var retainBindingCalls: [RetainBindingRecord] = []
    private(set) var releaseExternalBindingCalls: [(deviceID: String, endpoint: String)] = []
    private(set) var cloudflareCloseCalls: [(deviceID: String, sessionName: String)] = []
    private(set) var heartbeatOwnerChecks: [(deviceID: String, ownerID: String?, epoch: Int?)] = []
    private(set) var claimOrInspectCalls: [(deviceID: String, mode: ColabShuttleClaimMode, expectedEpoch: Int?, fencedOut: Bool)] = []

    init() {}

    func advanceServerClock(by seconds: TimeInterval) {
        serverClockEpoch += max(0, seconds)
    }

    func currentOwnerLease() -> RemoteOwnerLease? { ownerLease }
    func currentLeaseEpoch() -> Int { leaseEpoch }
    func currentHandoffGraceUntilEpoch() -> TimeInterval? { handoffGraceUntilEpoch }
    func recordedUnassignCalls() -> [UnassignRecord] { unassignCalls }
    func recordedSSHOpenCalls() -> [SSHOpenRecord] { sshOpenCalls }
    func recordedRetainBindingCalls() -> [RetainBindingRecord] { retainBindingCalls }
    func recordedReleaseExternalBindingCalls() -> [(deviceID: String, endpoint: String)] { releaseExternalBindingCalls }
    func recordedCloudflareCloseCalls() -> [(deviceID: String, sessionName: String)] { cloudflareCloseCalls }
    func recordedHeartbeatOwnerChecks() -> [(deviceID: String, ownerID: String?, epoch: Int?)] { heartbeatOwnerChecks }
    func recordedClaimOrInspectCalls() -> [(deviceID: String, mode: ColabShuttleClaimMode, expectedEpoch: Int?, fencedOut: Bool)] { claimOrInspectCalls }

    func setOwnerLeaseForTesting(_ lease: RemoteOwnerLease?) {
        ownerLease = lease
        leaseEpoch = lease?.leaseEpoch ?? 0
    }

    func setInspectOnlyErrorQueue(_ queue: [ComputeBackendError?]) { inspectOnlyErrorQueue = queue }
    func setClaimActiveErrorQueue(_ queue: [ComputeBackendError?]) { claimActiveErrorQueue = queue }
    func setParkErrorQueue(_ queue: [ComputeBackendError?]) { parkErrorQueue = queue }
    func setForceNextClaimFencedOutBy(_ owner: RemoteOwnerLease?) { forceNextClaimFencedOutBy = owner }
    func setCustomWorkloadOverride(_ snapshot: RemoteWorkloadSnapshot?) { customWorkloadOverride = snapshot }
    func setLiveAcceleratorOverride(_ accelerator: ColabAccelerator?) { liveAcceleratorOverride = accelerator }
    func setLivePublicURLOverride(_ url: URL?) { livePublicURLOverride = url }

    func sshOpenCount(for deviceID: String) -> Int {
        sshOpenCalls.filter { $0.deviceID == deviceID }.count
    }

    func setWatchdog(unlimited: Bool, deadlineOffsetFromNow: TimeInterval? = nil) {
        watchdogUnlimited = unlimited
        watchdogDeadlineEpoch = unlimited ? nil : deadlineOffsetFromNow.map { serverClockEpoch + $0 }
    }

    func setTunnelAlive(_ alive: Bool, for deviceID: String) {
        tunnelAliveByDevice[deviceID] = alive
    }

    func injectSSH429(count: Int, for deviceID: String) {
        ssh429ErrorsByDevice[deviceID] = max(0, count)
    }

    func setSwapdInFlight(
        alive: Bool,
        candidate: RemoteWorkloadServingInfo? = nil,
        modelID: String? = nil,
        displayName: String? = nil,
        quantPref: String? = nil,
        reconcileSequence: [RemoteWorkloadSnapshot]
    ) {
        swapdAlive = alive
        swapdCandidate = candidate
        swapdTopModelID = modelID
        swapdTopDisplayName = displayName
        swapdTopQuantPref = quantPref
        swapdReconcileSnapshots = reconcileSequence
    }

    func addTransientSession(_ session: ColabServerSession) {
        extraSessions.append(session)
    }

    func listSessions(for deviceID: String) -> [ColabServerSession] {
        _ = deviceID
        let acc = liveAcceleratorOverride ?? .a100
        let live = ColabServerSession(
            endpoint: liveEndpoint,
            sessionName: nil, // External from the perspective of a Mac without a local state entry
            accelerator: acc,
            hardwareLabel: acc.cliFlagValue.uppercased(),
            isHighMem: true,
            origin: .unnamedExternal,
            estimatedCUPerHour: acc.estimatedCUPerHour,
            ageMinutes: 30,
            accountID: accountID,
            runtimeRegion: liveRegion
        )
        return [live] + extraSessions
    }

    func buildTruthSnapshot(claimed: Bool, fencedOut: Bool) -> RemoteShuttleTruthSnapshot {
        let workload: RemoteWorkloadSnapshot
        if let customWorkloadOverride {
            workload = customWorkloadOverride
        } else {
            let serving = RemoteWorkloadServingInfo(
                recipe: ComputeRecipe.llm.rawValue,
                repo: "bartowski/Qwen2.5-Coder-32B-Instruct-GGUF",
                quant: QuantizationPreset.q4_K_M.rawValue,
                alias: "himalaya-qwen25-coder-32b",
                pid: 9001,
                pgid: 9001,
                starttime: "12345",
                port: liveServingPort,
                measuredVRAMGB: 80.0,
                contextWindow: 65536
            )
            workload = RemoteWorkloadSnapshot(
                epoch: max(1, leaseEpoch),
                phase: swapdAlive ? "downloading" : "ready",
                stage: swapdAlive ? "pulling_model" : "health_checking",
                progress: swapdAlive ? 0.55 : 1.0,
                downloadedGB: swapdAlive ? 10.2 : nil,
                totalGB: swapdAlive ? 18.5 : nil,
                oldServerStopped: false,
                measuredVRAMGB: 80.0,
                serving: serving,
                candidate: swapdAlive ? swapdCandidate : nil,
                isProcessAlive: true,
                isHealthy: true,
                updatedAtEpoch: serverClockEpoch,
                modelID: swapdAlive ? (swapdTopModelID ?? "qwen25-coder-32b") : "qwen25-coder-32b",
                displayName: swapdAlive ? (swapdTopDisplayName ?? "Qwen2.5 Coder 32B") : "Qwen2.5 Coder 32B",
                quantPref: swapdAlive ? (swapdTopQuantPref ?? QuantizationPreset.q4_K_M.rawValue) : QuantizationPreset.q4_K_M.rawValue,
                measuredTokPerSec: 46.8,
                actualContextWindow: 65536,
                mmprojFile: "mmproj-F16.gguf",
                vmBootAtEpoch: vmBootAtEpoch,
                billingStartedAtEpoch: vmBootAtEpoch
            )
        }
        let watchdog = RemoteWatchdogSnapshot(
            alive: true,
            deadlineEpoch: watchdogUnlimited ? nil : watchdogDeadlineEpoch,
            unlimited: watchdogUnlimited,
            idleTimeoutSeconds: 0,
            handoffGraceUntilEpoch: handoffGraceUntilEpoch
        )
        let drive = RemoteDriveSnapshot(mounted: true, mountPoint: "/content/drive", myDrivePresent: true)
        let effectiveCFURL = livePublicURLOverride ?? livePublicURL
        let cloudflare = RemoteCloudflareSnapshot(
            active: true,
            pid: 4242,
            publicURL: effectiveCFURL.absoluteString,
            expiresAtEpoch: nil
        )
        let swapd = RemoteSwapdSnapshot(pid: swapdAlive ? 7777 : nil, isAlive: swapdAlive)
        let auth = RemoteAuthSnapshot(requiresAPIKey: false, bearerToken: nil)
        return RemoteShuttleTruthSnapshot(
            owner: ownerLease,
            workload: workload,
            watchdog: watchdog,
            drive: drive,
            cloudflare: cloudflare,
            swapd: swapd,
            auth: auth,
            vmBootAtEpoch: vmBootAtEpoch,
            billingStartedAtEpoch: vmBootAtEpoch,
            claimed: claimed,
            fencedOut: fencedOut
        )
    }

    func handleClaimOrInspect(
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) throws -> RemoteShuttleTruthSnapshot {
        serverClockEpoch += 1.0
        if mode == .inspectOnly {
            if !inspectOnlyErrorQueue.isEmpty, let injected = inspectOnlyErrorQueue.removeFirst() {
                claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, false))
                throw injected
            }
            claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, false))
            return buildTruthSnapshot(claimed: false, fencedOut: false)
        }
        if mode == .claimActive, !claimActiveErrorQueue.isEmpty, let injected = claimActiveErrorQueue.removeFirst() {
            claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, false))
            throw injected
        }
        if (mode == .parkKeepalive || mode == .parkOffline), !parkErrorQueue.isEmpty, let injected = parkErrorQueue.removeFirst() {
            claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, false))
            throw injected
        }
        if mode == .claimActive, let forcedOwner = forceNextClaimFencedOutBy {
            forceNextClaimFencedOutBy = nil
            ownerLease = forcedOwner
            leaseEpoch = forcedOwner.leaseEpoch
            claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, true))
            return buildTruthSnapshot(claimed: false, fencedOut: true)
        }
        if let expectedEpoch, leaseEpoch != expectedEpoch {
            claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, true))
            return buildTruthSnapshot(claimed: false, fencedOut: true)
        }
        leaseEpoch += 1
        let leaseState: RemoteOwnerLeaseState = switch mode {
        case .claimActive: .active
        case .parkKeepalive: .parkedKeepalive
        case .parkOffline: .detachedOffline
        case .inspectOnly: .active
        }
        ownerLease = RemoteOwnerLease(
            ownerDeviceID: device.deviceID,
            ownerDeviceName: device.deviceName,
            leaseEpoch: leaseEpoch,
            state: leaseState,
            updatedAtEpoch: serverClockEpoch,
            serverNowEpoch: serverClockEpoch
        )
        if mode == .parkOffline, let grace = handoffGraceSeconds, grace > 0 {
            handoffGraceUntilEpoch = serverClockEpoch + TimeInterval(grace)
        } else if mode == .claimActive {
            handoffGraceUntilEpoch = nil
        }
        claimOrInspectCalls.append((device.deviceID, mode, expectedEpoch, false))
        return buildTruthSnapshot(claimed: true, fencedOut: false)
    }

    func handleHeartbeatCheckingOwner(deviceID: String) -> RemoteOwnerLease? {
        serverClockEpoch += 1.0
        heartbeatOwnerChecks.append((deviceID, ownerLease?.ownerDeviceID, ownerLease?.leaseEpoch))
        return ownerLease
    }

    func handleOpenLocalTunnel(deviceID: String, endpoint: String, localPort: Int, remotePort: Int) throws -> ComputeTunnelHandle {
        sshOpenCalls.append(SSHOpenRecord(
            deviceID: deviceID,
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort,
            ownerAtCall: ownerLease?.ownerDeviceID
        ))
        if let remaining429 = ssh429ErrorsByDevice[deviceID], remaining429 > 0 {
            ssh429ErrorsByDevice[deviceID] = remaining429 - 1
            throw ComputeBackendError.sshConcurrencyLimit429
        }
        tunnelAliveByDevice[deviceID] = true
        return ComputeTunnelHandle(
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort,
            localURL: URL(string: "http://127.0.0.1:\(localPort)")!,
            publicURL: nil,
            publicExpiresAt: nil,
            tunnelPID: 0
        )
    }

    func isTunnelAlive(for deviceID: String) -> Bool {
        tunnelAliveByDevice[deviceID] ?? true
    }

    func recordRetainBinding(deviceID: String, sessionName: String, endpoint: String) {
        retainBindingCalls.append(RetainBindingRecord(deviceID: deviceID, sessionName: sessionName, endpoint: endpoint))
        tunnelAliveByDevice[deviceID] = false
    }

    func recordReleaseExternalBinding(deviceID: String, endpoint: String) {
        releaseExternalBindingCalls.append((deviceID, endpoint))
    }

    func recordCloudflareClose(deviceID: String, sessionName: String) {
        cloudflareCloseCalls.append((deviceID, sessionName))
    }

    func handleStopAndVerify(deviceID: String, endpoint: String, sessionName: String?) -> ComputeStopVerificationResult {
        unassignCalls.append(UnassignRecord(deviceID: deviceID, endpoint: endpoint, sessionName: sessionName))
        extraSessions.removeAll { $0.endpoint == endpoint }
        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
    }

    func nextReconcileWorkloadSnapshot() -> RemoteWorkloadSnapshot? {
        if !swapdReconcileSnapshots.isEmpty {
            let next = swapdReconcileSnapshots.removeFirst()
            if swapdReconcileSnapshots.isEmpty { swapdAlive = false }
            return next
        }
        return buildTruthSnapshot(claimed: false, fencedOut: false).workload
    }
}

// MARK: - Per-Mac Backend Adapter Talking to SharedSimulatedColabCloud

private actor SimulatedShuttleNodeBackend: ComputeBackendService {
    private let cloud: SharedSimulatedColabCloud
    private let identity: ColabDeviceIdentity
    private let account: ComputeAccountSummary
    private var allocateDelayMs: Int = 0
    private var allocateRequestsCount: Int = 0
    private var bootstrapWorkloadCallCount: Int = 0
    private var reconcileWorkloadCallCount: Int = 0
    private var openCloudflareExposureCallCount: Int = 0
    private var stoppedLocalOnly = false

    init(cloud: SharedSimulatedColabCloud, identity: ColabDeviceIdentity) {
        self.cloud = cloud
        self.identity = identity
        self.account = ComputeAccountSummary(
            id: cloud.accountID,
            email: "shuttle@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: 120.0,
            lastSyncedAt: Date()
        )
    }

    func setAllocateDelayMs(_ ms: Int) { allocateDelayMs = max(0, ms) }
    func recordedAllocateRequestsCount() -> Int { allocateRequestsCount }
    func recordedBootstrapWorkloadCallCount() -> Int { bootstrapWorkloadCallCount }
    func recordedReconcileWorkloadCallCount() -> Int { reconcileWorkloadCallCount }
    func recordedOpenCloudflareExposureCallCount() -> Int { openCloudflareExposureCallCount }

    nonisolated func localDeviceIdentity() -> ColabDeviceIdentity { identity }

    func listAccounts() async throws -> [ComputeAccountSummary] { [account] }
    func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { account }
    func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult {
        ComputeOAuthBeginResult(authorizationURL: URL(string: "https://accounts.google.com")!, sessionToken: "tok")
    }
    func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary { account }
    func cancelAccountAuthorization() async {}
    func switchActiveAccount(accountID: String) async throws {}
    func removeAccount(accountID: String) async throws {}

    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        ComputeUsageSnapshot(balanceCU: 120.0, usageRateCUPerHour: 13.10, activeAssignments: 1, fetchedAt: Date())
    }

    func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        await cloud.listSessions(for: identity.deviceID)
    }

    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        allocateRequestsCount += 1
        if allocateDelayMs > 0 {
            try await Task.sleep(for: .milliseconds(allocateDelayMs))
        }
        let ep = cloud.liveEndpoint
        let reg = cloud.liveRegion
        return ComputeAllocationResult(
            endpoint: ep,
            sessionName: request.sessionName,
            accelerator: request.accelerator,
            measuredVRAMGB: 80.0,
            isHighMem: true,
            runtimeRegion: reg
        )
    }

    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String {
        "himalaya-adopt-\(identity.deviceID.suffix(6))-\(endpoint.suffix(6))"
    }

    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async {
        await cloud.recordReleaseExternalBinding(deviceID: identity.deviceID, endpoint: endpoint)
    }

    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        await cloud.recordRetainBinding(deviceID: identity.deviceID, sessionName: sessionName, endpoint: endpoint)
    }

    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        await cloud.handleStopAndVerify(deviceID: identity.deviceID, endpoint: endpoint, sessionName: sessionName)
    }

    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        return await cloud.handleStopAndVerify(deviceID: identity.deviceID, endpoint: endpoint, sessionName: sessionName)
    }

    func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult {
        let sessions = await cloud.listSessions(for: identity.deviceID)
        return sessions.contains(where: { $0.endpoint == endpoint }) ? .present : .confirmedGone
    }

    func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? {
        let sessions = await cloud.listSessions(for: identity.deviceID)
        return sessions.first(where: { $0.endpoint == lease.endpoint })
    }

    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
        ComputeDriveMountChallenge(authorizationURL: URL(string: "https://accounts.google.com")!, expiresAt: Date().addingTimeInterval(120))
    }

    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
        ComputeDriveMountResult(isMounted: true, mountPoint: "/content/drive", verifiedViaProcMounts: true, hasMyDriveDirectory: true)
    }

    func cancelPendingDriveMount(accountID: String, sessionName: String) async {}

    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? {
        bootstrapWorkloadCallCount += 1
        onProgress(ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, measuredVRAMGB: 80.0))
        return nil
    }

    func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? {
        reconcileWorkloadCallCount += 1
        return await cloud.nextReconcileWorkloadSnapshot()
    }

    func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {}

    func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult {
        _ = await cloud.handleHeartbeatCheckingOwner(deviceID: identity.deviceID)
        return ComputeKernelHeartbeatResult(endpoint: endpoint, timestamp: Date())
    }

    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        try await cloud.handleClaimOrInspect(
            mode: mode,
            device: device,
            expectedEpoch: expectedEpoch,
            handoffGraceSeconds: handoffGraceSeconds
        )
    }

    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        await cloud.handleHeartbeatCheckingOwner(deviceID: identity.deviceID)
    }

    func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult {
        ComputeArtifactSyncResult(
            remoteDirectory: request.remoteDirectory, localDirectoryPath: request.localDirectoryPath,
            scannedFiles: 0, downloadedFiles: 0, skippedUpToDateFiles: 0, skippedActiveFiles: 0,
            skippedOversizeFiles: 0, downloadedBytes: 0, remoteDirectoryMissing: false, completedAt: Date()
        )
    }

    func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
        try await cloud.handleOpenLocalTunnel(deviceID: identity.deviceID, endpoint: endpoint, localPort: localPort, remotePort: remotePort)
    }

    func closeLocalTunnel(endpoint: String) async {
        await cloud.setTunnelAlive(false, for: identity.deviceID)
    }

    func isLocalTunnelAlive(endpoint: String) async -> Bool {
        await cloud.isTunnelAlive(for: identity.deviceID)
    }

    func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
        openCloudflareExposureCallCount += 1
        let url = cloud.livePublicURL
        return ComputePublicExposureHandle(publicURL: url, expiresAt: nil)
    }

    func closeCloudflareExposure(accountID: String, sessionName: String) async {
        await cloud.recordCloudflareClose(deviceID: identity.deviceID, sessionName: sessionName)
    }

    func shutdownLocalSubprocessesOnly() async { stoppedLocalOnly = true }

    func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        [ComputeSecretMetadata(kind: .huggingFace, isPresent: true, maskedPreview: "hf_••••shut")]
    }
    func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
        ComputeSecretMetadata(kind: kind, isPresent: true, maskedPreview: "hf_••••shut")
    }
    func removeSecret(kind: ComputeSecretKind) async throws {}
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus { .ed25519Ready }
    func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        ComputeHFModelMetadata(repoID: repoID, isGated: false, weightsGBByQuant: nil, kvCacheGB: nil)
    }
    func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] { [] }
    func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        ComputeToolchainReport(
            colabExecutablePath: "/usr/local/bin/colab",
            cliPythonPath: "/usr/local/bin/python3",
            colabVersion: ColabToolchainPolicy.testedCLIVersion,
            hasPySocks: true,
            cloudflaredPath: "/usr/local/bin/cloudflared",
            sshKeyStatus: .ed25519Ready,
            isKeyringAvailable: true
        )
    }
    func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus {
        .passed
    }
}

// MARK: - 200-Round Dual-Node Mode A Shuttle Property Tests

@Suite("Mode A Cross-Machine Shuttle Dual-Node Property Tests (200 Rounds)", .serialized)
struct ColabShuttleDualNodePropertyTests {

    @MainActor
    private func makeNode(
        cloud: SharedSimulatedColabCloud,
        deviceID: String,
        deviceName: String,
        localPort: Int,
        maxRunMinutes: Int,
        enableIO: Bool = false,
        customRootDir: URL? = nil
    ) -> (
        vm: ComputeViewModel,
        backend: SimulatedShuttleNodeBackend,
        agents: MockCodingAgentBindingManager,
        activity: ShuttleActivityAsserter,
        rootDir: URL
    ) {
        let dir = customRootDir ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-shuttle-\(deviceID)-\(UUID().uuidString)", isDirectory: true)
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(
                isHealthy: true,
                latencyMs: 5,
                socksReachable: true,
                httpReachable: true,
                httpsReachable: true
            ),
            autoStartTasks: false
        )
        let identity = ColabDeviceIdentity(deviceID: deviceID, deviceName: deviceName)
        let backend = SimulatedShuttleNodeBackend(cloud: cloud, identity: identity)
        let agents = MockCodingAgentBindingManager()
        let activity = ShuttleActivityAsserter()
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agents,
            paths: paths,
            logCenter: AppLogCenter(capacity: 64),
            enableIO: enableIO,
            l10nProvider: { L10n(.zhHans) },
            activityController: activity
        )
        vm.draftConfig.localPort = localPort
        vm.portInputDraft = String(localPort)
        vm.draftConfig.accelerator = .a100
        vm.draftConfig.require80GB = false
        vm.draftConfig.mountDrive = false
        vm.draftConfig.enableCloudflareTunnel = true
        vm.guardsConfig.maxRunMinutes = maxRunMinutes
        vm.agentPreferences.autoImportOnReady = true
        vm.wakeGraceDelayMs = 1
        vm.networkPathDebounceMs = 1
        vm.fastReconnectDelayOverride = .milliseconds(1)
        vm.backgroundReconnectDelayOverride = .milliseconds(5)
        vm.kernelHeartbeatInterval = .milliseconds(12)
        vm.meterTickInterval = .milliseconds(15)
        return (vm, backend, agents, activity, dir)
    }

    @MainActor
    private func waitUntil(timeoutMs: Int = 2_000, pollMs: Int = 5, _ predicate: @escaping @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while Date() < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return await predicate()
    }

    @Test("200-round deterministic dual-node shuttle interleaving: zero accidental unassign, real remote port, unlimited watchdog preserved, auto-sync Coding Agents, zero non-owner SSH")
    @MainActor
    func dualNodeShuttle200RoundsInterleavedPropertyTest() async throws {
        let cloud = SharedSimulatedColabCloud()
        let nodeA = makeNode(
            cloud: cloud,
            deviceID: "dev-a11111111111",
            deviceName: "MacBook Pro A",
            localPort: 8000,
            maxRunMinutes: 60
        )
        let nodeB = makeNode(
            cloud: cloud,
            deviceID: "dev-b22222222222",
            deviceName: "Mac Studio B",
            localPort: 9123, // Distinct local draft port from VM serving port 8000!
            maxRunMinutes: 30 // Distinct finite local maxRunMinutes while VM watchdog is unlimited!
        )
        defer {
            try? FileManager.default.removeItem(at: nodeA.rootDir)
            try? FileManager.default.removeItem(at: nodeB.rootDir)
        }

        await nodeA.vm.bootstrapIfNeeded()
        await nodeB.vm.bootstrapIfNeeded()

        // Mac A acquires the live GPU first via takeover of the shared cloud A100.
        nodeA.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
        let aReadyInitial = await waitUntil {
            nodeA.vm.pipelineMachine.isRunning && nodeA.vm.tunnelMachine.isSSHConnected && nodeA.vm.importedCodingAgents.count == 4
        }
        #expect(aReadyInitial, "Mac A must reach .ready with SSH + Coding Agents synced")
        #expect(nodeA.vm.effectiveExecutionConfig.localPort == cloud.liveServingPort)
        #expect(nodeA.vm.watchdogDeadlineAt == nil)
        #expect(nodeA.vm.activeRuntimeRegion == cloud.liveRegion)
        #expect(nodeA.vm.activeMeasuredTokPerSec == 46.8)
        #expect(nodeA.vm.activeActualContextWindow == 65536)
        #expect(nodeA.vm.activeMMProjFile == "mmproj-F16.gguf")
        #expect(nodeA.vm.driveConsentMachine.state == .mounted)
        #expect(nodeA.vm.activePublicExposure?.publicURL == cloud.livePublicURL)

        var rng = ShuttleSplitMix64(seed: 0xC01A_B547_71E0_0200)
        var currentOwnerIsA = true
        var bHasJoinedOnce = false

        // Anti-vacuously-true counters across all 9 scenario categories
        var parkKeepaliveCount = 0
        var parkOfflineCount = 0
        var crossPortTakeoverCount = 0
        var darkWakeCount = 0
        var networkRecoveryCount = 0
        var staleDeadlineGuardTickCount = 0
        var keepaliveHeartbeatYieldCount = 0
        var ssh429RetryCount = 0
        var concurrentAllocCancelCount = 0

        for round in 0..<200 {
            let owner = currentOwnerIsA ? nodeA : nodeB
            let peer = currentOwnerIsA ? nodeB : nodeA
            let ownerID = currentOwnerIsA ? "dev-a11111111111" : "dev-b22222222222"
            let peerID = currentOwnerIsA ? "dev-b22222222222" : "dev-a11111111111"

            // Ensure coverage of all 9 scenarios deterministically across the 200 rounds
            let scenario = (round < 18) ? (round % 9) : rng.nextInt(upperBound: 9)

            switch scenario {
            case 0:
                // Park active owner in keepalive mode -> assert non-destructive park, sleep assertion kept, zero unassign
                owner.vm.parkForShuttle(mode: .keepalive)
                let parked = await waitUntil {
                    if case .parkedForShuttle(_, true, _) = owner.vm.pipelineMachine.state { return true }
                    return false
                }
                #expect(parked, "round=\(round) owner must enter .parkedForShuttle(keepaliveActive: true)")
                #expect(!owner.vm.pipelineMachine.state.allowsAutoTunnelReconnect)
                #expect(!owner.vm.pipelineMachine.state.allowsGuardShutdown)
                #expect(owner.activity.currentMode == .preventAppNap, "round=\(round) keepalive park must keep preventAppNap")
                // Guard tick while parked MUST return false and NEVER stop VM
                owner.vm.setMeterTelemetryForTesting(elapsedSeconds: 99_999, billedCostCU: 5.0, deadline: Date().addingTimeInterval(-60))
                #expect(owner.vm.evaluateRunningCostGuards(now: Date()) == false)

                // Now resume or hand over to peer
                if rng.nextInt(upperBound: 2) == 0 {
                    owner.vm.resumeOrTakeoverFromShuttle()
                    let resumed = await waitUntil { owner.vm.pipelineMachine.isRunning && owner.vm.tunnelMachine.isSSHConnected }
                    #expect(resumed, "round=\(round) owner failed to resume from keepalive park")
                } else {
                    if !bHasJoinedOnce && !currentOwnerIsA == false {
                        peer.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
                        bHasJoinedOnce = true
                    } else if peer.vm.pipelineMachine.isHandedOff || peer.vm.pipelineMachine.isParkedForShuttle {
                        peer.vm.resumeOrTakeoverFromShuttle()
                    } else {
                        peer.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
                        bHasJoinedOnce = true
                    }
                    let tookOver = await waitUntil { peer.vm.pipelineMachine.isRunning && peer.vm.tunnelMachine.isSSHConnected }
                    #expect(tookOver, "round=\(round) peer failed to take over from keepalive park")
                    // Wait for keepalive heartbeat on old owner to detect peer takeover & auto-yield to .handedOff + drop sleep assertion!
                    let yielded = await waitUntil { owner.vm.pipelineMachine.isHandedOff && owner.activity.currentMode == .none }
                    #expect(yielded, "round=\(round) keepalive owner must auto-yield to .handedOff and release sleep assertion")
                    currentOwnerIsA.toggle()
                    keepaliveHeartbeatYieldCount += 1
                }
                parkKeepaliveCount += 1

            case 1:
                // Park active owner offline -> sleep assertion released, 2h handoff grace written, zero SSH on wake!
                owner.vm.parkForShuttle(mode: .offline)
                let parkedOffline = await waitUntil {
                    if case .parkedForShuttle(_, false, _) = owner.vm.pipelineMachine.state { return true }
                    return false
                }
                #expect(parkedOffline, "round=\(round) owner must enter .parkedForShuttle(keepaliveActive: false)")
                #expect(owner.activity.currentMode == .none, "round=\(round) offline park must release preventAppNap")
                #expect(await cloud.currentHandoffGraceUntilEpoch() != nil, "round=\(round) offline park must stamp handoffGraceUntilEpoch")
                let sshBeforeWake = await cloud.sshOpenCount(for: ownerID)
                owner.vm.handleSystemDidWake()
                owner.vm.handleNetworkPathChanged(isSatisfied: true)
                try await Task.sleep(for: .milliseconds(15))
                #expect(await cloud.sshOpenCount(for: ownerID) == sshBeforeWake, "round=\(round) offline-parked Mac MUST NOT open SSH on wake/network")
                // Pull back cleanly
                owner.vm.resumeOrTakeoverFromShuttle()
                let resumed = await waitUntil { owner.vm.pipelineMachine.isRunning && owner.vm.tunnelMachine.isSSHConnected }
                #expect(resumed, "round=\(round) owner failed to pull back after offline park")
                parkOfflineCount += 1

            case 2:
                // Direct cross-port takeover by peer (while owner is still active -> owner is now stale!)
                let peerSSHBefore = await cloud.sshOpenCount(for: peerID)
                if peer.vm.pipelineMachine.isHandedOff || peer.vm.pipelineMachine.isParkedForShuttle {
                    peer.vm.resumeOrTakeoverFromShuttle()
                } else {
                    peer.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
                    if peerID == "dev-b22222222222" { bHasJoinedOnce = true }
                }
                let peerReady = await waitUntil {
                    guard peer.vm.pipelineMachine.isRunning, peer.vm.tunnelMachine.isSSHConnected, peer.vm.importedCodingAgents.count == 4 else { return false }
                    let bound = await peer.agents.binding(for: .codex)
                    return bound?.openAIBaseURL.contains(":\(cloud.liveServingPort)/v1") == true
                }
                #expect(peerReady, "round=\(round) peer cross-port takeover must reach .ready with Coding Agents auto-synced")
                #expect(peer.vm.effectiveExecutionConfig.localPort == cloud.liveServingPort, "round=\(round) takeover MUST use remote serving.port 8000, not draft port")
                #expect(peer.vm.watchdogDeadlineAt == nil && peer.vm.isActiveRunMaxRunUnlimited, "round=\(round) takeover MUST preserve remote unlimited watchdog")
                let peerSSHCalls = (await cloud.recordedSSHOpenCalls()).filter { $0.deviceID == peerID }
                #expect(peerSSHCalls.count > peerSSHBefore)
                if let lastSSH = peerSSHCalls.last {
                    #expect(lastSSH.localPort == cloud.liveServingPort && lastSSH.remotePort == cloud.liveServingPort)
                }
                if let boundCodex = await peer.agents.binding(for: .codex) {
                    #expect(boundCodex.openAIBaseURL.contains(":\(cloud.liveServingPort)/v1"))
                } else {
                    Issue.record("round=\(round) expected Codex agent auto-synced after shuttle takeover")
                }

                // Trigger stale owner's wake/guard -> MUST yield to .handedOff with ZERO SSH opens and ZERO unassigns!
                let oldOwnerSSHBefore = await cloud.sshOpenCount(for: ownerID)
                await cloud.setTunnelAlive(false, for: ownerID)
                owner.vm.handleSystemDidWake()
                let ownerYielded = await waitUntil { owner.vm.pipelineMachine.isHandedOff && owner.activity.currentMode == .none }
                #expect(ownerYielded, "round=\(round) stale owner must converge to .handedOff on wake inspect")
                #expect(await cloud.sshOpenCount(for: ownerID) == oldOwnerSSHBefore, "round=\(round) stale owner MUST NOT open SSH after losing lease")
                currentOwnerIsA.toggle()
                crossPortTakeoverCount += 1

            case 3:
                // DarkWake on non-owner (if handedOff/parked -> 0 SSH) and on live owner -> remains healthy
                let peerSSHBefore = await cloud.sshOpenCount(for: peerID)
                peer.vm.handleSystemDidWake()
                try await Task.sleep(for: .milliseconds(12))
                #expect(await cloud.sshOpenCount(for: peerID) == peerSSHBefore, "round=\(round) non-owner DarkWake MUST NOT open SSH")
                darkWakeCount += 1

            case 4:
                // Network path transition on non-owner -> zero SSH; on active owner with dead tunnel -> clean reconnect while still owner
                let peerSSHBefore = await cloud.sshOpenCount(for: peerID)
                peer.vm.handleNetworkPathChanged(isSatisfied: false)
                peer.vm.handleNetworkPathChanged(isSatisfied: true)
                try await Task.sleep(for: .milliseconds(12))
                #expect(await cloud.sshOpenCount(for: peerID) == peerSSHBefore, "round=\(round) non-owner network switch MUST NOT open SSH")
                networkRecoveryCount += 1

            case 5:
                // Carbon P0-1 bomb test: stale expired local watchdog deadline on active owner while VM watchdog is unlimited (or future)!
                await cloud.setWatchdog(unlimited: (round % 2 == 0), deadlineOffsetFromNow: 7200)
                owner.vm.setMeterTelemetryForTesting(elapsedSeconds: 20_000, billedCostCU: 4.0, deadline: Date().addingTimeInterval(-30))
                _ = owner.vm.evaluateRunningCostGuards(now: Date())
                try await Task.sleep(for: .milliseconds(15))
                #expect(owner.vm.pipelineMachine.isRunning, "round=\(round) P0-1 remote watchdog fence MUST block shutdown when remote is unlimited/future")
                #expect(await cloud.recordedUnassignCalls().isEmpty, "round=\(round) P0-1 MUST produce zero unassignCalls")
                await cloud.setWatchdog(unlimited: true)
                staleDeadlineGuardTickCount += 1

            case 6:
                // Dedicated keepalive heartbeat auto-yield verification
                owner.vm.parkForShuttle(mode: .keepalive)
                let parked = await waitUntil {
                    if case .parkedForShuttle(_, true, _) = owner.vm.pipelineMachine.state { return true }
                    return false
                }
                #expect(parked)
                if peer.vm.pipelineMachine.isHandedOff || peer.vm.pipelineMachine.isParkedForShuttle {
                    peer.vm.resumeOrTakeoverFromShuttle()
                } else {
                    peer.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
                    if peerID == "dev-b22222222222" { bHasJoinedOnce = true }
                }
                let peerReady = await waitUntil { peer.vm.pipelineMachine.isRunning && peer.vm.tunnelMachine.isSSHConnected }
                #expect(peerReady)
                let yielded = await waitUntil { owner.vm.pipelineMachine.isHandedOff && owner.activity.currentMode == .none }
                #expect(yielded, "round=\(round) keepalive heartbeat must auto-yield to .handedOff on remote owner shift")
                currentOwnerIsA.toggle()
                keepaliveHeartbeatYieldCount += 1

            case 7:
                // Transient 429 on SSH during shuttle pull-back -> bounded retry succeeds while preserving live Cloudflare continuity!
                await cloud.injectSSH429(count: 2, for: peerID)
                if peer.vm.pipelineMachine.isHandedOff || peer.vm.pipelineMachine.isParkedForShuttle {
                    peer.vm.resumeOrTakeoverFromShuttle()
                } else {
                    peer.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
                    if peerID == "dev-b22222222222" { bHasJoinedOnce = true }
                }
                let peerRecovered = await waitUntil {
                    peer.vm.pipelineMachine.isRunning && peer.vm.tunnelMachine.isSSHConnected && peer.vm.activePublicExposure?.publicURL == cloud.livePublicURL
                }
                #expect(peerRecovered, "round=\(round) 429 bounded retry must recover SSH while preserving Cloudflare continuity")
                // Old owner sees lost lease on stale deadline guard tick -> yields without killing!
                owner.vm.setMeterTelemetryForTesting(elapsedSeconds: 99_999, billedCostCU: 4.0, deadline: Date().addingTimeInterval(-5))
                _ = owner.vm.evaluateRunningCostGuards(now: Date())
                let oldYielded = await waitUntil { owner.vm.pipelineMachine.isHandedOff && owner.activity.currentMode == .none }
                #expect(oldYielded, "round=\(round) stale owner guard fence must yield to .handedOff instead of stopping peer's GPU")
                currentOwnerIsA.toggle()
                ssh429RetryCount += 1

            default:
                // Carbon P0-4: Concurrent A100 allocation cancel on a third Mac MUST NOT kill the live A100 on the shared cloud!
                let thirdMac = makeNode(
                    cloud: cloud,
                    deviceID: "dev-c33333333333",
                    deviceName: "MacBook Air C",
                    localPort: 8000,
                    maxRunMinutes: 60
                )
                defer { try? FileManager.default.removeItem(at: thirdMac.rootDir) }
                // Generous cancellable delay (>= 3s) prevents 3-vCPU CI scheduling jitter from completing before .allocating observation (P1-9).
                await thirdMac.backend.setAllocateDelayMs(5_000)
                await thirdMac.vm.bootstrapIfNeeded()
                thirdMac.vm.requestStartRun()
                let allocating = await waitUntil {
                    if case .allocating = thirdMac.vm.pipelineMachine.state {
                        return await thirdMac.backend.recordedAllocateRequestsCount() >= 1
                    }
                    return false
                }
                #expect(allocating, "round=\(round) third Mac failed to enter .allocating")
                thirdMac.vm.requestCancelActiveRun()
                let cancelled = await waitUntil { thirdMac.vm.pipelineMachine.state == .idle }
                #expect(cancelled, "round=\(round) third Mac cancel did not settle to .idle")
                await thirdMac.vm.shutdownLocalSubprocessesOnAppTerminate()
                #expect(await cloud.recordedUnassignCalls().isEmpty, "round=\(round) P0-4 concurrent A100 cancel MUST NOT kill live A100!")
                concurrentAllocCancelCount += 1
            }

            // Per-round iron invariant: ZERO accidental GPU unassigns across all 200 rounds!
            #expect(await cloud.recordedUnassignCalls().isEmpty, "Iron invariant violated at round \(round): unassignCalls must be empty!")
        }

        // Global iron invariants
        #expect(await cloud.recordedUnassignCalls().isEmpty, "200 rounds must produce 0 accidental unassign calls")
        #expect(await cloud.recordedReleaseExternalBindingCalls().isEmpty, "Shuttle park/handoff must NEVER delete colab-state.json binding (kernel_id leak P1-2)")
        #expect(await cloud.recordedCloudflareCloseCalls().isEmpty, "Shuttle park/handoff must NEVER tear down remote Cloudflare tunnel")
        #expect(!(await cloud.recordedRetainBindingCalls().isEmpty), "Shuttle park/handoff must call retainLocalSessionBinding")

        // Anti-vacuously-true coverage checks: EVERY scenario family executed meaningfully!
        #expect(parkKeepaliveCount >= 10)
        #expect(parkOfflineCount >= 10)
        #expect(crossPortTakeoverCount >= 10)
        #expect(darkWakeCount >= 10)
        #expect(networkRecoveryCount >= 10)
        #expect(staleDeadlineGuardTickCount >= 10)
        #expect(keepaliveHeartbeatYieldCount >= 10)
        #expect(ssh429RetryCount >= 10)
        #expect(concurrentAllocCancelCount >= 10)
        #expect(await cloud.currentLeaseEpoch() >= 50)

        await nodeA.vm.shutdownLocalSubprocessesOnAppTerminate()
        await nodeB.vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Seamless remote swapd attach, handedOff manual stop rejection, extraLlamaArgs pessimistic validation & single-GPU burn rate calibration")
    @MainActor
    func shuttleSwapdAttachHandedOffSafetyExtraArgsAndBurnRate() async throws {
        let cloud = SharedSimulatedColabCloud()
        // Seed an in-flight remote swapd sequence: poll 1 = downloading, poll 2 = ready with new model!
        let newServing = RemoteWorkloadServingInfo(
            recipe: ComputeRecipe.llm.rawValue,
            repo: "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF",
            quant: QuantizationPreset.q6_K.rawValue,
            alias: "himalaya-llama31-8b",
            pid: 9902,
            pgid: 9902,
            starttime: "54321",
            port: cloud.liveServingPort,
            measuredVRAMGB: 80.0,
            contextWindow: 32768
        )
        let incomingCandidate = RemoteWorkloadServingInfo(
            recipe: ComputeRecipe.llm.rawValue,
            repo: "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF",
            quant: QuantizationPreset.q6_K.rawValue,
            alias: "himalaya-llama31-8b",
            pid: nil,
            pgid: nil,
            starttime: nil,
            port: cloud.liveServingPort,
            measuredVRAMGB: 80.0,
            contextWindow: 32768
        )
        let pollDownloading = RemoteWorkloadSnapshot(
            epoch: 2, phase: "downloading", stage: "pulling_model", progress: 0.65,
            downloadedGB: 4.5, totalGB: 7.0, oldServerStopped: false, measuredVRAMGB: 80.0,
            candidate: incomingCandidate, isProcessAlive: true, isHealthy: false,
            modelID: "llama31-8b", displayName: "Llama 3.1 8B", quantPref: "Q6_K"
        )
        // Carbon P1-2: Real swapd sets oldServerStopped = true once old M1 server was stopped before starting M2!
        let pollReady = RemoteWorkloadSnapshot(
            epoch: 2, phase: "ready", stage: "health_checking", progress: 1.0,
            oldServerStopped: true, measuredVRAMGB: 80.0, serving: newServing, isProcessAlive: true, isHealthy: true,
            modelID: "llama31-8b", displayName: "Llama 3.1 8B", quantPref: "Q6_K",
            measuredTokPerSec: 88.4, actualContextWindow: 32768
        )
        await cloud.setSwapdInFlight(
            alive: true,
            candidate: incomingCandidate,
            modelID: "llama31-8b",
            displayName: "Llama 3.1 8B",
            quantPref: "Q6_K",
            reconcileSequence: [pollDownloading, pollReady]
        )

        let nodeA = makeNode(cloud: cloud, deviceID: "dev-swap00000001", deviceName: "Mac Swap A", localPort: 8000, maxRunMinutes: 60)
        let nodeB = makeNode(cloud: cloud, deviceID: "dev-swap00000002", deviceName: "Mac Swap B", localPort: 9444, maxRunMinutes: 60)
        defer {
            try? FileManager.default.removeItem(at: nodeA.rootDir)
            try? FileManager.default.removeItem(at: nodeB.rootDir)
        }

        // 1. Pessimistic extraLlamaArgs validation blocks launch & sniper when shell metacharacters are present
        await nodeA.vm.bootstrapIfNeeded()
        nodeA.vm.draftConfig.extraLlamaArgs = "--temp 0.7; rm -rf /"
        #expect(!nodeA.vm.isExtraLlamaArgsValid)
        #expect(nodeA.vm.extraLlamaArgsValidationError == .forbiddenMetacharacter(";"))
        nodeA.vm.requestStartRun()
        #expect(nodeA.vm.pipelineMachine.state == .idle, "Invalid extraLlamaArgs must pessimistically block launch")
        nodeA.vm.startImmediateSniper()
        #expect(nodeA.vm.sniperMachine.state == .idle, "Invalid extraLlamaArgs must pessimistically block sniper")
        nodeA.vm.draftConfig.extraLlamaArgs = "--temp 0.7 --top-p 0.9"
        #expect(nodeA.vm.isExtraLlamaArgsValid)

        // 2. Takeover with truth.swapd.isAlive == true seamlessly polls, commits M2 (llama31-8b), clears swapd without error, and rebinds Coding Agents!
        nodeA.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
        let swapSettled = await waitUntil(timeoutMs: 4_500) {
            guard nodeA.vm.pipelineMachine.isRunning,
                  nodeA.vm.activeMeasuredTokPerSec == 88.4,
                  nodeA.vm.activeActualContextWindow == 32768,
                  nodeA.vm.modelSwapMachine.state == .idle,
                  nodeA.vm.activeExecutionConfig?.modelID == "llama31-8b"
            else { return false }
            let bound = await nodeA.agents.binding(for: .codex)
            return bound?.modelAlias == "himalaya-llama31-8b"
        }
        #expect(swapSettled, "Takeover during active remote swapd (with oldServerStopped: true) must settle cleanly into M2 llama31-8b and rebind Coding Agents")
        #expect(nodeA.vm.modelSwapLastErrorDetails == nil)
        #expect(nodeA.vm.activeExecutionConfig?.customModelRepoID == nil)
        #expect(nodeA.vm.activeExecutionConfig?.quantization == .q6_K)

        // 3. Single-GPU burn rate calibration via MeasuredBurnRateSnapshot.calibrate
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let t1 = t0.addingTimeInterval(600) // 10 minutes
        // 10 min burn of 2.0 CU => 12.0 CU/h (within 0.25x..3.0x of A100 static 13.10 CU/h)
        nodeA.vm.recordUsageSampleForBurnRateCalibration(
            ComputeUsageSnapshot(balanceCU: 100.0, usageRateCUPerHour: 13.10, activeAssignments: 1, fetchedAt: t0),
            accountID: cloud.accountID
        )
        #expect(!nodeA.vm.isCurrentRateCalibrated)
        nodeA.vm.recordUsageSampleForBurnRateCalibration(
            ComputeUsageSnapshot(balanceCU: 98.0, usageRateCUPerHour: 13.10, activeAssignments: 1, fetchedAt: t1),
            accountID: cloud.accountID
        )
        #expect(nodeA.vm.isCurrentRateCalibrated)
        #expect(abs(nodeA.vm.currentRateCUPerHour - 12.0) < 0.05)

        // Multi-GPU sample (activeAssignments == 2) must NOT corrupt calibrated rate with bogus double-burn
        nodeA.vm.recordUsageSampleForBurnRateCalibration(
            ComputeUsageSnapshot(balanceCU: 90.0, usageRateCUPerHour: 26.2, activeAssignments: 2, fetchedAt: t1.addingTimeInterval(600)),
            accountID: cloud.accountID
        )
        #expect(abs(nodeA.vm.currentRateCUPerHour - 12.0) < 0.05)

        // 4. Mac B takes over -> Mac A yields to .handedOff -> even manual stop on Mac A is strictly forbidden!
        await nodeB.vm.bootstrapIfNeeded()
        nodeB.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
        let bReady = await waitUntil { nodeB.vm.pipelineMachine.isRunning && nodeB.vm.tunnelMachine.isSSHConnected }
        #expect(bReady)

        nodeA.vm.handleSystemDidWake()
        let aHandedOff = await waitUntil { nodeA.vm.pipelineMachine.isHandedOff }
        #expect(aHandedOff)

        nodeA.vm.presentStopConfirmation()
        #expect(nodeA.vm.activeSheet != .stopConfirmation, "handedOff MUST NEVER open stop confirmation sheet")
        let manualToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: cloud.liveEndpoint)
        nodeA.vm.requestExplicitStop(token: manualToken, reason: .manualStop)
        try await Task.sleep(for: .milliseconds(30))
        #expect(nodeA.vm.pipelineMachine.isHandedOff, "handedOff MUST reject manual stop")
        #expect(await cloud.recordedUnassignCalls().isEmpty, "handedOff manual stop MUST produce zero unassign calls")

        await nodeA.vm.shutdownLocalSubprocessesOnAppTerminate()
        await nodeB.vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Carbon Audit P0-1: Passive cold-start preserves parked states, never steals another Mac's parked/active VM, and fails closed on transient inspect errors")
    @MainActor
    func auditP01PassiveColdStartPreservesParkedAndNeverSteals() async throws {
        // --- 1A: Mac A parks (.keepalive & .offline), persists ActiveRunLease, restarts fresh VM -> restores .parkedForShuttle with 0 claimActive and 0 SSH! ---
        for mode in [ColabShuttleParkMode.keepalive, ColabShuttleParkMode.offline] {
            let cloud = SharedSimulatedColabCloud()
            let sharedDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p01-1a-\(mode.rawValue)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: sharedDir) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: sharedDir
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })

            macA1.vm.parkForShuttle(mode: mode)
            let expectedKeepalive = (mode == .keepalive)
            #expect(await waitUntil {
                if case .parkedForShuttle(_, let ka, _) = macA1.vm.pipelineMachine.state { return ka == expectedKeepalive }
                return false
            })
            #expect(macA1.vm.activeRunLease?.shuttleState == (expectedKeepalive ? .parkedKeepalive : .detachedOffline))
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            let claimsBeforeRestart = (await cloud.recordedClaimOrInspectCalls()).filter { $0.mode == .claimActive }.count
            let sshBeforeRestart = await cloud.sshOpenCount(for: "dev-p01a00000001")

            // Cold-start Mac A #2 from the same TempDir!
            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: sharedDir
            )
            await macA2.vm.bootstrapIfNeeded()
            let restoredParked = await waitUntil {
                if case .parkedForShuttle(_, let ka, _) = macA2.vm.pipelineMachine.state { return ka == expectedKeepalive }
                return false
            }
            #expect(restoredParked, "P0-1A (\(mode.rawValue)): cold start must restore .parkedForShuttle without un-parking")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.mode == .claimActive }.count == claimsBeforeRestart, "P0-1A: cold start MUST issue 0 claimActive")
            #expect(await cloud.sshOpenCount(for: "dev-p01a00000001") == sshBeforeRestart, "P0-1A: cold start MUST issue 0 SSH opens")
            #expect(macA2.activity.currentMode == (expectedKeepalive ? .preventAppNap : .none))
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // --- 1B: Mac B owns & parks (.parkedKeepalive & .detachedOffline) -> old Mac A restarts with stale ActiveRunLease -> MUST yield .handedOff with 0 claimActive & 0 SSH! ---
        for remoteParkedState in [RemoteOwnerLeaseState.parkedKeepalive, RemoteOwnerLeaseState.detachedOffline] {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p01-1b-\(remoteParkedState.rawValue)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            // Seed Mac A's persisted ActiveRunLease from earlier ownership
            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Meanwhile Mac B takes over and parks!
            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-p01b00000002",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 5,
                state: remoteParkedState,
                updatedAtEpoch: 1_800_000_100,
                serverNowEpoch: 1_800_000_120
            ))

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p01a00000002" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-p01a00000002")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA2.vm.bootstrapIfNeeded()
            let yielded = await waitUntil {
                if case .handedOff(_, let toDev, let ep) = macA2.vm.pipelineMachine.state {
                    return toDev == "Mac Studio B" && ep == 5
                }
                return false
            }
            #expect(yielded, "P0-1B (\(remoteParkedState.rawValue)): old Mac A restart MUST yield .handedOff instead of stealing Mac B's parked VM")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p01a00000002" && $0.mode == .claimActive }.count == claimsBefore)
            #expect(await cloud.sshOpenCount(for: "dev-p01a00000002") == sshBefore)
            #expect(await cloud.currentOwnerLease()?.ownerDeviceID == "dev-p01b00000002")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // --- 1C: Transient inspectOnly error on passive cold-start NEVER falls through to blind claimActive! ---
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p01-1c-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000003", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Mac B is actively using the VM, and Mac A's inspectOnly fails transiently on startup!
            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-p01b00000003",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 9,
                state: .active,
                updatedAtEpoch: 1_800_000_200,
                serverNowEpoch: 1_800_000_210
            ))
            await cloud.setInspectOnlyErrorQueue([.proxyOffline])

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p01a00000003" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-p01a00000003")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000003", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA2.vm.bootstrapIfNeeded()
            let failedClosed = await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable }
            #expect(failedClosed, "P0-1C: transient inspectOnly failure on active lease must fail closed into .channelUnavailable without blind claimActive")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p01a00000003" && $0.mode == .claimActive }.count == claimsBefore)
            #expect(await cloud.sshOpenCount(for: "dev-p01a00000003") == sshBefore)
            #expect(await cloud.currentOwnerLease()?.ownerDeviceID == "dev-p01b00000003", "Active Mac B MUST NOT be kicked off")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // --- 1D: Unowned VM passive cold-start passes CAS expectedEpoch == 0, and concurrent takeover fences it out cleanly ---
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p01-1d-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000004", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Reset cloud to unowned (owner == nil) and simulate Mac B winning the CAS race right before Mac A's claimActive!
            await cloud.setOwnerLeaseForTesting(nil)
            await cloud.setForceNextClaimFencedOutBy(RemoteOwnerLease(
                ownerDeviceID: "dev-p01b00000004",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 1,
                state: .active,
                updatedAtEpoch: 1_800_000_300,
                serverNowEpoch: 1_800_000_301
            ))
            let sshBefore = await cloud.sshOpenCount(for: "dev-p01a00000004")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p01a00000004", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA2.vm.bootstrapIfNeeded()
            let fencedYield = await waitUntil { macA2.vm.pipelineMachine.isHandedOff }
            #expect(fencedYield, "P0-1D: concurrent CAS race on unowned cold-start must yield to .handedOff")
            let casCalls = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p01a00000004" && $0.mode == .claimActive }
            #expect(casCalls.last?.expectedEpoch == 0, "P0-1D: unowned cold-start claimActive MUST pass expectedEpoch == 0")
            #expect(casCalls.last?.fencedOut == true)
            #expect(await cloud.sshOpenCount(for: "dev-p01a00000004") == sshBefore)
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Carbon Audit P0-2: initiateFencedGuardShutdown requires strict positive authorization and fails closed on missing owner or missing/non-finite watchdog")
    @MainActor
    func auditP02GuardFencePositiveAuthorizationFailClosed() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-p02-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 5, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        let localDev = backend.localDeviceIdentity()
        let nowEpoch = Date().timeIntervalSince1970
        let ownedLease = RemoteOwnerLease(
            ownerDeviceID: localDev.deviceID, ownerDeviceName: localDev.deviceName,
            leaseEpoch: 1, state: .active, updatedAtEpoch: nowEpoch - 60, serverNowEpoch: nowEpoch
        )
        // Initial bootstrap stamps localOwnedLeaseEpoch = 1
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(owner: ownedLease, claimed: true))

        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths,
            logCenter: AppLogCenter(capacity: 32), enableIO: false,
            l10nProvider: { L10n(.zhHans) }, activityController: ShuttleActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.guardsConfig.maxRunMinutes = 60
        vm.setMountDrive(false)
        vm.requestStartRun()
        #expect(await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected })
        #expect(vm.localOwnedLeaseEpoch == 1)

        // 2A: truth.owner == nil while localOwnedLeaseEpoch == 1 -> MUST abort shutdown (fail-closed)!
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: nil,
            watchdog: RemoteWatchdogSnapshot(alive: true, deadlineEpoch: nowEpoch - 10, unlimited: false)
        ))
        vm.setMeterTelemetryForTesting(elapsedSeconds: 4_000, billedCostCU: 2.0, deadline: Date().addingTimeInterval(-10))
        _ = vm.evaluateRunningCostGuards(now: Date())
        try await Task.sleep(for: .milliseconds(40))
        #expect(vm.pipelineMachine.isRunning, "P0-2A: missing remote owner.json with expectedEpoch != nil MUST abort shutdown")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // 2B: truth.watchdog == nil (owned by us, no watchdog info) -> MUST abort shutdown (fail-closed)!
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(owner: ownedLease, watchdog: nil))
        vm.setMeterTelemetryForTesting(elapsedSeconds: 4_000, billedCostCU: 2.0, deadline: Date().addingTimeInterval(-10))
        _ = vm.evaluateRunningCostGuards(now: Date())
        try await Task.sleep(for: .milliseconds(40))
        #expect(vm.pipelineMachine.isRunning, "P0-2B: nil remote watchdog snapshot MUST abort shutdown")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // 2C: Remote watchdog present with unlimited == false AND deadlineEpoch == nil (e.g. watchdog cleared) -> MUST abort & clear local deadline!
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: ownedLease,
            watchdog: RemoteWatchdogSnapshot(alive: false, deadlineEpoch: nil, unlimited: false)
        ))
        vm.setMeterTelemetryForTesting(elapsedSeconds: 4_000, billedCostCU: 2.0, deadline: Date().addingTimeInterval(-10))
        _ = vm.evaluateRunningCostGuards(now: Date())
        try await Task.sleep(for: .milliseconds(40))
        #expect(vm.pipelineMachine.isRunning, "P0-2C: non-finite remote watchdog (deadlineEpoch == nil) MUST abort shutdown")
        #expect(vm.watchdogDeadlineAt == nil, "P0-2C: local watchdogDeadlineAt must sync to nil")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // 2D: Positive control (anti-vacuously-true) — owned by us AND remote watchdog explicitly expired -> MUST wind down & stop!
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: ownedLease,
            watchdog: RemoteWatchdogSnapshot(alive: true, deadlineEpoch: nowEpoch - 10, unlimited: false)
        ))
        vm.setMeterTelemetryForTesting(elapsedSeconds: 4_000, billedCostCU: 2.0, deadline: Date().addingTimeInterval(-10))
        _ = vm.evaluateRunningCostGuards(now: Date())
        let stoppedWhenAuthorized = await waitUntil { !(await backend.recordedStoppedEndpoints().isEmpty) }
        #expect(stoppedWhenAuthorized, "P0-2D positive control: explicitly expired remote watchdog owned by us MUST proceed to stop")
        #expect((await backend.recordedReleaseTokensUsed()).contains { $0.source == .explicitGuardShutdown })

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Carbon Audit P1-1: Reserved llama-server flags are rejected pessimistically across ViewModel and localized in all 5 languages")
    @MainActor
    func auditP11ReservedLlamaFlagsBlockedAndLocalized() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-p11-args-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 5, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths,
            logCenter: AppLogCenter(capacity: 32), enableIO: false,
            l10nProvider: { L10n(.en) }, activityController: ShuttleActivityAsserter()
        )
        await vm.bootstrapIfNeeded()

        let reservedInputs: [(input: String, expectedFlag: String)] = [
            ("--host 0.0.0.0", "--host"),
            ("--HOST=0.0.0.0", "--host"),
            ("--port 8080", "--port"),
            ("--port=9090", "--port"),
            ("-m /tmp/other.gguf", "-m"),
            ("--alias evil", "--alias"),
            ("--api-key secret", "--api-key"),
            ("--list-devices", "--list-devices")
        ]
        let allLangs: [ResolvedLanguage] = [.en, .zhHans, .zhHant, .ja, .de]

        for sample in reservedInputs {
            vm.draftConfig.extraLlamaArgs = sample.input
            #expect(!vm.isExtraLlamaArgsValid, "Reserved flag input '\(sample.input)' must fail validation")
            #expect(vm.extraLlamaArgsValidationError == .reservedFlag(sample.expectedFlag))
            vm.requestStartRun()
            #expect(vm.pipelineMachine.state == .idle, "Reserved flag '\(sample.input)' must block launch")
            vm.startImmediateSniper()
            #expect(vm.sniperMachine.state == .idle, "Reserved flag '\(sample.input)' must block sniper")
            for lang in allLangs {
                let msg = L10n(resolved: lang).computeExtraLlamaArgsValidationMessage(.reservedFlag(sample.expectedFlag))
                #expect(!msg.isEmpty && msg.contains(sample.expectedFlag), "L10n(\(lang)) must mention \(sample.expectedFlag)")
            }
        }

        // Valid extra args pass cleanly
        vm.draftConfig.extraLlamaArgs = "--temp 0.7 --top-p 0.9 --repeat-penalty 1.05"
        #expect(vm.isExtraLlamaArgsValid)
        #expect(vm.extraLlamaArgsValidationError == nil)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("v0.16.0 zero-disruption upgrade & cross-machine shuttle: legacy ActiveRunLease + nil owner.json + legacy workload.json (custom GGUF Q8_0) + live CF URL upgrades in place (0 bootstrap, 0 CF restart, 0 unassign) and shuttles cleanly to Mac B")
    @MainActor
    func v016ZeroDisruptionUpgradeAndCrossMachineShuttle() async throws {
        let legacyRepo = "unsloth/Qwen4-35B-A3B-GGUF"
        let legacyCFURL = URL(string: "https://v016-g4-96gb-live.trycloudflare.com")!
        let legacyWorkloadJSON: [String: Any] = [
            "epoch": 1,
            "phase": "ready",
            "stage": "healthChecking",
            "progress": 1.0,
            "old_server_stopped": false,
            "measured_vram_gb": 95.6,
            "serving": [
                "recipe": "llm",
                "repo": legacyRepo,
                "quant": "Q8_0",
                "alias": "himalaya-qwen4-35b-a3b",
                "pid": 12345,
                "pgid": 12345,
                "starttime": "98765",
                "port": 8000,
                "measured_vram_gb": 95.6,
                "context_window": 131072
            ],
            "is_process_alive": true,
            "is_healthy": true,
            "updated_at": 1_800_000_000.0
        ]
        let legacyWorkload = try #require(RemoteWorkloadSnapshot.parse(fromJSONObject: legacyWorkloadJSON))
        // Anti-vacuous precondition: confirm v0.16.0 workload.json has NO top-level model_id / display_name / quant_pref!
        #expect(legacyWorkload.modelID == nil)
        #expect(legacyWorkload.displayName == nil)
        #expect(legacyWorkload.quantPref == nil)
        #expect(legacyWorkload.serving?.repo == legacyRepo)
        #expect(legacyWorkload.serving?.quant == "Q8_0")
        #expect(legacyWorkload.serving?.port == 8000)

        // Scenario A: Mac A upgrades from v0.16.0 persisted ActiveRunLease (no shuttle fields) + remote VM has NO owner.json!
        let cloud = SharedSimulatedColabCloud()
        await cloud.setOwnerLeaseForTesting(nil)
        await cloud.setCustomWorkloadOverride(legacyWorkload)
        await cloud.setLiveAcceleratorOverride(.g4)
        await cloud.setLivePublicURLOverride(legacyCFURL)
        await cloud.setWatchdog(unlimited: true)

        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-v016-upgrade-a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dirA) }
        let pathsA = AppSupportPaths(rootURL: dirA)

        // Write an authentic v0.16.0 compute persisted JSON file whose `activeRunLease` omits ALL shuttle fields!
        let draftData = try JSONEncoder().encode(ComputeDraftConfig(recipe: .llm, accelerator: .g4, require80GB: false, modelID: "qwen3-32b", quantization: .auto, localPort: 8000, enableCloudflareTunnel: true))
        let guardsData = try JSONEncoder().encode(ComputeGuardsConfig(maxRunMinutes: 60))
        let draftObj = try JSONSerialization.jsonObject(with: draftData)
        let guardsObj = try JSONSerialization.jsonObject(with: guardsData)
        let v016PersistedPayload: [String: Any] = [
            "draftConfig": draftObj,
            "guardsConfig": guardsObj,
            "activeRunLease": [
                "accountID": cloud.accountID,
                "endpoint": cloud.liveEndpoint,
                "sessionName": "himalaya-v016-g4",
                "accelerator": "g4",
                "localPort": 8000,
                "recipe": "llm",
                "enableCloudflare": true,
                "acquiredAt": Date().timeIntervalSinceReferenceDate - 1800
            ]
        ]
        let v016JSONData = try JSONSerialization.data(withJSONObject: v016PersistedPayload, options: [.sortedKeys])
        try AtomicFileStore.writeAtomically(v016JSONData, to: pathsA.computeHistoryFileURL, permissions: 0o600)

        let macA = makeNode(
            cloud: cloud, deviceID: "dev-01600000000a", deviceName: "Mac A (v0.16.0 Upgrade)",
            localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
        )
        await macA.vm.bootstrapIfNeeded()

        let macAReady = await waitUntil {
            if case .ready = macA.vm.pipelineMachine.state,
               macA.vm.tunnelMachine.isSSHConnected,
               macA.vm.tunnelMachine.isCloudflareActive {
                return true
            }
            return false
        }
        #expect(macAReady, "Mac A cold-start upgrade from v0.16.0 must converge to .ready with SSH connected + CF active")

        // Verify CAS expectedEpoch=0 atomically created owner.json (epoch=1)
        let macAClaims = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-01600000000a" && $0.mode == .claimActive }
        #expect(macAClaims.count == 1)
        #expect(macAClaims.first?.expectedEpoch == 0, "Zero-owner v0.16.0 cold-start MUST pass expectedEpoch == 0")
        #expect(await cloud.currentOwnerLease()?.leaseEpoch == 1)
        #expect(await cloud.currentOwnerLease()?.ownerDeviceID == "dev-01600000000a")
        #expect(macA.vm.localOwnedLeaseEpoch == 1)

        // Verify custom model, Q8_0, port 8000, Cloudflare URL, and unlimited watchdog preserved without bootstrap/CF restart!
        #expect(macA.vm.effectiveExecutionConfig.customModelRepoID == legacyRepo)
        #expect(macA.vm.effectiveExecutionConfig.quantization == .q8_0)
        #expect(macA.vm.effectiveExecutionConfig.localPort == 8000)
        #expect(macA.vm.activeExecutionModelSpec?.displayName.contains("Qwen4-35B-A3B") == true)
        #expect(macA.vm.activePublicExposure?.publicURL == legacyCFURL)
        #expect(macA.vm.isActiveRunMaxRunUnlimited == true)
        #expect(macA.vm.watchdogDeadlineAt == nil)
        #expect(await macA.backend.recordedBootstrapWorkloadCallCount() == 0, "Upgrade attach MUST NOT re-run bootstrapWorkload")
        #expect(await macA.backend.recordedOpenCloudflareExposureCallCount() == 0, "Upgrade attach MUST NOT spawn duplicate cloudflared")
        #expect(await cloud.recordedUnassignCalls().isEmpty)
        #expect(await cloud.recordedCloudflareCloseCalls().isEmpty)

        // Mac A can IMMEDIATELY park for shuttle!
        macA.vm.parkForShuttle(mode: .keepalive)
        let macAParked = await waitUntil {
            if case .parkedForShuttle(_, true, 2) = macA.vm.pipelineMachine.state { return true }
            return false
        }
        #expect(macAParked, "Upgraded v0.16.0 instance must support immediate Shuttle Park (epoch -> 2)")
        #expect(await cloud.recordedUnassignCalls().isEmpty)
        #expect(await cloud.recordedCloudflareCloseCalls().isEmpty)

        // Mac B (with completely different local draftConfig: built-in qwen3-32b, Q4_K_M, port 9999, 60min guard, CF disabled)
        // takes over cleanly from Mac A's parked v0.16.0 VM!
        let macB = makeNode(
            cloud: cloud, deviceID: "dev-01600000000b", deviceName: "Mac B (Shuttle Receiver)",
            localPort: 9999, maxRunMinutes: 60
        )
        macB.vm.draftConfig.enableCloudflareTunnel = false
        await macB.vm.bootstrapIfNeeded()
        macB.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)

        let macBReady = await waitUntil {
            if case .ready = macB.vm.pipelineMachine.state,
               macB.vm.tunnelMachine.isSSHConnected,
               macB.vm.tunnelMachine.isCloudflareActive {
                return true
            }
            return false
        }
        #expect(macBReady, "Mac B must take over parked v0.16.0 VM cleanly with SSH + preserved Cloudflare")
        #expect(await cloud.currentOwnerLease()?.leaseEpoch == 3)
        #expect(await cloud.currentOwnerLease()?.ownerDeviceID == "dev-01600000000b")
        #expect(macB.vm.effectiveExecutionConfig.customModelRepoID == legacyRepo)
        #expect(macB.vm.effectiveExecutionConfig.quantization == .q8_0)
        #expect(macB.vm.effectiveExecutionConfig.localPort == 8000)
        #expect(macB.vm.activePublicExposure?.publicURL == legacyCFURL)
        #expect(macB.vm.isActiveRunMaxRunUnlimited == true)
        #expect(macB.vm.watchdogDeadlineAt == nil)
        #expect(await macB.backend.recordedBootstrapWorkloadCallCount() == 0)
        #expect(await macB.backend.recordedOpenCloudflareExposureCallCount() == 0)
        let macBSSH = (await cloud.recordedSSHOpenCalls()).filter { $0.deviceID == "dev-01600000000b" }
        #expect(macBSSH.last?.remotePort == 8000, "Mac B must open SSH against real remote serving port 8000, not local draft 9999")

        let macAYielded = await waitUntil { macA.vm.pipelineMachine.isHandedOff }
        #expect(macAYielded, "Mac A must yield silently to .handedOff after Mac B takes over")
        #expect(await cloud.recordedUnassignCalls().isEmpty)
        #expect(await cloud.recordedCloudflareCloseCalls().isEmpty)

        await macA.vm.shutdownLocalSubprocessesOnAppTerminate()
        await macB.vm.shutdownLocalSubprocessesOnAppTerminate()

        // Scenario B: Mac B directly takes over an un-upgraded v0.16.0 VM (zero owner.json) without Mac A upgrading first!
        let directCloud = SharedSimulatedColabCloud()
        await directCloud.setOwnerLeaseForTesting(nil)
        await directCloud.setCustomWorkloadOverride(legacyWorkload)
        await directCloud.setLiveAcceleratorOverride(.g4)
        await directCloud.setLivePublicURLOverride(legacyCFURL)
        await directCloud.setWatchdog(unlimited: true)

        let directMacB = makeNode(
            cloud: directCloud, deviceID: "dev-01600000000c", deviceName: "Mac B Direct",
            localPort: 9876, maxRunMinutes: 45
        )
        directMacB.vm.draftConfig.enableCloudflareTunnel = false
        await directMacB.vm.bootstrapIfNeeded()
        directMacB.vm.requestTakeoverExternalSession(endpoint: directCloud.liveEndpoint)

        let directReady = await waitUntil {
            if case .ready = directMacB.vm.pipelineMachine.state,
               directMacB.vm.tunnelMachine.isSSHConnected,
               directMacB.vm.tunnelMachine.isCloudflareActive {
                return true
            }
            return false
        }
        #expect(directReady, "Mac B direct takeover of un-upgraded v0.16.0 VM must succeed seamlessly")
        #expect(await directCloud.currentOwnerLease()?.leaseEpoch == 1)
        #expect(await directCloud.currentOwnerLease()?.ownerDeviceID == "dev-01600000000c")
        #expect(directMacB.vm.effectiveExecutionConfig.customModelRepoID == legacyRepo)
        #expect(directMacB.vm.effectiveExecutionConfig.quantization == .q8_0)
        #expect(directMacB.vm.effectiveExecutionConfig.localPort == 8000)
        #expect(directMacB.vm.activePublicExposure?.publicURL == legacyCFURL)
        #expect(directMacB.vm.isActiveRunMaxRunUnlimited == true)
        #expect(directMacB.vm.watchdogDeadlineAt == nil)
        #expect(await directMacB.backend.recordedBootstrapWorkloadCallCount() == 0)
        #expect(await directMacB.backend.recordedOpenCloudflareExposureCallCount() == 0)
        #expect(await directCloud.recordedUnassignCalls().isEmpty)
        await directMacB.vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @MainActor
    @Test("P1-3 Regression: Cold-start transient reattachFailed(isNotFound404: false) into .channelUnavailable schedules background recovery and self-heals (both local owner -> .ready and remote owner -> .handedOff fail-closed)")
    func p13ColdStartTransientReattachSelfHealsViaBackgroundReconnect() async throws {
        // Scenario A: Local Mac owns the VM; cold-start inspectOnly fails transiently twice (e.g. exec timeout / proxyOffline),
        // enters .channelUnavailable while tunnelMachine is .disconnected, and MUST self-heal automatically to .ready via background reconnect!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p13-selfheal-a-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p13a00000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Inject 2 transient failures on inspectOnly (cold-start + 1st background tick), then 2nd background tick succeeds!
            await cloud.setInspectOnlyErrorQueue([
                .backendFailure(code: "shuttle_inspect_only_exec_timeout"),
                .proxyOffline
            ])

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p13a00000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.backgroundReconnectDelayOverride = .milliseconds(35)
            await macA2.vm.bootstrapIfNeeded()

            // Must first enter `.channelUnavailable` (never silently drop to `.idle` or stall forever)
            let enteredUnavailable = await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable }
            #expect(enteredUnavailable, "Cold-start transient inspectOnly failure must enter .channelUnavailable")

            // Must automatically self-heal to `.ready` with live SSH via background reconnect with zero user clicks!
            let recoveredToReady = await waitUntil(timeoutMs: 6_000) {
                if case .ready = macA2.vm.pipelineMachine.state, macA2.vm.tunnelMachine.isSSHConnected {
                    return true
                }
                return false
            }
            #expect(recoveredToReady, "P1-3: cold-start .channelUnavailable MUST self-heal automatically to .ready via background reconnect (got pipeline=\(macA2.vm.pipelineMachine.state), tunnel=\(macA2.vm.tunnelMachine.state))")
            #expect(macA2.vm.diagnosticTimeline.contains(where: { $0.stage == "background_reconnect_scheduled" }))
            #expect(macA2.vm.diagnosticTimeline.contains(where: { $0.stage == "background_reconnect_tick" }))
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Scenario B: Mac B owns the VM while Mac A's cold-start inspectOnly fails transiently once, then succeeds on background tick.
        // Mac A MUST self-heal cleanly from .channelUnavailable -> .handedOff("Mac Studio B") with ZERO claimActive and ZERO SSH!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-p13-selfheal-b-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-p13a00000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-p13b00000002",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 11,
                state: .active,
                updatedAtEpoch: 1_800_000_500,
                serverNowEpoch: 1_800_000_510
            ))
            await cloud.setInspectOnlyErrorQueue([.backendFailure(code: "shuttle_inspect_only_exec_timeout")])

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p13a00000002" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-p13a00000002")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-p13a00000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.backgroundReconnectDelayOverride = .milliseconds(35)
            await macA2.vm.bootstrapIfNeeded()

            let yieldedToHandedOff = await waitUntil(timeoutMs: 6_000) {
                if case .handedOff(_, let ownerName, let epoch) = macA2.vm.pipelineMachine.state {
                    return ownerName == "Mac Studio B" && epoch == 11
                }
                return false
            }
            #expect(yieldedToHandedOff, "P1-3 + P0-1C: cold-start background recovery seeing Mac B owner must yield to .handedOff with 0 claimActive and 0 SSH")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-p13a00000002" && $0.mode == .claimActive }.count == claimsBefore)
            #expect(await cloud.sshOpenCount(for: "dev-p13a00000002") == sshBefore)
            #expect(await cloud.currentOwnerLease()?.ownerDeviceID == "dev-p13b00000002")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @MainActor
    @Test("Adversarial P1-3: Cold-start .channelUnavailable MUST stay fail-closed under connectivity change & forceReconnectNow, restore parked state, clear stale error, and reconcile remote workload")
    func adversarialColdStartChannelUnavailableBypassAndReconcile() async throws {
        // Case A: Connectivity restored while in cold-start `.channelUnavailable` & Mac B owns VM,
        // and the first post-connectivity `inspectOnly` ALSO fails transiently.
        // Mac A MUST NOT fall through to fail-open `executeReconnectTunnel` / blind SSH open!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-adv-p13-a-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-adv13b000001",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 22,
                state: .active,
                updatedAtEpoch: 1_800_000_500,
                serverNowEpoch: 1_800_000_510
            ))
            // 1st failure: cold-start inspectOnly; 2nd failure: connectivity-triggered inspectOnly; 3rd call succeeds and reveals Mac B!
            await cloud.setInspectOnlyErrorQueue([
                .backendFailure(code: "shuttle_inspect_only_exec_timeout"),
                .proxyOffline
            ])

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000001" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-adv13a000001")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000001", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.networkPathDebounceMs = 10
            macA2.vm.backgroundReconnectDelayOverride = .milliseconds(80)
            await macA2.vm.bootstrapIfNeeded()
            #expect(await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable })

            // Fire connectivity change while still in unverified cold-start `.channelUnavailable`!
            macA2.vm.handleNetworkPathChanged(isSatisfied: true)

            let yielded = await waitUntil(timeoutMs: 6_000) {
                if case .handedOff(_, let name, let epoch) = macA2.vm.pipelineMachine.state {
                    return name == "Mac Studio B" && epoch == 22
                }
                return false
            }
            #expect(yielded, "Connectivity change in cold-start .channelUnavailable must stay fail-closed and yield to Mac B (got \(macA2.vm.pipelineMachine.state))")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000001" && $0.mode == .claimActive }.count == claimsBefore, "Must make ZERO claimActive calls on Mac B's VM")
            #expect(await cloud.sshOpenCount(for: "dev-adv13a000001") == sshBefore, "Must open ZERO SSH tunnels on Mac B's VM during transient connectivity failure")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Case B: User clicks `forceReconnectNow()` while in cold-start `.channelUnavailable` and Mac B owns VM.
        // Must verify ownership via `inspectOnly` and yield to `.handedOff` with 0 `claimActive` and 0 SSH!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-adv-p13-b-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-adv13b000002",
                ownerDeviceName: "Mac Studio B",
                leaseEpoch: 33,
                state: .active,
                updatedAtEpoch: 1_800_000_500,
                serverNowEpoch: 1_800_000_510
            ))
            await cloud.setInspectOnlyErrorQueue([.backendFailure(code: "shuttle_inspect_only_exec_timeout")])

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000002" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-adv13a000002")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000002", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            // Long background timer so `forceReconnectNow()` is what triggers recovery immediately.
            macA2.vm.backgroundReconnectDelayOverride = .seconds(30)
            await macA2.vm.bootstrapIfNeeded()
            #expect(await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable })

            macA2.vm.forceReconnectNow()

            let yielded = await waitUntil(timeoutMs: 4_000) {
                if case .handedOff(_, let name, let epoch) = macA2.vm.pipelineMachine.state {
                    return name == "Mac Studio B" && epoch == 33
                }
                return false
            }
            #expect(yielded, "forceReconnectNow in cold-start .channelUnavailable must run cold-start inspectOnly and yield to Mac B (got \(macA2.vm.pipelineMachine.state))")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000002" && $0.mode == .claimActive }.count == claimsBefore)
            #expect(await cloud.sshOpenCount(for: "dev-adv13a000002") == sshBefore)
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Case C: Connectivity change during cold-start `.channelUnavailable` when VM is locally `.parkedKeepalive`!
        // Must restore `.parkedForShuttle(keepaliveActive: true, leaseEpoch: 44)` with 0 `claimActive` and 0 SSH!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-adv-p13-c-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000003", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Remote owner is local Mac A in parkedKeepalive state (local persisted lease was still `.active`)
            await cloud.setOwnerLeaseForTesting(RemoteOwnerLease(
                ownerDeviceID: "dev-adv13a000003",
                ownerDeviceName: "Mac A",
                leaseEpoch: 44,
                state: .parkedKeepalive,
                updatedAtEpoch: 1_800_000_500,
                serverNowEpoch: 1_800_000_510
            ))
            await cloud.setInspectOnlyErrorQueue([.backendFailure(code: "shuttle_inspect_only_exec_timeout")])

            let claimsBefore = (await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000003" && $0.mode == .claimActive }.count
            let sshBefore = await cloud.sshOpenCount(for: "dev-adv13a000003")

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000003", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.networkPathDebounceMs = 10
            macA2.vm.backgroundReconnectDelayOverride = .seconds(30)
            await macA2.vm.bootstrapIfNeeded()
            #expect(await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable })

            macA2.vm.handleNetworkPathChanged(isSatisfied: true)

            let restoredParked = await waitUntil(timeoutMs: 4_000) {
                if case .parkedForShuttle(_, true, let epoch) = macA2.vm.pipelineMachine.state {
                    return epoch == 44
                }
                return false
            }
            #expect(restoredParked, "Connectivity change in cold-start .channelUnavailable must restore local .parkedForShuttle (got \(macA2.vm.pipelineMachine.state))")
            #expect((await cloud.recordedClaimOrInspectCalls()).filter { $0.deviceID == "dev-adv13a000003" && $0.mode == .claimActive }.count == claimsBefore)
            #expect(await cloud.sshOpenCount(for: "dev-adv13a000003") == sshBefore)
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Case D: Successful cold-start background recovery clears stale `lastErrorDetails`, records `localOwnedLeaseEpoch`,
        // AND triggers `reconcileRemoteWorkloadAfterReattach`!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-adv-p13-d-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000004", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            await cloud.setInspectOnlyErrorQueue([.backendFailure(code: "shuttle_inspect_only_exec_timeout")])

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000004", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.backgroundReconnectDelayOverride = .milliseconds(35)
            await macA2.vm.bootstrapIfNeeded()
            #expect(await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable })
            #expect(macA2.vm.selectedSlot.lastErrorDetails != nil)

            let recovered = await waitUntil(timeoutMs: 6_000) {
                if case .ready = macA2.vm.pipelineMachine.state, macA2.vm.tunnelMachine.isSSHConnected {
                    return true
                }
                return false
            }
            #expect(recovered)
            #expect(macA2.vm.selectedSlot.lastErrorDetails == nil, "Recovered cold-start slot must clear stale lastErrorDetails")
            #expect(macA2.vm.selectedSlot.localOwnedLeaseEpoch != nil, "Recovered cold-start slot must record localOwnedLeaseEpoch")
            let reconciled = await waitUntil(timeoutMs: 3_000) {
                await macA2.backend.recordedReconcileWorkloadCallCount() >= 1
            }
            #expect(reconciled, "Recovered cold-start slot must invoke reconcileRemoteWorkloadAfterReattach")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Case E: `parkForShuttle` failing transiently while in cold-start `.channelUnavailable`
        // MUST reschedule cold-start background reconnect instead of leaving the slot permanently silent!
        do {
            let cloud = SharedSimulatedColabCloud()
            let dirA = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-adv-p13-e-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dirA) }

            let macA1 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000005", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            await macA1.vm.bootstrapIfNeeded()
            macA1.vm.requestTakeoverExternalSession(endpoint: cloud.liveEndpoint)
            #expect(await waitUntil { macA1.vm.pipelineMachine.isRunning && macA1.vm.tunnelMachine.isSSHConnected })
            await macA1.vm.flushPersistenceForTesting()
            await macA1.vm.shutdownLocalSubprocessesOnAppTerminate()

            // Cold-start inspect fails transiently; next parkKeepalive fails transiently; then background recovery succeeds!
            await cloud.setInspectOnlyErrorQueue([.backendFailure(code: "shuttle_inspect_only_exec_timeout")])
            await cloud.setParkErrorQueue([.proxyOffline])

            let macA2 = makeNode(
                cloud: cloud, deviceID: "dev-adv13a000005", deviceName: "Mac A",
                localPort: 8000, maxRunMinutes: 60, enableIO: true, customRootDir: dirA
            )
            macA2.vm.backgroundReconnectDelayOverride = .milliseconds(50)
            await macA2.vm.bootstrapIfNeeded()
            #expect(await waitUntil { macA2.vm.pipelineMachine.isChannelUnavailable })

            // Trigger parkForShuttle while in cold-start `.channelUnavailable`; park fails with `.proxyOffline`.
            macA2.vm.parkForShuttle(mode: .keepalive)

            // Slot MUST reschedule background recovery and self-heal to `.ready` with SSH!
            let recoveredAfterFailedPark = await waitUntil(timeoutMs: 6_000) {
                if case .ready = macA2.vm.pipelineMachine.state, macA2.vm.tunnelMachine.isSSHConnected {
                    return true
                }
                return false
            }
            #expect(recoveredAfterFailedPark, "Failed parkForShuttle in cold-start .channelUnavailable must reschedule cold-start recovery instead of stalling silently")
            await macA2.vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }
}
