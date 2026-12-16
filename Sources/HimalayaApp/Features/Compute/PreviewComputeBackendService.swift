import Foundation
import HimalayaCore
import os

/// Minimal preview/smoke-runner stub of `ComputeBackendService`.
/// All test-only spy/fault-injection logic lives in `Tests/HimalayaPropertyTests/Support/MockComputeBackendService.swift`.
public actor PreviewComputeBackendService: ComputeBackendService {
    private let terminatingLock = OSAllocatedUnfairLock(initialState: false)
    public nonisolated var isAppTerminating: Bool { terminatingLock.withLock { $0 } }
    public nonisolated func markAppTerminating() { terminatingLock.withLock { $0 = true } }
    private var activeLeaseChecker: (@Sendable (String) async -> Bool)?
    private var accounts: [ComputeAccountSummary]
    private var sessions: [ColabServerSession]
    private var secrets: [ComputeSecretKind: ComputeSecretMetadata]
    private var sshKeyStatus: ComputeSSHKeyStatus
    private var hasPySocks: Bool
    private var isToolchainAvailable: Bool
    private var isKeyringAvailable: Bool
    private let simulatedDelayMs: Int
    private var customColabPath: String?
    private let previewDeviceIdentity = ColabDeviceIdentity(deviceID: "dev-preview00001", deviceName: "Preview Mac")
    private var previewOwnerLease: RemoteOwnerLease?
    private var previewLeaseEpoch: Int = 0
    private var allocationCountByAccelerator: [ColabAccelerator: Int] = [:]

    private static let sampleHFSearchResults: [ComputeHFModelSearchItem] = [
        ComputeHFModelSearchItem(repoID: "bartowski/Qwen_Qwen3-32B-GGUF", downloads: 128_400, likes: 620, isGated: false, pipelineTag: "text-generation", trendingScore: 42.5, architecture: "qwen3", contextLength: 40_960, tags: ["gguf", "reasoning"]),
        ComputeHFModelSearchItem(repoID: "bartowski/Qwen2.5-Coder-32B-Instruct-GGUF", downloads: 94_200, likes: 480, isGated: false, pipelineTag: "text-generation", trendingScore: 31.0, architecture: "qwen2", contextLength: 32_768, tags: ["gguf", "coding"]),
        ComputeHFModelSearchItem(repoID: "unsloth/DeepSeek-R1-Distill-Qwen-32B-GGUF", downloads: 175_300, likes: 890, isGated: false, pipelineTag: "text-generation", trendingScore: 54.0, architecture: "qwen2", contextLength: 131_072, tags: ["gguf", "reasoning"]),
        ComputeHFModelSearchItem(repoID: "unsloth/Qwen2.5-VL-7B-Instruct-GGUF", downloads: 86_500, likes: 410, isGated: false, pipelineTag: "image-text-to-text", trendingScore: 36.2, architecture: "qwen2vl", contextLength: 32_768, tags: ["gguf", "image-text-to-text"]),
        ComputeHFModelSearchItem(repoID: "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF", downloads: 210_900, likes: 740, isGated: false, pipelineTag: "text-generation", trendingScore: 22.0, architecture: "llama", contextLength: 131_072, tags: ["gguf"])
    ]
    private static let sampleComfyBrowseResults: [ComputeHFModelSearchItem] = [
        ComputeHFModelSearchItem(repoID: "black-forest-labs/FLUX.1-dev", downloads: 2_450_000, likes: 9_800, isGated: true, pipelineTag: "text-to-image", trendingScore: 88.0, tags: ["safetensors", "flux"]),
        ComputeHFModelSearchItem(repoID: "black-forest-labs/FLUX.1-schnell", downloads: 1_890_000, likes: 6_200, isGated: false, pipelineTag: "text-to-image", trendingScore: 64.0, tags: ["safetensors", "flux"]),
        ComputeHFModelSearchItem(repoID: "stabilityai/stable-diffusion-xl-base-1.0", downloads: 5_100_000, likes: 7_400, isGated: false, pipelineTag: "text-to-image", trendingScore: 45.0, tags: ["safetensors", "sdxl"])
    ]

    public init(
        initialAccounts: [ComputeAccountSummary] = [
            ComputeAccountSummary(id: "preview-acct-1", email: "colab-user@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 92.4, lastSyncedAt: Date())
        ],
        initialExternalSessions: [ColabServerSession] = [],
        hasHFToken: Bool = true,
        sshKeyStatus: ComputeSSHKeyStatus = .ed25519Ready,
        hasPySocks: Bool = true, isToolchainAvailable: Bool = true, isKeyringAvailable: Bool = true,
        simulatedDelayMs: Int = 20
    ) {
        self.accounts = initialAccounts; self.sessions = initialExternalSessions
        self.sshKeyStatus = sshKeyStatus; self.hasPySocks = hasPySocks
        self.isToolchainAvailable = isToolchainAvailable; self.isKeyringAvailable = isKeyringAvailable
        self.simulatedDelayMs = simulatedDelayMs
        self.secrets = [
            .huggingFace: ComputeSecretMetadata(kind: .huggingFace, isPresent: hasHFToken, maskedPreview: hasHFToken ? "hf_••••9k2m" : nil),
            .cloudflareTunnel: ComputeSecretMetadata(kind: .cloudflareTunnel, isPresent: false, maskedPreview: nil)
        ]
    }

    private func pace() async throws {
        if simulatedDelayMs > 0 { try await Task.sleep(for: .milliseconds(simulatedDelayMs)) }
    }

    public func listAccounts() async throws -> [ComputeAccountSummary] { try await pace(); return accounts }
    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { try await pace(); return accounts.first(where: \.isActive) }
    public func cancelAccountAuthorization() async {}
    public func releaseAdoptedExternalBinding (accountID: String, endpoint: String) async {}
    public func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        await closeLocalTunnel(endpoint: endpoint)
    }
    public nonisolated func localDeviceIdentity() -> ColabDeviceIdentity { previewDeviceIdentity }
    public func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        try await pace()
        let now = Date().timeIntervalSince1970
        if mode == .inspectOnly {
            return RemoteShuttleTruthSnapshot(owner: previewOwnerLease, claimed: false, fencedOut: false)
        }
        if let expectedEpoch, previewLeaseEpoch != expectedEpoch {
            return RemoteShuttleTruthSnapshot(owner: previewOwnerLease, claimed: false, fencedOut: true)
        }
        previewLeaseEpoch += 1
        let leaseState: RemoteOwnerLeaseState = switch mode {
        case .claimActive: .active
        case .parkKeepalive: .parkedKeepalive
        case .parkOffline: .detachedOffline
        case .inspectOnly: .active
        }
        let updated = RemoteOwnerLease(
            ownerDeviceID: device.deviceID,
            ownerDeviceName: device.deviceName,
            leaseEpoch: previewLeaseEpoch,
            state: leaseState,
            updatedAtEpoch: now,
            serverNowEpoch: now
        )
        previewOwnerLease = updated
        let graceUntil = (mode == .parkOffline && (handoffGraceSeconds ?? 0) > 0) ? (now + TimeInterval(handoffGraceSeconds ?? 0)) : nil
        return RemoteShuttleTruthSnapshot(
            owner: updated,
            watchdog: RemoteWatchdogSnapshot(alive: true, deadlineEpoch: nil, unlimited: true, idleTimeoutSeconds: 0, handoffGraceUntilEpoch: graceUntil),
            claimed: true,
            fencedOut: false
        )
    }
    public func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        try await pace()
        return previewOwnerLease
    }
    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {}
    public func closeLocalTunnel(endpoint: String) async {}
    public func isLocalTunnelAlive(endpoint: String) async -> Bool { true }
    public func closeCloudflareExposure(accountID: String, sessionName: String) async {}
    public func shutdownLocalSubprocessesOnly() async {}

    public func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult {
        try await pace(); return ComputeOAuthBeginResult(authorizationURL: URL(string: "https://accounts.google.com/o/oauth2/auth?client_id=preview")!, sessionToken: "preview-oauth-\(reauthorizingAccountID ?? "new")")
    }

    public func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary {
        try await pace()
        guard !authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ComputeBackendError.oauthRejected }
        if let existingID = reauthorizingAccountID, let idx = accounts.firstIndex(where: { $0.id == existingID }) {
            accounts[idx].isExpired = false; accounts[idx].lastSyncedAt = Date(); return accounts[idx]
        }
        for idx in accounts.indices { accounts[idx].isActive = false }
        let n = accounts.count + 1
        let created = ComputeAccountSummary(id: "preview-acct-\(n)", email: "colab-user-\(n)@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        accounts.append(created); return created
    }

    public func switchActiveAccount(accountID: String) async throws {
        try await pace()
        guard accounts.contains(where: { $0.id == accountID }) else { throw ComputeBackendError.activeAccountNotAdopted }
        for idx in accounts.indices { accounts[idx].isActive = (accounts[idx].id == accountID) }
    }

    public func removeAccount(accountID: String) async throws {
        try await removeAccount(accountID: accountID, activeLease: nil)
    }

    public func removeAccount(accountID: String, activeLease: ActiveRunLease?) async throws {
        try await pace()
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
        try await pace()
        let balance = accounts.first(where: { $0.id == accountID })?.lastKnownBalanceCU ?? 92.4
        let acctSessions = sessions.filter { $0.accountID == accountID }
        return ComputeUsageSnapshot(balanceCU: balance, usageRateCUPerHour: acctSessions.reduce(0.0) { $0 + $1.estimatedCUPerHour }, activeAssignments: acctSessions.count, fetchedAt: Date())
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        try await pace(); return sessions.filter { $0.accountID == accountID }
    }

    public func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        try await pace()
        let balance = accounts.first(where: { $0.id == accountID })?.lastKnownBalanceCU ?? 92.4
        let acctSessions = sessions.filter { $0.accountID == accountID }
        let usage = ComputeUsageSnapshot(
            balanceCU: balance,
            usageRateCUPerHour: acctSessions.reduce(0.0) { $0 + $1.estimatedCUPerHour },
            activeAssignments: acctSessions.count,
            fetchedAt: Date()
        )
        return (usage: usage, sessions: acctSessions)
    }

    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        try await pace()
        let nextSeq = (allocationCountByAccelerator[request.accelerator] ?? 0) + 1
        allocationCountByAccelerator[request.accelerator] = nextSeq
        let endpoint = nextSeq == 1 ? "m-s-preview-\(request.accelerator.rawValue)" : "m-s-preview-\(request.accelerator.rawValue)-\(nextSeq)"
        let vram = request.require80GB ? 80.0 : (request.requiresBlockingVRAMProbe ? request.accelerator.nominalVRAMGB : request.accelerator.conservativeWorstCaseVRAMGB)
        return ComputeAllocationResult(endpoint: endpoint, sessionName: request.sessionName, accelerator: request.accelerator, measuredVRAMGB: vram, isHighMem: request.requestHighMem)
    }

    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String { try await pace(); return "adopted-\(endpoint)" }

    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
        try await pace(); sessions.removeAll { $0.endpoint == endpoint }
        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
    }

    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        return try await stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }

    public func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult {
        sessions.contains(where: { $0.accountID == accountID && $0.endpoint == endpoint }) ? .present : .confirmedGone
    }

    public func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? {
        try await pace()
        return sessions.first(where: { $0.accountID == lease.accountID && $0.endpoint == lease.endpoint })
    }

    public func resetAssignWorkerPool() async {}
    public func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? { nil }
    public func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws {}
    public func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool { false }

    public func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
        try await pace(); return ComputeDriveMountChallenge(authorizationURL: URL(string: "https://accounts.google.com/o/oauth2/auth?scope=drive.preview")!, expiresAt: Date().addingTimeInterval(120))
    }
    public func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
        try await pace(); return ComputeDriveMountResult(isMounted: true, mountPoint: "/content/drive", verifiedViaProcMounts: true, hasMyDriveDirectory: true)
    }

    @discardableResult
    public func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? {
        let steps: [ComputeWorkloadProgress] = [
            ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.15, oldServerStopped: false),
            ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.55, downloadedGB: 11.2, totalGB: 20.4, oldServerStopped: false),
            ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.85, oldServerStopped: preserveWatchdogDeadline),
            ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: preserveWatchdogDeadline)
        ]
        for (idx, step) in steps.enumerated() { onProgress(step); if idx + 1 < steps.count { try await pace() } }
        let ctx = config.resolvedTargetContextWindow(measuredVRAMGB: nil, modelMaxContextTokens: ComputeModelCatalog.model(id: config.modelID)?.maxContextTokens)
        return RemoteWorkloadSnapshot(
            epoch: 1,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            serving: RemoteWorkloadServingInfo(
                recipe: config.recipe.rawValue,
                repo: config.customModelRepoID ?? ComputeModelCatalog.model(id: config.modelID)?.hfRepoID,
                quant: config.quantization.rawValue,
                alias: CodingAgentEndpointDescriptor.makeModelAlias(for: config),
                port: config.localPort,
                contextWindow: ctx
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: config.modelID,
            quantPref: config.quantization.rawValue,
            actualContextWindow: ctx
        )
    }

    public func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws { try await pace() }
    public func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult {
        try await pace(); return ComputeKernelHeartbeatResult(endpoint: endpoint, timestamp: Date())
    }

    public func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult {
        try await pace(); return ComputeArtifactSyncResult(remoteDirectory: request.remoteDirectory, localDirectoryPath: request.localDirectoryPath, scannedFiles: 1, downloadedFiles: 1, skippedUpToDateFiles: 0, skippedActiveFiles: 0, skippedOversizeFiles: 0, downloadedBytes: 1_048_576, remoteDirectoryMissing: false, completedAt: Date())
    }
    public func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
        try await pace(); return ComputeTunnelHandle(endpoint: endpoint, localPort: localPort, remotePort: remotePort, localURL: URL(string: "http://127.0.0.1:\(localPort)")!, publicURL: nil, publicExpiresAt: nil, tunnelPID: 0)
    }
    public func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
        try await pace(); return ComputePublicExposureHandle(publicURL: URL(string: "https://preview-tunnel.trycloudflare.com")!, expiresAt: exposureMinutes <= 0 ? nil : Date().addingTimeInterval(TimeInterval(exposureMinutes * 60)))
    }

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] { try await pace(); return ComputeSecretKind.allCases.compactMap { secrets[$0] } }

    public func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
        try await pace()
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let detectedProvider: ColabWebhookProvider? = (kind == .larkWebhookURL) ? ColabLarkWebhookURLValidator.detectProvider(for: trimmed) : nil
        let meta = ComputeSecretMetadata(kind: kind, isPresent: !trimmed.isEmpty, maskedPreview: trimmed.count >= 8 ? "\(trimmed.prefix(3))••••\(trimmed.suffix(4))" : "••••", detectedWebhookProvider: detectedProvider)
        secrets[kind] = meta; return meta
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        try await pace(); secrets[kind] = ComputeSecretMetadata(kind: kind, isPresent: false, maskedPreview: nil)
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus { try await pace(); sshKeyStatus = .ed25519Ready; return sshKeyStatus }
    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        try await pace(); return ComputeHFModelMetadata(repoID: repoID, isGated: false, weightsGBByQuant: nil, kvCacheGB: nil)
    }

    public func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        try await pace()
        return Array(Self.sampleHFSearchResults.filter { $0.repoID.localizedCaseInsensitiveContains(trimmed) }.prefix(max(1, min(limit, 50))))
    }

    public func browseHFModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) async throws -> [ComputeHFModelSearchItem] {
        guard recipe != .notebook, !category.isLocalOnly else { return [] }
        try await pace()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var pool = (recipe == .comfyui) ? Self.sampleComfyBrowseResults : Self.sampleHFSearchResults
        if !trimmed.isEmpty {
            pool = pool.filter { $0.repoID.localizedCaseInsensitiveContains(trimmed) }
        } else {
            switch category {
            case .vision: pool = pool.filter(\.isVision)
            case .reasoning: pool = pool.filter(\.isReasoning)
            case .coding: pool = pool.filter { $0.repoID.localizedCaseInsensitiveContains("coder") }
            case .flux: pool = pool.filter { $0.repoID.localizedCaseInsensitiveContains("flux") }
            case .sdxl: pool = pool.filter { $0.repoID.localizedCaseInsensitiveContains("sdxl") || $0.repoID.localizedCaseInsensitiveContains("xl") }
            default: break
            }
        }
        return Array(pool.prefix(max(1, min(limit, 24))))
    }

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        try await pace()
        let path = isToolchainAvailable ? (customColabPath ?? "/opt/himalaya-preview/.local/bin/colab") : nil
        return ComputeToolchainReport(
            colabExecutablePath: path, cliPythonPath: isToolchainAvailable ? "/opt/himalaya-preview/.local/share/uv/tools/google-colab-cli/bin/python" : nil,
            colabVersion: isToolchainAvailable ? ColabToolchainPolicy.testedCLIVersion : nil, hasPySocks: hasPySocks,
            cloudflaredPath: "/usr/local/bin/cloudflared", sshKeyStatus: sshKeyStatus, isKeyringAvailable: isKeyringAvailable,
            installSource: isToolchainAvailable ? (customColabPath == nil ? .uvManaged : .customPath) : .unknown,
            uvExecutablePath: "/opt/himalaya-preview/.local/bin/uv", uvVersion: "0.5.11",
            compatibility: !isToolchainAvailable ? .notInstalled : (requiresPySocks && !hasPySocks ? .missingPySocks : nil)
        )
    }
    public func currentCustomColabPath() async -> String? { customColabPath }
    public func updateCustomColabPath(_ path: String?) async { customColabPath = path }
    public func purgeAllAccountsAndKeychain() async throws { try await pace(); accounts = []; sessions = [] }

    public func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus {
        try? await pace()
        switch item {
        case .account:
            guard let acct = accounts.first(where: { $0.id == accountID }) ?? accounts.first(where: \.isActive) else { return .failed(.missing) }
            return acct.isExpired ? .failed(.expired) : .passed
        case .hfToken: return (secrets[.huggingFace]?.isPresent == true) ? .passed : .failed(.missing)
        case .sshKey: return (sshKeyStatus == .ed25519Ready || sshKeyStatus == .ecdsaReady) ? .passed : .failed(sshKeyStatus == .rsaOnly ? .rsaOnlyKey : .missing)
        case .proxy: return (requiresPySocks && !hasPySocks) ? .failed(.missingPySocks) : .passed
        case .cliToolchain: return isToolchainAvailable ? .passed : .failed(.unavailable)
        case .keyring: return isKeyringAvailable ? .passed : .failed(.locked)
        }
    }
}

/// Minimal zero-side-effect in-memory `CodingAgentBindingManaging` for previews & smoke runs.
public actor PreviewCodingAgentBindingManager: CodingAgentBindingManaging {
    private let installedAgents: [CodingAgentKind: String]
    private var bindings: [CodingAgentKind: CodingAgentEndpointDescriptor]

    public init(
        installedAgents: [CodingAgentKind: String] = [.pi: "/usr/local/bin/pi", .opencode: "/usr/local/bin/opencode", .codex: "/usr/local/bin/codex", .claudeCode: "/usr/local/bin/claude"],
        initialBindings: [CodingAgentKind: CodingAgentEndpointDescriptor] = [:]
    ) {
        self.installedAgents = installedAgents; self.bindings = initialBindings
    }

    public func detectInstalledAgents() async -> [CodingAgentKind: String] { installedAgents }

    public func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
        Dictionary(uniqueKeysWithValues: CodingAgentKind.allCases.map { agent in
            let execPath = installedAgents[agent]
            if let bound = bindings[agent] {
                let matches = (activeEndpointID != nil && bound.endpointID == activeEndpointID)
                return (agent, CodingAgentBindingState(agent: agent, isInstalled: execPath != nil, executablePath: execPath, phase: matches ? .imported : .staleNeedsCleanup, activeEndpointID: bound.endpointID, modelAlias: bound.modelAlias))
            }
            return (agent, CodingAgentBindingState(agent: agent, isInstalled: execPath != nil, executablePath: execPath, phase: execPath != nil ? .readyToImport : .notInstalled))
        })
    }

    public func importBindings(agents: Set<CodingAgentKind>, descriptor: CodingAgentEndpointDescriptor) async -> [CodingAgentKind: CodingAgentBindingState] {
        for agent in agents { bindings[agent] = descriptor }
        return await currentStatuses(activeEndpointID: descriptor.endpointID)
    }

    public func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
        for agent in (agents ?? Set(bindings.keys)) { bindings.removeValue(forKey: agent) }
        return await currentStatuses(activeEndpointID: nil)
    }
}
