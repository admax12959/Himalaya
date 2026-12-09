public import Foundation
public import HimalayaCore
import os

/// Live production implementation of `ComputeBackendService` composing:
/// - `ColabSlotCoordinator` (single-slot global keyring serialization + per-account `--config` isolation)
/// - `ColabCLIRunner` (proxy-sanitized CLI, FD-3 OpenSSH tunnel, Drive mount bridge, dual-side secret redaction)
/// - `ComputeSecretStore` (`AtomicFileStore` `0o600` + `FIFOPersistenceQueue`, zero Keychain APIs)
/// - `HuggingFaceCatalogClient` (`ProxyAwareHTTPClient` with `allowFailover = false`)
/// - `ColabToolchainResolver` (strictly non-billing CLI / Python / PySocks probe)
///
/// Thread safety: all mutable state is strictly isolated inside actors (`ColabSlotCoordinator`,
/// `ColabCLIRunner`) or `FIFOPersistenceQueue` (`ComputeSecretStore`).
public final class LiveComputeBackendService: ComputeBackendService, @unchecked Sendable {
    public typealias ProxyProber = @Sendable (ProxyConfig) async -> ProxyHealthReport

    private struct StartupHistoryScrubState: Sendable {
        var hasScrubbedResidualHistoryOnStartup: Bool = false
    }

    private struct CachedToolchainReportState: Sendable {
        var report: ComputeToolchainReport?
        var cachedAt: ContinuousClock.Instant?
        var requiresPySocks: Bool = false
        var routingSignature: String = ""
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
    private let customColabPath: String?
    private let customCloudflaredPath: String?
    private let checkTimeout: Duration
    private let toolchainCacheTTL: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory
    private let startupHistoryScrubLock = OSAllocatedUnfairLock(initialState: StartupHistoryScrubState())
    private let toolchainCacheLock = OSAllocatedUnfairLock(initialState: CachedToolchainReportState())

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
        customCloudflaredPath: String? = nil,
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
        self.homeDirectoryURL = homeDirectoryURL
        self.toolchainResolver = toolchainResolver
        self.hfCatalogClient = hfCatalogClient
        self.baseEnvironmentProvider = baseEnvironmentProvider
        self.customColabPath = customColabPath
        self.customCloudflaredPath = customCloudflaredPath
        self.checkTimeout = checkTimeout
        self.toolchainCacheTTL = max(.zero, toolchainCacheTTL)
        self.proxyProber = proxyProber ?? { config in
            await ProxyHealthProbe.probe(config: config, timeoutMs: 2_500)
        }

        let resolvedSecretStore = secretStore ?? ComputeSecretStore(paths: appSupportPaths)
        self.secretStore = resolvedSecretStore

        let toolchainProvider: @Sendable () async -> ColabToolchainSnapshot = {
            await toolchainResolver.resolve(
                customColabPath: customColabPath,
                customCloudflaredPath: customCloudflaredPath,
                environment: baseEnvironmentProvider()
            )
        }

        let resolvedCoordinator = slotCoordinator ?? ColabSlotCoordinator(
            paths: appSupportPaths,
            proxyConfigProvider: proxyConfigProvider,
            toolchainProvider: toolchainProvider,
            baseEnvironmentProvider: baseEnvironmentProvider,
            homeDirectoryURL: homeDirectoryURL,
            logCenter: logCenter,
            logCategory: logCategory
        )
        self.slotCoordinator = resolvedCoordinator

        self.cliRunner = cliRunner ?? ColabCLIRunner(
            paths: appSupportPaths,
            slotCoordinator: resolvedCoordinator,
            secretStore: resolvedSecretStore,
            proxyConfigProvider: proxyConfigProvider,
            toolchainProvider: toolchainProvider,
            baseEnvironmentProvider: baseEnvironmentProvider,
            homeDirectoryURL: homeDirectoryURL,
            sshExecutableURL: sshExecutableURL,
            sshKeygenExecutableURL: sshKeygenExecutableURL,
            stopVerificationTimeout: stopVerificationTimeout,
            stopVerificationPollInterval: stopVerificationPollInterval,
            tunnelStartupGracePeriod: tunnelStartupGracePeriod,
            logCenter: logCenter,
            logCategory: logCategory
        )
    }

    // MARK: - Accounts & OAuth

    public func listAccounts() async throws -> [ComputeAccountSummary] {
        try await slotCoordinator.listAccounts()
    }

    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? {
        try await slotCoordinator.adoptActiveKeyringAccount()
    }

    public func beginAccountAuthorization(
        reauthorizingAccountID: String?
    ) async throws -> ComputeOAuthBeginResult {
        try await slotCoordinator.beginAccountAuthorization(reauthorizingAccountID: reauthorizingAccountID)
    }

    public func completeAccountAuthorization(
        authorizationCode: String,
        reauthorizingAccountID: String?
    ) async throws -> ComputeAccountSummary {
        try await slotCoordinator.completeAccountAuthorization(
            authorizationCode: authorizationCode,
            reauthorizingAccountID: reauthorizingAccountID
        )
    }

    public func cancelAccountAuthorization() async {
        await slotCoordinator.cancelAccountAuthorization()
    }

    public func switchActiveAccount(accountID: String) async throws {
        try await slotCoordinator.switchActiveAccount(accountID: accountID)
    }

    public func removeAccount(accountID: String) async throws {
        try await slotCoordinator.removeAccount(accountID: accountID)
    }

    // MARK: - Usage & Remote Sessions

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        do {
            return try await cliRunner.fetchUsage(accountID: accountID)
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        do {
            return try await cliRunner.listServerSessions(accountID: accountID)
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    // MARK: - Runtime Allocation, External Adoption & Verified Teardown

    public func allocateSession(
        request: ComputeAllocationRequest
    ) async throws -> ComputeAllocationResult {
        do {
            return try await cliRunner.allocateSession(request: request)
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    public func adoptExternalSession(
        accountID: String,
        endpoint: String
    ) async throws -> String {
        try await cliRunner.adoptExternalSession(accountID: accountID, endpoint: endpoint)
    }

    public func releaseAdoptedExternalBinding(
        accountID: String,
        endpoint: String
    ) async {
        await cliRunner.releaseAdoptedExternalBinding(accountID: accountID, endpoint: endpoint)
    }

    public func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool
    ) async throws -> ComputeStopVerificationResult {
        try await cliRunner.stopAndVerifySession(
            accountID: accountID,
            endpoint: endpoint,
            sessionName: sessionName,
            saveToDrive: saveToDrive
        )
    }

    // MARK: - Google Drive Consent & Verification

    public func requestDriveMount(
        accountID: String,
        sessionName: String
    ) async throws -> ComputeDriveMountChallenge {
        try await cliRunner.requestDriveMount(accountID: accountID, sessionName: sessionName)
    }

    public func confirmDriveMountAndVerify(
        accountID: String,
        sessionName: String
    ) async throws -> ComputeDriveMountResult {
        try await cliRunner.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName)
    }

    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {
        await cliRunner.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
    }

    // MARK: - Remote Workload Bootstrap & Watchdog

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
            preserveWatchdogDeadline: false,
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
        do {
            try await cliRunner.bootstrapWorkload(
                accountID: accountID,
                sessionName: sessionName,
                config: config,
                maxRunMinutesOverride: maxRunMinutesOverride,
                preserveWatchdogDeadline: preserveWatchdogDeadline,
                onProgress: onProgress
            )
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    public func extendWatchdogDeadline(
        accountID: String,
        sessionName: String,
        additionalSeconds: Int
    ) async throws {
        try await cliRunner.extendWatchdogDeadline(
            accountID: accountID,
            sessionName: sessionName,
            additionalSeconds: additionalSeconds
        )
    }

    public func sendKernelHeartbeat(
        accountID: String,
        sessionName: String,
        endpoint: String
    ) async throws -> ComputeKernelHeartbeatResult {
        try await cliRunner.sendKernelHeartbeat(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: endpoint
        )
    }

    public func syncRemoteArtifacts(
        request: ComputeArtifactSyncRequest
    ) async throws -> ComputeArtifactSyncResult {
        try await cliRunner.syncRemoteArtifacts(request: request)
    }

    // MARK: - Local SSH Forwarding & Optional Public Exposure

    public func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle {
        do {
            return try await cliRunner.openLocalTunnel(
                accountID: accountID,
                sessionName: sessionName,
                endpoint: endpoint,
                localPort: localPort,
                remotePort: remotePort
            )
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    public func closeLocalTunnel(endpoint: String) async {
        await cliRunner.closeLocalTunnel(endpoint: endpoint)
    }

    public func isLocalTunnelAlive(endpoint: String) async -> Bool {
        await cliRunner.isLocalTunnelAlive(endpoint: endpoint)
    }

    public func openCloudflareExposure(
        accountID: String,
        sessionName: String,
        remotePort: Int,
        exposureMinutes: Int
    ) async throws -> ComputePublicExposureHandle {
        do {
            return try await cliRunner.openCloudflareExposure(
                accountID: accountID,
                sessionName: sessionName,
                remotePort: remotePort,
                exposureMinutes: exposureMinutes
            )
        } catch let error as ComputeBackendError {
            invalidateToolchainCacheIfNeeded(for: error)
            throw error
        }
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        await cliRunner.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
    }

    // MARK: - App-Private Secrets & Local SSH Keys

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        do {
            let payload = try await secretStore.loadAsync()
            triggerStartupHistoryScrubIfNeeded(preloadedPayload: payload)
            return ComputeSecretKind.allCases.map { kind in
                let key = Self.secretKey(for: kind)
                let raw = payload.token(for: key)
                let preview: String? = if let raw, !raw.isEmpty {
                    ComputeSecretStore.maskSecret(raw)
                } else {
                    nil
                }
                return ComputeSecretMetadata(
                    kind: kind,
                    isPresent: preview != nil,
                    maskedPreview: preview
                )
            }
        } catch let error as ComputeBackendError {
            throw error
        } catch {
            throw Self.mapSecretStoreError(error, defaultCode: "secret_load_failed")
        }
    }

    public func saveSecret(
        kind: ComputeSecretKind,
        value: String
    ) async throws -> ComputeSecretMetadata {
        let key = Self.secretKey(for: kind)
        do {
            try await secretStore.setToken(value, for: key)
            let raw = try await secretStore.tokenAsync(for: key)
            let preview: String? = if let raw, !raw.isEmpty {
                ComputeSecretStore.maskSecret(raw)
            } else {
                nil
            }
            logInfo("Updated compute secret metadata for \(kind.rawValue)")
            return ComputeSecretMetadata(
                kind: kind,
                isPresent: preview != nil,
                maskedPreview: preview
            )
        } catch let error as ComputeBackendError {
            throw error
        } catch {
            throw Self.mapSecretStoreError(error, defaultCode: "secret_save_failed")
        }
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        let key = Self.secretKey(for: kind)
        do {
            try await secretStore.setToken(nil, for: key)
        } catch let error as ComputeBackendError {
            throw error
        } catch {
            throw Self.mapSecretStoreError(error, defaultCode: "secret_remove_failed")
        }
        logInfo("Removed compute secret for \(kind.rawValue)")
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        try await cliRunner.ensureEd25519SSHKey(regenerate: regenerate)
    }

    // MARK: - Hugging Face Metadata, Live GGUF Search & Toolchain Self-Checks

    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        let proxyConfig = proxyConfigProvider()
        let hfToken = try? await secretStore.tokenAsync(for: .huggingFaceToken)
        return await hfCatalogClient.fetchModelMetadata(
            repoID: repoID,
            proxyConfig: proxyConfig,
            hfToken: hfToken
        )
    }

    public func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] {
        let proxyConfig = proxyConfigProvider()
        let hfToken = try? await secretStore.tokenAsync(for: .huggingFaceToken)
        do {
            let items = try await hfCatalogClient.searchGGUFModels(
                query: query,
                proxyConfig: proxyConfig,
                hfToken: hfToken,
                limit: limit
            )
            return items.map { item in
                ComputeHFModelSearchItem(
                    repoID: item.repoID,
                    downloads: item.downloads,
                    likes: item.likes,
                    isGated: item.isGated
                )
            }
        } catch is CancellationError {
            throw ComputeBackendError.cancelled
        } catch let error as ComputeBackendError {
            throw error
        } catch let error as HTTPClientError {
            switch error {
            case .invalidProxyConfiguration:
                throw ComputeBackendError.proxyOffline
            case .networkFailed(let detail):
                if detail.contains("-999") {
                    throw ComputeBackendError.cancelled
                }
                throw ComputeBackendError.proxyOffline
            default:
                throw ComputeBackendError.backendFailure(code: "hf_search_failed")
            }
        } catch {
            throw ComputeBackendError.backendFailure(code: "hf_search_failed")
        }
    }

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        try await inspectToolchain(requiresPySocks: requiresPySocks, forceRefresh: false)
    }

    public func inspectToolchain(
        requiresPySocks: Bool,
        forceRefresh: Bool
    ) async throws -> ComputeToolchainReport {
        triggerStartupHistoryScrubIfNeeded()
        let proxyConfig = proxyConfigProvider()
        let effectiveRequiresPySocks = requiresPySocks
            || (proxyConfig.usesExternalProxy && !proxyConfig.supportsHTTPProxy)
        let routingSignature = "\(proxyConfig.routingMode.rawValue)|\(proxyConfig.portMode.rawValue)|\(customColabPath ?? "")|\(customCloudflaredPath ?? "")"

        if !forceRefresh, toolchainCacheTTL > .zero {
            let now = ContinuousClock.now
            let cachedReport: ComputeToolchainReport? = toolchainCacheLock.withLock { state in
                guard let report = state.report,
                      let cachedAt = state.cachedAt,
                      now - cachedAt < toolchainCacheTTL,
                      state.routingSignature == routingSignature,
                      (!effectiveRequiresPySocks || state.requiresPySocks || report.hasPySocks),
                      Self.isHealthyForCacheReuse(report, requiresPySocks: effectiveRequiresPySocks)
                else {
                    return nil
                }
                return report
            }
            if let cachedReport {
                return cachedReport
            }
        }

        await toolchainResolver.invalidateCache()
        async let sshStatusProbe = cliRunner.inspectSSHKeyStatus()
        let snapshot = await resolveToolchainSnapshot()
        async let versionProbe: String? = snapshot.colabExecutableURL != nil
            ? await cliRunner.probeColabVersion()
            : nil
        async let keyringProbe: Bool = {
            guard snapshot.cliPythonURL != nil else { return false }
            guard let status = try? await slotCoordinator.inspectKeyringStatus() else { return false }
            return !status.legacyTokenFilePresent && !status.hasPendingBackup
        }()

        let (sshStatus, version, keyringAvailable) = await (sshStatusProbe, versionProbe, keyringProbe)

        if effectiveRequiresPySocks && !snapshot.pySocksAvailable {
            logWarning("PySocks unavailable while SOCKS5-only routing is active")
        }

        let report = ComputeToolchainReport(
            colabExecutablePath: snapshot.colabExecutableURL?.path,
            cliPythonPath: snapshot.cliPythonURL?.path,
            colabVersion: version,
            hasPySocks: snapshot.pySocksAvailable,
            cloudflaredPath: snapshot.cloudflaredURL?.path,
            sshKeyStatus: sshStatus,
            isKeyringAvailable: keyringAvailable
        )
        toolchainCacheLock.withLock { state in
            if toolchainCacheTTL > .zero,
               Self.isHealthyForCacheReuse(report, requiresPySocks: effectiveRequiresPySocks)
            {
                state.report = report
                state.cachedAt = ContinuousClock.now
                state.requiresPySocks = effectiveRequiresPySocks
                state.routingSignature = routingSignature
            } else {
                state = CachedToolchainReportState()
            }
        }
        return report
    }

    public func invalidateToolchainCache() async {
        toolchainCacheLock.withLock { $0 = CachedToolchainReportState() }
        await toolchainResolver.invalidateCache()
    }

    private func invalidateToolchainCacheIfNeeded(for error: ComputeBackendError) {
        switch error {
        case .toolchainMissing, .socks5MissingPySocks, .keyringUnavailable:
            toolchainCacheLock.withLock { $0 = CachedToolchainReportState() }
        default:
            break
        }
    }

    private static func isHealthyForCacheReuse(
        _ report: ComputeToolchainReport,
        requiresPySocks: Bool
    ) -> Bool {
        guard let colabPath = report.colabExecutablePath,
              let pyPath = report.cliPythonPath,
              report.isKeyringAvailable,
              report.sshKeyStatus == .ed25519Ready || report.sshKeyStatus == .ecdsaReady,
              !requiresPySocks || report.hasPySocks,
              FileManager.default.isExecutableFile(atPath: colabPath),
              FileManager.default.isExecutableFile(atPath: pyPath)
        else {
            return false
        }
        return true
    }

    public func runCheckItem(
        _ item: ComputeCheckItemID,
        accountID: String?,
        requiresPySocks: Bool
    ) async -> ComputeCheckStatus {
        await runWithBoundedTimeout(timeout: checkTimeout) { [self] in
            switch item {
            case .account:
                return await self.checkAccount(accountID: accountID)
            case .hfToken:
                return await self.checkHFToken()
            case .cfToken:
                return await self.checkCFToken()
            case .sshKey:
                return await self.checkSSHKey()
            case .proxy:
                return await self.checkProxy(requiresPySocks: requiresPySocks)
            case .cliToolchain:
                return await self.checkCLIToolchain(requiresPySocks: requiresPySocks)
            case .keyring:
                return await self.checkKeyring()
            }
        }
    }

    /// Hook invoked by `applicationWillTerminate`: terminates ONLY local SSH tunnels and local
    /// auxiliary subprocesses (Drive/OAuth helpers). NEVER stops remote billable Colab VMs.
    public func shutdownLocalSubprocessesOnly() async {
        logInfo("Shutting down local compute subprocesses only (preserving remote Colab VMs)")
        await cliRunner.shutdownLocalSubprocessesOnly()
    }

    // MARK: - Individual Preflight Check Implementations (All 7 Items)

    private func checkAccount(accountID: String?) async -> ComputeCheckStatus {
        guard let accounts = try? await slotCoordinator.listAccounts() else {
            return .failed(.unavailable)
        }
        let target: ComputeAccountSummary?
        if let accountID, !accountID.isEmpty {
            target = accounts.first { $0.id == accountID }
        } else {
            target = accounts.first { $0.isActive } ?? accounts.first
        }
        guard let target else {
            return .failed(.missing)
        }
        if target.isExpired {
            return .failed(.expired)
        }

        do {
            _ = try await cliRunner.fetchUsage(accountID: target.id)
            return .passed
        } catch let error as ComputeBackendError {
            switch error {
            case .oauthAuthorizationRequired, .oauthRejected, .oauthTimedOut:
                return .failed(.expired)
            case .keyringUnavailable, .activeAccountNotAdopted:
                return .failed(.locked)
            case .legacyTokenFileConflict:
                return .failed(.invalid)
            case .socks5MissingPySocks:
                return .failed(.missingPySocks)
            case .proxyOffline:
                return .failed(.offline)
            case .toolchainMissing:
                return .failed(.unavailable)
            default:
                return .failed(.unavailable)
            }
        } catch {
            return .failed(.unavailable)
        }
    }

    private func checkHFToken() async -> ComputeCheckStatus {
        guard let token = try? await secretStore.tokenAsync(for: .huggingFaceToken),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .failed(.missing)
        }
        return await hfCatalogClient.verifyToken(token, proxyConfig: proxyConfigProvider())
    }

    private func checkCFToken() async -> ComputeCheckStatus {
        guard let token = try? await secretStore.tokenAsync(for: .cloudflareTunnelToken),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .optionalUnset
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let validChars = trimmed.unicodeScalars.allSatisfy { $0.value >= 0x21 && $0.value <= 0x7E }
        guard validChars, trimmed.count >= 16 else {
            return .failed(.invalid)
        }
        return .passed
    }

    private func checkSSHKey() async -> ComputeCheckStatus {
        switch await cliRunner.inspectSSHKeyStatus() {
        case .ed25519Ready, .ecdsaReady:
            return .passed
        case .rsaOnly:
            return .failed(.rsaOnlyKey)
        case .missing:
            return .failed(.missing)
        }
    }

    private func checkProxy(requiresPySocks: Bool) async -> ComputeCheckStatus {
        let config = proxyConfigProvider()
        if config.routingMode == .direct {
            return .passed
        }
        let report = await proxyProber(config)
        guard report.isHealthy else {
            return .failed(.offline)
        }
        if requiresPySocks || !config.supportsHTTPProxy {
            let snapshot = await resolveToolchainSnapshot()
            if !snapshot.pySocksAvailable {
                return .failed(.missingPySocks)
            }
        }
        return .passed
    }

    private func checkCLIToolchain(requiresPySocks: Bool) async -> ComputeCheckStatus {
        let snapshot = await resolveToolchainSnapshot()
        guard snapshot.isColabReady else {
            return .failed(.unavailable)
        }
        let config = proxyConfigProvider()
        if (requiresPySocks || (config.usesExternalProxy && !config.supportsHTTPProxy)) && !snapshot.pySocksAvailable {
            return .failed(.missingPySocks)
        }
        return .passed
    }

    private func checkKeyring() async -> ComputeCheckStatus {
        do {
            let status = try await slotCoordinator.inspectKeyringStatus()
            if status.legacyTokenFilePresent {
                return .failed(.invalid)
            }
            if status.hasPendingBackup {
                return .failed(.locked)
            }
            return .passed
        } catch let error as ComputeBackendError {
            switch error {
            case .legacyTokenFileConflict:
                return .failed(.invalid)
            case .toolchainMissing:
                return .failed(.unavailable)
            default:
                return .failed(.locked)
            }
        } catch {
            return .failed(.locked)
        }
    }

    // MARK: - Helpers

    private func triggerStartupHistoryScrubIfNeeded(preloadedPayload: ComputeSecretsPayload? = nil) {
        let shouldRun = startupHistoryScrubLock.withLock { state -> Bool in
            guard !state.hasScrubbedResidualHistoryOnStartup else { return false }
            state.hasScrubbedResidualHistoryOnStartup = true
            return true
        }
        guard shouldRun else { return }

        if let preloadedPayload, Self.extractNonEmptySecrets(from: preloadedPayload).isEmpty {
            return
        }

        let capturedHome = homeDirectoryURL
        let capturedSecretStore = secretStore
        let capturedLogCenter = logCenter
        let capturedLogCategory = logCategory
        Task.detached(priority: .utility) {
            let payload: ComputeSecretsPayload? = if let preloadedPayload {
                preloadedPayload
            } else {
                try? await capturedSecretStore.loadAsync()
            }
            guard let payload else { return }
            let secrets = Self.extractNonEmptySecrets(from: payload)
            guard !secrets.isEmpty else { return }
            Self.runStartupHistoryScrub(
                homeDirectory: capturedHome,
                secrets: secrets,
                logCenter: capturedLogCenter,
                logCategory: capturedLogCategory
            )
        }
    }

    private static func runStartupHistoryScrub(
        homeDirectory: URL,
        secrets: [String],
        logCenter: AppLogCenter?,
        logCategory: AppLogCategory
    ) {
        let scrubbedCount = ColabHistoryRedactor.scrubAllHistoryFiles(
            homeDirectory: homeDirectory,
            secrets: secrets
        ) { error in
            logger.warning("Startup history scrub encountered file error: \(error.localizedDescription, privacy: .public)")
        }
        if scrubbedCount > 0 {
            let message = "Scrubbed \(scrubbedCount) residual secret occurrence(s) from Colab CLI history on startup"
            logger.info("\(message, privacy: .public)")
            logCenter?.info(category: logCategory, source: "Compute", message)
        }
    }

    private static func extractNonEmptySecrets(from payload: ComputeSecretsPayload) -> [String] {
        ComputeSecretKey.allCases.compactMap { key in
            guard let value = payload.token(for: key), !value.isEmpty else { return nil }
            return value
        }
    }

    private func resolveToolchainSnapshot() async -> ColabToolchainSnapshot {
        await toolchainResolver.resolve(
            customColabPath: customColabPath,
            customCloudflaredPath: customCloudflaredPath,
            environment: baseEnvironmentProvider()
        )
    }

    private func runWithBoundedTimeout(
        timeout: Duration,
        operation: @escaping @Sendable () async -> ComputeCheckStatus
    ) async -> ComputeCheckStatus {
        await withTaskGroup(of: ComputeCheckStatus.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return Task.isCancelled ? .unchecked : .failed(.timeout)
            }
            let first = await group.next() ?? .failed(.timeout)
            group.cancelAll()
            return first
        }
    }

    private static func mapSecretStoreError(_ error: any Error, defaultCode: String) -> ComputeBackendError {
        if let secretError = error as? ComputeSecretStoreError {
            switch secretError {
            case .invalidSecretControlCharacters:
                return .backendFailure(code: "secret_invalid_characters")
            case .invalidSessionName:
                return .backendFailure(code: "invalid_session_name")
            case .corruptSecretsFile:
                return .backendFailure(code: "secret_store_corrupt")
            case .persistenceFailed:
                return .backendFailure(code: defaultCode)
            }
        }
        return .backendFailure(code: defaultCode)
    }

    private static func secretKey(for kind: ComputeSecretKind) -> ComputeSecretKey {
        switch kind {
        case .huggingFace:
            return .huggingFaceToken
        case .cloudflareTunnel:
            return .cloudflareTunnelToken
        }
    }

    private func logInfo(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        logCenter?.info(category: logCategory, source: "Compute", message)
    }

    private func logWarning(_ message: String) {
        Self.logger.warning("\(message, privacy: .public)")
        logCenter?.warning(category: logCategory, source: "Compute", message)
    }
}
