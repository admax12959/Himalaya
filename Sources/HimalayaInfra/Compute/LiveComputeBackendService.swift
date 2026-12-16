public import Foundation
public import HimalayaCore
import os

public final class LiveComputeBackendService: ComputeBackendService, @unchecked Sendable {
    public typealias ProxyProber = @Sendable (ProxyConfig) async -> ProxyHealthReport

    private struct CachedToolchainReportState: Sendable {
        var report: ComputeToolchainReport?
        var cachedAt: ContinuousClock.Instant?
        var requiresPySocks = false
        var routingSignature = ""
    }

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "LiveComputeBackendService")

    public let appSupportPaths: AppSupportPaths
    public let slotCoordinator: ColabSlotCoordinator
    public let cliRunner: any ColabCLIRunning
    public let secretStore: ComputeSecretStore
    public let hfCatalogClient: HuggingFaceCatalogClient

    private let homeDirectoryURL: URL
    private let proxyConfigProvider: @Sendable () -> ProxyConfig
    private let toolchainResolver: ColabToolchainResolver
    private let proxyProber: ProxyProber
    private let baseEnvironmentProvider: @Sendable () -> [String: String]
    private let customColabPathBox: OSAllocatedUnfairLock<String?>
    private let checkTimeout: Duration
    private let toolchainCacheTTL: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory
    private let deviceIdentity: ColabDeviceIdentity
    private let startupHistoryScrubLock = OSAllocatedUnfairLock(initialState: false)
    private let toolchainCacheLock = OSAllocatedUnfairLock(initialState: CachedToolchainReportState())
    private let terminatingFlag = OSAllocatedUnfairLock(initialState: false)

    public var isAppTerminating: Bool { terminatingFlag.withLock { $0 } || cliRunner.isAppTerminating }

    public func markAppTerminating() {
        terminatingFlag.withLock { $0 = true }
        cliRunner.markAppTerminating()
    }

    public init(
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig,
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .compute,
        appSupportPaths: AppSupportPaths = AppSupportPaths(),
        toolchainResolver: ColabToolchainResolver = ColabToolchainResolver(),
        secretStore: ComputeSecretStore? = nil,
        hfCatalogClient: HuggingFaceCatalogClient = HuggingFaceCatalogClient(),
        slotCoordinator: ColabSlotCoordinator? = nil,
        cliRunner: (any ColabCLIRunning)? = nil,
        proxyProber: ProxyProber? = nil,
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        customColabPath: String? = nil,
        customCloudflaredPath _: String? = nil,
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        sshKeygenExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
        checkTimeout: Duration = .seconds(10),
        stopVerificationTimeout: Duration = .seconds(12),
        stopVerificationPollInterval: Duration = .milliseconds(250),
        tunnelStartupGracePeriod: Duration = ColabCLIRunner.defaultTunnelStartupGracePeriod,
        toolchainCacheTTL: Duration = .seconds(600)
    ) {
        self.proxyConfigProvider = proxyConfigProvider
        self.logCenter = logCenter
        self.logCategory = logCategory
        self.appSupportPaths = appSupportPaths
        self.deviceIdentity = ColabDeviceIdentityProvider.resolve(appSupportPaths: appSupportPaths)
        self.homeDirectoryURL = homeDirectoryURL
        self.toolchainResolver = toolchainResolver
        self.hfCatalogClient = hfCatalogClient
        self.baseEnvironmentProvider = baseEnvironmentProvider
        let colabPathBox = OSAllocatedUnfairLock<String?>(initialState: Self.normalizedCustomPath(customColabPath))
        self.customColabPathBox = colabPathBox
        self.checkTimeout = checkTimeout
        self.toolchainCacheTTL = max(.zero, toolchainCacheTTL)
        self.proxyProber = proxyProber ?? { await ProxyHealthProbe.probe(config: $0, timeoutMs: 2_500) }
        let store = secretStore ?? ComputeSecretStore(paths: appSupportPaths)
        self.secretStore = store
        let toolchainProvider: @Sendable () async -> ColabToolchainSnapshot = {
            await toolchainResolver.resolve(customColabPath: colabPathBox.withLock { $0 }, environment: baseEnvironmentProvider())
        }
        let coord = slotCoordinator ?? ColabSlotCoordinator(
            paths: appSupportPaths, proxyConfigProvider: proxyConfigProvider, toolchainProvider: toolchainProvider,
            baseEnvironmentProvider: baseEnvironmentProvider, homeDirectoryURL: homeDirectoryURL, logCenter: logCenter, logCategory: logCategory
        )
        self.slotCoordinator = coord
        self.cliRunner = cliRunner ?? ColabCLIRunner(
            paths: appSupportPaths, slotCoordinator: coord, secretStore: store, proxyConfigProvider: proxyConfigProvider,
            toolchainProvider: toolchainProvider, baseEnvironmentProvider: baseEnvironmentProvider, homeDirectoryURL: homeDirectoryURL,
            sshExecutableURL: sshExecutableURL, sshKeygenExecutableURL: sshKeygenExecutableURL,
            stopVerificationTimeout: stopVerificationTimeout, stopVerificationPollInterval: stopVerificationPollInterval,
            tunnelStartupGracePeriod: tunnelStartupGracePeriod, logCenter: logCenter, logCategory: logCategory
        )
    }

    // MARK: - Accounts, Sessions, Drive, Workload & Tunnels

    public func listAccounts() async throws -> [ComputeAccountSummary] { try await slotCoordinator.listAccounts() }
    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { try await slotCoordinator.adoptActiveKeyringAccount() }
    public func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult { try await slotCoordinator.beginAccountAuthorization(reauthorizingAccountID: reauthorizingAccountID) }
    public func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary {
        let summary = try await slotCoordinator.completeAccountAuthorization(authorizationCode: authorizationCode, reauthorizingAccountID: reauthorizingAccountID)
        await cliRunner.invalidateWorkers(forAccountID: summary.id)
        if let reauthID = reauthorizingAccountID, reauthID != summary.id {
            await cliRunner.invalidateWorkers(forAccountID: reauthID)
        }
        return summary
    }
    public func cancelAccountAuthorization() async { await slotCoordinator.cancelAccountAuthorization() }
    public func switchActiveAccount(accountID: String) async throws { try await slotCoordinator.switchActiveAccount(accountID: accountID) }
    public func removeAccount(accountID: String) async throws {
        try await removeAccount(accountID: accountID, activeLease: nil)
    }
    public func removeAccount(accountID: String, activeLease: ActiveRunLease?) async throws {
        try await slotCoordinator.removeAccount(accountID: accountID, activeLease: activeLease) { [cliRunner] in
            await cliRunner.invalidateWorkers(forAccountID: accountID)
        }
        await cliRunner.invalidateWorkers(forAccountID: accountID)
    }
    public func setActiveLeaseChecker(_ checker: (@Sendable (String) async -> Bool)?) async { await slotCoordinator.setActiveLeaseChecker(checker) }
    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot { try await withToolchainInvalidation { try await cliRunner.fetchUsage(accountID: accountID) } }
    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] { try await withToolchainInvalidation { try await cliRunner.listServerSessions(accountID: accountID) } }
    public func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        try await withToolchainInvalidation { try await cliRunner.syncAccountUsageAndSessions(accountID: accountID) }
    }
    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult { try await withToolchainInvalidation { try await cliRunner.allocateSession(request: request) } }
    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String { try await cliRunner.adoptExternalSession(accountID: accountID, endpoint: endpoint) }
    public func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async { await cliRunner.releaseAdoptedExternalBinding(accountID: accountID, endpoint: endpoint) }
    public func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async { await cliRunner.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint) }
    public func unlockEndpointForReattach(_ endpoint: String) async { await cliRunner.unlockEndpointForReattach(endpoint) }
    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        if isAppTerminating {
            await cliRunner.closeLocalTunnel(endpoint: endpoint)
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        return try await cliRunner.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }
    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        if isAppTerminating {
            await cliRunner.closeLocalTunnel(endpoint: endpoint)
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        return try await cliRunner.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive, releaseToken: releaseToken)
    }
    public func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult { await cliRunner.verifyEndpointAbsentTwice(accountID: accountID, endpoint: endpoint) }
    public func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? { try await cliRunner.recoverManagedSession(for: lease) }
    public func resetAssignWorkerPool() async { await cliRunner.resetAssignWorkerPool() }
    public func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? { try await cliRunner.reconcileRemoteWorkload(accountID: accountID, endpoint: endpoint, sessionName: sessionName) }
    public func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws { try await cliRunner.requestCancelRemoteSwap(accountID: accountID, endpoint: endpoint, sessionName: sessionName) }
    public func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool { await cliRunner.consumeTunnelInvalidationSignal(endpoint: endpoint) }
    public func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge { try await cliRunner.requestDriveMount(accountID: accountID, sessionName: sessionName) }
    public func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult { try await cliRunner.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName) }
    public func cancelPendingDriveMount(accountID: String, sessionName: String) async { await cliRunner.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName) }
    public func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws { try await cliRunner.extendWatchdogDeadline(accountID: accountID, sessionName: sessionName, additionalSeconds: additionalSeconds) }
    public func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult { try await cliRunner.sendKernelHeartbeat(accountID: accountID, sessionName: sessionName, endpoint: endpoint) }
    public func localDeviceIdentity() -> ColabDeviceIdentity { deviceIdentity }
    public func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        try await withToolchainInvalidation {
            try await cliRunner.claimOrInspectRemoteShuttle(
                accountID: accountID,
                sessionName: sessionName,
                mode: mode,
                device: device,
                expectedEpoch: expectedEpoch,
                handoffGraceSeconds: handoffGraceSeconds
            )
        }
    }
    public func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        try await cliRunner.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: sessionName)
    }
    public func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult { try await cliRunner.syncRemoteArtifacts(request: request) }
    public func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle { try await withToolchainInvalidation { try await cliRunner.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: localPort, remotePort: remotePort) } }
    public func closeLocalTunnel(endpoint: String) async { await cliRunner.closeLocalTunnel(endpoint: endpoint) }
    public func isLocalTunnelAlive(endpoint: String) async -> Bool { await cliRunner.isLocalTunnelAlive(endpoint: endpoint) }
    public func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle { try await withToolchainInvalidation { try await cliRunner.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: remotePort, exposureMinutes: exposureMinutes) } }
    public func closeCloudflareExposure(accountID: String, sessionName: String) async { await cliRunner.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus { try await cliRunner.ensureEd25519SSHKey(regenerate: regenerate) }

    @discardableResult
    public func bootstrapWorkload(
        accountID: String, sessionName: String, config: ComputeDraftConfig,
        maxRunMinutesOverride: Int? = nil, preserveWatchdogDeadline: Bool = false,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws -> RemoteWorkloadSnapshot? {
        try await withToolchainInvalidation {
            try await cliRunner.bootstrapWorkload(
                accountID: accountID, sessionName: sessionName, config: config,
                maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: preserveWatchdogDeadline, onProgress: onProgress
            )
        }
    }

    // MARK: - Secrets & Hugging Face Catalog

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        try await mapSecretErrors(defaultCode: "secret_load_failed") {
            let payload = try await secretStore.loadAsync()
            triggerStartupHistoryScrubIfNeeded(preloadedPayload: payload)
            return ComputeSecretKind.allCases.map { kind in
                let raw = payload.token(for: Self.secretKey(for: kind))
                let preview = raw.flatMap { $0.isEmpty ? nil : ComputeSecretStore.maskSecret($0) }
                let detectedProvider: ColabWebhookProvider? = (kind == .larkWebhookURL) ? raw.flatMap { ColabLarkWebhookURLValidator.detectProvider(for: $0) } : nil
                return ComputeSecretMetadata(kind: kind, isPresent: preview != nil, maskedPreview: preview, detectedWebhookProvider: detectedProvider)
            }
        }
    }

    public func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
        var detectedProvider: ColabWebhookProvider?
        if kind == .larkWebhookURL {
            switch ColabLarkWebhookURLValidator.validateAnySupportedProvider(value) {
            case .success(let matched):
                detectedProvider = matched.provider
            case .failure(let err):
                throw ComputeBackendError.backendFailure(code: "lark_webhook_invalid_url:\(err.localizedDescription)")
            }
        }
        let key = Self.secretKey(for: kind)
        let resolvedProvider = detectedProvider
        let metadata = try await mapSecretErrors(defaultCode: "secret_save_failed") {
            try await secretStore.setToken(value, for: key)
            let preview = (try await secretStore.tokenAsync(for: key)).flatMap { $0.isEmpty ? nil : ComputeSecretStore.maskSecret($0) }
            logInfo("Updated compute secret metadata for \(kind.rawValue)")
            return ComputeSecretMetadata(kind: kind, isPresent: preview != nil, maskedPreview: preview, detectedWebhookProvider: resolvedProvider)
        }
        if kind == .huggingFace {
            await hfCatalogClient.clearCache()
        }
        return metadata
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        try await mapSecretErrors(defaultCode: "secret_remove_failed") { try await secretStore.setToken(nil, for: Self.secretKey(for: kind)) }
        if kind == .huggingFace {
            await hfCatalogClient.clearCache()
        }
        logInfo("Removed compute secret for \(kind.rawValue)")
    }

    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        await hfCatalogClient.fetchModelMetadata(repoID: repoID, proxyConfig: proxyConfigProvider(), hfToken: try? await secretStore.tokenAsync(for: .huggingFaceToken))
    }

    public func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        do {
            return try await hfCatalogClient.searchGGUFModels(query: query, proxyConfig: proxyConfigProvider(), hfToken: try? await secretStore.tokenAsync(for: .huggingFaceToken), limit: limit)
                .map(Self.mapHFSearchResult)
        } catch { throw Self.mapHFSearchError(error) }
    }

    public func browseHFModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) async throws -> [ComputeHFModelSearchItem] {
        do {
            return try await hfCatalogClient.browseModels(
                recipe: recipe,
                category: category,
                sort: sort,
                query: query,
                proxyConfig: proxyConfigProvider(),
                hfToken: try? await secretStore.tokenAsync(for: .huggingFaceToken),
                limit: limit
            ).map(Self.mapHFSearchResult)
        } catch { throw Self.mapHFSearchError(error) }
    }

    private static func mapHFSearchResult(_ r: HuggingFaceCatalogClient.HFModelSearchResult) -> ComputeHFModelSearchItem {
        ComputeHFModelSearchItem(
            repoID: r.repoID,
            downloads: r.downloads,
            likes: r.likes,
            isGated: r.isGated,
            pipelineTag: r.pipelineTag,
            trendingScore: r.trendingScore,
            architecture: r.architecture,
            contextLength: r.contextLength,
            tags: r.tags,
            lastModified: r.lastModified
        )
    }

    private static func mapHFSearchError(_ error: any Error) -> ComputeBackendError {
        if error is CancellationError { return .cancelled }
        if let err = error as? ComputeBackendError { return err }
        if let err = error as? HTTPClientError {
            switch err {
            case .invalidProxyConfiguration: return .proxyOffline
            case .networkFailed(let d):
                if d.contains("-999") { return .cancelled }
                if d.contains("HTTP 429") { return .backendFailure(code: "hf_rate_limited_429") }
                return .proxyOffline
            default: return .backendFailure(code: "hf_search_failed")
            }
        }
        return .backendFailure(code: "hf_search_failed")
    }

    // MARK: - Toolchain Self-Checks & Preflight Items

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        try await inspectToolchain(requiresPySocks: requiresPySocks, forceRefresh: false)
    }

    public func inspectToolchain(requiresPySocks: Bool, forceRefresh: Bool) async throws -> ComputeToolchainReport {
        triggerStartupHistoryScrubIfNeeded()
        healStaleCustomColabPath()
        let proxyConfig = proxyConfigProvider()
        let needPySocks = requiresPySocks || (proxyConfig.usesExternalProxy && !proxyConfig.supportsHTTPProxy)
        let sig = "\(proxyConfig.routingMode.rawValue)|\(proxyConfig.portMode.rawValue)|\(customColabPathBox.withLock { $0 } ?? "")"
        if !forceRefresh, toolchainCacheTTL > .zero {
            let now = ContinuousClock.now
            if let hit = toolchainCacheLock.withLock({ st -> ComputeToolchainReport? in
                guard let r = st.report, let at = st.cachedAt, now - at < toolchainCacheTTL, st.routingSignature == sig,
                      (!needPySocks || st.requiresPySocks || r.hasPySocks), Self.isHealthyForCacheReuse(r, requiresPySocks: needPySocks) else { return nil }
                return r
            }) { return hit }
        }
        if forceRefresh {
            await toolchainResolver.invalidateCache()
        }
        async let sshProbe = cliRunner.inspectSSHKeyStatus()
        let snapshot = await resolveToolchainSnapshot()
        async let verProbe: String? = {
            if let v = snapshot.colabCLIVersion { return v }
            return snapshot.colabExecutableURL != nil ? await cliRunner.probeColabVersion() : nil
        }()
        async let krProbe: (available: Bool, timedOut: Bool) = {
            guard snapshot.cliPythonURL != nil else { return (false, false) }
            switch await slotCoordinator.probeKeyringStatus() {
            case .status(let st): return (!st.legacyTokenFilePresent && !st.hasPendingBackup, false)
            case .timedOut: return (false, true)
            case .unavailable: return (false, false)
            }
        }()
        let (sshStatus, version, keyring) = await (sshProbe, verProbe, krProbe)
        if needPySocks && !snapshot.pySocksAvailable { logWarning("PySocks unavailable while SOCKS5-only routing is active") }
        if keyring.timedOut { logWarning("Keyring probe timed out (a macOS Keychain access prompt may be waiting)") }
        let compatibility = ColabToolchainCompatibility.evaluate(
            hasExecutable: snapshot.colabExecutableURL != nil, hasPython: snapshot.cliPythonURL != nil, version: version,
            missingSymbols: snapshot.missingSymbols, hasPySocks: snapshot.pySocksAvailable, requiresPySocks: needPySocks
        )
        let report = ComputeToolchainReport(
            colabExecutablePath: snapshot.colabExecutableURL?.path, cliPythonPath: snapshot.cliPythonURL?.path,
            colabVersion: version, hasPySocks: snapshot.pySocksAvailable,
            cloudflaredPath: nil, sshKeyStatus: sshStatus, isKeyringAvailable: keyring.available,
            missingBridgeSymbols: snapshot.missingSymbols, installSource: snapshot.installSource, isKeyringTimedOut: keyring.timedOut,
            uvExecutablePath: snapshot.uvExecutableURL?.path, uvVersion: snapshot.uvVersion, compatibility: compatibility
        )
        toolchainCacheLock.withLock { st in
            st = (toolchainCacheTTL > .zero && Self.isHealthyForCacheReuse(report, requiresPySocks: needPySocks))
                ? CachedToolchainReportState(report: report, cachedAt: ContinuousClock.now, requiresPySocks: needPySocks, routingSignature: sig)
                : CachedToolchainReportState()
        }
        return report
    }

    public func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus {
        await withTaskGroup(of: ComputeCheckStatus.self) { group in
            group.addTask { [self] in
                switch item {
                case .account: return await self.checkAccount(accountID: accountID)
                case .hfToken: return await self.checkHFToken()
                case .sshKey: return await self.checkSSHKey()
                case .proxy: return await self.checkProxy(requiresPySocks: requiresPySocks)
                case .cliToolchain: return await self.checkCLIToolchain(requiresPySocks: requiresPySocks)
                case .keyring: return await self.checkKeyring()
                }
            }
            group.addTask { [checkTimeout] in try? await Task.sleep(for: checkTimeout); return Task.isCancelled ? .unchecked : .failed(.timeout) }
            let first = await group.next() ?? .failed(.timeout)
            group.cancelAll()
            return first
        }
    }

    // MARK: - Toolchain Lifecycle

    public func invalidateToolchainCache() async {
        toolchainCacheLock.withLock { $0 = CachedToolchainReportState() }
        await toolchainResolver.invalidateCache()
    }

    /// Takes effect immediately: the next resolve (including slot/runner providers) sees the new path.
    public func updateCustomColabPath(_ path: String?) async {
        customColabPathBox.withLock { $0 = Self.normalizedCustomPath(path) }
        await invalidateToolchainCache()
    }

    public func purgeAllAccountsAndKeychain() async throws {
        await cliRunner.resetAssignWorkerPool()
        try await slotCoordinator.purgeAllAccountsAndKeychain()
        await invalidateToolchainCache()
    }

    /// Drains the resident assign worker and local subprocesses, then drops cached toolchain state so nothing keeps
    /// executing (or trusting) the interpreter that is about to be replaced.
    public func prepareToolchainMutation() async {
        await shutdownLocalSubprocessesOnly()
        await slotCoordinator.invalidateActiveSlotVerification()
        await invalidateToolchainCache()
    }

    /// The effective user-chosen CLI path (after any stale-path self-heal) so the App can persist/clear it in sync.
    public func currentCustomColabPath() async -> String? {
        healStaleCustomColabPath()
        return customColabPathBox.withLock { $0 }
    }

    public func shutdownLocalSubprocessesOnly() async {
        logInfo("Shutting down local compute subprocesses only (preserving remote Colab VMs)")
        await cliRunner.shutdownLocalSubprocessesOnly()
    }

    // MARK: - Preflight Check Implementations

    private func checkAccount(accountID: String?) async -> ComputeCheckStatus {
        guard let accounts = try? await slotCoordinator.listAccounts() else { return .failed(.unavailable) }
        let target = (accountID?.isEmpty == false) ? accounts.first { $0.id == accountID } : (accounts.first { $0.isActive } ?? accounts.first)
        guard let target else { return .failed(.missing) }
        if target.isExpired { return .failed(.expired) }
        do { _ = try await cliRunner.fetchUsage(accountID: target.id); return .passed }
        catch let err as ComputeBackendError {
            switch err {
            case .oauthAuthorizationRequired, .oauthRejected, .oauthTimedOut: return .failed(.expired)
            case .keyringUnavailable: return .failed(.locked)
            case .activeAccountNotAdopted: return .failed(.notAdopted)
            case .legacyTokenFileConflict: return .failed(.invalid)
            case .socks5MissingPySocks: return .failed(.missingPySocks)
            case .proxyOffline: return .failed(.offline)
            default: return .failed(.unavailable)
            }
        } catch { return .failed(.unavailable) }
    }

    private func checkHFToken() async -> ComputeCheckStatus {
        guard let token = try? await secretStore.tokenAsync(for: .huggingFaceToken),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .failed(.missing) }
        return await hfCatalogClient.verifyToken(token, proxyConfig: proxyConfigProvider())
    }

    private func checkSSHKey() async -> ComputeCheckStatus {
        switch await cliRunner.inspectSSHKeyStatus() {
        case .ed25519Ready, .ecdsaReady: return .passed
        case .rsaOnly: return .failed(.rsaOnlyKey)
        case .missing: return .failed(.missing)
        }
    }

    private func checkProxy(requiresPySocks: Bool) async -> ComputeCheckStatus {
        let config = proxyConfigProvider()
        if config.routingMode == .direct { return .passed }
        guard (await proxyProber(config)).isHealthy else { return .failed(.offline) }
        if requiresPySocks || !config.supportsHTTPProxy, !(await resolveToolchainSnapshot()).pySocksAvailable { return .failed(.missingPySocks) }
        return .passed
    }

    private func checkCLIToolchain(requiresPySocks: Bool) async -> ComputeCheckStatus {
        healStaleCustomColabPath()
        let snapshot = await resolveToolchainSnapshot()
        let config = proxyConfigProvider()
        let needPySocks = requiresPySocks || (config.usesExternalProxy && !config.supportsHTTPProxy)
        let version: String? = if let v = snapshot.colabCLIVersion { v } else if snapshot.colabExecutableURL != nil { await cliRunner.probeColabVersion() } else { nil }
        switch ColabToolchainCompatibility.evaluate(
            hasExecutable: snapshot.colabExecutableURL != nil, hasPython: snapshot.cliPythonURL != nil, version: version,
            missingSymbols: snapshot.missingSymbols, hasPySocks: snapshot.pySocksAvailable, requiresPySocks: needPySocks
        ) {
        case .notInstalled, .brokenPython: return .failed(.unavailable)
        case .incompatible: return .failed(.invalid)
        case .missingPySocks: return .failed(.missingPySocks)
        case .compatible, .compatibleUnverified, .updateAvailable: return .passed
        }
    }

    private func checkKeyring() async -> ComputeCheckStatus {
        do {
            let status = try await slotCoordinator.inspectKeyringStatus()
            return status.legacyTokenFilePresent ? .failed(.invalid) : (status.hasPendingBackup ? .failed(.locked) : .passed)
        } catch let err as ComputeBackendError {
            switch err {
            case .legacyTokenFileConflict: return .failed(.invalid)
            case .toolchainMissing: return .failed(.unavailable)
            default: return .failed(.locked)
            }
        } catch { return .failed(.locked) }
    }

    // MARK: - Internal Helpers

    private func withToolchainInvalidation<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch let err as ComputeBackendError {
            switch err {
            case .toolchainMissing, .socks5MissingPySocks, .keyringUnavailable: toolchainCacheLock.withLock { $0 = CachedToolchainReportState() }
            default: break
            }
            throw err
        }
    }

    private static func isHealthyForCacheReuse(_ r: ComputeToolchainReport, requiresPySocks: Bool) -> Bool {
        guard let c = r.colabExecutablePath, let p = r.cliPythonPath, r.isKeyringAvailable,
              r.isColabCLIReady, r.sshKeyStatus == .ed25519Ready || r.sshKeyStatus == .ecdsaReady, !requiresPySocks || r.hasPySocks,
              FileManager.default.isExecutableFile(atPath: c), FileManager.default.isExecutableFile(atPath: p) else { return false }
        return true
    }

    private func triggerStartupHistoryScrubIfNeeded(preloadedPayload: ComputeSecretsPayload? = nil) {
        let shouldRun = startupHistoryScrubLock.withLock { done -> Bool in guard !done else { return false }; done = true; return true }
        guard shouldRun else { return }
        if let preloadedPayload, Self.extractNonEmptySecrets(from: preloadedPayload).isEmpty { return }
        let home = homeDirectoryURL, store = secretStore, lc = logCenter, cat = logCategory
        Task.detached(priority: .utility) {
            let loaded: ComputeSecretsPayload? = if let preloadedPayload { preloadedPayload } else { try? await store.loadAsync() }
            guard let payload = loaded else { return }
            let secrets = Self.extractNonEmptySecrets(from: payload)
            guard !secrets.isEmpty else { return }
            let count = ColabHistoryRedactor.scrubAllHistoryFiles(homeDirectory: home, secrets: secrets) {
                Self.logger.warning("Startup history scrub encountered file error: \($0.localizedDescription, privacy: .public)")
            }
            if count > 0 {
                let msg = "Scrubbed \(count) residual secret occurrence(s) from Colab CLI history on startup"
                Self.logger.info("\(msg, privacy: .public)"); lc?.info(category: cat, source: "Compute", msg)
            }
        }
    }

    private static func extractNonEmptySecrets(from payload: ComputeSecretsPayload) -> [String] {
        ComputeSecretKey.allCases.compactMap { payload.token(for: $0).flatMap { $0.isEmpty ? nil : $0 } }
    }

    private func resolveToolchainSnapshot() async -> ColabToolchainSnapshot {
        await toolchainResolver.resolve(customColabPath: customColabPathBox.withLock { $0 }, environment: baseEnvironmentProvider())
    }

    /// A custom path whose file vanished (deleted/moved) would otherwise pin the resolver to "not installed" forever,
    /// even after a reinstall into the standard location; clear it so normal discovery resumes.
    private func healStaleCustomColabPath() {
        guard let path = customColabPathBox.withLock({ $0 }) else { return }
        let expanded = (path as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        let usable = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && !isDir.boolValue && FileManager.default.isExecutableFile(atPath: expanded)
        guard !usable else { return }
        customColabPathBox.withLock { if $0 == path { $0 = nil } }
        toolchainCacheLock.withLock { $0 = CachedToolchainReportState() }
        logWarning("Cleared stale custom colab path (file is no longer executable)")
    }

    private static func normalizedCustomPath(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }

    private func mapSecretErrors<T>(defaultCode: String, _ body: () async throws -> T) async throws -> T {
        do { return try await body() }
        catch let err as ComputeBackendError { throw err }
        catch let err as ComputeSecretStoreError {
            switch err {
            case .invalidSecretControlCharacters: throw ComputeBackendError.backendFailure(code: "secret_invalid_characters")
            case .invalidSessionName: throw ComputeBackendError.backendFailure(code: "invalid_session_name")
            case .corruptSecretsFile: throw ComputeBackendError.backendFailure(code: "secret_store_corrupt")
            case .persistenceFailed: throw ComputeBackendError.backendFailure(code: defaultCode)
            }
        } catch { throw ComputeBackendError.backendFailure(code: defaultCode) }
    }

    private static func secretKey(for kind: ComputeSecretKind) -> ComputeSecretKey {
        switch kind {
        case .huggingFace: return .huggingFaceToken
        case .cloudflareTunnel: return .cloudflareTunnelToken
        case .larkWebhookURL: return .larkWebhookURL
        case .larkWebhookSecret: return .larkWebhookSecret
        }
    }

    private func logInfo(_ m: String) { Self.logger.info("\(m, privacy: .public)"); logCenter?.info(category: logCategory, source: "Compute", m) }
    private func logWarning(_ m: String) { Self.logger.warning("\(m, privacy: .public)"); logCenter?.warning(category: logCategory, source: "Compute", m) }
}
