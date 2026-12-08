public import Foundation
public import HimalayaCore
import Darwin
import os

/// Snapshot of an active local SSH tunnel registered with `ManagedProcessInspector` identity tuple.
public struct ActiveColabTunnelRecord: Sendable, Equatable {
    public let endpoint: String
    public let localPort: Int
    public let remotePort: Int
    public let pid: Int32
    public let identitySnapshot: ProcessIdentitySnapshot?

    public init(
        endpoint: String,
        localPort: Int,
        remotePort: Int,
        pid: Int32,
        identitySnapshot: ProcessIdentitySnapshot?
    ) {
        self.endpoint = endpoint
        self.localPort = localPort
        self.remotePort = remotePort
        self.pid = pid
        self.identitySnapshot = identitySnapshot
    }
}

/// Abstract execution boundary for Colab CLI, Python bridges, local SSH tunnels, and SSH key checks.
public protocol ColabCLIRunning: Sendable {
    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot
    func listServerSessions(accountID: String) async throws -> [ColabServerSession]
    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async
    func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool
    ) async throws -> ComputeStopVerificationResult
    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult
    func cancelPendingDriveMount(accountID: String, sessionName: String) async
    func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws
    func extendWatchdogDeadline(
        accountID: String,
        sessionName: String,
        additionalSeconds: Int
    ) async throws
    func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle
    func closeLocalTunnel(endpoint: String) async
    func isLocalTunnelAlive(endpoint: String) async -> Bool
    func lockTunnelForShutdown(endpoint: String) async
    func activeTunnelRecord(for endpoint: String) async -> ActiveColabTunnelRecord?
    func isTunnelLockedForShutdown(endpoint: String) async -> Bool
    func openCloudflareExposure(
        accountID: String,
        sessionName: String,
        remotePort: Int,
        exposureMinutes: Int
    ) async throws -> ComputePublicExposureHandle
    func closeCloudflareExposure(accountID: String, sessionName: String) async
    func inspectSSHKeyStatus() async -> ComputeSSHKeyStatus
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus
    func probeColabVersion() async -> String?
    func shutdownLocalSubprocessesOnly() async
}

/// Thread-safe event collector for a running `drive_mount.py` `StreamingProcessSession`.
private final class DriveMountEventCollector: @unchecked Sendable {
    enum DriveChallengeOutcome: Sendable {
        case authURL(URL)
        case completedImmediately
    }

    private struct State {
        var authURL: URL?
        var completed = false
        var cancelled = false
        var errorCode: String?
        var exitResult: StreamingProcessExitResult?
        var challengeWaiter: CheckedContinuation<DriveChallengeOutcome, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func handleStdoutLine(_ line: String) {
        let prefix = "HIMALAYA_DRIVE_EVENT:"
        guard let range = line.range(of: prefix) else { return }
        let jsonText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = obj["event"] as? String
        else {
            return
        }
        let rawURL = obj["url"] as? String
        let parsedErrorCode = (obj["error_code"] as? String) ?? (obj["error_type"] as? String) ?? "drive_mount_error"

        enum Action {
            case none
            case resumeSuccess(CheckedContinuation<DriveChallengeOutcome, any Error>, DriveChallengeOutcome)
            case resumeFailure(CheckedContinuation<DriveChallengeOutcome, any Error>, ComputeBackendError)
        }

        let action: Action = state.withLock { st in
            switch event {
            case "auth_url":
                if let rawURL,
                   let url = URL(string: rawURL),
                   url.scheme?.lowercased() == "https",
                   let host = url.host,
                   !host.isEmpty
                {
                    st.authURL = url
                    if let waiter = st.challengeWaiter {
                        st.challengeWaiter = nil
                        return .resumeSuccess(waiter, .authURL(url))
                    }
                }
            case "completed":
                st.completed = true
                if let waiter = st.challengeWaiter {
                    st.challengeWaiter = nil
                    return .resumeSuccess(waiter, .completedImmediately)
                }
            case "cancelled":
                st.cancelled = true
                if let waiter = st.challengeWaiter {
                    st.challengeWaiter = nil
                    return .resumeFailure(waiter, .cancelled)
                }
            case "error":
                st.errorCode = parsedErrorCode
                if let waiter = st.challengeWaiter {
                    st.challengeWaiter = nil
                    return .resumeFailure(waiter, .driveMountUnverified)
                }
            default:
                break
            }
            return .none
        }

        switch action {
        case .none:
            break
        case .resumeSuccess(let waiter, let outcome):
            waiter.resume(returning: outcome)
        case .resumeFailure(let waiter, let error):
            waiter.resume(throwing: error)
        }
    }

    func markExited(_ result: StreamingProcessExitResult) {
        let waiterToFail: (CheckedContinuation<DriveChallengeOutcome, any Error>, ComputeBackendError)? = state.withLock { st in
            st.exitResult = result
            guard let waiter = st.challengeWaiter else { return nil }
            st.challengeWaiter = nil
            if result.oauthPromptDetected {
                return (waiter, .oauthAuthorizationRequired)
            }
            if st.cancelled || result.cancelled {
                return (waiter, .cancelled)
            }
            return (waiter, .driveMountUnverified)
        }
        if let (waiter, error) = waiterToFail {
            waiter.resume(throwing: error)
        }
    }

    func waitForChallenge(timeout: Duration) async throws -> DriveChallengeOutcome {
        try await withThrowingTaskGroup(of: DriveChallengeOutcome.self) { group in
            group.addTask { [self] in
                try await withCheckedThrowingContinuation { continuation in
                    enum Immediate {
                        case none
                        case succeed(DriveChallengeOutcome)
                        case fail(ComputeBackendError)
                    }
                    let immediate: Immediate = self.state.withLock { st in
                        if let url = st.authURL {
                            return .succeed(.authURL(url))
                        }
                        if st.completed {
                            return .succeed(.completedImmediately)
                        }
                        if st.cancelled {
                            return .fail(.cancelled)
                        }
                        if st.errorCode != nil {
                            return .fail(.driveMountUnverified)
                        }
                        if let exitResult = st.exitResult {
                            if exitResult.oauthPromptDetected {
                                return .fail(.oauthAuthorizationRequired)
                            }
                            return .fail(.driveMountUnverified)
                        }
                        st.challengeWaiter = continuation
                        return .none
                    }
                    switch immediate {
                    case .none:
                        break
                    case .succeed(let outcome):
                        continuation.resume(returning: outcome)
                    case .fail(let error):
                        continuation.resume(throwing: error)
                    }
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ComputeBackendError.driveMountUnverified
            }
            guard let first = try await group.next() else {
                throw ComputeBackendError.driveMountUnverified
            }
            group.cancelAll()
            self.cancelPendingWaiter(with: .driveMountUnverified)
            return first
        }
    }

    func cancelPendingWaiter(with error: ComputeBackendError) {
        let waiter: CheckedContinuation<DriveChallengeOutcome, any Error>? = state.withLock { st in
            let w = st.challengeWaiter
            st.challengeWaiter = nil
            return w
        }
        waiter?.resume(throwing: error)
    }

    func snapshot() -> (completed: Bool, cancelled: Bool, errorCode: String?) {
        state.withLock { ($0.completed, $0.cancelled, $0.errorCode) }
    }
}

/// Thread-safe lifecycle & stderr collector for an active OpenSSH tunnel session.
/// Allows non-destructive early-exit observation without cancelling `StreamingProcessSession.waitUntilExited()`.
private final class TunnelLifecycleCollector: @unchecked Sendable {
    private struct State {
        var stderrLines: [String] = []
        var exitResult: StreamingProcessExitResult?
        var earlyExitWaiter: CheckedContinuation<StreamingProcessExitResult?, Never>?
        var intentionalClose = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func markIntentionalClose() {
        state.withLock { $0.intentionalClose = true }
    }

    func isIntentionalClose() -> Bool {
        state.withLock { $0.intentionalClose }
    }

    func appendStderr(_ line: String) {
        state.withLock { st in
            st.stderrLines.append(line)
            if st.stderrLines.count > 64 {
                st.stderrLines.removeFirst(st.stderrLines.count - 64)
            }
        }
    }

    func markExited(_ result: StreamingProcessExitResult) {
        let waiter: CheckedContinuation<StreamingProcessExitResult?, Never>? = state.withLock { st in
            st.exitResult = result
            let existing = st.earlyExitWaiter
            st.earlyExitWaiter = nil
            return existing
        }
        waiter?.resume(returning: result)
    }

    func cancelEarlyExitWaiter() {
        let waiter: CheckedContinuation<StreamingProcessExitResult?, Never>? = state.withLock { st in
            let existing = st.earlyExitWaiter
            st.earlyExitWaiter = nil
            return existing
        }
        waiter?.resume(returning: nil)
    }

    /// Observes whether the tunnel exits within `gracePeriod` WITHOUT terminating the tunnel when the timer elapses.
    func waitForEarlyExit(gracePeriod: Duration) async -> StreamingProcessExitResult? {
        await withTaskGroup(of: StreamingProcessExitResult?.self) { group in
            group.addTask { [self] in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        let existing: StreamingProcessExitResult? = self.state.withLock { st in
                            if let res = st.exitResult {
                                return res
                            }
                            st.earlyExitWaiter = continuation
                            return nil
                        }
                        if let existing {
                            continuation.resume(returning: existing)
                        }
                    }
                } onCancel: {
                    self.cancelEarlyExitWaiter()
                }
            }
            group.addTask {
                try? await Task.sleep(for: gracePeriod)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            self.cancelEarlyExitWaiter()
            return first
        }
    }

    func joinedStderr() -> String {
        state.withLock { $0.stderrLines.joined(separator: "\n") }
    }
}

/// Production Colab CLI, Python bridge, Drive mount, workload bootstrap, and hardened OpenSSH tunnel runner.
///
/// Enforces every safety contract:
/// - Proxy environment sanitization via `DirectOriginalEngine.buildProxyEnvironment` + `applyEnvironment`
///   stripping stale host `HTTP(S)_PROXY` under `.direct` and `.socks5Only`, and fail-closed `PySocks` check.
/// - `colab new` injects `COLAB_CLI_ASSIGN_RETRIES=0`, strips `--high-mem` on G4/H100, prevents session name
///   collisions, and immediately `SIGKILL`s process groups on non-interactive OAuth stderr prompts.
/// - `stopAndVerifySession` ALWAYS locks & terminates the local SSH tunnel FIRST, routes unnamed `[?]` or
///   cross-account instances through `unassignEndpointBridge --account-id`, and polls `assignments` to verify
///   disappearance (returning `verifiedStopped: false` on timeout; never falsely reporting stopped).
/// - `bootstrapWorkload` / `openCloudflareExposure` combine `remotePopSensitiveEnvPrelude` with
///   `ColabHistoryRedactor.withGuaranteedRedaction` across success, failure, and cancellation paths.
/// - `shutdownLocalSubprocessesOnly()` tears down ONLY local tunnels/helpers and NEVER stops remote VMs.
public actor ColabCLIRunner: ColabCLIRunning {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabCLIRunner")
    public static let adoptedExternalSessionPrefix = "himalaya-adopt-"

    private struct ActiveTunnelEntry {
        let record: ActiveColabTunnelRecord
        let session: StreamingProcessSession
        let lifecycleCollector: TunnelLifecycleCollector
        let drainTask: Task<Void, Never>
    }

    private struct PendingDriveMountEntry {
        let session: StreamingProcessSession
        let collector: DriveMountEventCollector
        let drainTask: Task<Void, Never>
        let completedImmediately: Bool
    }

    public nonisolated let paths: AppSupportPaths
    public nonisolated let homeDirectoryURL: URL

    private let slotCoordinator: ColabSlotCoordinator
    private let secretStore: ComputeSecretStore
    private let proxyConfigProvider: @Sendable () -> ProxyConfig
    private let toolchainProvider: @Sendable () async -> ColabToolchainSnapshot
    private let baseEnvironmentProvider: @Sendable () -> [String: String]
    private let sshExecutableURL: URL
    private let sshKeygenExecutableURL: URL
    private let processInspector: ManagedProcessInspector
    private let stopVerificationTimeout: Duration
    private let stopVerificationPollInterval: Duration
    private let tunnelStartupGracePeriod: Duration
    private let driveChallengeTimeout: Duration
    private let driveConfirmTimeout: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    private var activeTunnels: [String: ActiveTunnelEntry] = [:]
    private var lockedShutdownEndpoints: Set<String> = []
    private var pendingDriveMounts: [String: PendingDriveMountEntry] = [:]
    private var measuredVRAMGBBySession: [String: Double] = [:]

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        slotCoordinator: ColabSlotCoordinator,
        secretStore: ComputeSecretStore,
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig,
        toolchainProvider: @escaping @Sendable () async -> ColabToolchainSnapshot,
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"),
        sshKeygenExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
        processInspector: ManagedProcessInspector = .live(),
        stopVerificationTimeout: Duration = .seconds(12),
        stopVerificationPollInterval: Duration = .milliseconds(250),
        tunnelStartupGracePeriod: Duration = .seconds(8),
        driveChallengeTimeout: Duration = .seconds(20),
        driveConfirmTimeout: Duration = .seconds(60),
        logCenter: AppLogCenter? = .shared,
        logCategory: AppLogCategory = .app
    ) {
        self.paths = paths
        self.slotCoordinator = slotCoordinator
        self.secretStore = secretStore
        self.proxyConfigProvider = proxyConfigProvider
        self.toolchainProvider = toolchainProvider
        self.baseEnvironmentProvider = baseEnvironmentProvider
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL
        self.sshExecutableURL = sshExecutableURL.standardizedFileURL
        self.sshKeygenExecutableURL = sshKeygenExecutableURL.standardizedFileURL
        self.processInspector = processInspector
        self.stopVerificationTimeout = stopVerificationTimeout
        self.stopVerificationPollInterval = stopVerificationPollInterval
        self.tunnelStartupGracePeriod = tunnelStartupGracePeriod
        self.driveChallengeTimeout = driveChallengeTimeout
        self.driveConfirmTimeout = driveConfirmTimeout
        self.logCenter = logCenter
        self.logCategory = logCategory
    }

    // MARK: - Subprocess Environment Sanitization

    /// Constructs a validated subprocess environment that explicitly strips inherited host
    /// `HTTP(S)_PROXY` under `.direct` and `.socks5Only`, pins `HOME` to `homeDirectory`,
    /// and auto-heals `SSL_CERT_FILE` from `certifiBundlePath` when unset by the user.
    public static func buildSubprocessEnvironment(
        proxyConfig: ProxyConfig,
        baseEnvironment: [String: String],
        homeDirectory: URL,
        certifiBundlePath: String? = nil,
        extraEnvironment: [String: String] = [:]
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
            to: baseEnvironment
        )
        merged["HOME"] = homeDirectory.standardizedFileURL.path
        let existingSSLCert = merged["SSL_CERT_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingSSLCert.isEmpty,
           let certifiPath = certifiBundlePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !certifiPath.isEmpty
        {
            merged["SSL_CERT_FILE"] = certifiPath
        }
        for (key, value) in extraEnvironment {
            merged[key] = value
        }
        return merged
    }

    // MARK: - Usage & Server Sessions

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let result = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: ["--config", stateFileURL.path, "usage"],
                environment: env,
                timeout: .seconds(20),
                abortOnNonInteractiveOAuthPrompt: true
            )
        }

        if result.exit.oauthPromptDetected {
            _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        if result.exit.timedOut {
            throw ComputeBackendError.proxyOffline
        }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(
                command: "colab usage",
                exitCode: result.exit.exitCode,
                stdout: result.stdout,
                stderr: result.stderr
            )
            let mapped = ColabSlotCoordinator.mapCLIError(
                stdout: result.stdout,
                stderr: result.stderr,
                exitCode: result.exit.exitCode
            )
            if mapped == .oauthAuthorizationRequired {
                _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            }
            throw mapped
        }

        let snapshot = Self.parseUsageSnapshot(stdout: result.stdout, now: Date())
        _ = try? await slotCoordinator.updateAccountMetadata(
            accountID: accountID,
            isExpired: false,
            lastKnownBalanceCU: snapshot.balanceCU,
            lastSyncedAt: snapshot.fetchedAt
        )
        return snapshot
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let (result, stateFileURL) = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            let cmd = try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: ["--config", stateFileURL.path, "sessions"],
                environment: env,
                timeout: .seconds(20),
                abortOnNonInteractiveOAuthPrompt: true
            )
            return (cmd, stateFileURL)
        }

        if result.exit.oauthPromptDetected {
            _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        if result.exit.timedOut {
            throw ComputeBackendError.proxyOffline
        }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(
                command: "colab sessions",
                exitCode: result.exit.exitCode,
                stdout: result.stdout,
                stderr: result.stderr
            )
            let mapped = ColabSlotCoordinator.mapCLIError(
                stdout: result.stdout,
                stderr: result.stderr,
                exitCode: result.exit.exitCode
            )
            if mapped == .oauthAuthorizationRequired {
                _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            }
            throw mapped
        }

        let localManagedNames = Self.readLocalManagedSessionMap(stateFileURL: stateFileURL)
        return Self.parseServerSessions(
            stdout: result.stdout,
            accountID: accountID,
            localManagedByEndpoint: localManagedNames
        )
    }

    // MARK: - Runtime Allocation (`COLAB_CLI_ASSIGN_RETRIES=0`, G4/H100 `--high-mem` Strip, Collision Guard)

    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let effectiveHighMem = request.accelerator.effectiveHighMemFlag(requested: request.requestHighMem)

        // Force COLAB_CLI_ASSIGN_RETRIES=0 to prevent hidden 3x CLI backoff loops behind the FSM,
        // and align COLAB_CLI_REQUEST_TIMEOUT with our 60s allocation timeout when not user-specified.
        var allocateExtraEnv: [String: String] = ["COLAB_CLI_ASSIGN_RETRIES": "0"]
        let existingReqTimeout = baseEnvironmentProvider()["COLAB_CLI_REQUEST_TIMEOUT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if existingReqTimeout.isEmpty {
            allocateExtraEnv["COLAB_CLI_REQUEST_TIMEOUT"] = "50"
        }
        let env = try makeSubprocessEnv(
            proxyConfig: proxyConfig,
            certifiBundlePath: certifiBundlePath,
            extraEnvironment: allocateExtraEnv
        )
        let capturedLogCenter = logCenter
        let capturedLogCategory = logCategory

        let allocated: (endpoint: String, sessionName: String, measuredVRAMGB: Double) =
            try await slotCoordinator.withExclusiveAccountSlot(accountID: request.accountID) { stateFileURL in
                let uniqueSessionName = try Self.resolveCollisionFreeSessionName(
                    requested: request.sessionName,
                    stateFileURL: stateFileURL
                )

                var args: [String] = [
                    "--config", stateFileURL.path,
                    "new",
                    "--gpu", request.accelerator.cliFlagValue
                ]
                // Hard contract: G4 and H100 NEVER emit --high-mem.
                if effectiveHighMem && request.accelerator.supportsHighMem {
                    args.append("--high-mem")
                }
                args.append(contentsOf: ["-s", uniqueSessionName])

                let newResult = try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: args,
                    environment: env,
                    timeout: .seconds(60),
                    abortOnNonInteractiveOAuthPrompt: true
                )

                if newResult.exit.oauthPromptDetected {
                    throw ComputeBackendError.oauthAuthorizationRequired
                }
                if newResult.exit.cancelled {
                    throw ComputeBackendError.cancelled
                }
                if newResult.exit.timedOut {
                    throw ComputeBackendError.allocationCapacity503
                }
                guard newResult.exit.exitCode == 0 else {
                    capturedLogCenter?.warning(
                        category: capturedLogCategory,
                        source: "Compute",
                        Self.formatCLIErrorLog(
                            command: "colab new",
                            exitCode: newResult.exit.exitCode,
                            stdout: newResult.stdout,
                            stderr: newResult.stderr
                        )
                    )
                    throw ColabSlotCoordinator.mapCLIError(
                        stdout: newResult.stdout,
                        stderr: newResult.stderr,
                        exitCode: newResult.exit.exitCode
                    )
                }

                let endpoint = Self.parseAllocatedEndpoint(
                    stdout: newResult.stdout,
                    stderr: newResult.stderr,
                    sessionName: uniqueSessionName,
                    stateFileURL: stateFileURL
                )
                guard let endpoint, Self.isValidEndpoint(endpoint) else {
                    throw ComputeBackendError.backendFailure(code: "allocate_endpoint_unparsed")
                }

                // Measure real GPU VRAM via nvidia-smi so A100 40GB vs 80GB is grounded in truth.
                let vramProbeScript = """
                import subprocess, sys
                try:
                    out = subprocess.check_output(
                        ["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"],
                        text=True,
                        timeout=15
                    ).strip().splitlines()[0].strip()
                    print("HIMALAYA_VRAM_MIB:" + out)
                except Exception as exc:
                    print("HIMALAYA_VRAM_ERR:" + type(exc).__name__)
                    sys.exit(1)
                """

                let vramExec = try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: [
                        "--config", stateFileURL.path,
                        "exec",
                        "-s", uniqueSessionName
                    ],
                    environment: env,
                    timeout: .seconds(30),
                    abortOnNonInteractiveOAuthPrompt: true,
                    stdinPayload: vramProbeScript
                )

                if vramExec.exit.oauthPromptDetected {
                    throw ComputeBackendError.oauthAuthorizationRequired
                }

                let measuredGB = Self.parseMeasuredVRAMGB(stdout: vramExec.stdout)
                    ?? request.accelerator.conservativeWorstCaseVRAMGB

                return (endpoint: endpoint, sessionName: uniqueSessionName, measuredVRAMGB: measuredGB)
            }

        lockedShutdownEndpoints.remove(allocated.endpoint)
        measuredVRAMGBBySession[allocated.sessionName] = allocated.measuredVRAMGB
        logInfo("Allocated Colab session \(allocated.sessionName) (\(request.accelerator.cliFlagValue), \(allocated.measuredVRAMGB) GiB)")

        return ComputeAllocationResult(
            endpoint: allocated.endpoint,
            sessionName: allocated.sessionName,
            accelerator: request.accelerator,
            measuredVRAMGB: allocated.measuredVRAMGB,
            isHighMem: effectiveHighMem
        )
    }

    // MARK: - External Session Adoption & Non-Destructive Detach

    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String {
        guard Self.isValidEndpoint(endpoint) else {
            throw ComputeBackendError.backendFailure(code: "invalid_endpoint")
        }

        let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)
        let syntheticName = try Self.makeSyntheticSessionName(for: endpoint)

        // Real google-colab-cli StateStore schema is top-level `{ "<session>": SessionState }`.
        // Leaving `token_expires_at` omitted causes `common.py` to refresh proxy `token`/`url` via `list_assignments()`.
        var rootObj = Self.readRawStateJSON(at: stateFileURL)
        rootObj[syntheticName] = [
            "name": syntheticName,
            "endpoint": endpoint,
            "token": "",
            "url": ""
        ]
        try Self.writeRawStateJSON(rootObj, to: stateFileURL)

        lockedShutdownEndpoints.remove(endpoint)
        logInfo("Adopted external endpoint into isolated synthetic session \(syntheticName)")
        return syntheticName
    }

    public func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async {
        // Strictly local detachment: close local tunnel and prune synthetic state entry; NEVER unassign remote VM.
        await closeLocalTunnel(endpoint: endpoint)
        guard let stateFileURL = try? await slotCoordinator.accountStateFileURL(for: accountID) else {
            return
        }
        var rootObj = Self.readRawStateJSON(at: stateFileURL)
        var changed = false
        for (name, rawEntry) in rootObj {
            if name.hasPrefix(Self.adoptedExternalSessionPrefix),
               let entry = rawEntry as? [String: Any],
               (entry["endpoint"] as? String) == endpoint
            {
                rootObj.removeValue(forKey: name)
                changed = true
            }
        }
        if changed {
            try? Self.writeRawStateJSON(rootObj, to: stateFileURL)
        }
    }

    // MARK: - Stop & Verify (Tunnel Lock FIRST -> Teardown -> Assignments Verification)

    public func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool
    ) async throws -> ComputeStopVerificationResult {
        guard Self.isValidEndpoint(endpoint) else {
            throw ComputeBackendError.backendFailure(code: "invalid_endpoint")
        }

        // MANDATORY STEP 1: Lock and terminate local SSH tunnel FIRST so reconnect cannot race teardown.
        await lockTunnelForShutdown(endpoint: endpoint)

        if let sessionName {
            measuredVRAMGBBySession.removeValue(forKey: sessionName)
            await cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
        }

        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let activeAccount = try? await slotCoordinator.activeAccount()
        let isCrossAccount = activeAccount?.id != accountID
        let useDirectBridge = (sessionName == nil) || isCrossAccount

        // Optional Step 2: Best-effort bounded flush/save before shutdown when requested on a named session.
        if saveToDrive, let sessionName, !isCrossAccount {
            _ = try? await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
                _ = try? await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: [
                        "--config", stateFileURL.path,
                        "exec",
                        "-s", sessionName
                    ],
                    environment: env,
                    timeout: .seconds(8),
                    abortOnNonInteractiveOAuthPrompt: true,
                    stdinPayload: "import os\nos.sync()\n"
                )
            }
        }

        // Step 3: Execute teardown (unnamed `[?]` or cross-account ALWAYS uses unassignEndpointBridge --account-id).
        if useDirectBridge {
            let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)
            let bridgeResult = try await runUnassignEndpointBridge(
                cliPythonURL: cliPythonURL,
                stateFileURL: stateFileURL,
                endpoint: endpoint,
                accountID: accountID,
                environment: env,
                skipVerify: false
            )
            if bridgeResult.verifiedAbsent {
                logInfo("Verified remote endpoint stopped via isolated unassign bridge")
                return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
            }
            // Fall through to bounded verification polling loop to avoid false-green or premature failure.
            let verified = await pollUntilEndpointAbsentViaBridge(
                cliPythonURL: cliPythonURL,
                stateFileURL: stateFileURL,
                endpoint: endpoint,
                accountID: accountID,
                environment: env
            )
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: verified)
        } else if let sessionName {
            var stopSucceededOr404 = false
            let stopOutcome = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
                try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: ["--config", stateFileURL.path, "stop", "-s", sessionName],
                    environment: env,
                    timeout: .seconds(25),
                    abortOnNonInteractiveOAuthPrompt: true
                )
            }

            if stopOutcome.exit.oauthPromptDetected {
                throw ComputeBackendError.oauthAuthorizationRequired
            }

            let combined = "\(stopOutcome.stdout)\n\(stopOutcome.stderr)".lowercased()
            if stopOutcome.exit.exitCode == 0 || combined.contains("404") || combined.contains("not found") {
                stopSucceededOr404 = true
            }

            if !stopSucceededOr404 {
                // Fallback to direct Client.unassign bridge for stubborn or out-of-sync local state.
                let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)
                _ = try? await runUnassignEndpointBridge(
                    cliPythonURL: cliPythonURL,
                    stateFileURL: stateFileURL,
                    endpoint: endpoint,
                    accountID: accountID,
                    environment: env,
                    skipVerify: true
                )
            }

            // Step 4: Mandatory assignments verification loop — NEVER falsely report stopped on timeout.
            let verified = await pollUntilEndpointAbsentViaSessions(
                accountID: accountID,
                endpoint: endpoint
            )
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: verified)
        }

        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
    }

    // MARK: - Google Drive Consent & Dual Verification (`/proc/mounts` `fuse.drive` + `MyDrive`)

    public func requestDriveMount(
        accountID: String,
        sessionName: String
    ) async throws -> ComputeDriveMountChallenge {
        do {
            try ColabHistoryRedactor.validateSessionName(sessionName)
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_session_name")
        }

        await cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        // Ensure the global active slot matches `accountID` before launching the long-lived Drive helper.
        try await slotCoordinator.switchActiveAccount(accountID: accountID)
        let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)

        let config = StreamingProcessConfiguration(
            executable: cliPythonURL,
            arguments: [
                "-c",
                ColabPythonBridgeScripts.driveMountBridge,
                "--config", stateFileURL.path,
                "-s", sessionName,
                "--mount-path", "/content/drive",
                "--timeout", "120"
            ],
            environment: env,
            enableStdin: true,
            timeout: .seconds(150),
            abortOnNonInteractiveOAuthPrompt: true
        )

        let process: StreamingProcessSession
        do {
            process = try StreamingProcessSession.launch(configuration: config, inspector: processInspector)
        } catch {
            throw ComputeBackendError.toolchainMissing
        }

        let collector = DriveMountEventCollector()
        let drainTask = Task {
            for await event in process.events {
                switch event {
                case .stdoutLine(let line):
                    collector.handleStdoutLine(line)
                case .stderrLine:
                    break
                case .exited(let result):
                    collector.markExited(result)
                }
            }
        }

        let outcome: DriveMountEventCollector.DriveChallengeOutcome
        do {
            outcome = try await collector.waitForChallenge(timeout: driveChallengeTimeout)
        } catch {
            _ = try? process.writeStdinLine("cancel")
            process.terminate()
            _ = await process.waitUntilExited()
            drainTask.cancel()
            if let backendErr = error as? ComputeBackendError {
                throw backendErr
            }
            throw ComputeBackendError.driveMountUnverified
        }

        let key = Self.driveKey(accountID: accountID, sessionName: sessionName)
        switch outcome {
        case .authURL(let url):
            pendingDriveMounts[key] = PendingDriveMountEntry(
                session: process,
                collector: collector,
                drainTask: drainTask,
                completedImmediately: false
            )
            return ComputeDriveMountChallenge(
                authorizationURL: url,
                expiresAt: Date().addingTimeInterval(120)
            )
        case .completedImmediately:
            pendingDriveMounts[key] = PendingDriveMountEntry(
                session: process,
                collector: collector,
                drainTask: drainTask,
                completedImmediately: true
            )
            // Safe placeholder HTTPS URL representing already-authorized Drive consent ready for confirm/verify.
            guard let fallbackURL = URL(string: "https://accounts.google.com/o/oauth2/auth") else {
                throw ComputeBackendError.driveMountUnverified
            }
            return ComputeDriveMountChallenge(
                authorizationURL: fallbackURL,
                expiresAt: Date().addingTimeInterval(120)
            )
        }
    }

    public func confirmDriveMountAndVerify(
        accountID: String,
        sessionName: String
    ) async throws -> ComputeDriveMountResult {
        do {
            try ColabHistoryRedactor.validateSessionName(sessionName)
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_session_name")
        }

        let key = Self.driveKey(accountID: accountID, sessionName: sessionName)
        if let pending = pendingDriveMounts.removeValue(forKey: key) {
            if !pending.completedImmediately {
                do {
                    try pending.session.writeStdinLine("continue")
                } catch {
                    pending.session.terminate()
                    _ = await pending.session.waitUntilExited()
                    pending.drainTask.cancel()
                    throw ComputeBackendError.driveMountUnverified
                }
            }

            let exitResult: StreamingProcessExitResult
            do {
                exitResult = try await Self.waitForExit(pending.session, timeout: driveConfirmTimeout)
            } catch {
                _ = try? pending.session.writeStdinLine("cancel")
                pending.session.terminate()
                _ = await pending.session.waitUntilExited()
                pending.drainTask.cancel()
                throw ComputeBackendError.driveMountUnverified
            }

            await pending.drainTask.value
            let snap = pending.collector.snapshot()
            if exitResult.oauthPromptDetected {
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            if snap.cancelled || exitResult.cancelled {
                throw ComputeBackendError.cancelled
            }
            guard exitResult.exitCode == 0, snap.completed, snap.errorCode == nil else {
                return ComputeDriveMountResult(
                    isMounted: false,
                    mountPoint: nil,
                    verifiedViaProcMounts: false,
                    hasMyDriveDirectory: false
                )
            }
        }

        // Independent anti-false-green verification via `/proc/mounts` `fuse.drive` AND `MyDrive`.
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let verifyScript = ColabPythonBridgeScripts.verifyFuseDriveMountScript(mountPoint: "/content/drive")
        let checkResult = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: [
                    "--config", stateFileURL.path,
                    "exec",
                    "-s", sessionName
                ],
                environment: env,
                timeout: .seconds(25),
                abortOnNonInteractiveOAuthPrompt: true,
                stdinPayload: verifyScript
            )
        }

        if checkResult.exit.oauthPromptDetected {
            throw ComputeBackendError.oauthAuthorizationRequired
        }

        return Self.parseDriveVerificationResult(stdout: checkResult.stdout)
    }

    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {
        let key = Self.driveKey(accountID: accountID, sessionName: sessionName)
        guard let pending = pendingDriveMounts.removeValue(forKey: key) else {
            return
        }
        pending.collector.cancelPendingWaiter(with: .cancelled)
        _ = try? pending.session.writeStdinLine("cancel")
        pending.session.closeStdin()
        _ = try? await Self.waitForExit(pending.session, timeout: .seconds(2))
        if pending.session.isSameProcessAlive() {
            pending.session.terminate()
            _ = await pending.session.waitUntilExited()
        }
        pending.drainTask.cancel()
    }

    // MARK: - Remote Workload Bootstrap & Watchdog (Guaranteed Dual-Side Secret Redaction)

    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws {
        let historyFileURL: URL
        do {
            historyFileURL = try ColabHistoryRedactor.historyFileURL(
                homeDirectory: homeDirectoryURL,
                sessionName: sessionName
            )
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_session_name")
        }

        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        var injectedEnvPairs: [(key: String, value: String)] = []
        if let hfToken = try? secretStore.token(for: .huggingFaceToken), !hfToken.isEmpty {
            injectedEnvPairs.append(("HF_TOKEN", hfToken))
        }
        if config.enableCloudflareTunnel,
           let cfToken = try? secretStore.token(for: .cloudflareTunnelToken),
           !cfToken.isEmpty
        {
            injectedEnvPairs.append(("CF_TUNNEL_TOKEN", cfToken))
        }

        let frozenEnvPairs = injectedEnvPairs
        let secretKeys = frozenEnvPairs.map(\.key)
        let secretValues = frozenEnvPairs.map(\.value)

        let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(
            keys: secretKeys.isEmpty ? ["HF_TOKEN", "CF_TUNNEL_TOKEN"] : secretKeys
        )
        let maxRunMinutes = Self.readPersistedMaxRunMinutes(historyFileURL: paths.computeHistoryFileURL)
        let measuredVRAMGB = measuredVRAMGBBySession[sessionName]
        let remoteScript = Self.buildRemoteWorkloadScript(
            prelude: prelude,
            config: config,
            maxRunMinutes: maxRunMinutes,
            measuredVRAMGB: measuredVRAMGB
        )

        onProgress(ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.05))

        let (progressStream, progressContinuation) = AsyncStream.makeStream(of: ComputeWorkloadProgress.self)
        let coordinator = slotCoordinator
        let capturedLogCenter = logCenter
        let capturedLogCategory = logCategory
        let execTask = Task<Void, any Error> {
            defer { progressContinuation.finish() }
            try await Self.executeRedactedBootstrap(
                slotCoordinator: coordinator,
                accountID: accountID,
                sessionName: sessionName,
                colabURL: colabURL,
                environment: env,
                historyFileURL: historyFileURL,
                envPairs: frozenEnvPairs,
                secretValues: secretValues,
                remoteScript: remoteScript,
                progressContinuation: progressContinuation,
                logCenter: capturedLogCenter,
                logCategory: capturedLogCategory
            )
        }

        await withTaskCancellationHandler {
            for await update in progressStream {
                onProgress(update)
            }
        } onCancel: {
            execTask.cancel()
        }

        try await execTask.value
        onProgress(ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0))
    }

    private static func executeRedactedBootstrap(
        slotCoordinator: ColabSlotCoordinator,
        accountID: String,
        sessionName: String,
        colabURL: URL,
        environment: [String: String],
        historyFileURL: URL,
        envPairs: [(key: String, value: String)],
        secretValues: [String],
        remoteScript: String,
        progressContinuation: AsyncStream<ComputeWorkloadProgress>.Continuation,
        logCenter: AppLogCenter?,
        logCategory: AppLogCategory
    ) async throws {
        // Mandatory contract: redact `<HOME>/.config/colab-cli/history/<session>.jsonl` across
        // success, error, AND Task cancellation paths.
        try await ColabHistoryRedactor.withGuaranteedRedaction(
            historyFileURL: historyFileURL,
            secrets: secretValues
        ) {
            let execOutcome = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
                var args: [String] = [
                    "--config", stateFileURL.path,
                    "exec",
                    "-s", sessionName,
                    "--timeout", "0"
                ]
                for pair in envPairs {
                    args.append(contentsOf: ["--env", "\(pair.key)=\(pair.value)"])
                }

                return try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: args,
                    environment: environment,
                    timeout: .seconds(600),
                    abortOnNonInteractiveOAuthPrompt: true,
                    stdinPayload: remoteScript,
                    onStdoutLine: { line in
                        if let progress = Self.parseWorkloadProgress(from: line) {
                            progressContinuation.yield(progress)
                        }
                    }
                )
            }

            if execOutcome.exit.oauthPromptDetected {
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            if execOutcome.exit.cancelled {
                throw ComputeBackendError.cancelled
            }
            if execOutcome.exit.timedOut {
                throw ComputeBackendError.backendFailure(code: "workload_bootstrap_timeout")
            }
            guard execOutcome.exit.exitCode == 0 else {
                logCenter?.warning(
                    category: logCategory,
                    source: "Compute",
                    Self.formatCLIErrorLog(
                        command: "colab exec (bootstrap)",
                        exitCode: execOutcome.exit.exitCode,
                        stdout: execOutcome.stdout,
                        stderr: execOutcome.stderr
                    )
                )
                throw ColabSlotCoordinator.mapCLIError(
                    stdout: execOutcome.stdout,
                    stderr: execOutcome.stderr,
                    exitCode: execOutcome.exit.exitCode
                )
            }
        }
    }

    public func extendWatchdogDeadline(
        accountID: String,
        sessionName: String,
        additionalSeconds: Int
    ) async throws {
        do {
            try ColabHistoryRedactor.validateSessionName(sessionName)
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_session_name")
        }

        let clampedSeconds = max(60, min(additionalSeconds, 43_200))
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let script = """
        import json, os, time
        deadline_path = "/tmp/himalaya-watchdog.deadline"
        config_path = "/tmp/himalaya-watchdog.json"
        now = time.time()
        try:
            with open(deadline_path, "r", encoding="utf-8") as fh:
                current = float(fh.read().strip())
        except Exception:
            current = now
        updated = max(current, now) + \(clampedSeconds)
        with open(deadline_path, "w", encoding="utf-8") as fh:
            fh.write(f"{updated:.2f}\\n")
        try:
            cfg = {}
            if os.path.isfile(config_path):
                with open(config_path, "r", encoding="utf-8") as fh:
                    loaded = json.load(fh)
                    if isinstance(loaded, dict):
                        cfg = loaded
            cfg["deadline_epoch"] = updated
            tmp_path = config_path + ".tmp"
            with open(tmp_path, "w", encoding="utf-8") as fh:
                json.dump(cfg, fh)
            os.replace(tmp_path, config_path)
        except Exception:
            pass
        print(f"HIMALAYA_WATCHDOG_DEADLINE:{updated:.2f}")
        """

        let result = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: ["--config", stateFileURL.path, "exec", "-s", sessionName],
                environment: env,
                timeout: .seconds(20),
                abortOnNonInteractiveOAuthPrompt: true,
                stdinPayload: script
            )
        }
        if result.exit.oauthPromptDetected {
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(
                command: "colab exec (watchdog)",
                exitCode: result.exit.exitCode,
                stdout: result.stdout,
                stderr: result.stderr
            )
            throw ColabSlotCoordinator.mapCLIError(
                stdout: result.stdout,
                stderr: result.stderr,
                exitCode: result.exit.exitCode
            )
        }
    }

    // MARK: - Hardened Local SSH Tunnel (FD-3 Guard + `proxy_guard.py` + 4-Tuple Registry)

    public func openLocalTunnel(
        accountID: String,
        sessionName: String?,
        endpoint: String,
        localPort: Int,
        remotePort: Int
    ) async throws -> ComputeTunnelHandle {
        guard Self.isValidEndpoint(endpoint) else {
            throw ComputeBackendError.backendFailure(code: "invalid_endpoint")
        }
        guard !lockedShutdownEndpoints.contains(endpoint) else {
            throw ComputeBackendError.cancelled
        }
        guard ComputeDraftConfig.validatePort(localPort) == nil else {
            throw ComputeBackendError.localPortInUse(localPort)
        }
        guard ComputeDraftConfig.validatePort(remotePort) == nil else {
            throw ComputeBackendError.backendFailure(code: "forbidden_remote_port")
        }

        // Close any stale local tunnel previously owned by Himalaya for this exact endpoint.
        await closeLocalTunnel(endpoint: endpoint)

        // Fail-closed local loopback port availability check.
        guard Self.isLoopbackPortAvailable(localPort) else {
            throw ComputeBackendError.localPortInUse(localPort)
        }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        // Ensure active keyring slot matches `accountID` so `proxy_guard.py` uses the right token.
        try await slotCoordinator.switchActiveAccount(accountID: accountID)
        let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)

        let proxyGuardScriptURL = try ensureProxyGuardScriptOnDisk()
        let targetSessionArg = sessionName ?? endpoint
        let identityFilePath = Self.resolveSupportedSSHIdentityPath(homeDirectory: homeDirectoryURL)

        var proxyCommandParts: [String] = [
            Self.posixShellQuote(cliPythonURL.path),
            Self.posixShellQuote(proxyGuardScriptURL.path),
            "--config",
            Self.posixShellQuote(stateFileURL.path),
            "ssh",
            "--proxy-mode",
            "-s",
            Self.posixShellQuote(targetSessionArg)
        ]
        if let identityFilePath, !identityFilePath.isEmpty {
            proxyCommandParts.append(contentsOf: ["-i", Self.posixShellQuote(identityFilePath)])
        }
        let rawProxyCommand = proxyCommandParts.joined(separator: " ")

        let tunnelSpec = OpenSSHTunnelSpec(
            localPort: localPort,
            remotePort: remotePort,
            proxyCommand: rawProxyCommand,
            remoteHost: "colab-runtime",
            remoteUser: "root",
            identityFilePath: identityFilePath,
            sshExecutableURL: sshExecutableURL
        )

        let guardedConfig: StreamingProcessConfiguration
        do {
            guardedConfig = try OpenSSHTunnelCommandBuilder.buildGuardedConfiguration(
                spec: tunnelSpec,
                environment: env,
                gracePeriodMs: 400
            )
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_ssh_tunnel_spec")
        }

        let session: StreamingProcessSession
        do {
            session = try StreamingProcessSession.launch(configuration: guardedConfig, inspector: processInspector)
        } catch {
            throw ComputeBackendError.toolchainMissing
        }

        let lifecycleCollector = TunnelLifecycleCollector()
        let capturedLogCenter = logCenter
        let capturedLogCategory = logCategory
        let drainTask = Task {
            for await event in session.events {
                switch event {
                case .stderrLine(let line):
                    lifecycleCollector.appendStderr(line)
                    let summary = Self.sanitizeLogSummary(line)
                    if !summary.isEmpty {
                        capturedLogCenter?.warning(
                            category: capturedLogCategory,
                            source: "ComputeTunnel",
                            "SSH tunnel stderr: \(summary)"
                        )
                    }
                case .exited(let result):
                    lifecycleCollector.markExited(result)
                    if !result.cancelled && !lifecycleCollector.isIntentionalClose() && result.exitCode != 0 {
                        let stderrSummary = Self.sanitizeLogSummary(lifecycleCollector.joinedStderr())
                        let detail = stderrSummary.isEmpty ? "" : " (\(stderrSummary))"
                        capturedLogCenter?.warning(
                            category: capturedLogCategory,
                            source: "ComputeTunnel",
                            "SSH tunnel exited unexpectedly with code \(result.exitCode)\(detail)"
                        )
                    }
                case .stdoutLine:
                    break
                }
            }
        }

        // Concurrently await either (a) local loopback port readiness (fast-path return once SSH
        // finishes auth and binds 127.0.0.1:<localPort>) or (b) early process exit (e.g. HTTP 403,
        // proxy_guard exit 3, 404, 429, or port-in-use) up to `tunnelStartupGracePeriod`.
        // NEVER cancels `session.waitUntilExited()` so healthy tunnels stay alive.
        let startupOutcome = await Self.waitForTunnelStartupOutcome(
            collector: lifecycleCollector,
            localPort: localPort,
            gracePeriod: tunnelStartupGracePeriod
        )

        if case .exited(let earlyExit) = startupOutcome {
            await drainTask.value
            let stderrText = lifecycleCollector.joinedStderr()
            throw Self.mapTunnelFailure(exitResult: earlyExit, stderr: stderrText, localPort: localPort)
        }

        if !session.isSameProcessAlive() {
            let exitResult = await session.waitUntilExited()
            await drainTask.value
            let stderrText = lifecycleCollector.joinedStderr()
            throw Self.mapTunnelFailure(exitResult: exitResult, stderr: stderrText, localPort: localPort)
        }

        // Re-check shutdown lock after startup suspension point (prevents race with concurrent stop).
        if lockedShutdownEndpoints.contains(endpoint) {
            lifecycleCollector.markIntentionalClose()
            session.terminate()
            _ = await session.waitUntilExited()
            drainTask.cancel()
            throw ComputeBackendError.cancelled
        }

        let record = ActiveColabTunnelRecord(
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort,
            pid: session.pid,
            identitySnapshot: session.identitySnapshot
        )
        activeTunnels[endpoint] = ActiveTunnelEntry(
            record: record,
            session: session,
            lifecycleCollector: lifecycleCollector,
            drainTask: drainTask
        )

        guard let localURL = URL(string: "http://127.0.0.1:\(localPort)") else {
            await closeLocalTunnel(endpoint: endpoint)
            throw ComputeBackendError.localPortInUse(localPort)
        }

        logInfo("Opened hardened local SSH tunnel on 127.0.0.1:\(localPort) -> remote:\(remotePort) (pid \(session.pid))")
        return ComputeTunnelHandle(
            endpoint: endpoint,
            localPort: localPort,
            remotePort: remotePort,
            localURL: localURL,
            publicURL: nil,
            publicExpiresAt: nil,
            tunnelPID: session.pid
        )
    }

    public func closeLocalTunnel(endpoint: String) async {
        guard let entry = activeTunnels.removeValue(forKey: endpoint) else {
            return
        }
        entry.lifecycleCollector.markIntentionalClose()
        // Close parent stdin FIRST so the FD-3 parent-death guard sends SIGTERM -> bounded SIGKILL
        // to the exact SSH TARGET_PID and `wait "$TARGET_PID"` only returns AFTER SSH has exited.
        entry.session.closeStdin()
        let exitedCleanly = (try? await Self.waitForExit(entry.session, timeout: .seconds(2))) != nil
        if !exitedCleanly {
            entry.session.terminate(gracePeriodMs: 200)
            _ = await entry.session.waitUntilExited()
        }
        entry.drainTask.cancel()
    }

    public func isLocalTunnelAlive(endpoint: String) async -> Bool {
        guard let entry = activeTunnels[endpoint] else {
            return false
        }
        if entry.session.isSameProcessAlive() {
            return true
        }
        activeTunnels.removeValue(forKey: endpoint)
        entry.drainTask.cancel()
        return false
    }

    public func lockTunnelForShutdown(endpoint: String) async {
        lockedShutdownEndpoints.insert(endpoint)
        await closeLocalTunnel(endpoint: endpoint)
    }

    public func activeTunnelRecord(for endpoint: String) async -> ActiveColabTunnelRecord? {
        activeTunnels[endpoint]?.record
    }

    public func isTunnelLockedForShutdown(endpoint: String) async -> Bool {
        lockedShutdownEndpoints.contains(endpoint)
    }

    // MARK: - Optional Remote Cloudflare Exposure

    public func openCloudflareExposure(
        accountID: String,
        sessionName: String,
        remotePort: Int,
        exposureMinutes: Int
    ) async throws -> ComputePublicExposureHandle {
        let historyFileURL: URL
        do {
            historyFileURL = try ColabHistoryRedactor.historyFileURL(
                homeDirectory: homeDirectoryURL,
                sessionName: sessionName
            )
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_session_name")
        }
        guard ComputeDraftConfig.validatePort(remotePort) == nil else {
            throw ComputeBackendError.backendFailure(code: "forbidden_remote_port")
        }

        let proxyConfig = proxyConfigProvider()
        let (colabURL, _, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let cfToken = try? secretStore.token(for: .cloudflareTunnelToken)
        let hasToken = !(cfToken?.isEmpty ?? true)
        let injectedSecrets = cfToken.map { [$0] } ?? []
        let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["CF_TUNNEL_TOKEN"])
        let clampedMinutes = max(5, min(exposureMinutes, 720))

        let remoteScript = """
        \(prelude)
        import os
        import re
        import shutil
        import signal
        import subprocess
        import sys
        import time
        import urllib.parse

        PID_FILE = "/tmp/himalaya-cloudflared.pid"
        LOG_FILE = "/tmp/himalaya-cloudflared.log"
        BIN_FALLBACK = "/tmp/cloudflared"
        EXPOSURE_SECONDS = \(clampedMinutes * 60)

        def _stop_old_pid(pid_path, grace_s=3.0):
            if not os.path.isfile(pid_path):
                return
            try:
                with open(pid_path, "r", encoding="utf-8") as fh:
                    old_pid = int(fh.read().strip())
            except Exception:
                return
            if old_pid <= 1 or old_pid == os.getpid():
                return
            try:
                os.kill(old_pid, signal.SIGTERM)
            except ProcessLookupError:
                try:
                    os.remove(pid_path)
                except OSError:
                    pass
                return
            deadline = time.monotonic() + grace_s
            while time.monotonic() < deadline:
                try:
                    os.kill(old_pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.1)
            else:
                try:
                    os.kill(old_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            try:
                os.remove(pid_path)
            except OSError:
                pass

        def _ensure_cloudflared():
            found = shutil.which("cloudflared")
            if found:
                return found
            if os.path.isfile(BIN_FALLBACK) and os.access(BIN_FALLBACK, os.X_OK):
                return BIN_FALLBACK
            url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"
            subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", BIN_FALLBACK, url], check=True)
            os.chmod(BIN_FALLBACK, 0o755)
            return BIN_FALLBACK

        def _extract_public_url(log_text, is_named):
            if not is_named:
                m = re.search(r"https://[A-Za-z0-9-]+\\.trycloudflare\\.com", log_text)
                return m.group(0) if m else None
            hm = re.search(r'\\\\?"hostname\\\\?"\\s*:\\s*\\\\?"([A-Za-z0-9.-]+\\.[A-Za-z]{2,})\\\\?"', log_text)
            if not hm:
                hm = re.search(r'\\bhostname=([A-Za-z0-9.-]+\\.[A-Za-z]{2,})', log_text)
            if hm:
                host = hm.group(1).strip().rstrip(".,;:)]}'\\"")
                if host and host.lower() != "cloudflare.com" and not host.lower().endswith(".cloudflare.com"):
                    return "https://" + host
            for m in re.finditer(r"https://[A-Za-z0-9._-]+\\.[A-Za-z]{2,}(?:/[^\\s)]*)?", log_text):
                candidate = m.group(0).rstrip(".,;:)]}'\\"")
                parsed = urllib.parse.urlparse(candidate)
                host = (parsed.hostname or "").lower()
                if not host or host == "cloudflare.com" or host.endswith(".cloudflare.com"):
                    continue
                return candidate
            return None

        _stop_old_pid(PID_FILE)
        cf_bin = _ensure_cloudflared()
        token = _himalaya_env.get("CF_TUNNEL_TOKEN")
        is_named = bool(token)
        cmd = [cf_bin, "tunnel", "--no-autoupdate"]
        if is_named:
            cmd.extend(["run", "--token", token])
        else:
            cmd.extend(["--url", "http://127.0.0.1:\(remotePort)"])

        log_fh = open(LOG_FILE, "w", encoding="utf-8")
        try:
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=log_fh,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        finally:
            log_fh.close()

        with open(PID_FILE, "w", encoding="utf-8") as fh:
            fh.write(f"{proc.pid}\\n")

        deadline = time.monotonic() + 25.0
        found_url = None
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                sys.exit(1)
            try:
                with open(LOG_FILE, "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
                found_url = _extract_public_url(text, is_named)
                if found_url:
                    break
            except OSError:
                pass
            time.sleep(0.2)

        if not found_url:
            _stop_old_pid(PID_FILE, grace_s=1.0)
            sys.exit(1)

        # Spawn detached expiry timer that ONLY stops this exact cloudflared PID when exposureMinutes elapses.
        timer_code = (
            "import os, signal, sys, time\\n"
            "pid_file = sys.argv[1]\\n"
            "expected_pid = int(sys.argv[2])\\n"
            "delay_s = float(sys.argv[3])\\n"
            "time.sleep(max(1.0, delay_s))\\n"
            "try:\\n"
            "    with open(pid_file, 'r', encoding='utf-8') as fh:\\n"
            "        current_pid = int(fh.read().strip())\\n"
            "except Exception:\\n"
            "    sys.exit(0)\\n"
            "if current_pid != expected_pid or expected_pid <= 1:\\n"
            "    sys.exit(0)\\n"
            "try:\\n"
            "    os.kill(expected_pid, signal.SIGTERM)\\n"
            "except ProcessLookupError:\\n"
            "    sys.exit(0)\\n"
            "deadline = time.monotonic() + 3.0\\n"
            "while time.monotonic() < deadline:\\n"
            "    try:\\n"
            "        os.kill(expected_pid, 0)\\n"
            "    except ProcessLookupError:\\n"
            "        break\\n"
            "    time.sleep(0.1)\\n"
            "else:\\n"
            "    try:\\n"
            "        os.kill(expected_pid, signal.SIGKILL)\\n"
            "    except ProcessLookupError:\\n"
            "        pass\\n"
            "try:\\n"
            "    os.remove(pid_file)\\n"
            "except OSError:\\n"
            "    pass\\n"
        )
        subprocess.Popen(
            [sys.executable, "-c", timer_code, PID_FILE, str(proc.pid), str(EXPOSURE_SECONDS)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        print("HIMALAYA_CF_URL:" + found_url)
        """

        let execOutcome = try await Self.executeRedactedCloudflareStart(
            slotCoordinator: slotCoordinator,
            accountID: accountID,
            sessionName: sessionName,
            colabURL: colabURL,
            environment: env,
            historyFileURL: historyFileURL,
            cfToken: cfToken,
            injectedSecrets: injectedSecrets,
            remoteScript: remoteScript
        )

        if execOutcome.exit.oauthPromptDetected {
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        guard execOutcome.exit.exitCode == 0,
              let url = Self.parseCloudflareURL(stdout: execOutcome.stdout)
        else {
            throw ComputeBackendError.backendFailure(code: "cloudflare_exposure_failed")
        }

        return ComputePublicExposureHandle(
            publicURL: url,
            expiresAt: Date().addingTimeInterval(Double(clampedMinutes) * 60.0),
            hasQuickAccessKey: !hasToken
        )
    }

    private static func executeRedactedCloudflareStart(
        slotCoordinator: ColabSlotCoordinator,
        accountID: String,
        sessionName: String,
        colabURL: URL,
        environment: [String: String],
        historyFileURL: URL,
        cfToken: String?,
        injectedSecrets: [String],
        remoteScript: String
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        try await ColabHistoryRedactor.withGuaranteedRedaction(
            historyFileURL: historyFileURL,
            secrets: injectedSecrets
        ) {
            try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
                var args: [String] = [
                    "--config", stateFileURL.path,
                    "exec",
                    "-s", sessionName
                ]
                if let cfToken, !cfToken.isEmpty {
                    args.append(contentsOf: ["--env", "CF_TUNNEL_TOKEN=\(cfToken)"])
                }
                return try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: args,
                    environment: environment,
                    timeout: .seconds(35),
                    abortOnNonInteractiveOAuthPrompt: true,
                    stdinPayload: remoteScript
                )
            }
        }
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        guard (try? ColabHistoryRedactor.validateSessionName(sessionName)) != nil else {
            return
        }
        let proxyConfig = proxyConfigProvider()
        guard let (colabURL, _, certifiBundlePath) = try? await resolveValidatedToolchain(for: proxyConfig),
              let env = try? makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        else {
            return
        }

        let stopScript = ColabPythonBridgeScripts.remoteStopByPidFileScript(
            pidFilePath: "/tmp/himalaya-cloudflared.pid",
            graceSeconds: 3.0
        )
        _ = try? await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            _ = try? await Self.runStreamingCommand(
                executable: colabURL,
                arguments: ["--config", stateFileURL.path, "exec", "-s", sessionName],
                environment: env,
                timeout: .seconds(15),
                abortOnNonInteractiveOAuthPrompt: true,
                stdinPayload: stopScript
            )
        }
    }

    // MARK: - Local SSH Keys & Version Probe

    public func inspectSSHKeyStatus() async -> ComputeSSHKeyStatus {
        Self.inspectSSHKeyStatusOnDisk(homeDirectory: homeDirectoryURL)
    }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        let current = Self.inspectSSHKeyStatusOnDisk(homeDirectory: homeDirectoryURL)
        if !regenerate && current == .ed25519Ready {
            return .ed25519Ready
        }

        let sshDir = homeDirectoryURL.appendingPathComponent(".ssh", isDirectory: true).standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: sshDir)
        try FileManager.default.createDirectory(
            at: sshDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(sshDir.path, 0o700)

        let privURL = sshDir.appendingPathComponent("id_ed25519", isDirectory: false)
        let pubURL = sshDir.appendingPathComponent("id_ed25519.pub", isDirectory: false)
        try AtomicFileStore.rejectIfSymlink(at: privURL)
        try AtomicFileStore.rejectIfSymlink(at: pubURL)

        if regenerate {
            try? FileManager.default.removeItem(at: privURL)
            try? FileManager.default.removeItem(at: pubURL)
        }

        var env = baseEnvironmentProvider()
        env["HOME"] = homeDirectoryURL.path
        let out = await AsyncProcessRunner.run(
            executable: sshKeygenExecutableURL,
            arguments: ["-t", "ed25519", "-N", "", "-C", "himalaya-colab", "-f", privURL.path],
            environment: env,
            timeout: .seconds(10)
        )
        guard out.exitCode == 0, !out.timedOut else {
            throw ComputeBackendError.backendFailure(code: "ssh_keygen_failed")
        }
        return Self.inspectSSHKeyStatusOnDisk(homeDirectory: homeDirectoryURL)
    }

    public func probeColabVersion() async -> String? {
        let toolchain = await toolchainProvider()
        guard let colabURL = toolchain.colabExecutableURL else { return nil }
        let proxyConfig = proxyConfigProvider()
        let env = (try? makeSubprocessEnv(
            proxyConfig: proxyConfig,
            certifiBundlePath: toolchain.certifiBundlePath
        )) ?? baseEnvironmentProvider()
        let out = await AsyncProcessRunner.run(
            executable: colabURL,
            arguments: ["version"],
            environment: env,
            timeout: .seconds(5)
        )
        guard out.exitCode == 0, !out.timedOut else { return nil }
        let nonBannerLines = out.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.lowercased().hasPrefix("[colab]") }
        let candidate = nonBannerLines.first(where: { $0.lowercased().hasPrefix("version:") })
            ?? nonBannerLines.first
            ?? ""
        guard !candidate.isEmpty else { return nil }
        if candidate.lowercased().hasPrefix("version:") {
            let stripped = candidate.dropFirst("version:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? nil : stripped
        }
        return candidate
    }

    // MARK: - App Exit Local-Only Teardown (NEVER Stops Remote Billable VMs)

    /// Terminates ONLY local SSH tunnels and local auxiliary subprocesses (Drive/OAuth helpers).
    /// Strictly forbidden from issuing `colab stop` or `unassignEndpointBridge` against remote VMs.
    public func shutdownLocalSubprocessesOnly() async {
        let tunnelEndpoints = Array(activeTunnels.keys)
        for endpoint in tunnelEndpoints {
            await closeLocalTunnel(endpoint: endpoint)
        }

        let pendingDriveEntries = Array(pendingDriveMounts.values)
        pendingDriveMounts.removeAll()
        for entry in pendingDriveEntries {
            entry.collector.cancelPendingWaiter(with: .cancelled)
            entry.session.closeStdin()
            entry.session.terminate(gracePeriodMs: 200)
            _ = await entry.session.waitUntilExited()
            entry.drainTask.cancel()
        }

        await slotCoordinator.shutdownLocalSubprocessesOnly()
    }

    // MARK: - Internal Helpers

    private func resolveValidatedToolchain(
        for proxyConfig: ProxyConfig
    ) async throws -> (colabURL: URL, cliPythonURL: URL, certifiBundlePath: String?) {
        let snapshot = await toolchainProvider()
        do {
            try ColabToolchainResolver.validate(snapshot: snapshot, for: proxyConfig)
        } catch let error as ColabToolchainValidationError {
            switch error {
            case .missingColabCLI, .missingCLIPython:
                throw ComputeBackendError.toolchainMissing
            case .missingPySocksForSocks5Only:
                throw ComputeBackendError.socks5MissingPySocks
            }
        }
        guard let colabURL = snapshot.colabExecutableURL,
              let cliPythonURL = snapshot.cliPythonURL
        else {
            throw ComputeBackendError.toolchainMissing
        }
        return (colabURL, cliPythonURL, snapshot.certifiBundlePath)
    }

    private func makeSubprocessEnv(
        proxyConfig: ProxyConfig,
        certifiBundlePath: String? = nil,
        extraEnvironment: [String: String] = [:]
    ) throws -> [String: String] {
        try Self.buildSubprocessEnvironment(
            proxyConfig: proxyConfig,
            baseEnvironment: baseEnvironmentProvider(),
            homeDirectory: homeDirectoryURL,
            certifiBundlePath: certifiBundlePath,
            extraEnvironment: extraEnvironment
        )
    }

    private func ensureProxyGuardScriptOnDisk() throws -> URL {
        try paths.ensureBaseDirectories()
        let scriptsDir = paths.computeDirectoryURL.appendingPathComponent("scripts", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: scriptsDir)
        try FileManager.default.createDirectory(
            at: scriptsDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        if chmod(scriptsDir.path, 0o700) != 0 {
            throw AtomicFileStoreError.writeFailed(errno, scriptsDir.path)
        }
        let guardURL = scriptsDir.appendingPathComponent("proxy_guard.py", isDirectory: false)
        try AtomicFileStore.writeAtomically(
            Data(ColabPythonBridgeScripts.proxyGuard.utf8),
            to: guardURL,
            permissions: 0o600
        )
        return guardURL
    }

    private struct UnassignBridgeOutcome: Sendable {
        let ok: Bool
        let verifiedAbsent: Bool
        let errorCode: String?
    }

    private func runUnassignEndpointBridge(
        cliPythonURL: URL,
        stateFileURL: URL,
        endpoint: String,
        accountID: String,
        environment: [String: String],
        skipVerify: Bool
    ) async throws -> UnassignBridgeOutcome {
        var args: [String] = [
            "-c",
            ColabPythonBridgeScripts.unassignEndpointBridge,
            "--config", stateFileURL.path,
            "--endpoint", endpoint,
            "--account-id", accountID,
            "--timeout", "10"
        ]
        if skipVerify {
            args.append("--skip-verify")
        }

        let cmd = try await Self.runStreamingCommand(
            executable: cliPythonURL,
            arguments: args,
            environment: environment,
            timeout: .seconds(25),
            abortOnNonInteractiveOAuthPrompt: true
        )
        if cmd.exit.oauthPromptDetected {
            throw ComputeBackendError.oauthAuthorizationRequired
        }

        let trimmed = cmd.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let lastLine = trimmed.components(separatedBy: .newlines).last(where: { !$0.isEmpty }),
           let data = lastLine.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let ok = (obj["ok"] as? Bool) ?? false
            let verified = (obj["verified_absent"] as? Bool) ?? false
            let errCode = obj["error_code"] as? String
            return UnassignBridgeOutcome(ok: ok, verifiedAbsent: ok && verified, errorCode: errCode)
        }
        return UnassignBridgeOutcome(ok: false, verifiedAbsent: false, errorCode: "bridge_unparsed")
    }

    private func pollUntilEndpointAbsentViaBridge(
        cliPythonURL: URL,
        stateFileURL: URL,
        endpoint: String,
        accountID: String,
        environment: [String: String]
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: stopVerificationTimeout)
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return false }
            try? await Task.sleep(for: stopVerificationPollInterval)
            if let outcome = try? await runUnassignEndpointBridge(
                cliPythonURL: cliPythonURL,
                stateFileURL: stateFileURL,
                endpoint: endpoint,
                accountID: accountID,
                environment: environment,
                skipVerify: false
            ), outcome.verifiedAbsent {
                return true
            }
        }
        return false
    }

    private func pollUntilEndpointAbsentViaSessions(
        accountID: String,
        endpoint: String
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: stopVerificationTimeout)
        var firstAttempt = true
        while firstAttempt || ContinuousClock.now < deadline {
            firstAttempt = false
            if Task.isCancelled { return false }
            if let sessions = try? await listServerSessions(accountID: accountID) {
                if !sessions.contains(where: { $0.endpoint == endpoint }) {
                    return true
                }
            }
            if ContinuousClock.now >= deadline {
                break
            }
            try? await Task.sleep(for: stopVerificationPollInterval)
        }
        return false
    }

    private static func runStreamingCommand(
        executable: URL,
        arguments: [String],
        environment: [String: String],
        timeout: Duration?,
        abortOnNonInteractiveOAuthPrompt: Bool,
        stdinPayload: String? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        let config = StreamingProcessConfiguration(
            executable: executable,
            arguments: arguments,
            environment: environment,
            enableStdin: stdinPayload != nil,
            timeout: timeout,
            abortOnNonInteractiveOAuthPrompt: abortOnNonInteractiveOAuthPrompt
        )
        let session = try StreamingProcessSession.launch(configuration: config)
        if let stdinPayload {
            do {
                if !stdinPayload.isEmpty {
                    try session.writeStdin(Data(stdinPayload.utf8))
                }
            } catch {
                // Child may have exited early; still close stdin and collect real exit status & stderr.
            }
            session.closeStdin()
        }
        return await withTaskCancellationHandler {
            var stdoutLines: [String] = []
            var stderrLines: [String] = []
            var exitResult = StreamingProcessExitResult(exitCode: -1)
            for await event in session.events {
                switch event {
                case .stdoutLine(let line):
                    stdoutLines.append(line)
                    onStdoutLine?(line)
                case .stderrLine(let line):
                    stderrLines.append(line)
                case .exited(let res):
                    exitResult = res
                }
            }
            return (
                stdout: stdoutLines.joined(separator: "\n"),
                stderr: stderrLines.joined(separator: "\n"),
                exit: exitResult
            )
        } onCancel: {
            session.terminate()
        }
    }

    private static func waitForExit(
        _ session: StreamingProcessSession,
        timeout: Duration
    ) async throws -> StreamingProcessExitResult {
        try await withThrowingTaskGroup(of: StreamingProcessExitResult.self) { group in
            group.addTask {
                await session.waitUntilExited()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw ComputeBackendError.backendFailure(code: "process_exit_timeout")
            }
            guard let first = try await group.next() else {
                throw ComputeBackendError.backendFailure(code: "process_exit_timeout")
            }
            group.cancelAll()
            return first
        }
    }

    private func logInfo(_ message: String) {
        Self.logger.info("\(message, privacy: .public)")
        logCenter?.info(category: logCategory, source: "Compute", message)
    }

    private func logCLIErrorSummary(command: String, exitCode: Int32, stdout: String, stderr: String) {
        let message = Self.formatCLIErrorLog(command: command, exitCode: exitCode, stdout: stdout, stderr: stderr)
        Self.logger.warning("\(message, privacy: .public)")
        logCenter?.warning(category: logCategory, source: "Compute", message)
    }

    private static func formatCLIErrorLog(
        command: String,
        exitCode: Int32,
        stdout: String,
        stderr: String
    ) -> String {
        let primary = sanitizeLogSummary(stderr)
        let fallback = primary.isEmpty ? sanitizeLogSummary(stdout) : primary
        if fallback.isEmpty {
            return "\(command) failed with exit code \(exitCode)"
        }
        return "\(command) failed (exit \(exitCode)): \(fallback)"
    }

    static func sanitizeLogSummary(_ raw: String, maxChars: Int = 240) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " | ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        let scrubbed = collapsed
            .replacingOccurrences(of: #"(?i)bearer\s+[A-Za-z0-9._\-~+/=]+"#, with: "Bearer [REDACTED]", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)(token|secret|key)\s*[=:]\s*[^\s,;\"']+"#, with: "$1=[REDACTED]", options: .regularExpression)
        if scrubbed.count <= maxChars {
            return scrubbed
        }
        return String(scrubbed.prefix(maxChars)) + "..."
    }

    private enum TunnelStartupOutcome: Sendable {
        case exited(StreamingProcessExitResult)
        case portListening
        case graceElapsed
    }

    private static func waitForTunnelStartupOutcome(
        collector: TunnelLifecycleCollector,
        localPort: Int,
        gracePeriod: Duration
    ) async -> TunnelStartupOutcome {
        await withTaskGroup(of: TunnelStartupOutcome.self) { group in
            group.addTask {
                if let early = await collector.waitForEarlyExit(gracePeriod: gracePeriod) {
                    return .exited(early)
                }
                return .graceElapsed
            }
            group.addTask {
                while !Task.isCancelled {
                    if Self.isLoopbackPortReachable(localPort) {
                        return .portListening
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(80))
                    } catch {
                        return .graceElapsed
                    }
                }
                return .graceElapsed
            }
            let first = await group.next() ?? .graceElapsed
            group.cancelAll()
            return first
        }
    }

    // MARK: - Pure Parsers, State Helpers & Socket Probes

    private static func driveKey(accountID: String, sessionName: String) -> String {
        "\(accountID)::\(sessionName)"
    }

    static func isValidEndpoint(_ endpoint: String) -> Bool {
        let scalars = Array(endpoint.unicodeScalars)
        guard !scalars.isEmpty, scalars.count <= 256, !endpoint.contains("..") else {
            return false
        }
        return scalars.allSatisfy { s in
            (s >= "a" && s <= "z")
                || (s >= "A" && s <= "Z")
                || (s >= "0" && s <= "9")
                || s == "."
                || s == "_"
                || s == ":"
                || s == "-"
        }
    }

    private static func posixShellQuote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func isLoopbackPortAvailable(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return rc == 0
    }

    private static func isLoopbackPortReachable(_ port: Int, timeoutMs: Int32 = 25) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = Darwin.poll(&pfd, 1, timeoutMs)
        guard ready > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }
        var soError: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen) == 0 else {
            return false
        }
        return soError == 0
    }

    private static func resolveSupportedSSHIdentityPath(homeDirectory: URL) -> String? {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        for name in ["id_ed25519", "id_ecdsa"] {
            let priv = sshDir.appendingPathComponent(name, isDirectory: false)
            let pub = sshDir.appendingPathComponent("\(name).pub", isDirectory: false)
            if FileManager.default.fileExists(atPath: priv.path),
               FileManager.default.fileExists(atPath: pub.path),
               (try? AtomicFileStore.rejectIfSymlink(at: priv)) != nil
            {
                return priv.path
            }
        }
        return nil
    }

    static func inspectSSHKeyStatusOnDisk(homeDirectory: URL) -> ComputeSSHKeyStatus {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        let fm = FileManager.default
        let edPriv = sshDir.appendingPathComponent("id_ed25519")
        let edPub = sshDir.appendingPathComponent("id_ed25519.pub")
        if fm.fileExists(atPath: edPriv.path),
           fm.fileExists(atPath: edPub.path),
           (try? AtomicFileStore.rejectIfSymlink(at: edPriv)) != nil
        {
            return .ed25519Ready
        }
        let ecdsaPriv = sshDir.appendingPathComponent("id_ecdsa")
        let ecdsaPub = sshDir.appendingPathComponent("id_ecdsa.pub")
        if fm.fileExists(atPath: ecdsaPriv.path),
           fm.fileExists(atPath: ecdsaPub.path),
           (try? AtomicFileStore.rejectIfSymlink(at: ecdsaPriv)) != nil
        {
            return .ecdsaReady
        }
        let rsaPriv = sshDir.appendingPathComponent("id_rsa")
        if fm.fileExists(atPath: rsaPriv.path) {
            return .rsaOnly
        }
        return .missing
    }

    private static func mapTunnelFailure(
        exitResult: StreamingProcessExitResult,
        stderr: String,
        localPort: Int
    ) -> ComputeBackendError {
        if exitResult.oauthPromptDetected {
            return .oauthAuthorizationRequired
        }
        let lower = stderr.lowercased()
        if exitResult.exitCode == 3 || lower.contains("himalaya-proxy-guard") || lower.contains("blocked forbidden client.assign") {
            return .proxyGuardBlockedAssign
        }
        if lower.contains("address already in use") || lower.contains("could not request local forwarding") || lower.contains("cannot listen to port") {
            return .localPortInUse(localPort)
        }
        if lower.contains("403") || lower.contains("forbidden") {
            return .backendFailure(code: "ssh_tunnel_forbidden_403")
        }
        if lower.contains("404") || lower.contains("not found") {
            return .sessionLost404
        }
        if lower.contains("429") || lower.contains("too many") {
            return .sshConcurrencyLimit429
        }
        return .backendFailure(code: "ssh_tunnel_exit_\(exitResult.exitCode)")
    }

    private static func readRawStateJSON(at url: URL) -> [String: Any] {
        guard (try? AtomicFileStore.rejectIfSymlink(at: url)) != nil,
              FileManager.default.fileExists(atPath: url.path),
              let data = try? AtomicFileStore.readData(at: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return [:]
        }
        return obj
    }

    private static func writeRawStateJSON(_ object: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        try AtomicFileStore.writeAtomically(data, to: url, permissions: 0o600)
    }

    /// Reads managed local sessions from real top-level `colab-state.json` (`{ "<name>": SessionState }`).
    /// Strictly ignores synthetic external takeover bindings (`himalaya-adopt-*`) so detached or external
    /// instances are never misclassified as `.managedByHimalaya`.
    private static func readLocalManagedSessionMap(stateFileURL: URL) -> [String: String] {
        let root = readRawStateJSON(at: stateFileURL)
        var byEndpoint: [String: String] = [:]
        for (name, raw) in root {
            guard !name.hasPrefix(adoptedExternalSessionPrefix),
                  let dict = raw as? [String: Any],
                  let ep = dict["endpoint"] as? String,
                  !ep.isEmpty
            else {
                continue
            }
            byEndpoint[ep] = name
        }
        return byEndpoint
    }

    private static func resolveCollisionFreeSessionName(
        requested: String,
        stateFileURL: URL
    ) throws -> String {
        let sanitizedBase = sanitizeSessionNameBase(requested)
        let existingNames = Set(readExistingSessionNames(stateFileURL: stateFileURL))
        if !existingNames.contains(sanitizedBase) {
            try ColabHistoryRedactor.validateSessionName(sanitizedBase)
            return sanitizedBase
        }
        for attempt in 1...99 {
            let suffix = "-\(attempt)"
            let maxBaseLen = max(1, 63 - suffix.count)
            let candidate = String(sanitizedBase.prefix(maxBaseLen)) + suffix
            if !existingNames.contains(candidate) {
                try ColabHistoryRedactor.validateSessionName(candidate)
                return candidate
            }
        }
        let randSuffix = "-" + String(UUID().uuidString.prefix(6)).lowercased()
        let fallback = String(sanitizedBase.prefix(63 - randSuffix.count)) + randSuffix
        try ColabHistoryRedactor.validateSessionName(fallback)
        return fallback
    }

    private static func readExistingSessionNames(stateFileURL: URL) -> [String] {
        let root = readRawStateJSON(at: stateFileURL)
        return root.compactMap { key, value in
            (value is [String: Any]) ? key : nil
        }
    }

    private static func sanitizeSessionNameBase(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.map { s -> Character in
            let ok = (s >= "a" && s <= "z")
                || (s >= "A" && s <= "Z")
                || (s >= "0" && s <= "9")
                || s == "."
                || s == "_"
                || s == "-"
            return ok ? Character(s) : "-"
        }).replacingOccurrences(of: "..", with: "-")
        var trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
        if trimmed.isEmpty {
            trimmed = "session"
        }
        if let first = trimmed.unicodeScalars.first,
           !((first >= "a" && first <= "z") || (first >= "A" && first <= "Z") || (first >= "0" && first <= "9"))
        {
            trimmed = "s-\(trimmed)"
        }
        return String(trimmed.prefix(56))
    }

    private static func makeSyntheticSessionName(for endpoint: String) throws -> String {
        let base = sanitizeSessionNameBase("\(adoptedExternalSessionPrefix)\(endpoint)")
        try ColabHistoryRedactor.validateSessionName(base)
        return base
    }

    private static func stripColabBannerLines(_ raw: String, keepPipedSessionRows: Bool = false) -> String {
        raw.components(separatedBy: .newlines)
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.lowercased().hasPrefix("[colab]") {
                    if keepPipedSessionRows && trimmed.contains(" | ") {
                        return true
                    }
                    return false
                }
                return true
            }
            .joined(separator: "\n")
    }

    static func parseUsageSnapshot(stdout: String, now: Date) -> ComputeUsageSnapshot {
        let cleaned = stripColabBannerLines(stdout)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let balance = doubleField(obj["balance_cu"] ?? obj["balance"] ?? obj["compute_units"]) ?? 0.0
            let rate = doubleField(obj["usage_rate_cu_per_hour"] ?? obj["rate"] ?? obj["consumption_rate"]) ?? 0.0
            let active = intField(obj["active_assignments"] ?? obj["assignments"]) ?? 0
            return ComputeUsageSnapshot(
                balanceCU: max(0.0, balance),
                usageRateCUPerHour: max(0.0, rate),
                activeAssignments: max(0, active),
                fetchedAt: now
            )
        }

        var balance = 0.0
        var rate = 0.0
        var active = 0
        for line in cleaned.components(separatedBy: .newlines) {
            let lower = line.lowercased()
            if lower.contains("balance") || lower.contains("remaining") {
                if let val = firstDouble(in: line) { balance = val }
            } else if lower.contains("rate") || lower.contains("/h") || lower.contains("per hour") {
                if let val = firstDouble(in: line) { rate = val }
            } else if lower.contains("assignment") || lower.contains("active") {
                if let val = firstInt(in: line) { active = val }
            }
        }
        return ComputeUsageSnapshot(
            balanceCU: max(0.0, balance),
            usageRateCUPerHour: max(0.0, rate),
            activeAssignments: max(0, active),
            fetchedAt: now
        )
    }

    static func parseServerSessions(
        stdout: String,
        accountID: String,
        localManagedByEndpoint: [String: String]
    ) -> [ColabServerSession] {
        let cleaned = stripColabBannerLines(stdout, keepPipedSessionRows: true)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if (trimmed.hasPrefix("[") || trimmed.hasPrefix("{")),
           let data = trimmed.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            let rows: [[String: Any]]
            if let arr = parsed as? [[String: Any]] {
                rows = arr
            } else if let dict = parsed as? [String: Any],
                      let arr = (dict["sessions"] ?? dict["assignments"]) as? [[String: Any]]
            {
                rows = arr
            } else {
                rows = []
            }
            return rows.compactMap { row in
                guard let endpoint = row["endpoint"] as? String, !endpoint.isEmpty else {
                    return nil
                }
                let rawName = (row["name"] as? String) ?? (row["session_name"] as? String)
                let normalizedName: String? = {
                    guard let rawName else { return nil }
                    let t = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
                    return (t.isEmpty || t == "[?]" || t == "?") ? nil : t
                }()
                let hwLabel = (row["accelerator"] as? String) ?? (row["gpu"] as? String) ?? (row["hardware"] as? String) ?? "GPU"
                let accel = ColabAccelerator.parseCLIHardware(hwLabel)
                let isHighMem = (row["high_mem"] as? Bool) ?? (row["is_high_mem"] as? Bool) ?? false
                let ageMinutes = intField(row["age_minutes"])
                let managedName = localManagedByEndpoint[endpoint]
                let origin: ColabSessionOrigin
                if managedName != nil {
                    origin = .managedByHimalaya
                } else if normalizedName == nil {
                    origin = .unnamedExternal
                } else if (row["origin"] as? String)?.lowercased() == "browser" {
                    origin = .externalBrowser
                } else {
                    origin = .externalTerminal
                }
                return ColabServerSession(
                    endpoint: endpoint,
                    sessionName: normalizedName ?? managedName,
                    accelerator: accel,
                    hardwareLabel: hwLabel,
                    isHighMem: isHighMem,
                    origin: origin,
                    estimatedCUPerHour: accel?.estimatedCUPerHour ?? 0.0,
                    ageMinutes: ageMinutes,
                    accountID: accountID
                )
            }
        }

        // Plain-text line parser supporting real `google-colab-cli` format:
        // `[my-sess] m-s-abc | Hardware: A100 | Shape: High-RAM | Variant: GPU`
        // and unnamed orphaned server rows: `[?] m-s-orphan | Hardware: L4 | Shape: Standard | Variant: GPU`.
        var sessions: [ColabServerSession] = []
        for rawLine in cleaned.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.lowercased().hasPrefix("name"),
                  !line.lowercased().hasPrefix("no active"),
                  !line.hasPrefix("---")
            else {
                continue
            }
            let pipeSegments = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let headerTokens = (pipeSegments.first ?? line)
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
            guard headerTokens.count >= 2 else { continue }

            let rawToken = headerTokens[0]
            let strippedName: String
            if rawToken.hasPrefix("[") && rawToken.hasSuffix("]") && rawToken.count >= 2 {
                strippedName = String(rawToken.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            } else {
                strippedName = rawToken
            }
            let isUnnamed = strippedName.isEmpty || strippedName == "?"
            let parsedName: String? = isUnnamed ? nil : strippedName

            let allTokens = line.split(whereSeparator: { $0.isWhitespace || $0 == "|" }).map(String.init)
            let endpoint = headerTokens.dropFirst().first(where: { isValidEndpoint($0) })
                ?? allTokens.first(where: { $0.hasPrefix("m-s-") || $0.hasPrefix("ep-") })
                ?? headerTokens[1]
            guard isValidEndpoint(endpoint) else { continue }

            var hwLabel: String?
            for seg in pipeSegments.dropFirst() {
                if seg.lowercased().hasPrefix("hardware:") {
                    let val = seg.dropFirst("hardware:".count).trimmingCharacters(in: .whitespaces)
                    if !val.isEmpty {
                        hwLabel = val
                    }
                }
            }
            let hwToken = hwLabel
                ?? allTokens.first(where: { ColabAccelerator.parseCLIHardware($0) != nil })
                ?? "GPU"
            let accel = ColabAccelerator.parseCLIHardware(hwToken)
            let lowerLine = line.lowercased()
            let isHighMem = lowerLine.contains("high-ram")
                || lowerLine.contains("high-mem")
                || lowerLine.contains("highmem")
            let managedName = localManagedByEndpoint[endpoint]
            let origin: ColabSessionOrigin = if managedName != nil {
                .managedByHimalaya
            } else if isUnnamed {
                .unnamedExternal
            } else {
                .externalTerminal
            }

            sessions.append(
                ColabServerSession(
                    endpoint: endpoint,
                    sessionName: managedName ?? parsedName,
                    accelerator: accel,
                    hardwareLabel: hwToken,
                    isHighMem: isHighMem,
                    origin: origin,
                    estimatedCUPerHour: accel?.estimatedCUPerHour ?? 0.0,
                    ageMinutes: nil,
                    accountID: accountID
                )
            )
        }
        return sessions
    }

    private static func parseAllocatedEndpoint(
        stdout: String,
        stderr: String,
        sessionName: String,
        stateFileURL: URL
    ) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"),
           let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let ep = obj["endpoint"] as? String,
           !ep.isEmpty
        {
            return ep
        }

        let combined = "\(stdout)\n\(stderr)"
        for line in combined.components(separatedBy: .newlines) {
            if let range = line.range(of: "endpoint", options: .caseInsensitive) {
                let tail = String(line[range.upperBound...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: " :=-\"'"))
                if let token = tail.split(whereSeparator: { $0.isWhitespace }).first {
                    let candidate = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ",;\"'"))
                    if isValidEndpoint(candidate) {
                        return candidate
                    }
                }
            }
            for token in line.split(whereSeparator: { $0.isWhitespace }) {
                let candidate = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ",;\"'()[]"))
                if candidate.hasPrefix("m-s-") || candidate.hasPrefix("ep-") {
                    if isValidEndpoint(candidate) {
                        return candidate
                    }
                }
            }
        }

        let root = readRawStateJSON(at: stateFileURL)
        if let entry = root[sessionName] as? [String: Any],
           let ep = entry["endpoint"] as? String,
           isValidEndpoint(ep)
        {
            return ep
        }
        return nil
    }

    private static func parseMeasuredVRAMGB(stdout: String) -> Double? {
        for line in stdout.components(separatedBy: .newlines) {
            if let range = line.range(of: "HIMALAYA_VRAM_MIB:") {
                let raw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if let mib = Double(raw), mib.isFinite, mib > 0 {
                    let gib = (mib / 1024.0 * 10.0).rounded() / 10.0
                    return gib
                }
            }
        }
        return nil
    }

    private static func parseDriveVerificationResult(stdout: String) -> ComputeDriveMountResult {
        let prefix = "HIMALAYA_DRIVE_CHECK:"
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let range = line.range(of: prefix) else { continue }
            let jsonText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let data = jsonText.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }
            let mounted = (obj["mounted"] as? Bool) ?? false
            let fusePresent = (obj["fuse_present"] as? Bool) ?? false
            let myDrivePresent = (obj["my_drive_present"] as? Bool) ?? false
            let mountPoint = obj["mount_point"] as? String
            return ComputeDriveMountResult(
                isMounted: mounted,
                mountPoint: mountPoint,
                verifiedViaProcMounts: fusePresent,
                hasMyDriveDirectory: myDrivePresent
            )
        }
        return ComputeDriveMountResult(
            isMounted: false,
            mountPoint: nil,
            verifiedViaProcMounts: false,
            hasMyDriveDirectory: false
        )
    }

    private static func parseWorkloadProgress(from line: String) -> ComputeWorkloadProgress? {
        let prefix = "HIMALAYA_WORKLOAD_PROGRESS:"
        guard let range = line.range(of: prefix) else { return nil }
        let jsonText = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = jsonText.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawStage = obj["stage"] as? String,
              let stage = ComputeWorkloadStage(rawValue: rawStage)
        else {
            return nil
        }
        let fraction = doubleField(obj["fraction"]) ?? 0.0
        let downloaded = doubleField(obj["downloaded_gb"])
        let total = doubleField(obj["total_gb"])
        return ComputeWorkloadProgress(
            stage: stage,
            fractionCompleted: fraction,
            downloadedGB: downloaded,
            totalGB: total
        )
    }

    private static func parseCloudflareURL(stdout: String) -> URL? {
        let prefix = "HIMALAYA_CF_URL:"
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let range = line.range(of: prefix) else { continue }
            let raw = String(line[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let url = URL(string: raw),
               url.scheme?.lowercased() == "https",
               let host = url.host,
               !host.isEmpty
            {
                return url
            }
        }
        return nil
    }

    /// Builds the real remote VM workload bootstrap script executed via `colab exec -s <session>` stdin.
    ///
    /// Executes 4 real phases on the Colab VM:
    /// 1. `installingWatchdog`: spawns a detached stdlib-only `/tmp/himalaya-watchdog.py` daemon
    ///    (`start_new_session=True`, PID file `/tmp/himalaya-watchdog.pid`) monitoring deadline & idle timeout
    ///    (`/tmp/himalaya-heartbeat` + `nvidia-smi` utilization) and posting `/unassign` to dynamic `TBE_RUNTIME_ADDR`.
    /// 2. `pullingModel`: fetches recipe dependencies/weights (CUDA prebuilt `llama-server` + HF GGUF with live
    ///    `downloaded_gb`/`total_gb` reporting for `.llm`; `/content/ComfyUI` for `.comfyui`; Jupyter for `.notebook`).
    /// 3. `startingServer`: stops any prior managed server strictly by `/tmp/himalaya-workload.pid` + `os.kill`,
    ///    and starts the detached loopback-only server on `127.0.0.1:<port>`.
    /// 4. `healthChecking`: polls process liveness AND real `socket.create_connection(("127.0.0.1", port))` readiness
    ///    before exiting `0` (exits `1` fail-closed if the server crashes or fails to bind).
    /// Reads persisted `guardsConfig.maxRunMinutes` from `compute/history.json`, falling back
    /// cleanly to `ComputeGuardsConfig().maxRunMinutes` (120 min) if absent or unreadable.
    static func readPersistedMaxRunMinutes(historyFileURL: URL) -> Int {
        let fallback = ComputeGuardsConfig().maxRunMinutes
        guard (try? AtomicFileStore.rejectIfSymlink(at: historyFileURL)) != nil,
              FileManager.default.fileExists(atPath: historyFileURL.path),
              let data = try? AtomicFileStore.readData(at: historyFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let guards = obj["guardsConfig"] as? [String: Any],
              let rawMinutes = intField(guards["maxRunMinutes"]),
              rawMinutes >= 15
        else {
            return fallback
        }
        return rawMinutes
    }

    /// Transparently maps curated official non-GGUF base repos to their verified GGUF counterparts
    /// while preserving `ComputeModelCatalog`'s `requiresHFToken` gate contract.
    static func resolveGGUFRepoID(_ rawRepo: String) -> String {
        switch rawRepo.lowercased() {
        case "meta-llama/llama-3.1-8b-instruct":
            return "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF"
        default:
            return rawRepo
        }
    }

    static func buildRemoteWorkloadScript(
        prelude: String,
        config: ComputeDraftConfig,
        maxRunMinutes: Int = ComputeGuardsConfig().maxRunMinutes,
        measuredVRAMGB: Double? = nil
    ) -> String {
        let resolvedRepo: String = {
            if let custom = config.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty
            {
                return Self.resolveGGUFRepoID(custom)
            }
            if let builtIn = ComputeModelCatalog.model(id: config.modelID)?.hfRepoID,
               !builtIn.isEmpty
            {
                return Self.resolveGGUFRepoID(builtIn)
            }
            return Self.resolveGGUFRepoID(config.modelID)
        }()

        let safeRepo = resolvedRepo
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        let safeAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: config)
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
        let contextWindow = CodingAgentEndpointDescriptor.recommendedContextWindow(
            measuredVRAMGB: measuredVRAMGB,
            accelerator: config.accelerator
        )
        let safeQuant = config.quantization.rawValue
            .replacingOccurrences(of: "\"", with: "")
        let idleSeconds = max(300, config.idleShutdownMinutes * 60)
        let clampedMaxRunMinutes = max(15, maxRunMinutes)
        let mountDriveFlag = config.mountDrive ? "True" : "False"
        let port = config.localPort

        return """
        \(prelude)
        import json
        import os
        import re
        import signal
        import socket
        import subprocess
        import sys
        import textwrap
        import threading
        import time
        import urllib.error
        import urllib.parse
        import urllib.request
        import zipfile

        WATCHDOG_PID_FILE = "/tmp/himalaya-watchdog.pid"
        WATCHDOG_CFG_FILE = "/tmp/himalaya-watchdog.json"
        WATCHDOG_DEADLINE_FILE = "/tmp/himalaya-watchdog.deadline"
        WATCHDOG_SCRIPT_FILE = "/tmp/himalaya-watchdog.py"
        WATCHDOG_LOG_FILE = "/tmp/himalaya-watchdog.log"
        HEARTBEAT_FILE = "/tmp/himalaya-heartbeat"
        WORKLOAD_PID_FILE = "/tmp/himalaya-workload.pid"
        WORKLOAD_LOG_FILE = "/tmp/himalaya-workload.log"

        RECIPE = "\(config.recipe.rawValue)"
        MODEL_REPO = "\(safeRepo)"
        MODEL_ALIAS = "\(safeAlias)"
        CONTEXT_WINDOW = \(contextWindow)
        QUANT_PREF = "\(safeQuant)"
        MOUNT_DRIVE = \(mountDriveFlag)
        PORT = \(port)
        IDLE_TIMEOUT_S = \(idleSeconds)
        MAX_RUN_SECONDS = \(clampedMaxRunMinutes * 60)
        FALLBACK_LLAMA_TAGS = ("b13046", "b13045", "b12430")
        NVIDIA_LIB_DIR = "/usr/lib64-nvidia"

        def _emit(stage, fraction, downloaded_gb=None, total_gb=None):
            payload = {"stage": stage, "fraction": max(0.0, min(1.0, float(fraction)))}
            if downloaded_gb is not None:
                payload["downloaded_gb"] = round(float(downloaded_gb), 2)
            if total_gb is not None:
                payload["total_gb"] = round(float(total_gb), 2)
            sys.stdout.write("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps(payload, separators=(",", ":")) + "\\n")
            sys.stdout.flush()

        def _stop_pid_file(pid_path, grace_s=3.0):
            if not os.path.isfile(pid_path):
                return
            try:
                with open(pid_path, "r", encoding="utf-8") as fh:
                    old_pid = int(fh.read().strip())
            except Exception:
                return
            if old_pid <= 1 or old_pid == os.getpid():
                return
            try:
                os.kill(old_pid, signal.SIGTERM)
            except ProcessLookupError:
                try:
                    os.remove(pid_path)
                except OSError:
                    pass
                return
            deadline = time.monotonic() + grace_s
            while time.monotonic() < deadline:
                try:
                    os.kill(old_pid, 0)
                except ProcessLookupError:
                    break
                time.sleep(0.1)
            else:
                try:
                    os.kill(old_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            try:
                os.remove(pid_path)
            except OSError:
                pass

        def _discover_runtime_addr():
            addr = os.environ.get("TBE_RUNTIME_ADDR")
            if addr:
                return addr
            try:
                for entry in os.listdir("/proc"):
                    if not entry.isdigit():
                        continue
                    try:
                        with open(f"/proc/{entry}/environ", "rb") as fh:
                            for kv in fh.read().split(bytes([0])):
                                if kv.startswith(b"TBE_RUNTIME_ADDR="):
                                    val = kv.split(b"=", 1)[1].decode("utf-8", errors="ignore").strip()
                                    if val:
                                        return val
                    except OSError:
                        continue
            except OSError:
                pass
            return None

        def _install_watchdog():
            _emit("installingWatchdog", 0.08)
            _stop_pid_file(WATCHDOG_PID_FILE, grace_s=2.0)
            now = time.time()
            deadline_epoch = now + max(IDLE_TIMEOUT_S, MAX_RUN_SECONDS)
            with open(WATCHDOG_DEADLINE_FILE, "w", encoding="utf-8") as fh:
                fh.write(f"{deadline_epoch:.2f}\\n")
            with open(HEARTBEAT_FILE, "w", encoding="utf-8") as fh:
                fh.write(f"{now:.2f}\\n")
            cfg = {
                "deadline_epoch": deadline_epoch,
                "idle_timeout_s": IDLE_TIMEOUT_S,
                "cancelled": False,
                "runtime_addr": _discover_runtime_addr(),
                "heartbeat": HEARTBEAT_FILE,
                "deadline_file": WATCHDOG_DEADLINE_FILE,
                "log": WATCHDOG_LOG_FILE,
                "poll_s": 15,
                "started": now,
            }
            with open(WATCHDOG_CFG_FILE, "w", encoding="utf-8") as fh:
                json.dump(cfg, fh)

            watchdog_src = textwrap.dedent('''
            #!/usr/bin/env python3
            import json, os, subprocess, sys, time, urllib.request

            def _find_runtime_addr(cfg):
                addr = cfg.get("runtime_addr") or os.environ.get("TBE_RUNTIME_ADDR")
                if addr:
                    return addr
                try:
                    for entry in os.listdir("/proc"):
                        if not entry.isdigit():
                            continue
                        try:
                            with open(f"/proc/{entry}/environ", "rb") as fh:
                                for kv in fh.read().split(bytes([0])):
                                    if kv.startswith(b"TBE_RUNTIME_ADDR="):
                                        return kv.split(b"=", 1)[1].decode("utf-8", errors="ignore").strip()
                        except OSError:
                            continue
                except OSError:
                    pass
                return None

            def _gpu_util():
                try:
                    out = subprocess.run(
                        ["nvidia-smi", "--query-gpu=utilization.gpu", "--format=csv,noheader,nounits"],
                        capture_output=True, text=True, timeout=15, check=True
                    ).stdout
                    vals = [float(x.strip()) for x in out.splitlines() if x.strip()]
                    return max(vals) if vals else None
                except Exception:
                    return None

            def _unassign(addr):
                if not addr:
                    return False
                for _ in range(3):
                    try:
                        req = urllib.request.Request(f"http://{addr}/unassign", data=b"", method="POST")
                        with urllib.request.urlopen(req, timeout=20) as resp:
                            if resp.status == 200:
                                return True
                    except Exception:
                        time.sleep(5)
                return False

            def main():
                cfg_path = sys.argv[1]
                last_busy = time.time()
                while True:
                    try:
                        with open(cfg_path, "r", encoding="utf-8") as fh:
                            cfg = json.load(fh)
                    except Exception:
                        time.sleep(15)
                        continue
                    if cfg.get("cancelled"):
                        return 0
                    now = time.time()
                    deadline = cfg.get("deadline_epoch")
                    dfile = cfg.get("deadline_file")
                    if dfile and os.path.isfile(dfile):
                        try:
                            with open(dfile, "r", encoding="utf-8") as fh:
                                file_dl = float(fh.read().strip())
                            if not isinstance(deadline, (int, float)) or file_dl > deadline:
                                deadline = file_dl
                        except Exception:
                            pass
                    if isinstance(deadline, (int, float)) and now >= deadline:
                        _unassign(_find_runtime_addr(cfg))
                        return 0
                    idle_limit = cfg.get("idle_timeout_s")
                    if isinstance(idle_limit, (int, float)) and idle_limit > 0:
                        last = float(cfg.get("started") or now)
                        hb = cfg.get("heartbeat")
                        if hb and os.path.exists(hb):
                            try:
                                last = max(last, os.path.getmtime(hb))
                            except OSError:
                                pass
                        util = _gpu_util()
                        if util is not None and util >= 5.0:
                            last_busy = now
                        if (now - max(last, last_busy)) >= idle_limit:
                            _unassign(_find_runtime_addr(cfg))
                            return 0
                    time.sleep(max(5, int(cfg.get("poll_s") or 15)))

            if __name__ == "__main__":
                sys.exit(main())
            ''').lstrip()
            with open(WATCHDOG_SCRIPT_FILE, "w", encoding="utf-8") as fh:
                fh.write(watchdog_src)
            os.chmod(WATCHDOG_SCRIPT_FILE, 0o700)
            wd_log = open(WATCHDOG_LOG_FILE, "a", encoding="utf-8")
            try:
                wd_proc = subprocess.Popen(
                    [sys.executable, WATCHDOG_SCRIPT_FILE, WATCHDOG_CFG_FILE],
                    stdin=subprocess.DEVNULL,
                    stdout=wd_log,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            finally:
                wd_log.close()
            time.sleep(0.15)
            if wd_proc.poll() is not None:
                sys.stderr.write(f"watchdog_exited_early:{wd_proc.returncode}\\n")
                sys.exit(1)
            with open(WATCHDOG_PID_FILE, "w", encoding="utf-8") as fh:
                fh.write(f"{wd_proc.pid}\\n")
            _emit("installingWatchdog", 0.2)

        def _dir_bytes(path):
            total = 0
            for root, _, files in os.walk(path):
                for name in files:
                    try:
                        total += os.path.getsize(os.path.join(root, name))
                    except OSError:
                        pass
            return total

        def _find_llama_bindir(search_root):
            for r, _, fs in os.walk(search_root):
                if "llama-server" in fs:
                    srv = os.path.join(r, "llama-server")
                    if os.path.isfile(srv):
                        os.chmod(srv, 0o755)
                        return r
            return None

        def _extract_archive(archive_path, dest_dir):
            lower = archive_path.lower()
            if lower.endswith(".zip"):
                with zipfile.ZipFile(archive_path, "r") as zf:
                    zf.extractall(dest_dir)
            else:
                subprocess.run(["tar", "xzf", archive_path, "-C", dest_dir], check=True)

        def _discover_llama_release_candidates():
            candidates = []
            seen_tags = set()
            try:
                req = urllib.request.Request(
                    "https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=6",
                    headers={"User-Agent": "Himalaya/Compute", "Accept": "application/vnd.github+json"},
                )
                with urllib.request.urlopen(req, timeout=15) as resp:
                    releases = json.loads(resp.read().decode("utf-8"))
                for rel in releases:
                    tag = str(rel.get("tag_name") or "").strip()
                    if not re.match(r"^b\\d+$", tag) or tag in seen_tags:
                        continue
                    assets = rel.get("assets") or []
                    by_name = {
                        a.get("name", ""): a.get("browser_download_url", "")
                        for a in assets
                        if a.get("name") and a.get("browser_download_url")
                    }
                    cuda_bins = []
                    for name, url in by_name.items():
                        m = re.match(
                            r"^llama-" + re.escape(tag) + r"-bin-ubuntu-cuda-([0-9.]+)-x64\\.(tar\\.gz|zip)$",
                            name,
                        )
                        if m:
                            cuda_ver, ext = m.group(1), m.group(2)
                            pref = 0 if cuda_ver.startswith("12.") else 1
                            cudart_name = f"cudart-llama-{tag}-bin-ubuntu-cuda-{cuda_ver}-x64.{ext}"
                            pair = [(name, url)]
                            if cudart_name in by_name:
                                pair.append((cudart_name, by_name[cudart_name]))
                            cuda_bins.append((pref, cuda_ver, pair))
                    if cuda_bins:
                        cuda_bins.sort(key=lambda item: (item[0], item[1]))
                        candidates.append((tag, cuda_bins[0][2]))
                        seen_tags.add(tag)
            except Exception:
                pass

            fallback_tags = []
            try:
                out = subprocess.run(
                    ["git", "ls-remote", "--tags", "--refs", "https://github.com/ggml-org/llama.cpp", "b*"],
                    capture_output=True, text=True, timeout=20
                ).stdout
                nums = sorted({int(m.group(1)) for m in re.finditer(r"refs/tags/b(\\d+)$", out, re.M)}, reverse=True)
                fallback_tags.extend(f"b{n}" for n in nums[:3])
            except Exception:
                pass
            for tag in FALLBACK_LLAMA_TAGS:
                if tag not in fallback_tags:
                    fallback_tags.append(tag)
            for tag in fallback_tags:
                if tag in seen_tags:
                    continue
                base = f"https://github.com/ggml-org/llama.cpp/releases/download/{tag}"
                main_name = f"llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz"
                rt_name = f"cudart-llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz"
                candidates.append((tag, [(main_name, f"{base}/{main_name}"), (rt_name, f"{base}/{rt_name}")]))
                seen_tags.add(tag)
            return candidates

        def _install_prebuilt_llama(bin_root):
            os.makedirs(bin_root, exist_ok=True)
            existing = _find_llama_bindir(bin_root)
            if existing:
                return existing
            chosen_dir = None
            for tag, assets in _discover_llama_release_candidates():
                tag_dir = os.path.join(bin_root, f"release-{tag}")
                existing_tag = _find_llama_bindir(tag_dir)
                if existing_tag:
                    return existing_tag
                os.makedirs(tag_dir, exist_ok=True)
                downloaded = []
                ok = True
                for name, url in assets:
                    dst = os.path.join(tag_dir, name)
                    rc = subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", dst, url]).returncode
                    if rc != 0:
                        try:
                            if os.path.exists(dst):
                                os.remove(dst)
                        except OSError:
                            pass
                        ok = False
                        break
                    downloaded.append(dst)
                if ok:
                    try:
                        for dst in downloaded:
                            _extract_archive(dst, tag_dir)
                            try:
                                os.remove(dst)
                            except OSError:
                                pass
                        bindir = _find_llama_bindir(tag_dir)
                        if bindir:
                            for r, _, fs in os.walk(tag_dir):
                                if r == bindir:
                                    continue
                                for fname in fs:
                                    if ".so" in fname and not os.path.exists(os.path.join(bindir, fname)):
                                        subprocess.run(["cp", "-a", os.path.join(r, fname), os.path.join(bindir, fname)], check=False)
                            chosen_dir = bindir
                            break
                    except Exception:
                        pass
            if not chosen_dir:
                raise RuntimeError("unable_to_download_prebuilt_llama_server")
            return chosen_dir

        def _gguf_shard_stem(path):
            m = re.match(r"^(.*)-\\d{5}-of-\\d{5}\\.gguf$", path, re.I)
            if m:
                return m.group(1)
            return path[:-5] if path.lower().endswith(".gguf") else path

        def _match_quant(ggufs, quant_token):
            exact_pat = re.compile(
                r"(?:^|[-_./])" + re.escape(quant_token) + r"(?:-\\d{5}-of-\\d{5})?\\.gguf$",
                re.I,
            )
            exact = [(p, s) for p, s in ggufs if exact_pat.search(p)]
            if exact:
                return exact
            upper_q = quant_token.upper()
            return [(p, s) for p, s in ggufs if upper_q in p.upper()]

        def _pick_gguf_files(repo_id, hf_token, quant_pref):
            headers = {"User-Agent": "Himalaya/Compute"}
            if hf_token:
                headers["Authorization"] = f"Bearer {hf_token}"
            req = urllib.request.Request(
                f"https://huggingface.co/api/models/{repo_id}/tree/main?recursive=true",
                headers=headers,
            )
            with urllib.request.urlopen(req, timeout=30) as resp:
                tree = json.loads(resp.read().decode("utf-8"))
            ggufs = []
            for item in tree:
                path = item.get("path", "")
                if item.get("type") == "file" and path.lower().endswith(".gguf") and "mmproj" not in path.lower():
                    size = int((item.get("lfs") or {}).get("size") or item.get("size") or 0)
                    ggufs.append((path, size))
            if not ggufs:
                raise RuntimeError("no_gguf_files_in_repo")
            wanted = quant_pref.upper() if quant_pref and quant_pref.lower() != "auto" else "Q4_K_M"
            matched = _match_quant(ggufs, wanted)
            if not matched:
                for fallback in ("Q4_K_M", "Q6_K", "Q8_0", "Q4_0", "Q5_K_M"):
                    matched = _match_quant(ggufs, fallback)
                    if matched:
                        break
            if not matched:
                matched = [sorted(ggufs, key=lambda x: (x[1] if x[1] > 0 else 1 << 62, x[0]))[0]]
            groups = {}
            for p, s in matched:
                stem = _gguf_shard_stem(p)
                groups.setdefault(stem, []).append((p, s))
            best_stem = sorted(
                groups.keys(),
                key=lambda k: (len(groups[k]), len(k), k.lower()),
            )[0]
            chosen = sorted(groups[best_stem], key=lambda x: x[0])
            return [p for p, _ in chosen], sum(s for _, s in chosen)

        def _download_gguf_via_urllib(repo_id, filename, models_dir, hf_token):
            dest = os.path.join(models_dir, filename)
            os.makedirs(os.path.dirname(dest), exist_ok=True)
            tmp_dest = dest + ".part"
            quoted = urllib.parse.quote(filename, safe="/")
            url = f"https://huggingface.co/{repo_id}/resolve/main/{quoted}"
            headers = {"User-Agent": "Himalaya/Compute"}
            if hf_token:
                headers["Authorization"] = f"Bearer {hf_token}"
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as resp, open(tmp_dest, "wb") as out_fh:
                while True:
                    chunk = resp.read(1_048_576)
                    if not chunk:
                        break
                    out_fh.write(chunk)
            os.replace(tmp_dest, dest)

        def _download_gguf_files(repo_id, files, models_dir, hf_token):
            missing = [f for f in files if not (os.path.isfile(os.path.join(models_dir, f)) and os.path.getsize(os.path.join(models_dir, f)) > 0)]
            if not missing:
                return
            used_hf_hub = False
            try:
                from huggingface_hub import hf_hub_download
                for f in missing:
                    hf_hub_download(repo_id=repo_id, filename=f, local_dir=models_dir, token=hf_token or None)
                used_hf_hub = True
            except Exception:
                used_hf_hub = False
            if not used_hf_hub:
                for f in missing:
                    _download_gguf_via_urllib(repo_id, f, models_dir, hf_token)

        def _start_llm():
            models_dir = "/content/models"
            bin_root = "/content/llama-bin"
            os.makedirs(models_dir, exist_ok=True)
            hf_token = _himalaya_env.get("HF_TOKEN")
            _emit("pullingModel", 0.25)
            bindir = _install_prebuilt_llama(bin_root)
            files, total_bytes = _pick_gguf_files(MODEL_REPO, hf_token, QUANT_PREF)
            total_gb = total_bytes / 1_073_741_824.0 if total_bytes > 0 else None
            start_bytes = _dir_bytes(models_dir)
            done = threading.Event()
            def _report_dl():
                while not done.wait(2.0):
                    got = max(0, _dir_bytes(models_dir) - start_bytes)
                    got_gb = got / 1_073_741_824.0
                    frac = 0.25 + 0.50 * (min(1.0, got / total_bytes) if total_bytes > 0 else 0.5)
                    _emit("pullingModel", frac, downloaded_gb=got_gb, total_gb=total_gb)
            threading.Thread(target=_report_dl, daemon=True).start()
            try:
                _download_gguf_files(MODEL_REPO, files, models_dir, hf_token)
            finally:
                done.set()
            _emit("pullingModel", 0.78, downloaded_gb=total_gb, total_gb=total_gb)
            _emit("startingServer", 0.82)
            _stop_pid_file(WORKLOAD_PID_FILE, grace_s=3.0)
            model_path = os.path.join(models_dir, files[0])
            srv_env = dict(os.environ)
            ld_parts = [
                bindir,
                NVIDIA_LIB_DIR,
                "/usr/local/cuda/lib64",
                "/usr/local/cuda/targets/x86_64-linux/lib",
                srv_env.get("LD_LIBRARY_PATH", ""),
            ]
            srv_env["LD_LIBRARY_PATH"] = ":".join(p for p in ld_parts if p)
            llama_bin = os.path.join(bindir, "llama-server")
            supports_kv_quant = False
            try:
                help_out = subprocess.run(
                    [llama_bin, "--help"],
                    env=srv_env,
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                combined_help = (help_out.stdout or "") + "\\n" + (help_out.stderr or "")
                supports_kv_quant = ("-ctk" in combined_help) and ("-ctv" in combined_help)
            except Exception:
                supports_kv_quant = False
            log_fh = open(WORKLOAD_LOG_FILE, "w", encoding="utf-8")
            cmd = [
                llama_bin,
                "--host", "127.0.0.1",
                "--port", str(PORT),
                "-m", model_path,
                "--alias", MODEL_ALIAS,
                "--jinja",
                "-ngl", "99",
                "-c", str(CONTEXT_WINDOW),
                "-fa", "on",
                "-np", "1",
            ]
            if supports_kv_quant:
                cmd.extend(["-ctk", "q8_0", "-ctv", "q8_0"])
            try:
                return subprocess.Popen(
                    cmd, env=srv_env, stdin=subprocess.DEVNULL,
                    stdout=log_fh, stderr=subprocess.STDOUT, start_new_session=True
                )
            finally:
                log_fh.close()

        def _start_comfyui():
            comfy_dir = "/content/ComfyUI"
            _emit("pullingModel", 0.35)
            if not os.path.isdir(comfy_dir):
                subprocess.run(
                    ["git", "clone", "--depth", "1", "https://github.com/comfyanonymous/ComfyUI.git", comfy_dir],
                    check=True
                )
                req_file = os.path.join(comfy_dir, "requirements.txt")
                if os.path.isfile(req_file):
                    subprocess.run([sys.executable, "-m", "pip", "install", "-q", "-r", req_file], check=False)
            _emit("pullingModel", 0.75)
            _emit("startingServer", 0.82)
            _stop_pid_file(WORKLOAD_PID_FILE, grace_s=3.0)
            cmd = [sys.executable, os.path.join(comfy_dir, "main.py"), "--listen", "127.0.0.1", "--port", str(PORT)]
            drive_my_drive = "/content/drive/MyDrive"
            if MOUNT_DRIVE and os.path.isdir(drive_my_drive):
                out_dir = os.path.join(drive_my_drive, "Himalaya", "ComfyUI")
                os.makedirs(out_dir, exist_ok=True)
                cmd.extend(["--output-directory", out_dir])
            log_fh = open(WORKLOAD_LOG_FILE, "w", encoding="utf-8")
            try:
                return subprocess.Popen(
                    cmd, cwd=comfy_dir, stdin=subprocess.DEVNULL,
                    stdout=log_fh, stderr=subprocess.STDOUT, start_new_session=True
                )
            finally:
                log_fh.close()

        def _start_notebook():
            _emit("pullingModel", 0.5)
            _emit("startingServer", 0.82)
            _stop_pid_file(WORKLOAD_PID_FILE, grace_s=3.0)
            subcmd = "lab" if subprocess.run(
                [sys.executable, "-m", "jupyter", "lab", "--version"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
            ).returncode == 0 else "notebook"
            cmd = [
                sys.executable, "-m", "jupyter", subcmd,
                "--ip=127.0.0.1",
                f"--port={PORT}",
                "--no-browser",
                "--allow-root",
                "--ServerApp.token=",
                "--NotebookApp.token=",
                "--notebook-dir=/content",
            ]
            log_fh = open(WORKLOAD_LOG_FILE, "w", encoding="utf-8")
            try:
                return subprocess.Popen(
                    cmd, cwd="/content", stdin=subprocess.DEVNULL,
                    stdout=log_fh, stderr=subprocess.STDOUT, start_new_session=True
                )
            finally:
                log_fh.close()

        def _dump_workload_log_tail():
            try:
                with open(WORKLOAD_LOG_FILE, "r", encoding="utf-8", errors="replace") as lfh:
                    tail = lfh.readlines()[-20:]
                if tail:
                    sys.stderr.write("".join(tail) + "\\n")
            except OSError:
                pass

        def _warmup_llm_inference(proc, port, timeout_s):
            _emit("healthChecking", 0.95)
            body = json.dumps({
                "model": MODEL_ALIAS,
                "messages": [{"role": "user", "content": "hi"}],
                "max_tokens": 1,
                "temperature": 0,
            }).encode("utf-8")
            result = {"done": False, "ok": False, "err": None}

            def _run_warmup():
                try:
                    req = urllib.request.Request(
                        f"http://127.0.0.1:{port}/v1/chat/completions",
                        data=body,
                        headers={"Content-Type": "application/json"},
                        method="POST",
                    )
                    with urllib.request.urlopen(req, timeout=timeout_s) as resp:
                        _ = resp.read()
                        result["ok"] = (resp.status == 200)
                except Exception as exc:
                    result["err"] = f"{type(exc).__name__}:{exc}"
                finally:
                    result["done"] = True

            worker = threading.Thread(target=_run_warmup, daemon=True)
            worker.start()
            warmup_deadline = time.monotonic() + timeout_s
            last_keepalive = time.monotonic()
            while not result["done"]:
                if proc.poll() is not None:
                    _dump_workload_log_tail()
                    sys.stderr.write(f"workload_exited_early:{proc.returncode}\\n")
                    sys.exit(1)
                now_mono = time.monotonic()
                if now_mono >= warmup_deadline:
                    _dump_workload_log_tail()
                    sys.stderr.write("workload_warmup_timeout\\n")
                    sys.exit(1)
                if now_mono - last_keepalive >= 3.0:
                    _emit("healthChecking", 0.95)
                    last_keepalive = now_mono
                time.sleep(0.25)

            if proc.poll() is not None:
                _dump_workload_log_tail()
                sys.stderr.write(f"workload_exited_early:{proc.returncode}\\n")
                sys.exit(1)
            if not result["ok"]:
                _dump_workload_log_tail()
                sys.stderr.write(f"workload_warmup_failed:{result['err'] or 'non_200'}\\n")
                sys.exit(1)

        def _wait_for_port_ready(proc, port, check_http_health=False, timeout_s=300.0):
            _emit("healthChecking", 0.9)
            deadline = time.monotonic() + timeout_s
            while time.monotonic() < deadline:
                if proc.poll() is not None:
                    _dump_workload_log_tail()
                    sys.stderr.write(f"workload_exited_early:{proc.returncode}\\n")
                    sys.exit(1)
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=2.0):
                        if check_http_health:
                            try:
                                req = urllib.request.Request(f"http://127.0.0.1:{port}/health", method="GET")
                                with urllib.request.urlopen(req, timeout=2.0) as resp:
                                    if resp.status != 200:
                                        time.sleep(1.0)
                                        continue
                            except urllib.error.HTTPError:
                                time.sleep(1.0)
                                continue
                            except Exception:
                                time.sleep(1.0)
                                continue
                            warmup_budget = max(30.0, min(180.0, deadline - time.monotonic()))
                            _warmup_llm_inference(proc, port, warmup_budget)
                        if proc.poll() is not None:
                            sys.stderr.write(f"workload_exited_early:{proc.returncode}\\n")
                            sys.exit(1)
                        with open(HEARTBEAT_FILE, "w", encoding="utf-8") as fh:
                            fh.write(f"{time.time():.2f}\\n")
                        _emit("healthChecking", 1.0)
                        return
                except OSError:
                    time.sleep(1.0)
            sys.stderr.write("workload_healthcheck_timeout\\n")
            sys.exit(1)

        def _main():
            if PORT == 8080:
                sys.stderr.write("forbidden_colab_port_8080\\n")
                sys.exit(1)
            _install_watchdog()
            if RECIPE == "llm":
                proc = _start_llm()
            elif RECIPE == "comfyui":
                proc = _start_comfyui()
            elif RECIPE == "notebook":
                proc = _start_notebook()
            else:
                sys.stderr.write(f"unsupported_recipe:{RECIPE}\\n")
                sys.exit(1)
            with open(WORKLOAD_PID_FILE, "w", encoding="utf-8") as fh:
                fh.write(f"{proc.pid}\\n")
            _wait_for_port_ready(proc, PORT, check_http_health=(RECIPE == "llm"))

        _main()
        """
    }

    private static func doubleField(_ value: Any?) -> Double? {
        if let num = value as? NSNumber {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = value as? String, let d = Double(str), d.isFinite {
            return d
        }
        return nil
    }

    private static func intField(_ value: Any?) -> Int? {
        if let num = value as? NSNumber {
            return num.intValue
        }
        if let str = value as? String {
            return Int(str)
        }
        return nil
    }

    private static func firstDouble(in line: String) -> Double? {
        for match in line.matches(of: /\d+(?:\.\d+)?/) {
            if let val = Double(match.output) {
                return val
            }
        }
        return nil
    }

    private static func firstInt(in line: String) -> Int? {
        for match in line.matches(of: /\d+/) {
            if let val = Int(match.output) {
                return val
            }
        }
        return nil
    }
}
