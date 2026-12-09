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

    public init(
        hasActiveToken: Bool,
        hasPendingBackup: Bool,
        legacyTokenFilePresent: Bool
    ) {
        self.hasActiveToken = hasActiveToken
        self.hasPendingBackup = hasPendingBackup
        self.legacyTokenFilePresent = legacyTokenFilePresent
    }
}

/// Non-secret account registry payload persisted atomically (`0o600`) under `compute/accounts/accounts.json`.
private struct ComputeAccountRegistryPayload: Codable, Sendable, Equatable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    var accounts: [ComputeAccountSummary]
    var updatedAt: Date?

    init(
        schemaVersion: Int = ComputeAccountRegistryPayload.currentSchemaVersion,
        accounts: [ComputeAccountSummary] = [],
        updatedAt: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.accounts = accounts
        self.updatedAt = updatedAt
    }
}

/// JSON envelope emitted by `ColabPythonBridgeScripts.keyringSlotBridge`.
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

/// Thread-safe accumulator draining an interactive OAuth `StreamingProcessSession`
/// so stdout/stderr pipes never stall and the first `https://` authorization URL wakes `beginAccountAuthorization`.
private final class OAuthSessionStreamCollector: @unchecked Sendable {
    private struct State {
        var stdoutLines: [String] = []
        var stderrLines: [String] = []
        var discoveredURL: URL?
        var exitResult: StreamingProcessExitResult?
        var urlWaiter: CheckedContinuation<URL, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func appendStdout(_ line: String) {
        let candidateURL = Self.extractHTTPSURL(from: line)
        let waiterToResume: CheckedContinuation<URL, any Error>? = state.withLock { st in
            st.stdoutLines.append(line)
            if st.discoveredURL == nil, let url = candidateURL {
                st.discoveredURL = url
                let waiter = st.urlWaiter
                st.urlWaiter = nil
                return waiter
            }
            return nil
        }
        if let candidateURL, let waiterToResume {
            waiterToResume.resume(returning: candidateURL)
        }
    }

    func appendStderr(_ line: String) {
        let candidateURL = Self.extractHTTPSURL(from: line)
        let waiterToResume: CheckedContinuation<URL, any Error>? = state.withLock { st in
            st.stderrLines.append(line)
            if st.discoveredURL == nil, let url = candidateURL {
                st.discoveredURL = url
                let waiter = st.urlWaiter
                st.urlWaiter = nil
                return waiter
            }
            return nil
        }
        if let candidateURL, let waiterToResume {
            waiterToResume.resume(returning: candidateURL)
        }
    }

    func markExited(_ result: StreamingProcessExitResult) {
        let waiterToFail: CheckedContinuation<URL, any Error>? = state.withLock { st in
            st.exitResult = result
            let waiter = st.urlWaiter
            st.urlWaiter = nil
            return waiter
        }
        if let waiterToFail {
            if result.timedOut {
                waiterToFail.resume(throwing: ComputeBackendError.oauthTimedOut)
            } else if result.cancelled {
                waiterToFail.resume(throwing: ComputeBackendError.cancelled)
            } else {
                waiterToFail.resume(throwing: ComputeBackendError.oauthRejected)
            }
        }
    }

    func waitForAuthorizationURL(timeout: Duration) async throws -> URL {
        try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask { [self] in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        enum ImmediateAction {
                            case none
                            case succeed(URL)
                            case fail(ComputeBackendError)
                        }
                        let action: ImmediateAction = self.state.withLock { st in
                            if Task.isCancelled {
                                return .fail(.cancelled)
                            }
                            if let url = st.discoveredURL {
                                return .succeed(url)
                            }
                            if let exitResult = st.exitResult {
                                if exitResult.timedOut {
                                    return .fail(.oauthTimedOut)
                                }
                                if exitResult.cancelled {
                                    return .fail(.cancelled)
                                }
                                return .fail(.oauthRejected)
                            }
                            st.urlWaiter = continuation
                            return .none
                        }
                        switch action {
                        case .none:
                            break
                        case .succeed(let url):
                            continuation.resume(returning: url)
                        case .fail(let error):
                            continuation.resume(throwing: error)
                        }
                    }
                } onCancel: {
                    self.cancelPendingURLWaiter(with: .cancelled)
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ComputeBackendError.oauthTimedOut
            }
            guard let first = try await group.next() else {
                throw ComputeBackendError.oauthTimedOut
            }
            group.cancelAll()
            self.cancelPendingURLWaiter(with: ComputeBackendError.oauthTimedOut)
            return first
        }
    }

    func cancelPendingURLWaiter(with error: ComputeBackendError) {
        let waiter: CheckedContinuation<URL, any Error>? = state.withLock { st in
            let existing = st.urlWaiter
            st.urlWaiter = nil
            return existing
        }
        waiter?.resume(throwing: error)
    }

    func collectedOutput() -> (stdout: String, stderr: String) {
        state.withLock { st in
            (st.stdoutLines.joined(separator: "\n"), st.stderrLines.joined(separator: "\n"))
        }
    }

    static func extractHTTPSURL(from line: String) -> URL? {
        for rawToken in line.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(rawToken).trimmingCharacters(
                in: CharacterSet(charactersIn: "\"'<>()[]{},;")
            )
            guard trimmed.lowercased().hasPrefix("https://"),
                  let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https",
                  let host = url.host,
                  !host.isEmpty
            else {
                continue
            }
            return url
        }
        return nil
    }
}

/// Serializes all operations touching the global single-slot `google-colab-cli` keyring,
/// persists non-secret account metadata via `AtomicFileStore` (`0o600`) + `FIFOPersistenceQueue`,
/// and enforces isolated per-account `--config` state paths (`compute/accounts/<id>/colab-state.json`).
public actor ColabSlotCoordinator {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabSlotCoordinator")

    private final class LockWaiter: Sendable {
        let id = UUID()

        private struct State {
            var continuation: CheckedContinuation<Void, any Error>?
            var settled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func installIfNotCancelled(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
            state.withLock { st in
                if st.settled || Task.isCancelled {
                    st.settled = true
                    return false
                }
                st.continuation = continuation
                return true
            }
        }

        func resumeGranted() -> Bool {
            let cont: CheckedContinuation<Void, any Error>? = state.withLock { st in
                if st.settled {
                    return nil
                }
                st.settled = true
                let existing = st.continuation
                st.continuation = nil
                return existing
            }
            guard let cont else { return false }
            cont.resume()
            return true
        }

        func cancel() {
            let cont: CheckedContinuation<Void, any Error>? = state.withLock { st in
                if st.settled {
                    return nil
                }
                st.settled = true
                let existing = st.continuation
                st.continuation = nil
                return existing
            }
            cont?.resume(throwing: CancellationError())
        }
    }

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

    // Non-reentrant cancellable FIFO async mutex guarding the global single-slot keyring across `await` boundaries.
    private var isSlotLocked = false
    private var slotLockWaiters: [LockWaiter] = []

    // Lightweight inner FIFO mutex guarding accounts.json reads/writes against actor reentrancy across flush().
    private var isRegistryLocked = false
    private var registryLockWaiters: [LockWaiter] = []

    private var cachedAccounts: [ComputeAccountSummary]?
    private var verifiedActiveSlotID: String?
    private var pendingOAuth: PendingOAuthSession?
    private var hasUncommittedBeginAddTransaction = false
    private var inFlightBeginCollector: OAuthSessionStreamCollector?
    private var inFlightBeginProcess: StreamingProcessSession?

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig,
        toolchainProvider: @escaping @Sendable () async -> ColabToolchainSnapshot,
        processRunner: @escaping ColabToolchainResolver.ProcessRunner = { executable, arguments, environment, timeout in
            await AsyncProcessRunner.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                timeout: timeout
            )
        },
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        bridgeTimeoutSeconds: Double = 10.0,
        oauthURLTimeout: Duration = .seconds(15),
        oauthCompleteTimeout: Duration = .seconds(30),
        persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.compute.accounts.fifo"),
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .compute
    ) {
        self.paths = paths
        self.accountsRegistryURL = paths.computeAccountsDirectoryURL
            .appendingPathComponent("accounts.json", isDirectory: false)
            .standardizedFileURL
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.proxyConfigProvider = proxyConfigProvider
        self.toolchainProvider = toolchainProvider
        self.processRunner = processRunner
        self.baseEnvironmentProvider = baseEnvironmentProvider
        self.bridgeTimeoutSeconds = max(0.5, bridgeTimeoutSeconds)
        self.oauthURLTimeout = oauthURLTimeout
        self.oauthCompleteTimeout = oauthCompleteTimeout
        self.persistenceQueue = persistenceQueue
        self.logCenter = logCenter
        self.logCategory = logCategory
    }

    // MARK: - Exclusive Single-Slot Serialization (Cancellable FIFO)

    private func acquireSlotLock() async throws {
        try Task.checkCancellation()
        if !isSlotLocked {
            isSlotLocked = true
            return
        }
        let waiter = LockWaiter()
        slotLockWaiters.append(waiter)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if !waiter.installIfNotCancelled(continuation) {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                waiter.cancel()
            }
        } catch {
            slotLockWaiters.removeAll { $0.id == waiter.id }
            throw error
        }
    }

    private func releaseSlotLock() {
        while !slotLockWaiters.isEmpty {
            let next = slotLockWaiters.removeFirst()
            if next.resumeGranted() {
                return
            }
        }
        isSlotLocked = false
    }

    private func withSlotLock<T: Sendable>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await acquireSlotLock()
        defer { releaseSlotLock() }
        try Task.checkCancellation()
        return try await body()
    }

    private func acquireRegistryLock() async throws {
        try Task.checkCancellation()
        if !isRegistryLocked {
            isRegistryLocked = true
            return
        }
        let waiter = LockWaiter()
        registryLockWaiters.append(waiter)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    if !waiter.installIfNotCancelled(continuation) {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                waiter.cancel()
            }
        } catch {
            registryLockWaiters.removeAll { $0.id == waiter.id }
            throw error
        }
    }

    private func releaseRegistryLock() {
        while !registryLockWaiters.isEmpty {
            let next = registryLockWaiters.removeFirst()
            if next.resumeGranted() {
                return
            }
        }
        isRegistryLocked = false
    }

    private func withRegistryLock<T: Sendable>(
        _ body: () async throws -> T
    ) async throws -> T {
        try await acquireRegistryLock()
        defer { releaseRegistryLock() }
        return try await body()
    }

    /// Whether an interactive OAuth authorization flow is currently in progress.
    public var isOAuthInProgress: Bool {
        pendingOAuth != nil || inFlightBeginCollector != nil
    }

    /// Invalidates the in-memory active slot verification fingerprint so the next CLI
    /// execution re-verifies the native keyring via `switch-slot`.
    public func invalidateActiveSlotVerification() {
        verifiedActiveSlotID = nil
    }

    /// Switches the global keyring slot if needed under `slotLock`, prepares the account's
    /// isolated `--config` file URL, and RELEASES `slotLock` before returning so long-running
    /// remote workloads (e.g. `colab new` / `colab exec`) never starve concurrent read/stop calls.
    public func prepareAccountSlot(accountID: String) async throws -> URL {
        try await withSlotLock {
            try await ensureActiveSlotUnlocked(accountID: accountID, forceBridgeCheck: false)
        }
    }

    /// Validates that `accountID` exists in the managed registry and returns its isolated `--config`
    /// file URL WITHOUT switching or locking the global `google-colab-cli` keyring slot.
    /// Used by bridges (`proxy_guard.py`, `drive_mount.py`, `unassignEndpointBridge`) that read
    /// `SLOT_SERVICE` directly via `--account-id`.
    public func ensureAccountExistsAndStateFileURL(accountID: String) async throws -> URL {
        let accounts = try await withRegistryLock {
            try loadAccountsUnlocked()
        }
        guard accounts.contains(where: { $0.id == accountID }) else {
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        return try prepareAccountStateFileURL(accountID: accountID)
    }

    /// Executes `operation` while holding exclusive ownership of the global `google-colab-cli`
    /// keyring slot switched to `accountID`, providing the account's isolated `--config` file URL.
    ///
    /// Guarantees that concurrent tasks targeting different accounts NEVER interleave keyring slot
    /// switches or cause `colab sessions` to prune another account's `colab-state.json`.
    public func withExclusiveAccountSlot<T: Sendable>(
        accountID: String,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        try await withSlotLock {
            let stateURL = try await ensureActiveSlotUnlocked(accountID: accountID, forceBridgeCheck: false)
            return try await operation(stateURL)
        }
    }

    private func ensureActiveSlotUnlocked(
        accountID: String,
        forceBridgeCheck: Bool
    ) async throws -> URL {
        guard pendingOAuth == nil else {
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        var accounts = try await withRegistryLock {
            try loadAccountsUnlocked()
        }
        guard accounts.contains(where: { $0.id == accountID }) else {
            throw ComputeBackendError.oauthAuthorizationRequired
        }

        let alreadyVerified = !forceBridgeCheck
            && verifiedActiveSlotID == accountID
            && (accounts.first(where: { $0.id == accountID })?.isActive == true)

        if !alreadyVerified {
            let knownIDs = accounts.map(\.id)
            do {
                try await runKeyringBridge(
                    action: "switch-slot",
                    accountID: accountID,
                    knownIDs: knownIDs
                )
            } catch {
                verifiedActiveSlotID = nil
                throw error
            }
            verifiedActiveSlotID = accountID

            try await withRegistryLock {
                var latest = try loadAccountsUnlocked()
                var activeChanged = false
                for idx in latest.indices {
                    let shouldBeActive = latest[idx].id == accountID
                    if latest[idx].isActive != shouldBeActive {
                        latest[idx].isActive = shouldBeActive
                        activeChanged = true
                    }
                }
                if activeChanged {
                    try await persistAccountsUnlocked(latest)
                }
                accounts = latest
            }
        }

        return try prepareAccountStateFileURL(accountID: accountID)
    }

    // MARK: - Per-Account Isolated `--config` Path

    /// Ensures the per-account `0o700` directory exists and returns its isolated `--config` file path.
    public func accountStateFileURL(for accountID: String) throws -> URL {
        try prepareAccountStateFileURL(accountID: accountID)
    }

    private func prepareAccountStateFileURL(accountID: String) throws -> URL {
        _ = try paths.ensureComputeAccountDirectory(accountID: accountID)
        return try paths.computeAccountStateFileURL(accountID: accountID)
    }

    // MARK: - Account Registry Operations

    public func listAccounts() async throws -> [ComputeAccountSummary] {
        try await withRegistryLock {
            try loadAccountsUnlocked()
        }
    }

    public func account(id: String) async throws -> ComputeAccountSummary? {
        try await withRegistryLock {
            try loadAccountsUnlocked().first { $0.id == id }
        }
    }

    public func activeAccount() async throws -> ComputeAccountSummary? {
        try await withRegistryLock {
            try loadAccountsUnlocked().first { $0.isActive }
        }
    }

    @discardableResult
    public func updateAccountMetadata(
        accountID: String,
        isExpired: Bool? = nil,
        lastKnownBalanceCU: Double? = nil,
        lastSyncedAt: Date? = nil
    ) async throws -> ComputeAccountSummary? {
        try await withRegistryLock {
            var accounts = try loadAccountsUnlocked()
            guard let idx = accounts.firstIndex(where: { $0.id == accountID }) else {
                return nil
            }
            if let isExpired {
                accounts[idx].isExpired = isExpired
            }
            if let lastKnownBalanceCU {
                accounts[idx].lastKnownBalanceCU = lastKnownBalanceCU
            }
            if let lastSyncedAt {
                accounts[idx].lastSyncedAt = lastSyncedAt
            }
            try await persistAccountsUnlocked(accounts)
            return accounts[idx]
        }
    }

    public func inspectKeyringStatus() async throws -> ColabKeyringBridgeStatus {
        try await withSlotLock {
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
    }

    /// Adopts an existing unmanaged credential in the native `google-colab-cli` active keyring slot
    /// into an isolated Himalaya slot without triggering interactive OAuth.
    public func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? {
        try await withSlotLock {
            guard pendingOAuth == nil else {
                throw ComputeBackendError.oauthAuthorizationRequired
            }

            var status = try await runKeyringBridge(action: "status")
            if status.hasPendingBackup == true {
                logWarning("Detected orphaned pending OAuth backup before adoption; running automatic rollback-add recovery")
                _ = try await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                verifiedActiveSlotID = nil
                status = try await runKeyringBridge(action: "status", allowAutoRecovery: false)
            }
            if status.legacyTokenFilePresent == true {
                throw ComputeBackendError.legacyTokenFileConflict
            }
            guard status.hasActiveToken == true else {
                return nil
            }

            let toolchain = await toolchainProvider()
            let proxyConfig = proxyConfigProvider()
            let (colabURL, _) = try validateToolchainForNetwork(toolchain: toolchain, proxyConfig: proxyConfig)

            let probeDir = try makeEphemeralOAuthConfigDir(prefix: "adopt")
            defer { try? FileManager.default.removeItem(at: probeDir) }
            let probeStateFile = probeDir.appendingPathComponent("colab-state.json", isDirectory: false)

            let env = try buildSanitizedEnvironment(
                for: proxyConfig,
                certifiBundlePath: toolchain.certifiBundlePath
            )
            let config = StreamingProcessConfiguration(
                executable: colabURL,
                arguments: ["--config", probeStateFile.path, "whoami"],
                environment: env,
                enableStdin: false,
                timeout: .seconds(15),
                abortOnNonInteractiveOAuthPrompt: true
            )
            let session = try StreamingProcessSession.launch(configuration: config)
            var stdoutLines: [String] = []
            var stderrLines: [String] = []
            var exitResult = StreamingProcessExitResult(exitCode: -1)
            await withTaskCancellationHandler {
                for await event in session.events {
                    switch event {
                    case .stdoutLine(let line):
                        stdoutLines.append(line)
                    case .stderrLine(let line):
                        stderrLines.append(line)
                    case .exited(let res):
                        exitResult = res
                    }
                }
                exitResult = await session.waitUntilExited()
            } onCancel: {
                session.terminate()
            }

            if exitResult.cancelled || Task.isCancelled {
                throw ComputeBackendError.cancelled
            }
            if exitResult.oauthPromptDetected {
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            if exitResult.timedOut {
                throw ComputeBackendError.oauthTimedOut
            }
            guard exitResult.exitCode == 0 else {
                throw Self.mapCLIError(stdout: stdoutLines.joined(separator: "\n"), stderr: stderrLines.joined(separator: "\n"), exitCode: exitResult.exitCode)
            }

            guard let email = Self.parseEmail(
                stdout: stdoutLines.joined(separator: "\n"),
                stderr: stderrLines.joined(separator: "\n")
            ) else {
                throw ComputeBackendError.backendFailure(code: "whoami_email_unparsed")
            }

            let existingAccounts = try await withRegistryLock {
                try loadAccountsUnlocked()
            }
            let accountID = existingAccounts.first(where: { $0.email.lowercased() == email.lowercased() })?.id
                ?? Self.makeDeterministicAccountID(for: email)

            _ = try await runKeyringBridge(action: "commit-add", accountID: accountID)
            verifiedActiveSlotID = accountID
            _ = try prepareAccountStateFileURL(accountID: accountID)

            let updatedSummary = try await withRegistryLock {
                var accounts = try loadAccountsUnlocked()
                let now = Date()
                var summary = ComputeAccountSummary(
                    id: accountID,
                    email: email,
                    isActive: true,
                    isExpired: false,
                    lastKnownBalanceCU: nil,
                    lastSyncedAt: now
                )
                for idx in accounts.indices {
                    accounts[idx].isActive = false
                }
                if let existingIdx = accounts.firstIndex(where: { $0.id == accountID }) {
                    summary.lastKnownBalanceCU = accounts[existingIdx].lastKnownBalanceCU
                    accounts[existingIdx] = summary
                } else {
                    accounts.append(summary)
                }
                try await persistAccountsUnlocked(accounts)
                return summary
            }
            logInfo("Adopted active keyring account into isolated slot \(accountID)")
            return updatedSummary
        }
    }

    /// Starts an interactive copy-paste OAuth flow by backing up & clearing the active slot (`begin-add`,
    /// fail-closed if legacy `token.json` exists) and launching `colab whoami` with writable stdin.
    public func beginAccountAuthorization(
        reauthorizingAccountID: String?
    ) async throws -> ComputeOAuthBeginResult {
        try await withSlotLock {
            if pendingOAuth != nil || hasUncommittedBeginAddTransaction {
                await cleanupPendingOAuthUnlocked(runRollback: true)
            }
            verifiedActiveSlotID = nil

            let toolchain = await toolchainProvider()
            let proxyConfig = proxyConfigProvider()
            let (colabURL, _) = try validateToolchainForNetwork(toolchain: toolchain, proxyConfig: proxyConfig)

            _ = try await runKeyringBridge(action: "begin-add")
            hasUncommittedBeginAddTransaction = true

            let tempDir: URL
            do {
                tempDir = try makeEphemeralOAuthConfigDir(prefix: "oauth")
            } catch {
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
                throw ComputeBackendError.backendFailure(code: "oauth_temp_dir_failed")
            }
            let tempConfigFile = tempDir.appendingPathComponent("colab-state.json", isDirectory: false)

            let env: [String: String]
            do {
                env = try buildSanitizedEnvironment(
                    for: proxyConfig,
                    certifiBundlePath: toolchain.certifiBundlePath
                )
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
                throw error
            }

            let config = StreamingProcessConfiguration(
                executable: colabURL,
                arguments: ["--config", tempConfigFile.path, "whoami"],
                environment: env,
                enableStdin: true,
                timeout: .seconds(180),
                abortOnNonInteractiveOAuthPrompt: false
            )

            let process: StreamingProcessSession
            do {
                process = try StreamingProcessSession.launch(configuration: config)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
                throw ComputeBackendError.toolchainMissing
            }

            let collector = OAuthSessionStreamCollector()
            let drainTask = Task {
                for await event in process.events {
                    switch event {
                    case .stdoutLine(let line):
                        collector.appendStdout(line)
                    case .stderrLine(let line):
                        collector.appendStderr(line)
                    case .exited(let result):
                        collector.markExited(result)
                    }
                }
            }

            inFlightBeginCollector = collector
            inFlightBeginProcess = process
            defer {
                inFlightBeginCollector = nil
                inFlightBeginProcess = nil
            }

            let authURL: URL
            do {
                authURL = try await collector.waitForAuthorizationURL(timeout: oauthURLTimeout)
            } catch {
                process.terminate()
                _ = await process.waitUntilExited()
                drainTask.cancel()
                try? FileManager.default.removeItem(at: tempDir)
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
                if error is CancellationError {
                    throw ComputeBackendError.cancelled
                }
                if let backendErr = error as? ComputeBackendError {
                    throw backendErr
                }
                throw ComputeBackendError.oauthTimedOut
            }

            if Task.isCancelled {
                process.terminate()
                _ = await process.waitUntilExited()
                drainTask.cancel()
                try? FileManager.default.removeItem(at: tempDir)
                _ = try? await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
                hasUncommittedBeginAddTransaction = false
                throw ComputeBackendError.cancelled
            }

            let token = UUID().uuidString
            pendingOAuth = PendingOAuthSession(
                sessionToken: token,
                reauthorizingAccountID: reauthorizingAccountID,
                process: process,
                collector: collector,
                drainTask: drainTask,
                tempConfigDir: tempDir,
                tempConfigFile: tempConfigFile
            )
            logInfo("Started interactive OAuth authorization session")
            return ComputeOAuthBeginResult(authorizationURL: authURL, sessionToken: token)
        }
    }

    /// Submits the user-pasted OAuth authorization code to the hosted `colab whoami` session,
    /// commits the new token into an isolated keyring slot, and persists non-secret account metadata.
    public func completeAccountAuthorization(
        authorizationCode: String,
        reauthorizingAccountID: String?
    ) async throws -> ComputeAccountSummary {
        try await withSlotLock {
            guard let pending = pendingOAuth else {
                throw ComputeBackendError.oauthAuthorizationRequired
            }

            let trimmedCode = authorizationCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedCode.isEmpty,
                  !trimmedCode.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
            else {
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
                exitResult = try await waitForProcessExitWithTimeout(
                    pending.process,
                    timeout: oauthCompleteTimeout
                )
            } catch {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                if error is CancellationError {
                    throw ComputeBackendError.cancelled
                }
                if let backendErr = error as? ComputeBackendError {
                    throw backendErr
                }
                throw ComputeBackendError.oauthTimedOut
            }

            await pending.drainTask.value
            let collected = pending.collector.collectedOutput()

            guard exitResult.exitCode == 0, !exitResult.timedOut, !exitResult.cancelled else {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                if exitResult.timedOut {
                    throw ComputeBackendError.oauthTimedOut
                }
                if exitResult.cancelled {
                    throw ComputeBackendError.cancelled
                }
                throw ComputeBackendError.oauthRejected
            }

            guard let email = Self.parseEmail(stdout: collected.stdout, stderr: collected.stderr) else {
                await cleanupPendingOAuthUnlocked(runRollback: true)
                throw ComputeBackendError.oauthRejected
            }

            let existingAccounts = try await withRegistryLock {
                try loadAccountsUnlocked()
            }
            let targetReauthID = reauthorizingAccountID ?? pending.reauthorizingAccountID
            let existingByEmail = existingAccounts.first(where: { $0.email.lowercased() == email.lowercased() })
            let resolvedAccountID: String
            if let targetReauthID, !targetReauthID.isEmpty {
                if let targetAcct = existingAccounts.first(where: { $0.id == targetReauthID }),
                   !targetAcct.email.isEmpty,
                   targetAcct.email.lowercased() != email.lowercased()
                {
                    // Prevent overwriting a different slot's email (which would create duplicate emails across slots).
                    resolvedAccountID = existingByEmail?.id ?? Self.makeDeterministicAccountID(for: email)
                } else if let existingByEmail, existingByEmail.id != targetReauthID {
                    resolvedAccountID = existingByEmail.id
                } else {
                    resolvedAccountID = targetReauthID
                }
            } else if let existingByEmail {
                resolvedAccountID = existingByEmail.id
            } else {
                resolvedAccountID = Self.makeDeterministicAccountID(for: email)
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

            let summary = try await withRegistryLock {
                var accounts = try loadAccountsUnlocked()
                let now = Date()
                var updated = ComputeAccountSummary(
                    id: resolvedAccountID,
                    email: email,
                    isActive: true,
                    isExpired: false,
                    lastKnownBalanceCU: nil,
                    lastSyncedAt: now
                )
                for idx in accounts.indices {
                    accounts[idx].isActive = false
                }
                if let existingIdx = accounts.firstIndex(where: { $0.id == resolvedAccountID }) {
                    updated.lastKnownBalanceCU = accounts[existingIdx].lastKnownBalanceCU
                    accounts[existingIdx] = updated
                } else {
                    accounts.append(updated)
                }
                try await persistAccountsUnlocked(accounts)
                return updated
            }
            logInfo("Completed OAuth authorization for isolated slot \(resolvedAccountID)")
            return summary
        }
    }

    /// Cancels any in-flight interactive OAuth flow and executes `rollback-add` to restore the previous active slot.
    public func cancelAccountAuthorization() async {
        inFlightBeginCollector?.cancelPendingURLWaiter(with: .cancelled)
        inFlightBeginProcess?.terminate()
        _ = try? await withSlotLock {
            await cleanupPendingOAuthUnlocked(runRollback: true)
        }
    }

    /// Switches the global `google-colab-cli` active slot to `accountID`, passing all `--known` account IDs
    /// so unmanaged active credentials fail closed with `.activeAccountNotAdopted`.
    public func switchActiveAccount(accountID: String) async throws {
        try await withSlotLock {
            guard pendingOAuth == nil else {
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            let existingAccounts = try await withRegistryLock {
                try loadAccountsUnlocked()
            }
            guard existingAccounts.contains(where: { $0.id == accountID }) else {
                throw ComputeBackendError.oauthAuthorizationRequired
            }

            let knownIDs = existingAccounts.map(\.id)
            do {
                _ = try await runKeyringBridge(
                    action: "switch-slot",
                    accountID: accountID,
                    knownIDs: knownIDs
                )
            } catch {
                verifiedActiveSlotID = nil
                throw error
            }
            verifiedActiveSlotID = accountID

            try await withRegistryLock {
                var accounts = try loadAccountsUnlocked()
                for idx in accounts.indices {
                    accounts[idx].isActive = (accounts[idx].id == accountID)
                }
                try await persistAccountsUnlocked(accounts)
            }
            logInfo("Switched active compute slot to \(accountID)")
        }
    }

    /// Removes a managed account slot and its isolated local state directory.
    /// If removing the active slot while other accounts exist, activates another managed account first.
    public func removeAccount(accountID: String) async throws {
        try await withSlotLock {
            guard pendingOAuth == nil else {
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            let existingAccounts = try await withRegistryLock {
                try loadAccountsUnlocked()
            }
            guard let removeIdx = existingAccounts.firstIndex(where: { $0.id == accountID }) else {
                return
            }

            let knownIDs = existingAccounts.map(\.id)
            var fallbackID: String?
            if existingAccounts[removeIdx].isActive,
               let fallback = existingAccounts.first(where: { $0.id != accountID })
            {
                _ = try await runKeyringBridge(
                    action: "switch-slot",
                    accountID: fallback.id,
                    knownIDs: knownIDs
                )
                fallbackID = fallback.id
                verifiedActiveSlotID = fallback.id
            } else if verifiedActiveSlotID == accountID {
                verifiedActiveSlotID = nil
            }

            _ = try await runKeyringBridge(
                action: "delete-slot",
                accountID: accountID,
                knownIDs: knownIDs
            )

            try await withRegistryLock {
                var accounts = try loadAccountsUnlocked()
                if let fallbackID {
                    for idx in accounts.indices {
                        accounts[idx].isActive = (accounts[idx].id == fallbackID)
                    }
                }
                accounts.removeAll { $0.id == accountID }
                try await persistAccountsUnlocked(accounts)
            }

            if let dirURL = try? paths.computeAccountDirectoryURL(accountID: accountID) {
                try? AtomicFileStore.rejectIfSymlink(at: dirURL)
                if FileManager.default.fileExists(atPath: dirURL.path) {
                    try? FileManager.default.removeItem(at: dirURL)
                }
            }
            logInfo("Removed isolated compute account slot \(accountID)")
        }
    }

    /// Terminates local OAuth helper processes on App exit without touching remote Colab VMs.
    public func shutdownLocalSubprocessesOnly() async {
        inFlightBeginCollector?.cancelPendingURLWaiter(with: .cancelled)
        inFlightBeginProcess?.terminate()
        _ = try? await withSlotLock {
            await cleanupPendingOAuthUnlocked(runRollback: true)
        }
    }

    // MARK: - Internal Helpers

    private func cleanupPendingOAuthUnlocked(runRollback: Bool) async {
        verifiedActiveSlotID = nil
        let hadPendingOAuth = (pendingOAuth != nil)
        let hadBeginAddTransaction = hasUncommittedBeginAddTransaction
        if let pending = pendingOAuth {
            pendingOAuth = nil
            pending.collector.cancelPendingURLWaiter(with: .cancelled)
            pending.process.terminate()
            _ = await pending.process.waitUntilExited()
            pending.drainTask.cancel()
            try? FileManager.default.removeItem(at: pending.tempConfigDir)
        }
        hasUncommittedBeginAddTransaction = false
        if runRollback && (hadPendingOAuth || hadBeginAddTransaction) {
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
        guard let cliPythonURL = toolchain.cliPythonURL else {
            throw ComputeBackendError.toolchainMissing
        }

        let proxyConfig = proxyConfigProvider()
        let env = try buildSanitizedEnvironment(
            for: proxyConfig,
            certifiBundlePath: toolchain.certifiBundlePath
        )

        var args: [String] = [
            "-c",
            ColabPythonBridgeScripts.keyringSlotBridge,
            "--timeout",
            String(format: "%.2f", bridgeTimeoutSeconds)
        ]
        for known in knownIDs where !known.isEmpty {
            args.append(contentsOf: ["--known", known])
        }
        args.append(action)
        if let accountID, !accountID.isEmpty {
            args.append(accountID)
        }

        let timeoutDuration = Duration.seconds(max(2.0, bridgeTimeoutSeconds + 5.0))
        let output = await processRunner(cliPythonURL, args, env, timeoutDuration)

        if output.timedOut {
            throw ComputeBackendError.keyringUnavailable
        }

        let trimmedStdout = output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lastJSONLine = trimmedStdout.components(separatedBy: .newlines).last(where: { !$0.isEmpty }),
              let data = lastJSONLine.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(KeyringBridgeResponse.self, from: data)
        else {
            throw ComputeBackendError.keyringUnavailable
        }

        if decoded.ok && output.exitCode == 0 {
            return decoded
        }

        if allowAutoRecovery,
           pendingOAuth == nil,
           decoded.errorCode == "pending_backup_exists",
           action != "rollback-add",
           action != "commit-add"
        {
            logWarning("Detected orphaned pending OAuth backup during \(action); running automatic rollback-add recovery")
            _ = try await runKeyringBridge(action: "rollback-add", allowAutoRecovery: false)
            verifiedActiveSlotID = nil
            return try await runKeyringBridge(
                action: action,
                accountID: accountID,
                knownIDs: knownIDs,
                allowAutoRecovery: false
            )
        }

        throw Self.mapBridgeError(decoded)
    }

    private func validateToolchainForNetwork(
        toolchain: ColabToolchainSnapshot,
        proxyConfig: ProxyConfig
    ) throws -> (colabURL: URL, cliPythonURL: URL) {
        do {
            try ColabToolchainResolver.validate(snapshot: toolchain, for: proxyConfig)
        } catch let error as ColabToolchainValidationError {
            switch error {
            case .missingColabCLI, .missingCLIPython:
                throw ComputeBackendError.toolchainMissing
            case .missingPySocksForSocks5Only:
                throw ComputeBackendError.socks5MissingPySocks
            }
        }
        guard let colabURL = toolchain.colabExecutableURL,
              let cliPythonURL = toolchain.cliPythonURL
        else {
            throw ComputeBackendError.toolchainMissing
        }
        return (colabURL, cliPythonURL)
    }

    private func buildSanitizedEnvironment(
        for proxyConfig: ProxyConfig,
        certifiBundlePath: String? = nil
    ) throws -> [String: String] {
        let proxyEnv: [String: String]
        do {
            proxyEnv = try DirectOriginalEngine.buildProxyEnvironment(config: proxyConfig)
        } catch {
            throw ComputeBackendError.proxyOffline
        }
        var merged = DirectOriginalEngine.applyEnvironment(
            proxyEnv,
            for: proxyConfig,
            to: baseEnvironmentProvider()
        )
        merged["HOME"] = homeDirectoryURL.path
        let existingSSLCert = merged["SSL_CERT_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingSSLCert.isEmpty,
           let certifiPath = certifiBundlePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !certifiPath.isEmpty
        {
            merged["SSL_CERT_FILE"] = certifiPath
        }
        return merged
    }

    private func loadAccountsUnlocked() throws -> [ComputeAccountSummary] {
        if let cachedAccounts {
            return cachedAccounts
        }
        try AtomicFileStore.rejectIfSymlink(at: accountsRegistryURL)
        guard FileManager.default.fileExists(atPath: accountsRegistryURL.path) else {
            cachedAccounts = []
            return []
        }
        let data = try AtomicFileStore.readData(at: accountsRegistryURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(ComputeAccountRegistryPayload.self, from: data)
        guard payload.schemaVersion == ComputeAccountRegistryPayload.currentSchemaVersion else {
            throw ComputeBackendError.backendFailure(code: "unsupported_accounts_schema")
        }
        cachedAccounts = payload.accounts
        return payload.accounts
    }

    private func persistAccountsUnlocked(_ accounts: [ComputeAccountSummary]) async throws {
        let targetURL = accountsRegistryURL
        let pathsCopy = paths
        let payload = ComputeAccountRegistryPayload(accounts: accounts, updatedAt: Date())
        let errorBox = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)

        persistenceQueue.enqueue {
            do {
                try pathsCopy.ensureBaseDirectories()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .iso8601
                let encoded = try encoder.encode(payload)
                try AtomicFileStore.writeAtomically(encoded, to: targetURL, permissions: 0o600)
            } catch {
                errorBox.withLock { $0 = error }
            }
        }

        await persistenceQueue.flush()
        if let err = errorBox.withLock({ $0 }) {
            throw err
        }
        cachedAccounts = accounts
    }

    private func makeEphemeralOAuthConfigDir(prefix: String) throws -> URL {
        try paths.ensureBaseDirectories()
        let dir = paths.computeDirectoryURL
            .appendingPathComponent(".tmp-\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: dir)
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if chmod(dir.path, 0o700) != 0 {
            throw AtomicFileStoreError.writeFailed(errno, dir.path)
        }
        return dir
    }

    private func waitForProcessExitWithTimeout(
        _ process: StreamingProcessSession,
        timeout: Duration
    ) async throws -> StreamingProcessExitResult {
        try await withThrowingTaskGroup(of: StreamingProcessExitResult.self) { group in
            group.addTask {
                await process.waitUntilExited()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ComputeBackendError.oauthTimedOut
            }
            guard let result = try await group.next() else {
                throw ComputeBackendError.oauthTimedOut
            }
            group.cancelAll()
            return result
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

    // MARK: - Deterministic Parsers & Error Mappers

    private static func mapBridgeError(_ response: KeyringBridgeResponse) -> ComputeBackendError {
        switch response.errorCode {
        case "legacy_token_file_present":
            return .legacyTokenFileConflict
        case "active_account_not_adopted":
            return .activeAccountNotAdopted
        case "pending_backup_exists", "keyring_unavailable", "keyring_timeout", "keyring_error", "keyring_write_verification_failed":
            return .keyringUnavailable
        case "slot_not_found", "active_token_missing":
            return .oauthAuthorizationRequired
        case let code?:
            return .backendFailure(code: code)
        case nil:
            return .keyringUnavailable
        }
    }

    private static func matchesWordToken(_ text: String, code: String) -> Bool {
        text.range(of: "(?<!:)\\b\(code)\\b", options: .regularExpression) != nil
    }

    static func mapCLIError(stdout: String, stderr: String, exitCode: Int32) -> ComputeBackendError {
        let combined = "\(stdout)\n\(stderr)".lowercased()
        if combined.contains("missing dependencies for socks support") || combined.contains("missing_pysocks") {
            return .socks5MissingPySocks
        }
        // `colab exec` prints `Session '<name>' appears to be lost (404/401). Cleaning up.` when a VM is reclaimed;
        // match this explicit reclaimed-session banner BEFORE the generic 401 OAuth check so we never misclassify
        // a reclaimed runtime as an expired Google OAuth token.
        if combined.contains("appears to be lost")
            || (combined.contains("session") && combined.contains("404/401"))
        {
            return .sessionLost404
        }
        if combined.contains("to authorize colab-cli")
            || combined.contains("unauthorized")
            || combined.contains("invalid_grant")
            || matchesWordToken(combined, code: "401")
        {
            return .oauthAuthorizationRequired
        }
        if combined.contains("allocation refused (precondition failed)")
            || combined.contains("precondition failed")
            || matchesWordToken(combined, code: "412")
        {
            return .allocationRefused412
        }
        if combined.contains("backend rejected accelerator")
            || matchesWordToken(combined, code: "400")
        {
            return .acceleratorRejected400
        }
        if matchesWordToken(combined, code: "404")
            || combined.contains("not_found")
            || (combined.contains("session") && combined.contains("not found"))
        {
            return .sessionLost404
        }
        if matchesWordToken(combined, code: "429")
            || combined.contains("too many requests")
            || combined.contains("rate limit")
        {
            return .sshConcurrencyLimit429
        }
        if matchesWordToken(combined, code: "503")
            || combined.contains("service unavailable")
            || combined.contains("readtimeout")
            || combined.contains("read timed out")
        {
            return .allocationCapacity503
        }
        if combined.contains("bad gateway")
            || combined.contains("gateway timeout")
            || matchesWordToken(combined, code: "502")
            || matchesWordToken(combined, code: "504")
        {
            return .gatewayTimeout502_504
        }
        if combined.contains("proxyerror")
            || combined.contains("cannot connect to proxy")
            || combined.contains("unable to connect to proxy")
            || combined.contains("connectionerror")
            || combined.contains("connectionrefusederror")
            || combined.contains("connection refused")
            || combined.contains("connection reset")
            || combined.contains("connecttimeout")
            || combined.contains("connect timed out")
            || combined.contains("sslerror")
            || combined.contains("certificate verify failed")
            || combined.contains("nameresolutionerror")
            || combined.contains("failed to resolve")
            || combined.contains("nodename nor servname")
            || combined.contains("temporary failure in name resolution")
            || combined.contains("network is unreachable")
            || combined.contains("remotedisconnected")
        {
            return .proxyOffline
        }
        if matchesWordToken(combined, code: "403") || combined.contains("forbidden") {
            if combined.contains("denylist") {
                return .denylisted403
            }
            if combined.contains("quota") {
                return .quotaExceeded403
            }
            return .backendFailure(code: "http_403_forbidden")
        }
        if matchesWordToken(combined, code: "500") || combined.contains("internal server error") {
            return .backendFailure(code: "http_500_internal_error")
        }
        return .backendFailure(code: "cli_exit_\(exitCode)")
    }

    static func parseEmail(stdout: String, stderr _: String) -> String? {
        // Parse strictly from stdout (never stderr) so exception/help strings cannot hijack account identity.
        let cleanedStdout = stripColabBannerLines(stdout)
        if let jsonEmail = parseEmailFromJSON(cleanedStdout) {
            return jsonEmail
        }
        let emailPattern = /[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/
        let lines = cleanedStdout.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for line in lines {
            if line.lowercased().hasPrefix("email:") {
                if let match = line.firstMatch(of: emailPattern) {
                    return String(match.output)
                }
            }
        }
        for line in lines {
            if let match = line.wholeMatch(of: emailPattern) {
                return String(match.output)
            }
        }
        for match in cleanedStdout.matches(of: emailPattern) {
            let candidate = String(match.output)
            if !candidate.isEmpty {
                return candidate
            }
        }
        return nil
    }

    private static func stripColabBannerLines(_ raw: String) -> String {
        raw.components(separatedBy: .newlines)
            .filter { line in
                !line.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .hasPrefix("[colab]")
            }
            .joined(separator: "\n")
    }

    private static func parseEmailFromJSON(_ stdout: String) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        for key in ["email", "account", "user"] {
            if let value = obj[key] as? String, value.contains("@") {
                return value.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    static func makeDeterministicAccountID(for email: String) -> String {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(normalized.utf8))
        let hexPrefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "acct-\(hexPrefix)"
    }
}
