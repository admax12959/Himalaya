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
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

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
        tunnelStartupGracePeriod: Duration = .milliseconds(250),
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
    /// `HTTP(S)_PROXY` under `.direct` and `.socks5Only` and pins `HOME` to `homeDirectory`.
    public static func buildSubprocessEnvironment(
        proxyConfig: ProxyConfig,
        baseEnvironment: [String: String],
        homeDirectory: URL,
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
        for (key, value) in extraEnvironment {
            merged[key] = value
        }
        return merged
    }

    // MARK: - Usage & Server Sessions

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let effectiveHighMem = request.accelerator.effectiveHighMemFlag(requested: request.requestHighMem)

        // Force COLAB_CLI_ASSIGN_RETRIES=0 to prevent hidden 3x CLI backoff loops behind the FSM.
        let env = try makeSubprocessEnv(
            proxyConfig: proxyConfig,
            extraEnvironment: ["COLAB_CLI_ASSIGN_RETRIES": "0"]
        )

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
                args.append(contentsOf: ["--name", uniqueSessionName])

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
                        "-s", uniqueSessionName,
                        "--",
                        vramProbeScript
                    ],
                    environment: env,
                    timeout: .seconds(30),
                    abortOnNonInteractiveOAuthPrompt: true
                )

                if vramExec.exit.oauthPromptDetected {
                    throw ComputeBackendError.oauthAuthorizationRequired
                }

                let measuredGB = Self.parseMeasuredVRAMGB(stdout: vramExec.stdout)
                    ?? request.accelerator.conservativeWorstCaseVRAMGB

                return (endpoint: endpoint, sessionName: uniqueSessionName, measuredVRAMGB: measuredGB)
            }

        lockedShutdownEndpoints.remove(allocated.endpoint)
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

        var rootObj = Self.readRawStateJSON(at: stateFileURL)
        var sessionsMap = (rootObj["sessions"] as? [String: Any]) ?? [:]
        sessionsMap[syntheticName] = [
            "name": syntheticName,
            "endpoint": endpoint,
            "himalaya_synthetic_takeover": true
        ]
        rootObj["sessions"] = sessionsMap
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
        guard var sessionsMap = rootObj["sessions"] as? [String: Any] else {
            return
        }
        var changed = false
        for (name, rawEntry) in sessionsMap {
            if let entry = rawEntry as? [String: Any],
               (entry["endpoint"] as? String) == endpoint,
               (entry["himalaya_synthetic_takeover"] as? Bool) == true
            {
                sessionsMap.removeValue(forKey: name)
                changed = true
            }
        }
        if changed {
            rootObj["sessions"] = sessionsMap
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
            await cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
        }

        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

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
                        "-s", sessionName,
                        "--",
                        "import os; os.sync()"
                    ],
                    environment: env,
                    timeout: .seconds(8),
                    abortOnNonInteractiveOAuthPrompt: true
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
                    arguments: ["--config", stateFileURL.path, "stop", sessionName],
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
        let (_, cliPythonURL) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

        let verifyScript = ColabPythonBridgeScripts.verifyFuseDriveMountScript(mountPoint: "/content/drive")
        let checkResult = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: [
                    "--config", stateFileURL.path,
                    "exec",
                    "-s", sessionName,
                    "--",
                    verifyScript
                ],
                environment: env,
                timeout: .seconds(25),
                abortOnNonInteractiveOAuthPrompt: true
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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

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
        let remoteScript = Self.buildRemoteWorkloadScript(
            prelude: prelude,
            config: config
        )

        onProgress(ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.05))

        let (progressStream, progressContinuation) = AsyncStream.makeStream(of: ComputeWorkloadProgress.self)
        let coordinator = slotCoordinator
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
                progressContinuation: progressContinuation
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
        progressContinuation: AsyncStream<ComputeWorkloadProgress>.Continuation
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
                    "-s", sessionName
                ]
                for pair in envPairs {
                    args.append(contentsOf: ["--env", "\(pair.key)=\(pair.value)"])
                }
                args.append(contentsOf: ["--", remoteScript])

                return try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: args,
                    environment: environment,
                    timeout: .seconds(600),
                    abortOnNonInteractiveOAuthPrompt: true,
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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

        let script = """
        import time
        deadline_path = "/tmp/himalaya-watchdog.deadline"
        now = time.time()
        try:
            with open(deadline_path, "r", encoding="utf-8") as fh:
                current = float(fh.read().strip())
        except Exception:
            current = now
        updated = max(current, now) + \(clampedSeconds)
        with open(deadline_path, "w", encoding="utf-8") as fh:
            fh.write(f"{updated:.2f}\\n")
        print(f"HIMALAYA_WATCHDOG_DEADLINE:{updated:.2f}")
        """

        let result = try await slotCoordinator.withExclusiveAccountSlot(accountID: accountID) { stateFileURL in
            try await Self.runStreamingCommand(
                executable: colabURL,
                arguments: ["--config", stateFileURL.path, "exec", "-s", sessionName, "--", script],
                environment: env,
                timeout: .seconds(20),
                abortOnNonInteractiveOAuthPrompt: true
            )
        }
        if result.exit.oauthPromptDetected {
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        guard result.exit.exitCode == 0 else {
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
        let (_, cliPythonURL) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

        // Ensure active keyring slot matches `accountID` so `proxy_guard.py` uses the right token.
        try await slotCoordinator.switchActiveAccount(accountID: accountID)
        let stateFileURL = try await slotCoordinator.accountStateFileURL(for: accountID)

        let proxyGuardScriptURL = try ensureProxyGuardScriptOnDisk()
        let targetSessionArg = sessionName ?? endpoint
        let rawProxyCommand = [
            Self.posixShellQuote(cliPythonURL.path),
            Self.posixShellQuote(proxyGuardScriptURL.path),
            "--config",
            Self.posixShellQuote(stateFileURL.path),
            "ssh",
            Self.posixShellQuote(targetSessionArg),
            "--proxy-mode"
        ].joined(separator: " ")

        let identityFilePath = Self.resolveSupportedSSHIdentityPath(homeDirectory: homeDirectoryURL)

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
        let drainTask = Task {
            for await event in session.events {
                switch event {
                case .stderrLine(let line):
                    lifecycleCollector.appendStderr(line)
                case .exited(let result):
                    lifecycleCollector.markExited(result)
                case .stdoutLine:
                    break
                }
            }
        }

        // Brief startup health check to catch immediate proxy_guard exit 3, 404, 429, or port-in-use
        // WITHOUT cancelling `session.waitUntilExited()` (which would terminate healthy tunnels).
        let earlyExit = await lifecycleCollector.waitForEarlyExit(gracePeriod: tunnelStartupGracePeriod)

        if let earlyExit {
            await drainTask.value
            let stderrText = lifecycleCollector.joinedStderr()
            throw Self.mapTunnelFailure(exitResult: earlyExit, stderr: stderrText, localPort: localPort)
        }

        // Re-check shutdown lock after startup suspension point (prevents race with concurrent stop).
        if lockedShutdownEndpoints.contains(endpoint) {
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
        let (colabURL, _) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig)

        let cfToken = try? secretStore.token(for: .cloudflareTunnelToken)
        let hasToken = !(cfToken?.isEmpty ?? true)
        let injectedSecrets = cfToken.map { [$0] } ?? []
        let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["CF_TUNNEL_TOKEN"])
        let clampedMinutes = max(5, min(exposureMinutes, 720))

        let remoteScript = """
        \(prelude)
        import os, re, subprocess, sys, time
        pid_file = "/tmp/himalaya-cloudflared.pid"
        token = _himalaya_env.get("CF_TUNNEL_TOKEN")
        cmd = ["cloudflared", "tunnel", "--no-autoupdate"]
        if token:
            cmd.extend(["run", "--token", token])
        else:
            cmd.extend(["--url", "http://127.0.0.1:\(remotePort)"])
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        with open(pid_file, "w", encoding="utf-8") as fh:
            fh.write(f"{proc.pid}\\n")
        deadline = time.monotonic() + 20.0
        found_url = None
        while time.monotonic() < deadline and proc.stdout is not None:
            line = proc.stdout.readline()
            if not line:
                break
            m = re.search(r"https://[A-Za-z0-9._-]+\\.[A-Za-z]{2,}(?:/[^\\s]*)?", line)
            if m:
                found_url = m.group(0)
                break
        if not found_url:
            sys.exit(1)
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
                args.append(contentsOf: ["--", remoteScript])
                return try await Self.runStreamingCommand(
                    executable: colabURL,
                    arguments: args,
                    environment: environment,
                    timeout: .seconds(35),
                    abortOnNonInteractiveOAuthPrompt: true
                )
            }
        }
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        guard (try? ColabHistoryRedactor.validateSessionName(sessionName)) != nil else {
            return
        }
        let proxyConfig = proxyConfigProvider()
        guard let (colabURL, _) = try? await resolveValidatedToolchain(for: proxyConfig),
              let env = try? makeSubprocessEnv(proxyConfig: proxyConfig)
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
                arguments: ["--config", stateFileURL.path, "exec", "-s", sessionName, "--", stopScript],
                environment: env,
                timeout: .seconds(15),
                abortOnNonInteractiveOAuthPrompt: true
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
        let env = (try? makeSubprocessEnv(proxyConfig: proxyConfig)) ?? baseEnvironmentProvider()
        let out = await AsyncProcessRunner.run(
            executable: colabURL,
            arguments: ["--version"],
            environment: env,
            timeout: .seconds(5)
        )
        guard out.exitCode == 0, !out.timedOut else { return nil }
        let trimmed = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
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
    ) async throws -> (colabURL: URL, cliPythonURL: URL) {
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
        return (colabURL, cliPythonURL)
    }

    private func makeSubprocessEnv(
        proxyConfig: ProxyConfig,
        extraEnvironment: [String: String] = [:]
    ) throws -> [String: String] {
        try Self.buildSubprocessEnvironment(
            proxyConfig: proxyConfig,
            baseEnvironment: baseEnvironmentProvider(),
            homeDirectory: homeDirectoryURL,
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
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        let config = StreamingProcessConfiguration(
            executable: executable,
            arguments: arguments,
            environment: environment,
            enableStdin: false,
            timeout: timeout,
            abortOnNonInteractiveOAuthPrompt: abortOnNonInteractiveOAuthPrompt
        )
        let session = try StreamingProcessSession.launch(configuration: config)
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

    private static func readLocalManagedSessionMap(stateFileURL: URL) -> [String: String] {
        let root = readRawStateJSON(at: stateFileURL)
        let sessions = (root["sessions"] as? [String: Any]) ?? root
        var byEndpoint: [String: String] = [:]
        for (name, raw) in sessions {
            if let dict = raw as? [String: Any],
               let ep = dict["endpoint"] as? String,
               !ep.isEmpty
            {
                byEndpoint[ep] = name
            }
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
        if let sessions = root["sessions"] as? [String: Any] {
            return Array(sessions.keys)
        }
        return Array(root.keys.filter { $0 != "sessions" })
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
        let base = sanitizeSessionNameBase("ext-\(endpoint)")
        try ColabHistoryRedactor.validateSessionName(base)
        return base
    }

    static func parseUsageSnapshot(stdout: String, now: Date) -> ComputeUsageSnapshot {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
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
        for line in stdout.components(separatedBy: .newlines) {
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
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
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

        // Plain-text table / line parser supporting `[?]` unnamed rows.
        var sessions: [ColabServerSession] = []
        for rawLine in stdout.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty,
                  !line.lowercased().hasPrefix("name"),
                  !line.lowercased().hasPrefix("no active"),
                  !line.hasPrefix("---")
            else {
                continue
            }
            let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard tokens.count >= 2 else { continue }
            let rawName = tokens[0]
            let isUnnamed = (rawName == "[?]" || rawName == "?")
            let endpoint = tokens.first(where: { $0.hasPrefix("m-s-") || $0.hasPrefix("ep-") }) ?? tokens[1]
            guard isValidEndpoint(endpoint) else { continue }

            let hwToken = tokens.first(where: { ColabAccelerator.parseCLIHardware($0) != nil }) ?? "GPU"
            let accel = ColabAccelerator.parseCLIHardware(hwToken)
            let isHighMem = line.lowercased().contains("high-mem") || line.lowercased().contains("highmem")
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
                    sessionName: isUnnamed ? managedName : rawName,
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
        let sessions = (root["sessions"] as? [String: Any]) ?? root
        if let entry = sessions[sessionName] as? [String: Any],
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

    private static func buildRemoteWorkloadScript(
        prelude: String,
        config: ComputeDraftConfig
    ) -> String {
        let modelTarget = (config.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? config.modelID
        let safeModel = modelTarget.replacingOccurrences(of: "\"", with: "")
        let idleSeconds = max(300, config.idleShutdownMinutes * 60)

        return """
        \(prelude)
        import json, os, signal, sys, time

        def _emit(stage, fraction, downloaded_gb=None, total_gb=None):
            payload = {"stage": stage, "fraction": fraction}
            if downloaded_gb is not None:
                payload["downloaded_gb"] = downloaded_gb
            if total_gb is not None:
                payload["total_gb"] = total_gb
            sys.stdout.write("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps(payload, separators=(",", ":")) + "\\n")
            sys.stdout.flush()

        _emit("installingWatchdog", 0.2)
        with open("/tmp/himalaya-watchdog.deadline", "w", encoding="utf-8") as fh:
            fh.write(f"{time.time() + \(idleSeconds):.2f}\\n")
        _emit("pullingModel", 0.5)
        _workload_recipe = "\(config.recipe.rawValue)"
        _workload_model = "\(safeModel)"
        _workload_port = \(config.localPort)
        _emit("startingServer", 0.8)
        _emit("healthChecking", 0.95)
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
