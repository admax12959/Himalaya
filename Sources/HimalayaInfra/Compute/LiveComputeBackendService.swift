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

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "LiveComputeBackendService")

    public let appSupportPaths: AppSupportPaths
    public let slotCoordinator: ColabSlotCoordinator
    public let cliRunner: any ColabCLIRunning
    public let secretStore: ComputeSecretStore
    public let hfCatalogClient: HuggingFaceCatalogClient

    private let proxyConfigProvider: @Sendable () -> ProxyConfig
    private let toolchainResolver: ColabToolchainResolver
    private let proxyProber: ProxyProber
    private let baseEnvironmentProvider: @Sendable () -> [String: String]
    private let customColabPath: String?
    private let customCloudflaredPath: String?
    private let checkTimeout: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    public init(
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig,
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .app,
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
        tunnelStartupGracePeriod: Duration = .seconds(8)
    ) {
        self.proxyConfigProvider = proxyConfigProvider
        self.logCenter = logCenter
        self.logCategory = logCategory
        self.appSupportPaths = appSupportPaths
        self.toolchainResolver = toolchainResolver
        self.hfCatalogClient = hfCatalogClient
        self.baseEnvironmentProvider = baseEnvironmentProvider
        self.customColabPath = customColabPath
        self.customCloudflaredPath = customCloudflaredPath
        self.checkTimeout = checkTimeout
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
        try await cliRunner.fetchUsage(accountID: accountID)
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        try await cliRunner.listServerSessions(accountID: accountID)
    }

    // MARK: - Runtime Allocation, External Adoption & Verified Teardown

    public func allocateSession(
        request: ComputeAllocationRequest
    ) async throws -> ComputeAllocationResult {
        try await cliRunner.allocateSession(request: request)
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
        try await cliRunner.bootstrapWorkload(
            accountID: accountID,
            sessionName: sessionName,
            config: config,
            onProgress: onProgress
        )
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

    // MARK: - Local SSH Forwarding & Optional Public Exposure

    public func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle {
        try await cliRunner.openLocalTunnel(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort
        )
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
        try await cliRunner.openCloudflareExposure(
            accountID: accountID,
            sessionName: sessionName,
            remotePort: remotePort,
            exposureMinutes: exposureMinutes
        )
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        await cliRunner.closeCloudflareExposure(accountID: accountID, sessionName: sessionName)
    }

    // MARK: - App-Private Secrets & Local SSH Keys

    public func loadSecretMetadata() async throws -> [ComputeSecretMetadata] {
        var list: [ComputeSecretMetadata] = []
        for kind in ComputeSecretKind.allCases {
            let key = Self.secretKey(for: kind)
            let preview = try secretStore.maskedPreview(for: key)
            list.append(
                ComputeSecretMetadata(
                    kind: kind,
                    isPresent: preview != nil,
                    maskedPreview: preview
                )
            )
        }
        return list
    }

    public func saveSecret(
        kind: ComputeSecretKind,
        value: String
    ) async throws -> ComputeSecretMetadata {
        let key = Self.secretKey(for: kind)
        do {
            try await secretStore.setToken(value, for: key)
        } catch {
            throw ComputeBackendError.backendFailure(code: "secret_save_failed")
        }
        let preview = try secretStore.maskedPreview(for: key)
        logInfo("Updated compute secret metadata for \(kind.rawValue)")
        return ComputeSecretMetadata(
            kind: kind,
            isPresent: preview != nil,
            maskedPreview: preview
        )
    }

    public func removeSecret(kind: ComputeSecretKind) async throws {
        let key = Self.secretKey(for: kind)
        do {
            try await secretStore.setToken(nil, for: key)
        } catch {
            throw ComputeBackendError.backendFailure(code: "secret_remove_failed")
        }
        logInfo("Removed compute secret for \(kind.rawValue)")
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        try await cliRunner.ensureEd25519SSHKey(regenerate: regenerate)
    }

    // MARK: - Hugging Face Metadata & Toolchain Self-Checks

    public func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
        let proxyConfig = proxyConfigProvider()
        let hfToken = try? secretStore.token(for: .huggingFaceToken)
        return await hfCatalogClient.fetchModelMetadata(
            repoID: repoID,
            proxyConfig: proxyConfig,
            hfToken: hfToken
        )
    }

    public func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
        let snapshot = await resolveToolchainSnapshot()
        let sshStatus = await cliRunner.inspectSSHKeyStatus()
        let version = snapshot.colabExecutableURL != nil ? await cliRunner.probeColabVersion() : nil

        let keyringAvailable: Bool
        if snapshot.cliPythonURL != nil {
            if let status = try? await slotCoordinator.inspectKeyringStatus() {
                keyringAvailable = !status.legacyTokenFilePresent
            } else {
                keyringAvailable = false
            }
        } else {
            keyringAvailable = false
        }

        let proxyConfig = proxyConfigProvider()
        if (requiresPySocks || (proxyConfig.usesExternalProxy && !proxyConfig.supportsHTTPProxy))
            && !snapshot.pySocksAvailable
        {
            logWarning("PySocks unavailable while SOCKS5-only routing is active")
        }

        return ComputeToolchainReport(
            colabExecutablePath: snapshot.colabExecutableURL?.path,
            cliPythonPath: snapshot.cliPythonURL?.path,
            colabVersion: version,
            hasPySocks: snapshot.pySocksAvailable,
            cloudflaredPath: snapshot.cloudflaredURL?.path,
            sshKeyStatus: sshStatus,
            isKeyringAvailable: keyringAvailable
        )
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
                return self.checkCFToken()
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
        guard let token = try? secretStore.token(for: .huggingFaceToken),
              !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .failed(.missing)
        }
        return await hfCatalogClient.verifyToken(token, proxyConfig: proxyConfigProvider())
    }

    private func checkCFToken() -> ComputeCheckStatus {
        guard let token = try? secretStore.token(for: .cloudflareTunnelToken),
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
                return .failed(.timeout)
            }
            let first = await group.next() ?? .failed(.timeout)
            group.cancelAll()
            return first
        }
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
