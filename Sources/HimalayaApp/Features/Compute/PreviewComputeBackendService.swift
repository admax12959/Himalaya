import Foundation
import HimalayaCore

/// Zero-side-effect in-memory `ComputeBackendService` implementation used by `GUISmokeRunner`,
/// `SnapshotRenderer`, `enableIO == false` sandboxes, and unit tests.
/// NEVER invokes any real `colab` CLI, subprocess, Keyring, or network I/O.
public actor PreviewComputeBackendService: ComputeBackendService {
    public struct BootstrapCallRecord: Sendable, Equatable {
        public let accountID: String
        public let sessionName: String
        public let config: ComputeDraftConfig
        public let maxRunMinutesOverride: Int?
        public let preserveWatchdogDeadline: Bool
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
    private var sshTunnelDelayMs: Int?
    private var cloudflareDelayMs: Int?
    private var tunnelOpenAttempts = 0
    private var cloudflareOpenAttempts = 0
    private var lastCloudflareExposureMinutes: Int?
    private var stoppedEndpoints: [String] = []
    private var closedTunnels: [String] = []
    private var cancelledDriveMounts: [String] = []
    private var shutdownLocalSubprocessesCount: Int = 0
    private var stopVerificationShouldSucceed: Bool = true
    private var landOrphanOnAllocateStart: Bool = false
    private var simulatedHFSearchResults: [ComputeHFModelSearchItem] = [
        ComputeHFModelSearchItem(repoID: "Qwen/Qwen3-32B-GGUF", downloads: 128_400, likes: 1_920, isGated: false),
        ComputeHFModelSearchItem(repoID: "bartowski/Qwen2.5-14B-Instruct-GGUF", downloads: 94_200, likes: 840, isGated: false),
        ComputeHFModelSearchItem(repoID: "bartowski/Llama-3.3-70B-Instruct-GGUF", downloads: 76_100, likes: 1_150, isGated: true),
        ComputeHFModelSearchItem(repoID: "unsloth/DeepSeek-R1-Distill-Qwen-32B-GGUF", downloads: 61_500, likes: 730, isGated: false)
    ]
    private var hfSearchDelayMsByQuery: [String: Int] = [:]
    private var hfSearchErrorToThrow: ComputeBackendError?
    private var saveSecretErrorToThrow: ComputeBackendError?
    private var switchAccountErrorToThrow: ComputeBackendError?
    private var removeAccountErrorToThrow: ComputeBackendError?
    private var fetchUsageErrorToThrow: ComputeBackendError?
    private var listSessionsErrorToThrow: ComputeBackendError?
    private var allocateErrorQueue: [ComputeBackendError?] = []
    private var allocateRequests: [ComputeAllocationRequest] = []
    private var simulatedAllocationVRAMGBByAccelerator: [ColabAccelerator: Double] = [:]
    private var simulatedBootstrapMeasuredVRAMGB: Double?
    private var lastBootstrapMaxRunMinutesOverride: Int?
    private var bootstrapCalls: [BootstrapCallRecord] = []
    private var bootstrapPlanQueue: [SimulatedBootstrapPlan] = []
    private var checkItemDelayMs: Int?
    private var inspectToolchainCount: Int = 0
    private var switchAccountCallCount: Int = 0
    private var removeAccountCallCount: Int = 0
    private var closedCloudflareCount: Int = 0
    private var usageFetchCount: Int = 0
    private var kernelHeartbeatCallCount: Int = 0
    private var artifactSyncCallCount: Int = 0
    private var kernelHeartbeatErrorQueue: [ComputeBackendError?] = []
    private var artifactSyncErrorQueue: [ComputeBackendError?] = []
    private var simulatedArtifactSyncDownloadedFiles: Int = 1
    private var simulatedArtifactSyncDownloadedBytes: Int64 = 1_048_576
    private var lastArtifactSyncRequest: ComputeArtifactSyncRequest?
    private var lifecycleOrder: [String] = []

    public init(
        accounts: [ComputeAccountSummary]? = nil,
        sessions: [ColabServerSession] = [],
        sshKeyStatus: ComputeSSHKeyStatus = .ed25519Ready,
        isKeyringAvailable: Bool = true,
        isToolchainAvailable: Bool = true,
        hasPySocks: Bool = true,
        hasHFToken: Bool = true,
        hasCFToken: Bool = false,
        simulatedDelayMs: Int = 20
    ) {
        self.accounts = accounts ?? [
            ComputeAccountSummary(
                id: "preview-acct-1",
                email: "researcher@example.com",
                isActive: true,
                isExpired: false,
                lastKnownBalanceCU: 92.4,
                lastSyncedAt: Date().addingTimeInterval(-120)
            )
        ]
        self.sessions = sessions
        self.sshKeyStatus = sshKeyStatus
        self.isKeyringAvailable = isKeyringAvailable
        self.isToolchainAvailable = isToolchainAvailable
        self.hasPySocks = hasPySocks
        self.simulatedDelayMs = max(0, simulatedDelayMs)
        self.secrets = [
            .huggingFace: ComputeSecretMetadata(
                kind: .huggingFace,
                isPresent: hasHFToken,
                maskedPreview: hasHFToken ? "hf_••••9a2f" : nil
            ),
            .cloudflareTunnel: ComputeSecretMetadata(
                kind: .cloudflareTunnel,
                isPresent: hasCFToken,
                maskedPreview: hasCFToken ? "eyJ••••k81z" : nil
            )
        ]
    }

    // Test inspection helpers
    public func recordedStoppedEndpoints() -> [String] { stoppedEndpoints }
    public func recordedClosedTunnels() -> [String] { closedTunnels }
    public func recordedCancelledDriveMounts() -> [String] { cancelledDriveMounts }
    public func recordedShutdownLocalSubprocessesCount() -> Int { shutdownLocalSubprocessesCount }
    public func recordedInspectToolchainCount() -> Int { inspectToolchainCount }
    public func recordedSwitchAccountCallCount() -> Int { switchAccountCallCount }
    public func recordedRemoveAccountCallCount() -> Int { removeAccountCallCount }
    public func recordedClosedCloudflareCount() -> Int { closedCloudflareCount }
    public func recordedUsageFetchCount() -> Int { usageFetchCount }
    public func recordedKernelHeartbeatCallCount() -> Int { kernelHeartbeatCallCount }
    public func recordedArtifactSyncCallCount() -> Int { artifactSyncCallCount }
    public func recordedLastArtifactSyncRequest() -> ComputeArtifactSyncRequest? { lastArtifactSyncRequest }
    public func recordedLifecycleOrder() -> [String] { lifecycleOrder }
    public func resetRecordedLifecycleOrder() { lifecycleOrder.removeAll() }
    public func setKernelHeartbeatErrorQueue(_ queue: [ComputeBackendError?]) { kernelHeartbeatErrorQueue = queue }
    public func setArtifactSyncErrorQueue(_ queue: [ComputeBackendError?]) { artifactSyncErrorQueue = queue }
    public func setSimulatedArtifactSyncResult(downloadedFiles: Int, downloadedBytes: Int64) {
        simulatedArtifactSyncDownloadedFiles = max(0, downloadedFiles)
        simulatedArtifactSyncDownloadedBytes = max(0, downloadedBytes)
    }
    public func setStopVerificationShouldSucceed(_ value: Bool) { stopVerificationShouldSucceed = value }
    public func setLandOrphanOnAllocateStart(_ value: Bool) { landOrphanOnAllocateStart = value }
    public func setSimulatedHFSearchResults(_ items: [ComputeHFModelSearchItem]) { simulatedHFSearchResults = items }
    public func setHFSearchDelayMs(_ delayMs: Int, forQuery query: String) {
        hfSearchDelayMsByQuery[query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = max(0, delayMs)
    }
    public func setHFSearchError(_ error: ComputeBackendError?) { hfSearchErrorToThrow = error }
    public func setSaveSecretError(_ error: ComputeBackendError?) { saveSecretErrorToThrow = error }
    public func setSwitchAccountError(_ error: ComputeBackendError?) { switchAccountErrorToThrow = error }
    public func setRemoveAccountError(_ error: ComputeBackendError?) { removeAccountErrorToThrow = error }
    public func setFetchUsageError(_ error: ComputeBackendError?) { fetchUsageErrorToThrow = error }
    public func setListSessionsError(_ error: ComputeBackendError?) { listSessionsErrorToThrow = error }
    public func setAllocateErrorQueue(_ queue: [ComputeBackendError?]) { allocateErrorQueue = queue }
    public func recordedAllocateRequests() -> [ComputeAllocationRequest] { allocateRequests }
    public func setSimulatedAllocationVRAMGB(_ vramGB: Double?, for accelerator: ColabAccelerator) {
        if let vramGB {
            simulatedAllocationVRAMGBByAccelerator[accelerator] = vramGB
        } else {
            simulatedAllocationVRAMGBByAccelerator.removeValue(forKey: accelerator)
        }
    }
    public func setSimulatedBootstrapMeasuredVRAMGB(_ vramGB: Double?) { simulatedBootstrapMeasuredVRAMGB = vramGB }
    public func recordedLastBootstrapMaxRunMinutesOverride() -> Int? { lastBootstrapMaxRunMinutesOverride }
    public func recordedBootstrapCalls() -> [BootstrapCallRecord] { bootstrapCalls }
    public func setBootstrapPlanQueue(_ plans: [SimulatedBootstrapPlan]) { bootstrapPlanQueue = plans }
    public func setCheckItemDelayMs(_ delayMs: Int?) { checkItemDelayMs = delayMs.map { max(0, $0) } }
    public func setAccounts(_ updated: [ComputeAccountSummary]) { accounts = updated }

    private func pace() async throws {
        guard simulatedDelayMs > 0 else { return }
        try await Task.sleep(for: .milliseconds(simulatedDelayMs))
    }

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
        let url = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?client_id=preview")!
        return ComputeOAuthBeginResult(
            authorizationURL: url,
            sessionToken: "preview-oauth-\(reauthorizingAccountID ?? "new")"
        )
    }

    public func completeAccountAuthorization(
        authorizationCode: String,
        reauthorizingAccountID: String?
    ) async throws -> ComputeAccountSummary {
        try await pace()
        let trimmed = authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ComputeBackendError.oauthRejected
        }
        if let existingID = reauthorizingAccountID,
           let idx = accounts.firstIndex(where: { $0.id == existingID })
        {
            accounts[idx].isExpired = false
            accounts[idx].lastSyncedAt = Date()
            return accounts[idx]
        }
        for idx in accounts.indices {
            accounts[idx].isActive = false
        }
        let nextNum = accounts.count + 1
        let created = ComputeAccountSummary(
            id: "preview-acct-\(nextNum)",
            email: "colab-user-\(nextNum)@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: 100.0,
            lastSyncedAt: Date()
        )
        accounts.append(created)
        return created
    }

    public func cancelAccountAuthorization() async {}

    public func switchActiveAccount(accountID: String) async throws {
        try await pace()
        switchAccountCallCount += 1
        if let err = switchAccountErrorToThrow {
            throw err
        }
        guard accounts.contains(where: { $0.id == accountID }) else {
            throw ComputeBackendError.activeAccountNotAdopted
        }
        for idx in accounts.indices {
            accounts[idx].isActive = (accounts[idx].id == accountID)
        }
    }

    public func removeAccount(accountID: String) async throws {
        try await pace()
        removeAccountCallCount += 1
        if let err = removeAccountErrorToThrow {
            throw err
        }
        accounts.removeAll { $0.id == accountID }
        if !accounts.isEmpty && !accounts.contains(where: \.isActive) {
            accounts[0].isActive = true
        }
    }

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        usageFetchCount += 1
        try await pace()
        if let err = fetchUsageErrorToThrow {
            throw err
        }
        let balance = accounts.first(where: { $0.id == accountID })?.lastKnownBalanceCU ?? 92.4
        return ComputeUsageSnapshot(
            balanceCU: balance,
            usageRateCUPerHour: sessions.reduce(0.0) { $0 + $1.estimatedCUPerHour },
            activeAssignments: sessions.count,
            fetchedAt: Date()
        )
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        try await pace()
        if let err = listSessionsErrorToThrow {
            throw err
        }
        return sessions.filter { $0.accountID == accountID }
    }

    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        lifecycleOrder.append("allocate")
        allocateRequests.append(request)
        if landOrphanOnAllocateStart {
            let orphan = ColabServerSession(
                endpoint: "m-s-orphan-\(request.sessionName)",
                sessionName: request.sessionName,
                accelerator: request.accelerator,
                hardwareLabel: request.accelerator.cliFlagValue,
                isHighMem: request.requestHighMem,
                origin: .managedByHimalaya,
                estimatedCUPerHour: request.accelerator.estimatedCUPerHour,
                ageMinutes: 0,
                accountID: request.accountID
            )
            sessions.append(orphan)
        }
        try await pace()
        if !allocateErrorQueue.isEmpty {
            let nextError = allocateErrorQueue.removeFirst()
            if let nextError {
                throw nextError
            }
        }
        let vram = simulatedAllocationVRAMGBByAccelerator[request.accelerator]
            ?? (request.require80GB
                ? 80.0
                : (request.requiresBlockingVRAMProbe
                    ? request.accelerator.nominalVRAMGB
                    : request.accelerator.conservativeWorstCaseVRAMGB))
        return ComputeAllocationResult(
            endpoint: "m-s-preview-\(request.accelerator.rawValue)",
            sessionName: request.sessionName,
            accelerator: request.accelerator,
            measuredVRAMGB: vram,
            isHighMem: request.requestHighMem
        )
    }

    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String {
        try await pace()
        return "adopted-\(endpoint)"
    }

    public func releaseAdoptedExternalBinding (accountID: String, endpoint: String) async {}

    public func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool
    ) async throws -> ComputeStopVerificationResult {
        try await pace()
        stoppedEndpoints.append(endpoint)
        if stopVerificationShouldSucceed {
            sessions.removeAll { $0.endpoint == endpoint }
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
        }
        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
    }

    public func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
        lifecycleOrder.append("requestDriveMount")
        try await pace()
        let url = URL(string: "https://accounts.google.com/o/oauth2/auth?scope=drive.preview")!
        return ComputeDriveMountChallenge(
            authorizationURL: url,
            expiresAt: Date().addingTimeInterval(120)
        )
    }

    public func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
        lifecycleOrder.append("confirmDriveMount")
        try await pace()
        return ComputeDriveMountResult(
            isMounted: true,
            mountPoint: "/content/drive",
            verifiedViaProcMounts: true,
            hasMyDriveDirectory: true
        )
    }

    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {
        cancelledDriveMounts.append("\(accountID):\(sessionName)")
    }

    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        try await bootstrapWorkload(
            accountID: accountID,
            sessionName: sessionName,
            config: config,
            maxRunMinutesOverride: nil,
            onProgress: onProgress
        )
    }

    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        try await bootstrapWorkload(
            accountID: accountID,
            sessionName: sessionName,
            config: config,
            maxRunMinutesOverride: maxRunMinutesOverride,
            preserveWatchdogDeadline: false,
            onProgress: onProgress
        )
    }

    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int?,
        preserveWatchdogDeadline: Bool,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        lastBootstrapMaxRunMinutesOverride = maxRunMinutesOverride
        bootstrapCalls.append(
            BootstrapCallRecord(
                accountID: accountID,
                sessionName: sessionName,
                config: config,
                maxRunMinutesOverride: maxRunMinutesOverride,
                preserveWatchdogDeadline: preserveWatchdogDeadline
            )
        )
        lifecycleOrder.append(preserveWatchdogDeadline ? "hotSwapBootstrap" : "bootstrap")

        if !bootstrapPlanQueue.isEmpty {
            let plan = bootstrapPlanQueue.removeFirst()
            switch plan {
            case .succeed(let steps, let stepDelayMs):
                let sequence = steps ?? [
                    ComputeWorkloadProgress(
                        stage: .pullingModel,
                        fractionCompleted: 0.45,
                        downloadedGB: 9.2,
                        totalGB: 19.8,
                        measuredVRAMGB: simulatedBootstrapMeasuredVRAMGB,
                        oldServerStopped: false
                    ),
                    ComputeWorkloadProgress(
                        stage: .startingServer,
                        fractionCompleted: 0.80,
                        oldServerStopped: true
                    ),
                    ComputeWorkloadProgress(
                        stage: .healthChecking,
                        fractionCompleted: 1.0,
                        oldServerStopped: true
                    )
                ]
                for step in sequence {
                    try Task.checkCancellation()
                    onProgress(step)
                    if let d = stepDelayMs {
                        if d > 0 { try await Task.sleep(for: .milliseconds(d)) }
                    } else {
                        try await pace()
                    }
                }
                try Task.checkCancellation()
                return

            case .succeedAfterDelayIgnoringCancel(let steps, let finalDelayMs):
                for step in steps {
                    onProgress(step)
                }
                if finalDelayMs > 0 {
                    // Intentionally swallow cancellation to simulate remote /health == 200 completing
                    // just before local cancel reached the remote process.
                    try? await Task.sleep(for: .milliseconds(finalDelayMs))
                }
                return

            case .fail(let stepsBeforeFailure, let error, let stepDelayMs):
                for step in stepsBeforeFailure {
                    try Task.checkCancellation()
                    onProgress(step)
                    if let d = stepDelayMs {
                        if d > 0 { try await Task.sleep(for: .milliseconds(d)) }
                    } else {
                        try await pace()
                    }
                }
                throw error

            case .hangUntilCancelled(let stepsBeforeHang):
                for step in stepsBeforeHang {
                    try Task.checkCancellation()
                    onProgress(step)
                }
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(25))
                }
                throw CancellationError()
            }
        }

        onProgress(
            ComputeWorkloadProgress(
                stage: .installingWatchdog,
                fractionCompleted: 0.15,
                measuredVRAMGB: simulatedBootstrapMeasuredVRAMGB,
                oldServerStopped: false
            )
        )
        try await pace()
        onProgress(
            ComputeWorkloadProgress(
                stage: .pullingModel,
                fractionCompleted: 0.55,
                downloadedGB: 11.2,
                totalGB: 20.4,
                oldServerStopped: false
            )
        )
        try await pace()
        onProgress(
            ComputeWorkloadProgress(
                stage: .startingServer,
                fractionCompleted: 0.85,
                oldServerStopped: preserveWatchdogDeadline
            )
        )
        try await pace()
        onProgress(
            ComputeWorkloadProgress(
                stage: .healthChecking,
                fractionCompleted: 1.0,
                oldServerStopped: preserveWatchdogDeadline
            )
        )
    }

    public func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {
        try await pace()
    }

    public func sendKernelHeartbeat(
        accountID: String,
        sessionName: String,
        endpoint: String
    ) async throws -> ComputeKernelHeartbeatResult {
        _ = accountID
        _ = sessionName
        try await pace()
        kernelHeartbeatCallCount += 1
        if !kernelHeartbeatErrorQueue.isEmpty {
            if let injected = kernelHeartbeatErrorQueue.removeFirst() {
                throw injected
            }
        }
        return ComputeKernelHeartbeatResult(endpoint: endpoint, timestamp: Date())
    }

    public func syncRemoteArtifacts(
        request: ComputeArtifactSyncRequest
    ) async throws -> ComputeArtifactSyncResult {
        try await pace()
        artifactSyncCallCount += 1
        lastArtifactSyncRequest = request
        if !artifactSyncErrorQueue.isEmpty {
            if let injected = artifactSyncErrorQueue.removeFirst() {
                throw injected
            }
        }
        return ComputeArtifactSyncResult(
            remoteDirectory: request.remoteDirectory,
            localDirectoryPath: request.localDirectoryPath,
            scannedFiles: max(simulatedArtifactSyncDownloadedFiles, 1),
            downloadedFiles: simulatedArtifactSyncDownloadedFiles,
            skippedUpToDateFiles: 0,
            skippedActiveFiles: 0,
            skippedOversizeFiles: 0,
            downloadedBytes: simulatedArtifactSyncDownloadedBytes,
            remoteDirectoryMissing: false,
            completedAt: Date()
        )
    }

    public func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle {
        lifecycleOrder.append("openTunnel")
        tunnelOpenAttempts += 1
        if let customDelay = sshTunnelDelayMs {
            if customDelay > 0 {
                try await Task.sleep(for: .milliseconds(customDelay))
            }
        } else {
            try await pace()
        }
        if !sshTunnelErrorQueue.isEmpty {
            if let injected = sshTunnelErrorQueue.removeFirst() {
                throw injected
            }
        } else if shouldFailTunnelOpen {
            throw ComputeBackendError.sshTunnelFailed(exitCode: 255, detail: "simulated_tunnel_open_failed")
        }
        simulatedTunnelAlive = true
        let localURL = URL(string: "http://127.0.0.1:\(localPort)")!
        return ComputeTunnelHandle(
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort,
            localURL: localURL,
            publicURL: nil,
            publicExpiresAt: nil,
            tunnelPID: 0
        )
    }

    public func closeLocalTunnel(endpoint: String) async {
        closedTunnels.append(endpoint)
    }

    public func isLocalTunnelAlive(endpoint: String) async -> Bool {
        _ = endpoint
        return simulatedTunnelAlive
    }

    public func setSimulatedTunnelAlive(_ alive: Bool) {
        simulatedTunnelAlive = alive
    }

    public func setShouldFailTunnelOpen(_ shouldFail: Bool) {
        shouldFailTunnelOpen = shouldFail
    }

    public func setSSHTunnelErrorQueue(_ queue: [ComputeBackendError?]) {
        sshTunnelErrorQueue = queue
    }

    public func setShouldFailCloudflareExposure(_ shouldFail: Bool) {
        shouldFailCloudflareExposure = shouldFail
    }

    public func setCloudflareExposureErrorQueue(_ queue: [ComputeBackendError?]) {
        cloudflareExposureErrorQueue = queue
    }

    public func setCloudflarePublicURLQueue(_ urls: [URL]) {
        cloudflarePublicURLQueue = urls
    }

    public func setSSHTunnelDelayMs(_ delayMs: Int?) {
        sshTunnelDelayMs = delayMs.map { max(0, $0) }
    }

    public func setCloudflareDelayMs(_ delayMs: Int?) {
        cloudflareDelayMs = delayMs.map { max(0, $0) }
    }

    public func recordedTunnelOpenAttempts() -> Int {
        tunnelOpenAttempts
    }

    public func recordedCloudflareOpenAttempts() -> Int {
        cloudflareOpenAttempts
    }

    public func recordedLastCloudflareExposureMinutes() -> Int? {
        lastCloudflareExposureMinutes
    }

    public func openCloudflareExposure(
        accountID: String,
        sessionName: String,
        remotePort: Int,
        exposureMinutes: Int
    ) async throws -> ComputePublicExposureHandle {
        cloudflareOpenAttempts += 1
        lastCloudflareExposureMinutes = exposureMinutes
        if let customDelay = cloudflareDelayMs {
            if customDelay > 0 {
                try await Task.sleep(for: .milliseconds(customDelay))
            }
        } else {
            try await pace()
        }
        if !cloudflareExposureErrorQueue.isEmpty {
            if let injected = cloudflareExposureErrorQueue.removeFirst() {
                throw injected
            }
        } else if shouldFailCloudflareExposure {
            throw ComputeBackendError.cloudflareTunnelFailed(detail: "simulated_cloudflare_open_failed")
        }
        let url = cloudflarePublicURLQueue.isEmpty
            ? URL(string: "https://preview-tunnel.trycloudflare.com")!
            : cloudflarePublicURLQueue.removeFirst()
        let expiresAt: Date? = exposureMinutes <= 0
            ? nil
            : Date().addingTimeInterval(TimeInterval(exposureMinutes * 60))
        return ComputePublicExposureHandle(
            publicURL: url,
            expiresAt: expiresAt,
            hasQuickAccessKey: true
        )
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        _ = accountID
        _ = sessionName
        closedCloudflareCount += 1
    }

    public var shutdownLocalSubprocessesDelayMs: Int = 0

    public func setShutdownLocalSubprocessesDelayMs(_ delayMs: Int) {
        shutdownLocalSubprocessesDelayMs = max(0, delayMs)
    }

    public func shutdownLocalSubprocessesOnly() async {
        if shutdownLocalSubprocessesDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(shutdownLocalSubprocessesDelayMs))
        }
        shutdownLocalSubprocessesCount += 1
    }

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        try await pace()
        return ComputeSecretKind.allCases.compactMap { secrets[$0] }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
        try await pace()
        if let err = saveSecretErrorToThrow {
            throw err
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = String(trimmed.prefix(3))
        let suffix = String(trimmed.suffix(4))
        let preview = trimmed.count >= 8 ? "\(prefix)••••\(suffix)" : "••••"
        let meta = ComputeSecretMetadata(kind: kind, isPresent: !trimmed.isEmpty, maskedPreview: preview)
        secrets[kind] = meta
        return meta
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        try await pace()
        secrets[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        try await pace()
        sshKeyStatus = .ed25519Ready
        return sshKeyStatus
    }

    private var simulatedHFMetadataByRepo: [String: ComputeHFModelMetadata] = [:]
    private var hfMetadataFetchCountsByRepo: [String: Int] = [:]

    public func setSimulatedHFMetadata(_ metadata: ComputeHFModelMetadata?, for repoID: String) {
        if let metadata {
            simulatedHFMetadataByRepo[repoID] = metadata
        } else {
            simulatedHFMetadataByRepo.removeValue(forKey: repoID)
        }
    }

    public func recordedHFMetadataFetchCount(for repoID: String) -> Int {
        hfMetadataFetchCountsByRepo[repoID, default: 0]
    }

    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        try await pace()
        hfMetadataFetchCountsByRepo[repoID, default: 0] += 1
        if let configured = simulatedHFMetadataByRepo[repoID] {
            return configured
        }
        return ComputeHFModelMetadata(
            repoID: repoID,
            isGated: false,
            weightsGBByQuant: nil,
            kvCacheGB: nil
        )
    }

    public func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let key = trimmed.lowercased()
        if let customDelay = hfSearchDelayMsByQuery[key] {
            if customDelay > 0 {
                try await Task.sleep(for: .milliseconds(customDelay))
            }
        } else {
            try await pace()
        }
        try Task.checkCancellation()
        if let err = hfSearchErrorToThrow {
            throw err
        }
        let clampedLimit = max(1, min(limit, 50))
        let matches = simulatedHFSearchResults.filter {
            $0.repoID.localizedCaseInsensitiveContains(trimmed)
        }
        return Array(matches.prefix(clampedLimit))
    }

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        inspectToolchainCount += 1
        try await pace()
        return ComputeToolchainReport(
            colabExecutablePath: isToolchainAvailable ? "/usr/local/bin/colab" : nil,
            cliPythonPath: isToolchainAvailable ? "/usr/local/bin/python3" : nil,
            colabVersion: isToolchainAvailable ? "0.8.0-preview" : nil,
            hasPySocks: hasPySocks,
            cloudflaredPath: "/usr/local/bin/cloudflared",
            sshKeyStatus: sshKeyStatus,
            isKeyringAvailable: isKeyringAvailable
        )
    }

    public func runCheckItem(
        _ item: ComputeCheckItemID,
        accountID: String?,
        requiresPySocks: Bool
    ) async -> ComputeCheckStatus {
        if let delayMs = checkItemDelayMs {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
        } else {
            try? await pace()
        }
        switch item {
        case .account:
            guard let acct = accounts.first(where: { $0.id == accountID }) ?? accounts.first(where: \.isActive) else {
                return .failed(.missing)
            }
            return acct.isExpired ? .failed(.expired) : .passed
        case .hfToken:
            return (secrets[.huggingFace]?.isPresent == true) ? .passed : .failed(.missing)
        case .cfToken:
            return (secrets[.cloudflareTunnel]?.isPresent == true) ? .passed : .optionalUnset
        case .sshKey:
            switch sshKeyStatus {
            case .ed25519Ready, .ecdsaReady: return .passed
            case .rsaOnly: return .failed(.rsaOnlyKey)
            case .missing: return .failed(.missing)
            }
        case .proxy:
            if requiresPySocks && !hasPySocks { return .failed(.missingPySocks) }
            return .passed
        case .cliToolchain:
            return isToolchainAvailable ? .passed : .failed(.unavailable)
        case .keyring:
            return isKeyringAvailable ? .passed : .failed(.locked)
        }
    }
}

/// Zero-side-effect in-memory `CodingAgentBindingManaging` used by `GUISmokeRunner`,
/// `SnapshotRenderer`, `enableIO == false` sandboxes, and unit tests.
/// NEVER reads or mutates any real user config files under `$HOME`.
public actor PreviewCodingAgentBindingManager: CodingAgentBindingManaging {
    private var installedAgents: [CodingAgentKind: String]
    private var bindings: [CodingAgentKind: CodingAgentEndpointDescriptor]
    private var importedCallCount: Int = 0
    private var cleanupCallCount: Int = 0
    private var failingAgents: Set<CodingAgentKind> = []
    private var userModifiedOnCleanup: Set<CodingAgentKind> = []

    public init(
        installedAgents: [CodingAgentKind: String] = [
            .pi: "/usr/local/bin/pi",
            .opencode: "/usr/local/bin/opencode",
            .codex: "/usr/local/bin/codex",
            .claudeCode: "/usr/local/bin/claude"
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

    public func detectInstalledAgents() async -> [CodingAgentKind: String] {
        installedAgents
    }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        var result: [CodingAgentKind: CodingAgentBindingState] = [:]
        for agent in CodingAgentKind.allCases {
            let execPath = installedAgents[agent]
            let isInstalled = (execPath != nil)
            if let bound = bindings[agent] {
                let matches = (activeEndpointID != nil && bound.endpointID == activeEndpointID)
                result[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: isInstalled,
                    executablePath: execPath,
                    phase: matches ? .imported : .staleNeedsCleanup,
                    activeEndpointID: bound.endpointID,
                    modelAlias: bound.modelAlias
                )
            } else {
                result[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: isInstalled,
                    executablePath: execPath,
                    phase: isInstalled ? .readyToImport : .notInstalled
                )
            }
        }
        return result
    }

    public func importBindings(
        agents: Set<CodingAgentKind>,
        descriptor: CodingAgentEndpointDescriptor
    ) async -> [CodingAgentKind: CodingAgentBindingState] {
        importedCallCount += 1
        var overrides: [CodingAgentKind: CodingAgentBindingPhase] = [:]
        for agent in CodingAgentKind.allCases where agents.contains(agent) {
            if failingAgents.contains(agent) {
                overrides[agent] = .failed
            } else {
                bindings[agent] = descriptor
            }
        }
        var statuses = await currentStatuses(activeEndpointID: descriptor.endpointID)
        for (agent, phase) in overrides {
            statuses[agent] = CodingAgentBindingState(
                agent: agent,
                isInstalled: installedAgents[agent] != nil,
                executablePath: installedAgents[agent],
                phase: phase,
                activeEndpointID: bindings[agent]?.endpointID,
                modelAlias: bindings[agent]?.modelAlias,
                detailMessage: "preview_failed"
            )
        }
        return statuses
    }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        cleanupCallCount += 1
        let targets = agents ?? Set(bindings.keys)
        var modified: Set<CodingAgentKind> = []
        for agent in targets {
            if bindings.removeValue(forKey: agent) != nil, userModifiedOnCleanup.contains(agent) {
                modified.insert(agent)
            }
        }
        var statuses = await currentStatuses(activeEndpointID: nil)
        for agent in modified {
            statuses[agent] = CodingAgentBindingState(
                agent: agent,
                isInstalled: installedAgents[agent] != nil,
                executablePath: installedAgents[agent],
                phase: .modifiedByUser,
                detailMessage: "user_modified"
            )
        }
        return statuses
    }
}
