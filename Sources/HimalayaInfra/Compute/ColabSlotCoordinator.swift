public import Foundation
public import HimalayaCore
import CryptoKit
import Darwin
import os

/// Snapshot returned by `ColabPythonBridgeScripts.keyringSlotBridge status`.
public struct ColabKeyringBridgeStatus: Sendable, Equatable, Hashable {
    public let hasActiveToken: Bool
    public let hasPendingBackup: Bool
    public let legacyTokenFilePresent: Bool

    public init(hasActiveToken: Bool, hasPendingBackup: Bool, legacyTokenFilePresent: Bool) {
        self.hasActiveToken = hasActiveToken
        self.hasPendingBackup = hasPendingBackup
        self.legacyTokenFilePresent = legacyTokenFilePresent
    }
}

/// Result of a non-throwing keyring probe that distinguishes a blocked keychain (ACL prompt pending) from other failures.
public enum ColabKeyringProbeOutcome: Sendable, Equatable {
    case status(ColabKeyringBridgeStatus)
    /// The bridge did not answer in time (typically a macOS Keychain access dialog is waiting).
    case timedOut
    case unavailable
}

private struct ComputeAccountRegistryPayload: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1
    let schemaVersion: Int
    var accounts: [ComputeAccountSummary]
    var updatedAt: Date?

    init(schemaVersion: Int = 1, accounts: [ComputeAccountSummary] = [], updatedAt: Date? = nil) {
        self.schemaVersion = schemaVersion; self.accounts = accounts; self.updatedAt = updatedAt
    }
}

private struct KeyringBridgeResponse: Decodable, Sendable {
    let ok: Bool
    let errorCode: String?
    let errorType: String?
    let httpStatus: Int?
    let hasActiveToken: Bool?
    let hasPendingBackup: Bool?
    let legacyTokenFilePresent: Bool?
    let backedUpPrevious: Bool?
    let restoredPrevious: Bool?
    let accountID: String?
    let syncedOutgoing: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case errorCode = "error_code"
        case errorType = "error_type"
        case httpStatus = "http_status"
        case hasActiveToken = "has_active_token"
        case hasPendingBackup = "has_pending_backup"
        case legacyTokenFilePresent = "legacy_token_file_present"
        case backedUpPrevious = "backed_up_previous"
        case restoredPrevious = "restored_previous"
        case accountID = "account_id"
        case syncedOutgoing = "synced_outgoing"
    }
}

private final class OAuthSessionStreamCollector: @unchecked Sendable {
    private struct OutputState { var stdoutLines: [String] = []; var stderrLines: [String] = [] }
    private let output = OSAllocatedUnfairLock(initialState: OutputState())
    private let urlWaiter = OneShotTimedEventWaiter<URL>()

    func appendLine(_ line: String, isStderr: Bool) {
        output.withLock { if isStderr { $0.stderrLines.append(line) } else { $0.stdoutLines.append(line) } }
        if let url = Self.extractHTTPSURL(from: line) { urlWaiter.succeed(url) }
    }

    func markExited(_ result: StreamingProcessExitResult) {
        let err: ComputeBackendError = result.timedOut ? .oauthTimedOut : (result.cancelled ? .cancelled : .oauthRejected)
        urlWaiter.fail(err)
    }

    func waitForAuthorizationURL(timeout: Duration) async throws -> URL {
        try await urlWaiter.wait(timeout: timeout, timeoutError: { ComputeBackendError.oauthTimedOut }, cancelError: { ComputeBackendError.cancelled })
    }

    func cancelPendingURLWaiter(with error: ComputeBackendError) { urlWaiter.cancelPending(with: error) }

    func collectedOutput() -> (stdout: String, stderr: String) {
        output.withLock { ($0.stdoutLines.joined(separator: "\n"), $0.stderrLines.joined(separator: "\n")) }
    }

    static func extractHTTPSURL(from line: String) -> URL? {
        for rawToken in line.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(rawToken).trimmingCharacters(in: CharacterSet(charactersIn: "\"'<>()[]{},;"))
            if trimmed.lowercased().hasPrefix("https://"),
               let url = URL(string: trimmed),
               url.scheme?.lowercased() == "https",
               let host = url.host, !host.isEmpty
            { return url }
        }
        return nil
    }
}

/// Serializes all operations touching the global single-slot `google-colab-cli` keyring,
/// persists non-secret account metadata via `AtomicFileStore` (`0o600`) + `FIFOPersistenceQueue`,
/// and enforces isolated per-account `--config` state paths (`compute/accounts/<id>/colab-state.json`).
public actor ColabSlotCoordinator {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabSlotCoordinator")
    private static let emailRegex = /[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/

    private struct PendingOAuthSession {
        let sessionToken: String
        let reauthorizingAccountID: String?
        let process: StreamingProcessSession
        let collector: OAuthSessionStreamCollector
        let drainTask: Task<Void, Never>
        let tempConfigDir: URL
        let tempConfigFile: URL
    }

    public nonisolated let paths: AppSupportPaths
    public nonisolated let accountsRegistryURL: URL
    public nonisolated let homeDirectoryURL: URL

    private let persistenceQueue: FIFOPersistenceQueue
    private let proxyConfigProvider: @Sendable () -> ProxyConfig
    private let toolchainProvider: @Sendable () async -> ColabToolchainSnapshot
    private let processRunner: ColabToolchainResolver.ProcessRunner
    private let baseEnvironmentProvider: @Sendable () -> [String: String]
    private let bridgeTimeoutSeconds: Double
    private let oauthURLTimeout: Duration
    private let oauthCompleteTimeout: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    private let slotLock = CancellableAsyncMutex()
    private let registryLock = CancellableAsyncMutex()

    private var cachedAccounts: [ComputeAccountSummary]?
    private var verifiedActiveSlotID: String?
    private var pendingOAuth: PendingOAuthSession?
    private var hasUncommittedBeginAddTransaction = false
    private var inFlightBeginCollector: OAuthSessionStreamCollector?
    private var inFlightBeginProcess: StreamingProcessSession?
    private var lastBridgeCallTimedOut = false
    private var activeLeaseChecker: (@Sendable (String) async -> Bool)?

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig,
        toolchainProvider: @escaping @Sendable () async -> ColabToolchainSnapshot,
        processRunner: @escaping ColabToolchainResolver.ProcessRunner = { executable, arguments, environment, timeout in
            await AsyncProcessRunner.run(executable: executable, arguments: arguments, environment: environment, timeout: timeout)
        },
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        bridgeTimeoutSeconds: Double = 10.0,
        oauthURLTimeout: Duration = .seconds(15),
        oauthCompleteTimeout: Duration = .seconds(30),
        persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.accounts.fifo"),
        activeLeaseChecker: (@Sendable (String) async -> Bool)? = nil,
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .compute
    ) {
        self.paths = paths
        self.accountsRegistryURL = paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json", isDirectory: false).standardizedFileURL
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.proxyConfigProvider = proxyConfigProvider
        self.toolchainProvider = toolchainProvider
        self.processRunner = processRunner
        self.baseEnvironmentProvider = baseEnvironmentProvider
        self.bridgeTimeoutSeconds = max(0.5, bridgeTimeoutSeconds)
        self.oauthURLTimeout = oauthURLTimeout
        self.oauthCompleteTimeout = oauthCompleteTimeout
        self.persistenceQueue = persistenceQueue
        self.activeLeaseChecker = activeLeaseChecker
        self.logCenter = logCenter
        self.logCategory = logCategory
    }

    public var isOAuthInProgress: Bool { pendingOAuth != nil || inFlightBeginCollector != nil }
    public func invalidateActiveSlotVerification() { verifiedActiveSlotID = nil }
    public func setActiveLeaseChecker(_ checker: (@Sendable (String) async -> Bool)?) { activeLeaseChecker = checker }

    public func prepareAccountSlot(accountID: String) async throws -> URL {
        try await slotLock.withLock { try await ensureActiveSlotUnlocked(accountID: accountID, forceBridgeCheck: false) }
    }

    public func ensureAccountExistsAndStateFileURL(accountID: String) async throws -> URL {
        let accounts = try await registryLock.withLock { try loadAccountsUnlocked() }
        guard accounts.contains(where: { $0.id == accountID }) else { throw ComputeBackendError.oauthAuthorizationRequired }
        return try prepareAccountStateFileURL(accountID: accountID)
    }

    public func withExclusiveAccountSlot<T: Sendable>(
        accountID: String,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        try await slotLock.withLock {
            let stateURL = try await ensureActiveSlotUnlocked(accountID: accountID, forceBridgeCheck: false)
            return try await operation(stateURL)
        }
    }

    private func ensureActiveSlotUnlocked(accountID: String, forceBridgeCheck: Bool) async throws -> URL {
        guard pendingOAuth == nil else { throw ComputeBackendError.backendFailure(code: "oauth_flow_in_progress") }
        let accounts = try await registryLock.withLock { try loadAccountsUnlocked() }
        guard let targetAccount = accounts.first(where: { $0.id == accountID }) else { throw ComputeBackendError.oauthAuthorizationRequired }

        let alreadyVerified = !forceBridgeCheck && verifiedActiveSlotID == accountID && targetAccount.isActive

        if !alreadyVerified {
            do {
                try await runKeyringBridge(action: "switch-slot", accountID: accountID, knownIDs: accounts.map(\.id))
            } catch ComputeBackendError.activeAccountNotAdopted {
                if try await tryAutoReconcileSameAccountSlotUnlocked(targetAccount: targetAccount) {
                    // Active keyring token belongs to the exact same managed account (e.g. rotated refresh_token); synced safely.
                } else {
                    verifiedActiveSlotID = nil
                    throw ComputeBackendError.activeAccountNotAdopted
                }
            } catch {
                verifiedActiveSlotID = nil
                throw error
            }
            verifiedActiveSlotID = accountID
            try await registryLock.withLock {
                var latest = try loadAccountsUnlocked()
                var changed = false
                for idx in latest.indices {
                    let active = (latest[idx].id == accountID)
                    if latest[idx].isActive != active { latest[idx].isActive = active; changed = true }
                }
                if changed { try await persistAccountsUnlocked(latest) }
            }
        }
        return try prepareAccountStateFileURL(accountID: accountID)
    }

    public func accountStateFileURL(for accountID: String) throws -> URL { try prepareAccountStateFileURL(accountID: accountID) }

    private func prepareAccountStateFileURL(accountID: String) throws -> URL {
        _ = try paths.ensureComputeAccountDirectory(accountID: accountID)
        return try paths.computeAccountStateFileURL(accountID: accountID)
    }

    // MARK: - Account Registry Operations

    public func listAccounts() async throws -> [ComputeAccountSummary] {
        try await registryLock.withLock { try loadAccountsUnlocked() }
    }

    public func activeAccount() async throws -> ComputeAccountSummary? {
        try await registryLock.withLock { try loadAccountsUnlocked().first { $0.isActive } }
    }

    @discardableResult
    public func updateAccountMetadata(
        accountID: String,
        isExpired: Bool? = nil,
        lastKnownBalanceCU: Double? = nil,
        lastSyncedAt: Date? = nil
    ) async throws -> ComputeAccountSummary? {
        try await registryLock.withLock {
            var accounts = try loadAccountsUnlocked()
            guard let idx = accounts.firstIndex(where: { $0.id == accountID }) else { return nil }
            var durableChanged = false
            if let isExpired, accounts[idx].isExpired != isExpired {
                accounts[idx].isExpired = isExpired
                durableChanged = true
            }
            if let lastKnownBalanceCU, accounts[idx].lastKnownBalanceCU != lastKnownBalanceCU {
                accounts[idx].lastKnownBalanceCU = lastKnownBalanceCU
                durableChanged = true
            }
            if let lastSyncedAt { accounts[idx].lastSyncedAt = lastSyncedAt }
            if durableChanged {
                try await persistAccountsUnlocked(accounts)
            } else {
                cachedAccounts = accounts
            }
            return accounts[idx]
        }
    }

    public func inspectKeyringStatus() async throws -> ColabKeyringBridgeStatus {
        try await slotLock.withLock { try await inspectKeyringStatusUnlocked() }
    }

    private func inspectKeyringStatusUnlocked() async throws -> ColabKeyringBridgeStatus {
        var response = try await runKeyringBridge(action: "status")
        if pendingOAuth == nil && response.hasPendingBackup == true {
            logWarning("Detected orphaned pending OAuth backup in keyring; running automatic rollback-add recovery")
            _ = try await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
            verifiedActiveSlotID = nil
            response = try await runKeyringBridge(action: "status", allowAutoRecovery: false)
        }
        return ColabKeyringBridgeStatus(
            hasActiveToken: response.hasActiveToken ?? false,
            hasPendingBackup: response.hasPendingBackup ?? false,
            legacyTokenFilePresent: response.legacyTokenFilePresent ?? false
        )
    }

    /// Same bridge call as `inspectKeyringStatus`, but reports a keychain-blocked timeout as its own outcome.
    public func probeKeyringStatus() async -> ColabKeyringProbeOutcome {
        let outcome = try? await slotLock.withLock { () async -> ColabKeyringProbeOutcome in
            lastBridgeCallTimedOut = false
            do { return .status(try await inspectKeyringStatusUnlocked()) }
            catch { return lastBridgeCallTimedOut ? .timedOut : .unavailable }
        }
        return outcome ?? .unavailable
    }

    /// L2 uninstall: pessimistically clears every Keychain slot, the active `google-colab-cli` token and any pending
    /// backup through the `purge-all-slots` bridge (must run while `colab`'s Python still exists), then removes
    /// `compute/accounts/*` and the in-memory active-slot state. A failing bridge throws and leaves local state untouched.
    public func purgeAllAccountsAndKeychain() async throws {
        try await slotLock.withLock {
            await cleanupPendingOAuthUnlocked(runRollback: false)
            let existing = try await registryLock.withLock { try loadAccountsUnlocked() }
            // Orphaned per-account directories (registry lost/corrupt) still name Keychain slots that must go.
            let accountsDir = paths.computeAccountsDirectoryURL
            let children = (try? FileManager.default.contentsOfDirectory(at: accountsDir, includingPropertiesForKeys: nil)) ?? []
            let orphanIDs = children.map(\.lastPathComponent).filter { name in
                !name.hasPrefix(".") && name != accountsRegistryURL.lastPathComponent && (try? paths.computeAccountDirectoryURL(accountID: name)) != nil
            }
            var knownIDs: [String] = []
            for id in existing.map(\.id) + orphanIDs where !knownIDs.contains(id) { knownIDs.append(id) }
            _ = try await runKeyringBridge(action: "purge-all-slots", knownIDs: knownIDs, allowAutoRecovery: false)
            verifiedActiveSlotID = nil
            await persistenceQueue.flush()
            try await registryLock.withLock {
                try AtomicFileStore.rejectIfSymlink(at: accountsRegistryURL)
                if FileManager.default.fileExists(atPath: accountsRegistryURL.path) { try FileManager.default.removeItem(at: accountsRegistryURL) }
                cachedAccounts = []
                let remaining = (try? FileManager.default.contentsOfDirectory(at: accountsDir, includingPropertiesForKeys: nil)) ?? []
                for child in remaining { try? FileManager.default.removeItem(at: child) } // never follows symlinks
            }
            logInfo("Purged all compute account slots and Keychain entries")
        }
    }

    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? {
        try await slotLock.withLock {
            guard pendingOAuth == nil else { throw ComputeBackendError.oauthAuthorizationRequired }
            var status = try await runKeyringBridge(action: "status")
            if status.hasPendingBackup == true {
                logWarning("Detected orphaned pending OAuth backup before adoption; running automatic rollback-add recovery")
                _ = try await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                verifiedActiveSlotID = nil
                status = try await runKeyringBridge(action: "status", allowAutoRecovery: false)
            }
            if status.legacyTokenFilePresent == true { throw ComputeBackendError.legacyTokenFileConflict }
            guard status.hasActiveToken == true else { return nil }

            let toolchain = await toolchainProvider()
            let proxyConfig = proxyConfigProvider()
            let (colabURL, _) = try ComputeInfraHelpers.validateToolchainForNetwork(toolchain, proxyConfig: proxyConfig)

            let probeDir = try makeEphemeralOAuthConfigDir(prefix: "adopt")
            defer { try? FileManager.default.removeItem(at: probeDir) }
            let probeStateFile = probeDir.appendingPathComponent("colab-state.json", isDirectory: false)
            let env = try buildSanitizedEnvironment(for: proxyConfig, certifiBundlePath: toolchain.certifiBundlePath)

            let session = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: colabURL, arguments: ["--config", probeStateFile.path, "whoami"],
                environment: env, enableStdin: false, timeout: .seconds(15), abortOnNonInteractiveOAuthPrompt: true
            ))
            var stdoutLines: [String] = []; var stderrLines: [String] = []
            var exitResult = StreamingProcessExitResult(exitCode: -1)
            await withTaskCancellationHandler {
                for await event in session.events {
                    switch event {
                    case .stdoutLine(let line): stdoutLines.append(line)
                    case .stderrLine(let line): stderrLines.append(line)
                    case .exited(let res): exitResult = res
                    }
                }
                exitResult = await session.waitUntilExited()
            } onCancel: { session.terminate() }

            if exitResult.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
            if exitResult.oauthPromptDetected { throw ComputeBackendError.oauthAuthorizationRequired }
            if exitResult.timedOut { throw ComputeBackendError.oauthTimedOut }
            let stdout = stdoutLines.joined(separator: "\n"), stderr = stderrLines.joined(separator: "\n")
            guard exitResult.exitCode == 0 else { throw Self.mapCLIError(stdout: stdout, stderr: stderr, exitCode: exitResult.exitCode) }
            guard let email = Self.parseEmail(stdout: stdout, stderr: stderr) else { throw ComputeBackendError.backendFailure(code: "whoami_email_unparsed") }

            let existing = try await registryLock.withLock { try loadAccountsUnlocked() }
            let accountID = existing.first(where: { $0.email.lowercased() == email.lowercased() })?.id ?? Self.makeDeterministicAccountID(for: email)
            _ = try await runKeyringBridge(action: "commit-add", accountID: accountID)
            verifiedActiveSlotID = accountID
            _ = try prepareAccountStateFileURL(accountID: accountID)
            let summary = try await upsertActiveAccount(accountID: accountID, email: email)
            logInfo("Adopted active keyring account into isolated slot \(accountID)")
            return summary
        }
    }

    public func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult {
        try await slotLock.withLock {
            if pendingOAuth != nil || hasUncommittedBeginAddTransaction {
                await cleanupPendingOAuthUnlocked(runRollback: true)
            }
            verifiedActiveSlotID = nil
            let toolchain = await toolchainProvider()
            let proxyConfig = proxyConfigProvider()
            let (colabURL, _) = try ComputeInfraHelpers.validateToolchainForNetwork(toolchain, proxyConfig: proxyConfig)

            _ = try await runKeyringBridge(action: "begin-add")
            hasUncommittedBeginAddTransaction = true

            func rollbackBegin(tempDir: URL?, process: StreamingProcessSession?, drainTask: Task<Void, Never>?) async {
                if let process { process.terminate(); _ = await process.waitUntilExited() }
                drainTask?.cancel()
                if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
            }

            let tempDir: URL
            do { tempDir = try makeEphemeralOAuthConfigDir(prefix: "oauth") } catch {
                await rollbackBegin(tempDir: nil, process: nil, drainTask: nil)
                throw ComputeBackendError.backendFailure(code: "oauth_temp_dir_failed")
            }
            let tempConfigFile = tempDir.appendingPathComponent("colab-state.json", isDirectory: false)
            let env: [String: String]
            do { env = try buildSanitizedEnvironment(for: proxyConfig, certifiBundlePath: toolchain.certifiBundlePath) } catch {
                await rollbackBegin(tempDir: tempDir, process: nil, drainTask: nil)
                throw error
            }

            let process: StreamingProcessSession
            do {
                process = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                    executable: colabURL, arguments: ["--config", tempConfigFile.path, "whoami"],
                    environment: env, enableStdin: true, timeout: .seconds(180), abortOnNonInteractiveOAuthPrompt: false
                ))
            } catch {
                await rollbackBegin(tempDir: tempDir, process: nil, drainTask: nil)
                throw ComputeBackendError.toolchainMissing
            }

            let collector = OAuthSessionStreamCollector()
            let drainTask = Task {
                for await event in process.events {
                    switch event {
                    case .stdoutLine(let line): collector.appendLine(line, isStderr: false)
                    case .stderrLine(let line): collector.appendLine(line, isStderr: true)
                    case .exited(let result): collector.markExited(result)
                    }
                }
            }
            inFlightBeginCollector = collector
            inFlightBeginProcess = process
            defer { inFlightBeginCollector = nil; inFlightBeginProcess = nil }

            let authURL: URL
            do {
                authURL = try await collector.waitForAuthorizationURL(timeout: oauthURLTimeout)
            } catch {
                await rollbackBegin(tempDir: tempDir, process: process, drainTask: drainTask)
                if error is CancellationError { throw ComputeBackendError.cancelled }
                throw (error as? ComputeBackendError) ?? .oauthTimedOut
            }
            if Task.isCancelled {
                await rollbackBegin(tempDir: tempDir, process: process, drainTask: drainTask)
                throw ComputeBackendError.cancelled
            }

            let token = UUID().uuidString
            pendingOAuth = PendingOAuthSession(
                sessionToken: token, reauthorizingAccountID: reauthorizingAccountID,
                process: process, collector: collector, drainTask: drainTask,
                tempConfigDir: tempDir, tempConfigFile: tempConfigFile
            )
            logInfo("Started interactive OAuth authorization session")
            return ComputeOAuthBeginResult(authorizationURL: authURL, sessionToken: token)
        }
    }

    public func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary {
        try await slotLock.withLock {
            guard let pending = pendingOAuth else { throw ComputeBackendError.oauthAuthorizationRequired }
            let trimmedCode = authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCode.isEmpty, !trimmedCode.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw ComputeBackendError.oauthRejected
            }
            do {
                try pending.process.writeStdinLine(trimmedCode)
                pending.process.closeStdin()
            } catch {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                throw ComputeBackendError.oauthRejected
            }

            let exitResult: StreamingProcessExitResult
            do {
                exitResult = try await ComputeInfraHelpers.waitForExit(pending.process, timeout: oauthCompleteTimeout, timeoutError: { ComputeBackendError.oauthTimedOut })
            } catch {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                if error is CancellationError { throw ComputeBackendError.cancelled }
                throw (error as? ComputeBackendError) ?? .oauthTimedOut
            }
            await pending.drainTask.value
            let collected = pending.collector.collectedOutput()

            guard exitResult.exitCode == 0, !exitResult.timedOut, !exitResult.cancelled else {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                throw exitResult.timedOut ? ComputeBackendError.oauthTimedOut : (exitResult.cancelled ? .cancelled : .oauthRejected)
            }
            guard let email = Self.parseEmail(stdout: collected.stdout, stderr: collected.stderr) else {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                throw ComputeBackendError.oauthRejected
            }

            let existing = try await registryLock.withLock { try loadAccountsUnlocked() }
            let targetReauthID = reauthorizingAccountID ?? pending.reauthorizingAccountID
            let existingByEmail = existing.first(where: { $0.email.lowercased() == email.lowercased() })
            let resolvedAccountID: String
            if let targetReauthID, !targetReauthID.isEmpty {
                if let targetAcct = existing.first(where: { $0.id == targetReauthID }), !targetAcct.email.isEmpty, targetAcct.email.lowercased() != email.lowercased() {
                    resolvedAccountID = existingByEmail?.id ?? Self.makeDeterministicAccountID(for: email)
                } else if let existingByEmail, existingByEmail.id != targetReauthID {
                    resolvedAccountID = existingByEmail.id
                } else {
                    resolvedAccountID = targetReauthID
                }
            } else {
                resolvedAccountID = existingByEmail?.id ?? Self.makeDeterministicAccountID(for: email)
            }

            do {
                _ = try await runKeyringBridge(action: "commit-add", accountID: resolvedAccountID, allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
            } catch {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                throw error
            }

            try? FileManager.default.removeItem(at: pending.tempConfigDir)
            pendingOAuth = nil
            verifiedActiveSlotID = resolvedAccountID
            _ = try prepareAccountStateFileURL(accountID: resolvedAccountID)
            let summary = try await upsertActiveAccount(accountID: resolvedAccountID, email: email)
            logInfo("Completed OAuth authorization for isolated slot \(resolvedAccountID)")
            return summary
        }
    }

    public func cancelAccountAuthorization() async {
        inFlightBeginCollector?.cancelPendingURLWaiter(with: .cancelled)
        inFlightBeginProcess?.terminate()
        _ = try? await slotLock.withLock { await cleanupPendingOAuthUnlocked(runRollback: true) }
    }

    public func switchActiveAccount(accountID: String) async throws {
        try await slotLock.withLock {
            guard pendingOAuth == nil else { throw ComputeBackendError.backendFailure(code: "oauth_flow_in_progress") }
            let existing = try await registryLock.withLock { try loadAccountsUnlocked() }
            guard let targetAccount = existing.first(where: { $0.id == accountID }) else { throw ComputeBackendError.oauthAuthorizationRequired }
            do {
                _ = try await runKeyringBridge(action: "switch-slot", accountID: accountID, knownIDs: existing.map(\.id))
            } catch ComputeBackendError.activeAccountNotAdopted {
                if try await tryAutoReconcileSameAccountSlotUnlocked(targetAccount: targetAccount) {
                    // Active keyring token belongs to the exact same target account; synced safely.
                } else {
                    verifiedActiveSlotID = nil
                    throw ComputeBackendError.activeAccountNotAdopted
                }
            } catch {
                verifiedActiveSlotID = nil
                throw error
            }
            verifiedActiveSlotID = accountID
            try await registryLock.withLock {
                var accounts = try loadAccountsUnlocked()
                for idx in accounts.indices { accounts[idx].isActive = (accounts[idx].id == accountID) }
                try await persistAccountsUnlocked(accounts)
            }
            logInfo("Switched active compute slot to \(accountID)")
        }
    }

    public func removeAccount(accountID: String) async throws {
        try await removeAccount(accountID: accountID, activeLease: nil, beforeRemovingDirectory: nil)
    }

    public func removeAccount(
        accountID: String,
        activeLease: ActiveRunLease?,
        beforeRemovingDirectory: (@Sendable () async -> Void)? = nil
    ) async throws {
        try await slotLock.withLock {
            guard pendingOAuth == nil else { throw ComputeBackendError.backendFailure(code: "oauth_flow_in_progress") }
            if let lease = activeLease, lease.isValid, lease.accountID == accountID {
                logWarning("Refused to remove account \(accountID) because an active run lease exists for endpoint \(lease.endpoint)")
                throw ComputeBackendError.backendFailure(code: "account_has_active_session")
            }
            if let checker = activeLeaseChecker, await checker(accountID) {
                logWarning("Refused to remove account \(accountID) because active lease checker reported a live session")
                throw ComputeBackendError.backendFailure(code: "account_has_active_session")
            }
            if await hasActiveManagedStateEntriesOnDisk(accountID: accountID) {
                logWarning("Refused to remove account \(accountID) because colab-state.json still tracks active managed session(s)")
                throw ComputeBackendError.backendFailure(code: "account_has_active_session")
            }
            let existing = try await registryLock.withLock { try loadAccountsUnlocked() }
            guard let removeIdx = existing.firstIndex(where: { $0.id == accountID }) else { return }
            if let beforeRemovingDirectory {
                await beforeRemovingDirectory()
            }
            let knownIDs = existing.map(\.id)
            var fallbackID: String?
            if existing[removeIdx].isActive, let fallback = existing.first(where: { $0.id != accountID }) {
                _ = try await runKeyringBridge(action: "switch-slot", accountID: fallback.id, knownIDs: knownIDs)
                fallbackID = fallback.id
                verifiedActiveSlotID = fallback.id
            } else if verifiedActiveSlotID == accountID {
                verifiedActiveSlotID = nil
            }
            _ = try await runKeyringBridge(action: "delete-slot", accountID: accountID, knownIDs: knownIDs)
            try await registryLock.withLock {
                var accounts = try loadAccountsUnlocked()
                if let fallbackID {
                    for idx in accounts.indices { accounts[idx].isActive = (accounts[idx].id == fallbackID) }
                }
                accounts.removeAll { $0.id == accountID }
                try await persistAccountsUnlocked(accounts)
            }
            if let dirURL = try? paths.computeAccountDirectoryURL(accountID: accountID) {
                try? AtomicFileStore.rejectIfSymlink(at: dirURL)
                if FileManager.default.fileExists(atPath: dirURL.path) { try? FileManager.default.removeItem(at: dirURL) }
            }
            logInfo("Removed isolated compute account slot \(accountID)")
        }
    }

    internal func hasActiveManagedStateEntriesOnDisk(
        accountID: String,
        lockTimeout: Duration = .seconds(5)
    ) async -> Bool {
        guard let stateURL = try? paths.computeAccountStateFileURL(accountID: accountID) else {
            // Fail-closed: invalid or unresolvable account path must refuse destructive directory removal.
            return true
        }
        let stdStateURL = stateURL.standardizedFileURL
        let parentDir = stdStateURL.deletingLastPathComponent()
        var parentSt = stat()
        if lstat(parentDir.path, &parentSt) != 0 {
            if errno == ENOENT { return false }
            return true
        }
        if (parentSt.st_mode & S_IFMT) != S_IFDIR {
            // Fail-closed: refuse destructive directory removal on symlinked or non-directory account path.
            return true
        }
        var stateSt = stat()
        let stateExists: Bool
        if lstat(stateURL.path, &stateSt) == 0 {
            if (stateSt.st_mode & S_IFMT) == S_IFLNK {
                // Fail-closed: refuse destructive directory removal on symlinked state file.
                return true
            }
            stateExists = true
        } else if errno == ENOENT {
            stateExists = false
        } else {
            // Fail-closed: cannot verify state file absence safely.
            return true
        }
        let canonicalParentPath = SafeUserPathResolver.resolveRealPath(parentDir.path) ?? parentDir.resolvingSymlinksInPath().path
        let lockPath = URL(fileURLWithPath: canonicalParentPath, isDirectory: true)
            .appendingPathComponent(stdStateURL.lastPathComponent + ".himalaya.lock", isDirectory: false).path
        var lockSt = stat()
        let lockExists: Bool
        if lstat(lockPath, &lockSt) == 0 {
            if (lockSt.st_mode & S_IFMT) == S_IFLNK {
                // Fail-closed: refuse destructive directory removal on symlinked lock file.
                return true
            }
            lockExists = true
        } else if errno == ENOENT {
            lockExists = false
        } else {
            return true
        }
        if !stateExists && !lockExists {
            return false
        }
        do {
            return try await ColabCLIRunner.withPOSIXStateFileLock(
                stateFileURL: stateURL,
                timeout: lockTimeout
            ) {
                try AtomicFileStore.rejectIfSymlink(at: stateURL)
                var lockedStateSt = stat()
                if lstat(stateURL.path, &lockedStateSt) != 0 {
                    if errno == ENOENT { return false }
                    return true
                }
                if (lockedStateSt.st_mode & S_IFMT) == S_IFLNK { return true }
                let data = try AtomicFileStore.readData(at: stateURL)
                guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    // Fail-closed: corrupt non-object JSON in colab-state.json refuses destructive removal.
                    return true
                }
                return obj.values.contains { raw in
                    guard let entry = raw as? [String: Any],
                          let endpoint = (entry["endpoint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
                    return !endpoint.isEmpty
                }
            }
        } catch {
            // Fail-closed: if lock cannot be opened (e.g. symlink / ELOOP / permissions), times out,
            // is cancelled, or state file cannot be inspected safely, refuse destructive directory removal.
            return true
        }
    }

    public func shutdownLocalSubprocessesOnly() async {
        await cancelAccountAuthorization()
    }

    // MARK: - Internal Helpers

    private func tryAutoReconcileSameAccountSlotUnlocked(targetAccount: ComputeAccountSummary) async throws -> Bool {
        guard pendingOAuth == nil else { return false }
        let expectedEmail = targetAccount.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !expectedEmail.isEmpty else { return false }

        let toolchain = await toolchainProvider()
        let proxyConfig = proxyConfigProvider()
        guard let (colabURL, _) = try? ComputeInfraHelpers.validateToolchainForNetwork(toolchain, proxyConfig: proxyConfig),
              let probeDir = try? makeEphemeralOAuthConfigDir(prefix: "reconcile"),
              let env = try? buildSanitizedEnvironment(for: proxyConfig, certifiBundlePath: toolchain.certifiBundlePath) else {
            return false
        }
        defer { try? FileManager.default.removeItem(at: probeDir) }
        let probeStateFile = probeDir.appendingPathComponent("colab-state.json", isDirectory: false)

        let session: StreamingProcessSession
        do {
            session = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: colabURL, arguments: ["--config", probeStateFile.path, "whoami"],
                environment: env, enableStdin: false, timeout: .seconds(10), abortOnNonInteractiveOAuthPrompt: true
            ))
        } catch {
            return false
        }
        var stdoutLines: [String] = []; var stderrLines: [String] = []
        var exitResult = StreamingProcessExitResult(exitCode: -1)
        await withTaskCancellationHandler {
            for await event in session.events {
                switch event {
                case .stdoutLine(let line): stdoutLines.append(line)
                case .stderrLine(let line): stderrLines.append(line)
                case .exited(let res): exitResult = res
                }
            }
            exitResult = await session.waitUntilExited()
        } onCancel: { session.terminate() }

        guard !exitResult.cancelled, !exitResult.timedOut, !exitResult.oauthPromptDetected, exitResult.exitCode == 0,
              let actualEmail = Self.parseEmail(stdout: stdoutLines.joined(separator: "\n"), stderr: stderrLines.joined(separator: "\n")),
              actualEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == expectedEmail else {
            return false
        }

        _ = try await runKeyringBridge(action: "commit-add", accountID: targetAccount.id, allowAutoRecovery: false)
        logInfo("Auto-reconciled rotated active keyring token for managed slot \(targetAccount.id)")
        return true
    }

    private func upsertActiveAccount(accountID: String, email: String) async throws -> ComputeAccountSummary {
        try await registryLock.withLock {
            var accounts = try loadAccountsUnlocked()
            var summary = ComputeAccountSummary(id: accountID, email: email, isActive: true, isExpired: false, lastKnownBalanceCU: nil, lastSyncedAt: Date())
            for idx in accounts.indices { accounts[idx].isActive = false }
            if let existingIdx = accounts.firstIndex(where: { $0.id == accountID }) {
                summary.lastKnownBalanceCU = accounts[existingIdx].lastKnownBalanceCU
                accounts[existingIdx] = summary
            } else {
                accounts.append(summary)
            }
            try await persistAccountsUnlocked(accounts)
            return summary
        }
    }

    private func cleanupPendingOAuthUnlocked(runRollback: Bool) async {
        verifiedActiveSlotID = nil
        let hadWork = (pendingOAuth != nil) || hasUncommittedBeginAddTransaction
        if let pending = pendingOAuth {
            pendingOAuth = nil
            pending.collector.cancelPendingURLWaiter(with: .cancelled)
            pending.process.terminate()
            _ = await pending.process.waitUntilExited()
            pending.drainTask.cancel()
            try? FileManager.default.removeItem(at: pending.tempConfigDir)
        }
        hasUncommittedBeginAddTransaction = false
        if runRollback && hadWork {
            _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
        }
    }

    @discardableResult
    private func runKeyringBridge(
        action: String,
        accountID: String? = nil,
        knownIDs: [String] = [],
        allowAutoRecovery: Bool = true
    ) async throws -> KeyringBridgeResponse {
        let toolchain = await toolchainProvider()
        guard let cliPythonURL = toolchain.cliPythonURL else { throw ComputeBackendError.toolchainMissing }
        let env = try buildSanitizedEnvironment(for: proxyConfigProvider(), certifiBundlePath: toolchain.certifiBundlePath)

        var args = ["-c", ColabPythonBridgeScripts.keyringSlotBridge, "--timeout", String(format: "%.2f", bridgeTimeoutSeconds)]
        for known in knownIDs where !known.isEmpty { args.append(contentsOf: ["--known", known]) }
        args.append(action)
        if let accountID, !accountID.isEmpty { args.append(accountID) }

        let output = await processRunner(cliPythonURL, args, env, .seconds(max(2.0, bridgeTimeoutSeconds + 5.0)))
        if output.timedOut { lastBridgeCallTimedOut = true; throw ComputeBackendError.keyringUnavailable }

        let trimmedStdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastJSONLine = trimmedStdout.components(separatedBy: .newlines).last(where: { !$0.isEmpty }),
              let data = lastJSONLine.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(KeyringBridgeResponse.self, from: data)
        else { throw ComputeBackendError.keyringUnavailable }

        if decoded.ok && output.exitCode == 0 { return decoded }
        if allowAutoRecovery, pendingOAuth == nil, decoded.errorCode == "pending_backup_exists", action != "rollback-add", action != "commit-add" {
            logWarning("Detected orphaned pending OAuth backup during \(action); running automatic rollback-add recovery")
            _ = try await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
            verifiedActiveSlotID = nil
            return try await runKeyringBridge(action: action, accountID: accountID, knownIDs: knownIDs, allowAutoRecovery: false)
        }
        if decoded.errorCode == "keyring_timeout" { lastBridgeCallTimedOut = true }
        throw Self.mapBridgeError(decoded)
    }

    private func buildSanitizedEnvironment(for proxyConfig: ProxyConfig, certifiBundlePath: String? = nil) throws -> [String: String] {
        try ComputeInfraHelpers.buildSanitizedEnvironment(
            proxyConfig: proxyConfig, baseEnvironment: baseEnvironmentProvider(),
            homeDirectoryURL: homeDirectoryURL, certifiBundlePath: certifiBundlePath
        )
    }

    private func loadAccountsUnlocked() throws -> [ComputeAccountSummary] {
        if let cachedAccounts { return cachedAccounts }
        try AtomicFileStore.rejectIfSymlink(at: accountsRegistryURL)
        guard FileManager.default.fileExists(atPath: accountsRegistryURL.path) else { cachedAccounts = []; return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(ComputeAccountRegistryPayload.self, from: try AtomicFileStore.readData(at: accountsRegistryURL))
        guard payload.schemaVersion == ComputeAccountRegistryPayload.currentSchemaVersion else {
            throw ComputeBackendError.backendFailure(code: "unsupported_accounts_schema")
        }
        cachedAccounts = payload.accounts
        return payload.accounts
    }

    private func persistAccountsUnlocked(_ accounts: [ComputeAccountSummary]) async throws {
        let targetURL = accountsRegistryURL, pathsCopy = paths
        let payload = ComputeAccountRegistryPayload(accounts: accounts, updatedAt: Date())
        let errorBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        persistenceQueue.enqueue {
            do {
                try pathsCopy.ensureBaseDirectories()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                try AtomicFileStore.writeAtomically(try encoder.encode(payload), to: targetURL, permissions: 0o600)
            } catch { errorBox.withLock { $0 = error } }
        }
        await persistenceQueue.flush()
        if let err = errorBox.withLock({ $0 }) { throw err }
        cachedAccounts = accounts
    }

    private func makeEphemeralOAuthConfigDir(prefix: String) throws -> URL {
        try paths.ensureBaseDirectories()
        let dir = paths.computeDirectoryURL.appendingPathComponent(".tmp-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try ComputeInfraHelpers.ensurePrivateDirectory(dir)
        return dir
    }

    private func logInfo(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        logCenter?.info(category: logCategory, source: "Compute", message)
    }

    private func logWarning(_ message: String) {
        Self.logger.warning("\(message, privacy: .public)")
        logCenter?.warning(category: logCategory, source: "Compute", message)
    }

    // MARK: - Deterministic Parsers & Error Mappers

    private static func mapBridgeError(_ response: KeyringBridgeResponse) -> ComputeBackendError {
        switch response.errorCode {
        case "legacy_token_file_present": return .legacyTokenFileConflict
        case "active_account_not_adopted": return .activeAccountNotAdopted
        case "pending_backup_exists", "keyring_unavailable", "keyring_timeout", "keyring_error", "keyring_write_verification_failed", nil:
            return .keyringUnavailable
        case "slot_not_found", "active_token_missing": return .oauthAuthorizationRequired
        case let code?: return .backendFailure(code: code)
        }
    }

    static func mapCLIError(stdout: String, stderr: String, exitCode: Int32) -> ComputeBackendError {
        let combined = "\(stdout)\n\(stderr)".lowercased()
        let hasCode: (String) -> Bool = { ComputeInfraHelpers.matchesHTTPStatusCode(combined, code: $0) }
        if combined.contains("[himalaya-keyring-error]") { return .keyringUnavailable }
        if combined.contains("missing dependencies for socks support") || combined.contains("missing_pysocks") { return .socks5MissingPySocks }
        if combined.contains("appears to be lost") || (combined.contains("session") && combined.contains("404/401")) { return .sessionLost404 }
        if combined.contains("to authorize colab-cli") || combined.contains("unauthorized") || combined.contains("invalid_grant") || hasCode("401") { return .oauthAuthorizationRequired }
        if combined.contains("allocation refused (precondition failed)") || combined.contains("precondition failed") || hasCode("412") { return .allocationRefused412 }
        if combined.contains("backend rejected accelerator") || hasCode("400") { return .acceleratorRejected400 }
        if ComputeInfraHelpers.matchesContextualColab404(combined) { return .sessionLost404 }
        if hasCode("429") || combined.contains("too many requests") || combined.contains("rate limit") { return .sshConcurrencyLimit429 }
        if hasCode("503") || combined.contains("service unavailable") || combined.contains("readtimeout") || combined.contains("read timed out") { return .allocationCapacity503 }
        if combined.contains("bad gateway") || combined.contains("gateway timeout") || hasCode("502") || hasCode("504") { return .gatewayTimeout502_504 }
        let netNeedles = ["proxyerror", "cannot connect to proxy", "unable to connect to proxy", "connectionerror", "connectionrefusederror",
                          "connection refused", "connection reset", "connecttimeout", "connect timed out", "sslerror", "certificate verify failed",
                          "nameresolutionerror", "failed to resolve", "nodename nor servname", "temporary failure in name resolution",
                          "network is unreachable", "remotedisconnected"]
        if netNeedles.contains(where: { combined.contains($0) }) { return .proxyOffline }
        if hasCode("403") || combined.contains("forbidden") {
            if combined.contains("denylist")
                || combined.contains("ineligible_runtime_spec")
                || combined.contains("permission_denied")
                || combined.contains("suspected abusive")
                || combined.contains("abusive activity")
                || combined.contains("blocked from accessing colab")
            {
                return .denylisted403
            }
            if combined.contains("quota") { return .quotaExceeded403 }
            return .backendFailure(code: "http_403_forbidden")
        }
        if hasCode("500") || combined.contains("internal server error") { return .backendFailure(code: "http_500_internal_error") }
        return .backendFailure(code: "cli_exit_\(exitCode)")
    }

    static func parseEmail(stdout: String, stderr _: String) -> String? {
        let cleaned = ComputeInfraHelpers.stripColabBannerLines(stdout)
        if let jsonEmail = parseEmailFromJSON(cleaned) { return jsonEmail }
        let lines = cleaned.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for line in lines where line.lowercased().hasPrefix("email:") {
            if let m = line.firstMatch(of: emailRegex) { return String(m.output) }
        }
        for line in lines {
            if let m = line.wholeMatch(of: emailRegex) { return String(m.output) }
        }
        return cleaned.firstMatch(of: emailRegex).map { String($0.output) }
    }

    private static func parseEmailFromJSON(_ stdout: String) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        for key in ["email", "account", "user"] {
            if let v = obj[key] as? String, v.contains("@") { return v.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        return nil
    }

    static func makeDeterministicAccountID(for email: String) -> String {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hexPrefix = SHA256.hash(data: Data(normalized.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "acct-\(hexPrefix)"
    }
}
