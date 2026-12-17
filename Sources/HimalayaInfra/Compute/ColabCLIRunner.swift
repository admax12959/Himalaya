public import Foundation
public import HimalayaCore
import CryptoKit
import Darwin
import os

@_silgen_name("flock")
internal func himalayaPOSIXFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Snapshot of an active local SSH tunnel registered with `ManagedProcessInspector` identity tuple.
public struct ActiveColabTunnelRecord: Sendable, Equatable {
    public let endpoint: String
    public let localPort: Int
    public let remotePort: Int
    public let pid: Int32
    public let identitySnapshot: ProcessIdentitySnapshot?

    public init(endpoint: String, localPort: Int, remotePort: Int, pid: Int32, identitySnapshot: ProcessIdentitySnapshot?) {
        self.endpoint = endpoint; self.localPort = localPort; self.remotePort = remotePort
        self.pid = pid; self.identitySnapshot = identitySnapshot
    }
}

/// Abstract execution boundary for Colab CLI, Python bridges, local SSH tunnels, and SSH key checks.
public protocol ColabCLIRunning: Sendable {
    var isAppTerminating: Bool { get }
    func markAppTerminating()
    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot
    func listServerSessions(accountID: String) async throws -> [ColabServerSession]
    func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession])
    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async
    func unlockEndpointForReattach(_ endpoint: String) async
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult
    func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult
    func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession?
    func resetAssignWorkerPool() async
    func invalidateWorkers(forAccountID accountID: String) async
    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult
    func cancelPendingDriveMount(accountID: String, sessionName: String) async
    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot?
    func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot?
    func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws
    func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws
    func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult
    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot
    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease?
    func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult
    func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle
    func reapStaleRemoteSSHSessions(accountID: String, sessionName: String, endpoint: String, device: ColabDeviceIdentity, expectedEpoch: Int?) async throws -> RemoteSSHReapResult
    func closeLocalTunnel(endpoint: String) async
    func isLocalTunnelAlive(endpoint: String) async -> Bool
    func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool
    func lockTunnelForShutdown(endpoint: String) async
    func activeTunnelRecord(for endpoint: String) async -> ActiveColabTunnelRecord?
    func isTunnelLockedForShutdown(endpoint: String) async -> Bool
    func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle
    func closeCloudflareExposure(accountID: String, sessionName: String) async
    func inspectSSHKeyStatus() async -> ComputeSSHKeyStatus
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus
    func probeColabVersion() async -> String?
    func shutdownLocalSubprocessesOnly() async
}

public extension ColabCLIRunning {
    var isAppTerminating: Bool { false }
    func markAppTerminating() {}
    func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        let usage = try await fetchUsage(accountID: accountID)
        let sessions = try await listServerSessions(accountID: accountID)
        return (usage, sessions)
    }
    func unlockEndpointForReattach(_ endpoint: String) async {}
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        await closeLocalTunnel(endpoint: endpoint)
    }
    func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        RemoteShuttleTruthSnapshot()
    }
    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        _ = try await sendKernelHeartbeat(accountID: accountID, sessionName: sessionName, endpoint: "")
        return nil
    }
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool, releaseToken: UserReleaseToken) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        return try await stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }
    func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult { .inconclusive(reason: "unsupported") }
    func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? { nil }
    func resetAssignWorkerPool() async {}
    func invalidateWorkers(forAccountID accountID: String) async {}
    func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? { nil }
    func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws {}
    func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool { false }
    func reapStaleRemoteSSHSessions(accountID: String, sessionName: String, endpoint: String, device: ColabDeviceIdentity, expectedEpoch: Int?) async throws -> RemoteSSHReapResult {
        RemoteSSHReapResult(outcome: .unsupported)
    }
    @discardableResult
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int? = nil, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? {
        try await bootstrapWorkload(accountID: accountID, sessionName: sessionName, config: config, maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: false, onProgress: onProgress)
    }
}

// MARK: - Event Collectors (Backed by OneShotTimedEventWaiter)

private final class DriveMountEventCollector: @unchecked Sendable {
    enum DriveChallengeOutcome: Sendable { case authURL(URL), completedImmediately(ComputeDriveMountResult?) }
    struct Snapshot: Sendable {
        var authURL: URL?; var completed = false; var driveCheck: ComputeDriveMountResult?
        var cancelled = false; var errorCode: String?; var errorType: String?; var httpStatus: Int?
    }

    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    private let challengeWaiter = OneShotTimedEventWaiter<DriveChallengeOutcome>()

    static func mapDriveError(code: String?, type: String?, httpStatus: Int?) -> ComputeBackendError {
        if code == "slot_not_found" || code == "keyring_unavailable" { return .keyringUnavailable }
        if httpStatus == 401 || httpStatus == 403 { return .oauthAuthorizationRequired }
        if httpStatus == 404 { return .sessionLost404 }
        if let lo = type?.lowercased() {
            if lo.contains("cancelled") { return .cancelled }
            if ["timeout", "proxy", "connection", "ssl", "socks"].contains(where: { lo.contains($0) }) { return .proxyOffline }
        }
        if let st = httpStatus, (500...599).contains(st) || st == 429 { return .proxyOffline }
        return .driveMountUnverified
    }

    func handleStdoutLine(_ line: String) {
        guard let r = line.range(of: "HIMALAYA_DRIVE_EVENT:"),
              let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let event = obj["event"] as? String else { return }
        let check: ComputeDriveMountResult? = (obj["drive_check"] as? [String: Any]).flatMap { c in
            guard let m = c["mounted"] as? Bool else { return nil }
            return ComputeDriveMountResult(isMounted: m, mountPoint: c["mount_point"] as? String, verifiedViaProcMounts: (c["fuse_present"] as? Bool) ?? false, hasMyDriveDirectory: (c["my_drive_present"] as? Bool) ?? false)
        }
        switch event {
        case "auth_url":
            if let raw = obj["url"] as? String, let u = URL(string: raw), u.scheme?.lowercased() == "https", let h = u.host, !h.isEmpty {
                state.withLock { $0.authURL = u }; challengeWaiter.succeed(.authURL(u))
            }
        case "completed":
            challengeWaiter.succeed(.completedImmediately(state.withLock { st in st.completed = true; if let check { st.driveCheck = check }; return st.driveCheck }))
        case "cancelled":
            state.withLock { $0.cancelled = true }; challengeWaiter.fail(ComputeBackendError.cancelled)
        case "error":
            let code = obj["error_code"] as? String, type = obj["error_type"] as? String, status = obj["http_status"] as? Int
            state.withLock { $0.errorCode = code ?? type ?? "drive_mount_error"; $0.errorType = type; $0.httpStatus = status }
            challengeWaiter.fail(Self.mapDriveError(code: code, type: type, httpStatus: status))
        default: break
        }
    }

    func markExited(_ result: StreamingProcessExitResult) {
        challengeWaiter.fail(state.withLock { st -> ComputeBackendError in
            if result.oauthPromptDetected { return .oauthAuthorizationRequired }
            if st.cancelled || result.cancelled { return .cancelled }
            if st.errorCode != nil || st.httpStatus != nil || st.errorType != nil { return Self.mapDriveError(code: st.errorCode, type: st.errorType, httpStatus: st.httpStatus) }
            return .driveMountUnverified
        })
    }

    func waitForChallenge(timeout: Duration) async throws -> DriveChallengeOutcome {
        try await challengeWaiter.wait(timeout: timeout, timeoutError: { ComputeBackendError.driveMountUnverified }, cancelError: { ComputeBackendError.cancelled })
    }

    func cancelPendingWaiter(with error: ComputeBackendError, markTaskCancelled: Bool = false) {
        if markTaskCancelled { challengeWaiter.fail(error) } else { challengeWaiter.cancelPending(with: error) }
    }

    func snapshot() -> Snapshot { state.withLock { $0 } }
}

private final class TunnelLifecycleCollector: @unchecked Sendable {
    private struct State { var stderrLines: [String] = []; var intentionalClose = false; var exited = false }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let exitWaiter = OneShotTimedEventWaiter<StreamingProcessExitResult>()

    func appendStderr(_ line: String) {
        state.withLock {
            if $0.stderrLines.count >= 128 { $0.stderrLines.removeFirst($0.stderrLines.count - 127) }
            $0.stderrLines.append(line)
        }
    }
    func markIntentionalClose() { state.withLock { $0.intentionalClose = true } }
    func isIntentionalClose() -> Bool { state.withLock { $0.intentionalClose } }
    func hasExited() -> Bool { state.withLock { $0.exited } }
    func markExited(_ result: StreamingProcessExitResult) {
        state.withLock { $0.exited = true }
        exitWaiter.succeed(result)
    }
    func joinedStderr() -> String { state.withLock { $0.stderrLines.joined(separator: "\n") } }
    func waitForEarlyExit(gracePeriod: Duration) async -> StreamingProcessExitResult? {
        try? await exitWaiter.wait(timeout: gracePeriod, timeoutError: { CancellationError() }, cancelError: { CancellationError() })
    }
}

// MARK: - Persistent Warm Control-Plane Worker

private enum WorkerLane: String, Hashable, Sendable, CaseIterable {
    case control
    case assign
}

private struct WorkerSlotID: Hashable, Sendable {
    let accountID: String
    let lane: WorkerLane
}

private struct AssignWorkerKey: Equatable, Hashable, Sendable { let accountID: String; let proxyConfigFingerprint: String; let colabExecutablePath: String; let cliPythonPath: String }
private struct AssignWorkerSessionPayload: Sendable { let sessionName: String; let endpoint: String; let accelerator: String; let variant: String; let machineShape: String; let runtimeProxyURL: String; let runtimeProxyToken: String; let tokenExpiresAtISO: String? }
private struct AssignWorkerListedSession: Sendable { let name: String?; let endpoint: String; let accelerator: String; let machineShape: String; let runtimeProxyURL: String?; let runtimeProxyToken: String?; let tokenExpiresAtISO: String? }

private final class WorkerStartWaiter: @unchecked Sendable {
    let id = UUID()
    private struct State {
        var continuation: CheckedContinuation<AssignWorkerProcess?, any Error>?
        var settled: Result<AssignWorkerProcess?, any Error>?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<AssignWorkerProcess?, any Error>) {
        let immediate: Result<AssignWorkerProcess?, any Error>? = state.withLock { st in
            if let settled = st.settled { return settled }
            st.continuation = continuation
            return nil
        }
        if let immediate { continuation.resume(with: immediate) }
    }

    func settle(_ result: Result<AssignWorkerProcess?, any Error>) {
        let cont: CheckedContinuation<AssignWorkerProcess?, any Error>? = state.withLock { st in
            guard st.settled == nil else { return nil }
            st.settled = result
            let c = st.continuation
            st.continuation = nil
            return c
        }
        cont?.resume(with: result)
    }
}

private struct AssignWorkerResponse: Sendable {
    let id: String?; let event: String?; let ok: Bool; let cmd: String?
    let errorCode: String?; let errorType: String?; let statusCode: Int?; let retryAfterSeconds: Int?
    let bodyCodes: [String]; let isReadTimeout: Bool; let isProxyError: Bool
    let elapsedMs: Int?; let bodyExcerpt: String?
    let session: AssignWorkerSessionPayload?; let activeAssignments: Int?
    let newMatchingEndpoints: [String]; let allEndpoints: [String]; let supportsNBHReconcile: Bool
    let balanceCU: Double?; let burnRateCUPerHour: Double?; let listedSessions: [AssignWorkerListedSession]; let verifiedAbsent: Bool

    static func parse(line: String) -> AssignWorkerResponse? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let ok = (obj["ok"] as? Bool) ?? false, cmd = obj["cmd"] as? String
        let allEndpoints = (obj["assignments"] as? [[String: Any]])?.compactMap { $0["endpoint"] as? String }.filter { !$0.isEmpty } ?? []
        var sess: AssignWorkerSessionPayload?
        if cmd == "assign", ok, let ep = obj["endpoint"] as? String, !ep.isEmpty {
            sess = AssignWorkerSessionPayload(sessionName: (obj["session_name"] as? String) ?? "", endpoint: ep, accelerator: (obj["accelerator"] as? String) ?? "NONE", variant: (obj["variant"] as? String) ?? "GPU", machineShape: (obj["machine_shape"] as? String) ?? "STANDARD", runtimeProxyURL: (obj["runtime_proxy_url"] as? String) ?? "", runtimeProxyToken: (obj["runtime_proxy_token"] as? String) ?? "", tokenExpiresAtISO: obj["token_expires_at_iso"] as? String)
        } else if cmd == "reconcile", ok, let c = obj["claimed_session"] as? [String: Any], let ep = c["endpoint"] as? String, !ep.isEmpty {
            sess = AssignWorkerSessionPayload(sessionName: (c["session_name"] as? String) ?? "", endpoint: ep, accelerator: (c["accelerator"] as? String) ?? "NONE", variant: (c["variant"] as? String) ?? "GPU", machineShape: (c["machine_shape"] as? String) ?? "STANDARD", runtimeProxyURL: (c["runtime_proxy_url"] as? String) ?? "", runtimeProxyToken: (c["runtime_proxy_token"] as? String) ?? "", tokenExpiresAtISO: c["token_expires_at_iso"] as? String)
        }
        let listed: [AssignWorkerListedSession] = (obj["sessions"] as? [[String: Any]])?.compactMap { row in
            guard let ep = row["endpoint"] as? String, !ep.isEmpty else { return nil }
            let rn = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let proxyURL = (row["runtime_proxy_url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let proxyToken = (row["runtime_proxy_token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokenExp = (row["token_expires_at_iso"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return AssignWorkerListedSession(
                name: (rn?.isEmpty == false && rn != "[?]" && rn != "?") ? rn : nil,
                endpoint: ep,
                accelerator: (row["accelerator"] as? String) ?? "GPU",
                machineShape: (row["machine_shape"] as? String) ?? "STANDARD",
                runtimeProxyURL: (proxyURL?.isEmpty == false) ? proxyURL : nil,
                runtimeProxyToken: (proxyToken?.isEmpty == false) ? proxyToken : nil,
                tokenExpiresAtISO: (tokenExp?.isEmpty == false) ? tokenExp : nil
            )
        } ?? []
        return AssignWorkerResponse(
            id: obj["id"] as? String, event: obj["event"] as? String, ok: ok, cmd: cmd,
            errorCode: obj["error_code"] as? String, errorType: obj["error_type"] as? String,
            statusCode: (obj["status_code"] as? NSNumber)?.intValue, retryAfterSeconds: (obj["retry_after_seconds"] as? NSNumber)?.intValue,
            bodyCodes: (obj["body_codes"] as? [String]) ?? [], isReadTimeout: (obj["is_read_timeout"] as? Bool) ?? false, isProxyError: (obj["is_proxy_error"] as? Bool) ?? false,
            elapsedMs: (obj["elapsed_ms"] as? NSNumber)?.intValue, bodyExcerpt: obj["body_excerpt"] as? String,
            session: sess, activeAssignments: (obj["active_assignments"] as? NSNumber)?.intValue ?? (obj["assignments_count"] as? NSNumber)?.intValue,
            newMatchingEndpoints: (obj["new_matching_endpoints"] as? [String]) ?? [], allEndpoints: allEndpoints,
            supportsNBHReconcile: (obj["supports_nbh_reconcile"] as? Bool) ?? false,
            balanceCU: (obj["balance_cu"] as? NSNumber)?.doubleValue, burnRateCUPerHour: (obj["burn_rate_cu_per_hour"] as? NSNumber)?.doubleValue,
            listedSessions: listed, verifiedAbsent: (obj["verified_absent"] as? Bool) ?? false
        )
    }
}

private enum AssignWorkerCommand: Sendable {
    case usage, sessions, accountSync
    case assign(sessionName: String, accelerator: String, variant: String, highMem: Bool, requestTimeoutSeconds: Int, notebookHash: String)
    case persistSession(AssignWorkerSessionPayload)
    case reconcile(claimSessionName: String?, knownEndpoints: [String], expectedAccelerator: String?, expectedHighMem: Bool, notebookHash: String?, strictNBHOnly: Bool = false, pendingSessionPrefix: String? = nil, persist: Bool = true)
    case unassign(endpoint: String)
    case unassignAndVerify(endpoint: String, skipUnassign: Bool, skipVerify: Bool, verifyTimeoutSeconds: Double, verifyPollIntervalSeconds: Double)

    func jsonLine(id: String) throws -> String {
        var obj: [String: Any] = ["id": id]
        switch self {
        case .usage: obj["cmd"] = "usage"
        case .sessions: obj["cmd"] = "sessions"
        case .accountSync: obj["cmd"] = "account_sync"
        case .assign(let sn, let acc, let v, let hm, let t, let nbh):
            obj["cmd"] = "assign"; obj["session_name"] = sn; obj["accelerator"] = acc; obj["variant"] = v; obj["high_mem"] = hm; obj["request_timeout_sec"] = t; obj["notebook_hash"] = nbh; obj["persist"] = false
        case .persistSession(let p):
            obj["cmd"] = "persist_session"; obj["session_name"] = p.sessionName; obj["endpoint"] = p.endpoint; obj["accelerator"] = p.accelerator; obj["variant"] = p.variant; obj["machine_shape"] = p.machineShape; obj["runtime_proxy_url"] = p.runtimeProxyURL; obj["runtime_proxy_token"] = p.runtimeProxyToken
            if let exp = p.tokenExpiresAtISO { obj["token_expires_at_iso"] = exp }
        case .reconcile(let claim, let known, let acc, let hm, let nbh, let strictNBH, let pendingPrefix, let persist):
            obj["cmd"] = "reconcile"; obj["known_endpoints"] = known; obj["expected_high_mem"] = hm; obj["expected_variant"] = "GPU"; obj["persist"] = persist
            if let claim { obj["claim_session_name"] = claim }
            if let acc { obj["expected_accelerator"] = acc }
            if let nbh { obj["notebook_hash"] = nbh }
            if strictNBH { obj["strict_nbh_only"] = true }
            if let pendingPrefix, !pendingPrefix.isEmpty { obj["pending_session_prefix"] = pendingPrefix }
        case .unassign(let ep): obj["cmd"] = "unassign"; obj["endpoint"] = ep; obj["skip_state_remove"] = true
        case .unassignAndVerify(let ep, let su, let sv, let vt, let vp):
            obj["cmd"] = "unassign_and_verify"; obj["endpoint"] = ep; obj["skip_unassign"] = su; obj["skip_verify"] = sv; obj["skip_state_remove"] = true; obj["verify_timeout_sec"] = vt; obj["verify_poll_interval_sec"] = vp
        }
        return String(decoding: try JSONSerialization.data(withJSONObject: obj, options: []), as: UTF8.self)
    }
}

private struct AssignWorkerTimeoutError: Error, Sendable {}
private struct AssignWorkerImportUnavailableError: Error, Sendable {}
/// Thrown when a caller cancels while waiting in `commandLock` (stdin was NEVER written),
/// so callers MUST NOT kill a healthy shared worker serving another slot.
private struct AssignWorkerQueuedCancelError: Error, Sendable {}

private actor AssignWorkerProcess {
    enum StartupOutcome: Sendable { case ready, importUnavailable }
    private struct WaiterState: Sendable {
        var bufferedReady: AssignWorkerResponse?; var readyWaiter: CheckedContinuation<AssignWorkerResponse, any Error>?
        var replyWaiter: (id: String, continuation: CheckedContinuation<AssignWorkerResponse, any Error>)?; var exitError: (any Error)?; var isClosed = false
    }

    private let session: StreamingProcessSession
    private let waiterState = OSAllocatedUnfairLock(initialState: WaiterState())
    private let commandLock = CancellableAsyncMutex()
    private var drainTask: Task<Void, Never>?
    private var nextReqID: UInt64 = 0
    private(set) var supportsNBHReconcile = false

    init(cliPythonURL: URL, stateFileURL: URL, accountID: String, environment: [String: String]) throws {
        var env = environment
        env["COLAB_CLI_ASSIGN_RETRIES"] = "0"
        if (env["COLAB_CLI_REQUEST_TIMEOUT"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { env["COLAB_CLI_REQUEST_TIMEOUT"] = "50" }
        self.session = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
            executable: cliPythonURL, arguments: ["-u", "-c", ColabPythonBridgeScripts.colabAssignWorker, "--config", stateFileURL.path, "--account-id", accountID, "--timeout", "10"],
            environment: env, enableStdin: true, timeout: nil, abortOnNonInteractiveOAuthPrompt: true
        ))
    }

    var isAlive: Bool { !waiterState.withLock { $0.isClosed || $0.exitError != nil } && session.isSameProcessAlive() }

    func startAndWaitReady(timeout: Duration = .seconds(10)) async throws -> StartupOutcome {
        startDrainingIfNeeded()
        let resp = try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: AssignWorkerResponse.self) { g in
                g.addTask { [self] in try await self.waitForReadyResponse() }
                g.addTask { try await Task.sleep(for: timeout); throw AssignWorkerTimeoutError() }
                do {
                    guard let first = try await g.next() else { throw AssignWorkerTimeoutError() }
                    g.cancelAll()
                    return first
                } catch {
                    g.cancelAll()
                    await self.terminateNow()
                    throw error
                }
            }
        } onCancel: { Task { await self.terminateNow() } }
        if resp.ok { supportsNBHReconcile = resp.supportsNBHReconcile; return .ready }
        await terminateNow()
        if resp.errorCode == "worker_import_error" { return .importUnavailable }
        throw Self.mapErrorResponse(resp)
    }

    func send(_ command: AssignWorkerCommand, timeout: Duration) async throws -> AssignWorkerResponse {
        var enteredExecution = false
        do {
            return try await commandLock.withLock {
                enteredExecution = true
                return try await self._sendUnlocked(command, timeout: timeout)
            }
        } catch is CancellationError {
            if !enteredExecution {
                throw AssignWorkerQueuedCancelError()
            }
            throw ComputeBackendError.cancelled
        }
    }

    func shutdown(fastShutdown: Bool = false) async {
        let already = waiterState.withLock { st -> Bool in if st.isClosed { return true }; st.isClosed = true; return false }
        if !already {
            _ = try? session.writeStdinLine(#"{"id":"quit","cmd":"quit"}"#); session.closeStdin()
            let quitGrace: Duration = fastShutdown ? .milliseconds(150) : .milliseconds(350)
            let exited = await Task.detached(priority: .userInitiated) { [session, quitGrace] in
                (try? await ComputeInfraHelpers.waitForExit(session, timeout: quitGrace, timeoutError: { CancellationError() })) != nil
            }.value
            if !exited && session.isSameProcessAlive() {
                session.terminate(gracePeriodMs: fastShutdown ? 100 : 200)
                _ = await session.waitUntilExited()
            }
        }
        failAllWaiters(with: ComputeBackendError.cancelled); drainTask?.cancel(); drainTask = nil
    }

    func terminateNow() async {
        waiterState.withLock { $0.isClosed = true }; failAllWaiters(with: ComputeBackendError.cancelled); session.closeStdin()
        if session.isSameProcessAlive() { session.terminate(gracePeriodMs: 150); _ = await session.waitUntilExited() }
        drainTask?.cancel(); drainTask = nil
    }

    private func startDrainingIfNeeded() {
        guard drainTask == nil else { return }
        let s = session, w = waiterState
        drainTask = Task.detached(priority: .userInitiated) {
            for await event in s.events {
                switch event {
                case .stdoutLine(let line):
                    guard let resp = AssignWorkerResponse.parse(line: line) else { continue }
                    let (rc, rep) = w.withLock { st -> (CheckedContinuation<AssignWorkerResponse, any Error>?, CheckedContinuation<AssignWorkerResponse, any Error>?) in
                        if resp.event == "ready" { if let rw = st.readyWaiter { st.readyWaiter = nil; return (rw, nil) }; st.bufferedReady = resp; return (nil, nil) }
                        if let rw = st.replyWaiter, resp.id == rw.id { st.replyWaiter = nil; return (nil, rw.continuation) }
                        return (nil, nil)
                    }
                    rc?.resume(returning: resp); rep?.resume(returning: resp)
                case .stderrLine: break
                case .exited(let ex):
                    let err: any Error = ex.oauthPromptDetected ? ComputeBackendError.oauthAuthorizationRequired : (ex.cancelled ? ComputeBackendError.cancelled : ComputeBackendError.backendFailure(code: "assign_worker_exited_\(ex.exitCode)"))
                    let (a, b) = w.withLock { st -> (CheckedContinuation<AssignWorkerResponse, any Error>?, CheckedContinuation<AssignWorkerResponse, any Error>?) in
                        st.exitError = err; st.isClosed = true; let x = st.readyWaiter, y = st.replyWaiter?.continuation; st.readyWaiter = nil; st.replyWaiter = nil; return (x, y)
                    }
                    a?.resume(throwing: err); b?.resume(throwing: err)
                }
            }
        }
    }

    private func waitForReadyResponse() async throws -> AssignWorkerResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let imm: Result<AssignWorkerResponse, any Error>? = waiterState.withLock { st in
                    if Task.isCancelled { return .failure(ComputeBackendError.cancelled) }
                    if let b = st.bufferedReady { st.bufferedReady = nil; return .success(b) }
                    if let e = st.exitError { return .failure(e) }
                    if st.isClosed { return .failure(ComputeBackendError.cancelled) }
                    st.readyWaiter = cont; return nil
                }
                if let imm { cont.resume(with: imm) }
            }
        } onCancel: {
            let cont: CheckedContinuation<AssignWorkerResponse, any Error>? = self.waiterState.withLock { st in
                let w = st.readyWaiter; st.readyWaiter = nil; return w
            }
            cont?.resume(throwing: ComputeBackendError.cancelled)
        }
    }

    private func _sendUnlocked(_ command: AssignWorkerCommand, timeout: Duration) async throws -> AssignWorkerResponse {
        if Task.isCancelled { throw AssignWorkerQueuedCancelError() }
        guard isAlive else { throw ComputeBackendError.backendFailure(code: "assign_worker_not_alive") }
        nextReqID &+= 1; let reqID = "req-\(nextReqID)"; let line = try command.jsonLine(id: reqID)
        if Task.isCancelled { throw AssignWorkerQueuedCancelError() }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: AssignWorkerResponse.self) { g in
                g.addTask { [self] in
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { cont in
                            let fail: (any Error)? = self.waiterState.withLock { st in
                                if Task.isCancelled { return ComputeBackendError.cancelled }
                                if let e = st.exitError { return e }; if st.isClosed { return ComputeBackendError.cancelled }; st.replyWaiter = (reqID, cont); return nil
                            }
                            if let fail { cont.resume(throwing: fail); return }
                            do { try self.session.writeStdinLine(line) } catch {
                                let w = self.waiterState.withLock { st -> CheckedContinuation<AssignWorkerResponse, any Error>? in let c = st.replyWaiter?.continuation; st.replyWaiter = nil; return c }
                                w?.resume(throwing: ComputeBackendError.backendFailure(code: "assign_worker_stdin_failed"))
                            }
                        }
                    } onCancel: {
                        let w = self.waiterState.withLock { st -> CheckedContinuation<AssignWorkerResponse, any Error>? in
                            guard st.replyWaiter?.id == reqID else { return nil }
                            let c = st.replyWaiter?.continuation; st.replyWaiter = nil; return c
                        }
                        w?.resume(throwing: ComputeBackendError.cancelled)
                    }
                }
                g.addTask { try await Task.sleep(for: timeout); throw AssignWorkerTimeoutError() }
                do { guard let first = try await g.next() else { throw AssignWorkerTimeoutError() }; g.cancelAll(); return first }
                catch { g.cancelAll(); await self.terminateNow(); throw error }
            }
        } onCancel: { Task { await self.terminateNow() } }
    }

    private func failAllWaiters(with error: any Error) {
        let (a, b) = waiterState.withLock { st -> (CheckedContinuation<AssignWorkerResponse, any Error>?, CheckedContinuation<AssignWorkerResponse, any Error>?) in
            let x = st.readyWaiter, y = st.replyWaiter?.continuation; st.readyWaiter = nil; st.replyWaiter = nil; return (x, y)
        }
        a?.resume(throwing: error); b?.resume(throwing: error)
    }

    static func mapErrorResponse(_ resp: AssignWorkerResponse) -> ComputeBackendError {
        if resp.errorCode == "proxy_offline" { return .proxyOffline }
        if resp.errorCode == "oauth_authorization_required" || resp.statusCode == 401 || resp.bodyCodes.contains("UNAUTHENTICATED") || resp.errorCode == "slot_not_found" { return .oauthAuthorizationRequired }
        if resp.errorCode == "keyring_timeout" || resp.errorCode == "keyring_unavailable" { return .keyringUnavailable }
        if resp.statusCode == 412 || resp.bodyCodes.contains("TooManyAssignments") || resp.bodyCodes.contains("PreconditionFailed") { return .precondition412(activeAssignments: nil) }
        if resp.statusCode == 429 || resp.bodyCodes.contains("RATE_LIMIT_EXCEEDED") { return .assignRateLimit429(retryAfterSeconds: resp.retryAfterSeconds) }
        if resp.statusCode == 403 {
            let isDenied = resp.bodyCodes.contains("DENYLISTED")
                || resp.bodyCodes.contains("INELIGIBLE_RUNTIME_SPEC")
                || resp.bodyCodes.contains("PERMISSION_DENIED")
            return isDenied ? .denylisted403 : .quotaExceeded403
        }
        if resp.statusCode == 400 || resp.bodyCodes.contains("INVALID_ARGUMENT") { return .acceleratorRejected400 }
        if resp.statusCode == 502 || resp.statusCode == 504 { return .gatewayTimeout502_504 }
        if resp.statusCode == 503 || resp.isReadTimeout { return .allocationCapacity503 }
        if resp.isProxyError { return .proxyOffline }
        return .backendFailure(code: resp.errorCode ?? "assign_worker_failed_\(resp.statusCode.map(String.init) ?? "unknown")")
    }
}

// MARK: - ColabCLIRunner

public actor ColabCLIRunner: ColabCLIRunning {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ColabCLIRunner")
    public static let adoptedExternalSessionPrefix = "himalaya-adopt-"
    public static let defaultTunnelStartupGracePeriod: Duration = .seconds(25)

    // Precompiled regexes (zero per-call NSRegularExpression compilation).
    private static let macOSUserHomePattern = #"(?<![A-Za-z0-9_])"# + "/" + "Users" + "/" + #"[A-Za-z0-9._-]+"#
    private static let tunnelTokenRegex = try? NSRegularExpression(pattern: #"(?i)("?TUNNEL_TOKEN"?\s*[:=]\s*["']?)[^\s"',;\}]+"#)
    private static let macOSUserHomeRegex = try? NSRegularExpression(pattern: macOSUserHomePattern)
    private static let cliTokenFlagRegex = try? NSRegularExpression(pattern: #"(?i)(--token(?:\s+|=)["']?)[^\s"']+"#)
    private static let bearerRegex = try? NSRegularExpression(pattern: #"(?i)bearer\s+[A-Za-z0-9._\-~+/=]+"#)
    private static let jsonSecretRegex = try? NSRegularExpression(pattern: #"(?i)("[^"\r\n]*(?:token|secret|password|passwd|api_key|authorization|key)[^"\r\n]*"\s*:\s*)(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,}\]]+)"#)
    private static let kvSecretRegex = try? NSRegularExpression(pattern: #"(?i)\b([A-Za-z0-9_]*(?:token|secret|password|passwd|api_key|authorization|key))\s*([=:])\s*(?:"[^"\r\n]*"|'[^'\r\n]*'|[^\s,;&]+)"#)
    private static let hfTokenRegex = try? NSRegularExpression(pattern: #"\bhf_[A-Za-z0-9]{10,}\b"#)
    private static let allocatedEndpointRegex = try? NSRegularExpression(pattern: #"(?i)\bendpoint\s*[:=]\s*["']?([A-Za-z0-9._:-]+)"#)
    private static let teardownSignalBareRegex = try? NSRegularExpression(pattern: #"^(?:Terminated|Killed|Hangup)(?::\s*\d+)?$"#)
    private static let teardownSignalPrefixedRegex = try? NSRegularExpression(pattern: #"^.+:\s*line\s+\d+:\s*\d+\s+(?:Terminated|Killed|Hangup)(?::\s*\d+)?(?:\s+.*)?$"#)

    public static func isIntentionalTeardownSignalLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        if teardownSignalBareRegex?.firstMatch(in: trimmed, range: range) != nil { return true }
        return teardownSignalPrefixedRegex?.firstMatch(in: trimmed, range: range) != nil
    }

    private struct ActiveTunnelEntry {
        let generation: UInt64
        let record: ActiveColabTunnelRecord
        let session: StreamingProcessSession
        let lifecycleCollector: TunnelLifecycleCollector
        let drainTask: Task<Void, Never>
        let controlSocketPath: String?
        var controlMasterInvalidated: Bool = false
        var processExited: Bool = false
    }
    private struct InFlightTunnelEntry {
        let generation: UInt64
        let session: StreamingProcessSession
        let lifecycleCollector: TunnelLifecycleCollector
        let drainTask: Task<Void, Never>
        let controlSocketPath: String?
    }
    private struct PendingDriveMountEntry { let session: StreamingProcessSession; let collector: DriveMountEventCollector; let stderrTail: TunnelLifecycleCollector; let drainTask: Task<Void, Never>; let completedImmediately: Bool; let driveCheck: ComputeDriveMountResult? }
    private struct ProxyGuardDiskCache { let url: URL; let dev: dev_t; let ino: ino_t; let size: off_t; let mtimeSec: Int; let mtimeNsec: Int }
    private struct WorkerPoolEntry: Sendable { let key: AssignWorkerKey; let worker: AssignWorkerProcess }
    private struct InFlightWorkerStart { let key: AssignWorkerKey; let generation: UInt64; let epoch: UInt64; let task: Task<AssignWorkerProcess, any Error>; var waiters: [UUID: WorkerStartWaiter] }

    internal struct StateFileLockTimeoutError: Error, Sendable, Equatable, LocalizedError {
        let lockPath: String
        let timeout: Duration
        var errorDescription: String? { "Timed out acquiring state file lock at \(lockPath)" }
    }

    /// Concurrent dispatch queue for short POSIX `.himalaya.lock` I/O critical sections so
    /// cross-process lock operations never block Swift's cooperative pool and never serialize unrelated accounts.
    private static let stateFileLockIOQueue = DispatchQueue(
        label: "dev.himalaya.infra.colab-state-flock-io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    internal static let defaultStateFileLockTimeout: Duration = .seconds(15)
    private static let proxyTokenNearExpiryLeadSeconds: TimeInterval = 600.0
    private static let defaultNearExpiryRefreshTimeout: Duration = .seconds(8)
    private static let defaultNearExpiryRefreshCooldown: Duration = .seconds(15)
    private static let defaultGuardedExecTimeout: Duration = .seconds(25)

    public nonisolated let paths: AppSupportPaths
    public nonisolated let homeDirectoryURL: URL

    private let terminatingFlag = OSAllocatedUnfairLock(initialState: false)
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
    private let endpointAbsenceRecheckDelay: Duration
    private let workloadPollInterval: Duration
    private let workloadIdleTimeout: Duration
    private let workerStartupTimeout: Duration
    private let nearExpiryRefreshTimeout: Duration
    private let nearExpiryRefreshCooldown: Duration
    private let guardedExecTimeout: Duration
    private let logCenter: AppLogCenter?
    private let logCategory: AppLogCategory

    /// Lock ordering DAG (strictly acyclic):
    /// `accountAssignLocks[acct]` -> `accountStateLocks[acct]` -> `worker.commandLock` -> `flock(colab-state.json.himalaya.lock)` -> `colab_cli` `StateStore(.lock)`
    /// `accountAssignLocks[acct]` -> `accountStateLocks[acct]` -> `flock(colab-state.json.himalaya.lock)`
    /// and `accountAssignLocks[acct]` -> `slotCoordinator.slotLock` (CLI fallback only) -> `slotCoordinator.registryLock`.
    private let accountAssignLocks = KeyedAsyncMutex<String>()
    private let accountStateLocks = KeyedAsyncMutex<String>()
    private var activeTunnels: [String: ActiveTunnelEntry] = [:]
    private var inFlightTunnelSessions: [String: InFlightTunnelEntry] = [:]
    private var inFlightTunnelPortsByEndpoint: [String: (generation: UInt64, port: Int)] = [:]
    private var invalidatedTunnelEndpoints: Set<String> = []
    private var activeArtifactSyncSessions: [UUID: (endpoint: String, session: StreamingProcessSession)] = [:]
    private var lockedShutdownEndpoints: Set<String> = []
    private var pendingDriveMounts: [String: PendingDriveMountEntry] = [:]
    private var inFlightDriveSessions: [String: StreamingProcessSession] = [:]
    private var driveMountGenerationByKey: [String: UInt64] = [:]
    private var tunnelOpenGenerationByEndpoint: [String: UInt64] = [:]
    private var measuredVRAMGBBySession: [String: Double] = [:]
    private var inFlightAllocatedSessionNames: [String: Set<String>] = [:]
    private var inFlightAllocatedEndpoints: [String: Set<String>] = [:]
    private struct NearExpiryFailureCooldownEntry: Sendable {
        let recordedAt: ContinuousClock.Instant
        let proxyFingerprint: String
    }

    private var lastNearExpiryTokenRefreshByAccount: [String: ContinuousClock.Instant] = [:]
    private var lastNearExpiryTokenRefreshFailureByAccount: [String: NearExpiryFailureCooldownEntry] = [:]
    private var inFlightNearExpiryTokenRefreshAccounts: Set<String> = []
    private var controlWorkers: [String: WorkerPoolEntry] = [:]
    private var assignWorkers: [String: WorkerPoolEntry] = [:]
    private var inFlightWorkerStarts: [WorkerSlotID: InFlightWorkerStart] = [:]
    private var workerGenerationBySlot: [WorkerSlotID: UInt64] = [:]
    private var globalWorkerPoolEpoch: UInt64 = 0
    private var assignWorkerImportUnsupportedKeys: Set<AssignWorkerKey> = []
    private var knownServerEndpointsByAccount: [String: Set<String>] = [:]
    private var cachedProxyGuard: ProxyGuardDiskCache?

    public nonisolated var isAppTerminating: Bool { terminatingFlag.withLock { $0 } }

    public nonisolated func markAppTerminating() {
        terminatingFlag.withLock { $0 = true }
    }

    public func activeInFlightAllocatedSessionNames(for accountID: String) -> Set<String> {
        inFlightAllocatedSessionNames[accountID] ?? []
    }

    public init(
        paths: AppSupportPaths = AppSupportPaths(), slotCoordinator: ColabSlotCoordinator, secretStore: ComputeSecretStore,
        proxyConfigProvider: @escaping @Sendable () -> ProxyConfig, toolchainProvider: @escaping @Sendable () async -> ColabToolchainSnapshot,
        baseEnvironmentProvider: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        homeDirectoryURL: URL = FileManager.default.homeDirectoryForCurrentUser,
        sshExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh"), sshKeygenExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/ssh-keygen"),
        processInspector: ManagedProcessInspector = .live(), stopVerificationTimeout: Duration = .seconds(12),
        stopVerificationPollInterval: Duration = .milliseconds(250), tunnelStartupGracePeriod: Duration = ColabCLIRunner.defaultTunnelStartupGracePeriod,
        driveChallengeTimeout: Duration = .seconds(20), driveConfirmTimeout: Duration = .seconds(60),
        endpointAbsenceRecheckDelay: Duration = .milliseconds(300),
        workloadPollInterval: Duration = .milliseconds(1_500),
        workloadIdleTimeout: Duration = .seconds(180),
        workerStartupTimeout: Duration = .seconds(10),
        nearExpiryRefreshTimeout: Duration = .seconds(8),
        nearExpiryRefreshCooldown: Duration = .seconds(15),
        guardedExecTimeout: Duration = .seconds(25),
        logCenter: AppLogCenter? = .shared, logCategory: AppLogCategory = .compute
    ) {
        self.paths = paths; self.slotCoordinator = slotCoordinator; self.secretStore = secretStore
        self.proxyConfigProvider = proxyConfigProvider; self.toolchainProvider = toolchainProvider; self.baseEnvironmentProvider = baseEnvironmentProvider
        self.homeDirectoryURL = homeDirectoryURL.standardizedFileURL; self.sshExecutableURL = sshExecutableURL.standardizedFileURL
        self.sshKeygenExecutableURL = sshKeygenExecutableURL.standardizedFileURL; self.processInspector = processInspector
        self.stopVerificationTimeout = stopVerificationTimeout; self.stopVerificationPollInterval = stopVerificationPollInterval
        self.tunnelStartupGracePeriod = tunnelStartupGracePeriod; self.driveChallengeTimeout = driveChallengeTimeout
        self.driveConfirmTimeout = driveConfirmTimeout
        self.endpointAbsenceRecheckDelay = max(.zero, endpointAbsenceRecheckDelay)
        self.workloadPollInterval = max(.milliseconds(50), workloadPollInterval)
        self.workloadIdleTimeout = max(.seconds(5), workloadIdleTimeout)
        self.workerStartupTimeout = max(.milliseconds(100), workerStartupTimeout)
        self.nearExpiryRefreshTimeout = max(.milliseconds(50), nearExpiryRefreshTimeout)
        self.nearExpiryRefreshCooldown = max(.zero, nearExpiryRefreshCooldown)
        self.guardedExecTimeout = max(.milliseconds(100), guardedExecTimeout)
        self.logCenter = logCenter; self.logCategory = logCategory
    }

    public static func buildSubprocessEnvironment(proxyConfig: ProxyConfig, baseEnvironment: [String: String], homeDirectory: URL, certifiBundlePath: String? = nil, extraEnvironment: [String: String] = [:]) throws -> [String: String] {
        try ComputeInfraHelpers.buildSanitizedEnvironment(proxyConfig: proxyConfig, baseEnvironment: baseEnvironment, homeDirectoryURL: homeDirectory.standardizedFileURL, certifiBundlePath: certifiBundlePath, extraEnv: extraEnvironment)
    }

    private static func vramSessionKey(accountID: String, sessionName: String) -> String { "\(accountID)::\(sessionName)" }

    private func withAccountAssignLock<T: Sendable>(accountID: String, _ op: () async throws -> T) async throws -> T {
        do { return try await accountAssignLocks.withLock(for: accountID, op) }
        catch is CancellationError { throw ComputeBackendError.cancelled }
    }

    private func withAccountStateLock<T: Sendable>(accountID: String, _ op: @Sendable () async throws -> T) async throws -> T {
        do { return try await accountStateLocks.withLock(for: accountID, op) }
        catch is CancellationError { throw ComputeBackendError.cancelled }
    }

    /// Acquires BOTH the in-process per-account state mutex AND the cross-process POSIX
    /// `flock(LOCK_EX | LOCK_NB)` on canonical sibling `colab-state.json.himalaya.lock`
    /// (strictly disjoint from `colab_cli`'s `filelock.ReadWriteLock` `.lock`, matching Python's patched `StateStore`)
    /// so Swift and Python processes never overwrite sibling slots, `kernel_id`, or fresher tokens.
    private func withAccountStateFileLock<T: Sendable>(
        accountID: String,
        stateFileURL: URL,
        timeout: Duration = defaultStateFileLockTimeout,
        _ op: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withAccountStateLock(accountID: accountID) {
            try await Self.withPOSIXStateFileLock(stateFileURL: stateFileURL, timeout: timeout, op)
        }
    }

    internal static func canonicalStateLockURL(for stateFileURL: URL) throws -> URL {
        let stdURL = stateFileURL.standardizedFileURL
        let parentDir = stdURL.deletingLastPathComponent()
        try ComputeInfraHelpers.ensurePrivateDirectory(parentDir)
        let canonicalParentPath = SafeUserPathResolver.resolveRealPath(parentDir.path) ?? parentDir.resolvingSymlinksInPath().path
        let canonicalParent = URL(fileURLWithPath: canonicalParentPath, isDirectory: true)
        let lockURL = canonicalParent.appendingPathComponent(stdURL.lastPathComponent + ".himalaya.lock", isDirectory: false)
        try AtomicFileStore.rejectIfSymlink(at: lockURL)
        return lockURL
    }

    internal static func withPOSIXStateFileLock<T: Sendable>(
        stateFileURL: URL,
        timeout: Duration = defaultStateFileLockTimeout,
        _ op: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let (fd, lockPath): (Int32, String) = try await withCheckedThrowingContinuation { continuation in
            stateFileLockIOQueue.async {
                do {
                    let lockURL = try canonicalStateLockURL(for: stateFileURL)
                    let openedFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
                    guard openedFD >= 0 else {
                        let err = errno
                        if err == ELOOP {
                            throw AtomicFileStoreError.symlinkRejected(lockURL.path)
                        }
                        throw AtomicFileStoreError.openFailed(err, lockURL.path)
                    }
                    var fdStat = stat()
                    guard fstat(openedFD, &fdStat) == 0, (fdStat.st_mode & S_IFMT) == S_IFREG else {
                        let err = errno
                        _ = Darwin.close(openedFD)
                        throw AtomicFileStoreError.openFailed(err == 0 ? EFTYPE : err, lockURL.path)
                    }
                    continuation.resume(returning: (openedFD, lockURL.path))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let boundedTimeout = max(.zero, timeout)
        let deadline = ContinuousClock.now.advanced(by: boundedTimeout)
        var acquired = false
        defer {
            if !acquired {
                _ = Darwin.close(fd)
            }
        }

        var backoffMs: Int64 = 5
        while true {
            try Task.checkCancellation()
            if himalayaPOSIXFlock(fd, LOCK_EX | LOCK_NB) == 0 {
                acquired = true
                break
            }
            let err = errno
            if err == EINTR { continue }
            guard err == EWOULDBLOCK || err == EAGAIN else {
                throw AtomicFileStoreError.writeFailed(err, lockPath)
            }
            let now = ContinuousClock.now
            if now >= deadline {
                throw StateFileLockTimeoutError(lockPath: lockPath, timeout: boundedTimeout)
            }
            let remaining = deadline - now
            let sleepDuration = min(.milliseconds(backoffMs), remaining)
            try await Task.sleep(for: sleepDuration)
            backoffMs = min(backoffMs * 2, 50)
        }

        return try await withCheckedThrowingContinuation { continuation in
            stateFileLockIOQueue.async {
                defer {
                    _ = himalayaPOSIXFlock(fd, LOCK_UN)
                    _ = Darwin.close(fd)
                }
                do {
                    let value = try op()
                    continuation.resume(returning: value)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Best-effort near-expiry proxy token refresh (`< 10 min` remaining) via the warm `.control` worker
    /// before invoking `proxy_guard.py`, preventing 1-hour runtime proxy token expiry from tripping
    /// `Client.assign` (`exit 3` / `.proxyGuardBlockedAssign`) during long-running sessions.
    private func refreshLocalProxyTokenIfNearExpiry(
        accountID: String,
        sessionName: String?,
        endpoint: String?,
        stateFileURL: URL,
        cliPythonURL: URL,
        environment: [String: String]
    ) async {
        guard !isAppTerminating, !Task.isCancelled else { return }
        let needsRefresh = (try? await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
            Self.isLocalProxyTokenNearExpiry(stateFileURL: stateFileURL, sessionName: sessionName, endpoint: endpoint)
        }) ?? false
        guard needsRefresh else { return }
        let proxyConfig = proxyConfigProvider()
        let proxyFP = Self.proxyRefreshFingerprint(for: proxyConfig)
        let now = ContinuousClock.now
        if let lastFailure = lastNearExpiryTokenRefreshFailureByAccount[accountID] {
            if lastFailure.proxyFingerprint == proxyFP {
                if now - lastFailure.recordedAt < nearExpiryRefreshCooldown {
                    return
                }
            } else {
                // Proxy routing/config changed -> immediately invalidate stale failure cooldown.
                lastNearExpiryTokenRefreshFailureByAccount.removeValue(forKey: accountID)
            }
        }
        if let last = lastNearExpiryTokenRefreshByAccount[accountID], now - last < nearExpiryRefreshCooldown {
            return
        }
        guard !inFlightNearExpiryTokenRefreshAccounts.contains(accountID) else { return }
        inFlightNearExpiryTokenRefreshAccounts.insert(accountID)
        defer { inFlightNearExpiryTokenRefreshAccounts.remove(accountID) }

        let snapshot = await toolchainProvider()
        guard let colabURL = snapshot.colabExecutableURL else { return }
        let key = makeWorkerKey(
            accountID: accountID,
            proxyConfig: proxyConfig,
            certifi: snapshot.certifiBundlePath,
            colabURL: colabURL,
            cliPythonURL: cliPythonURL
        )
        let controlSlot = WorkerSlotID(accountID: accountID, lane: .control)
        let worker: AssignWorkerProcess?
        do {
            worker = try await ensureWorker(
                lane: .control,
                key: key,
                cliPythonURL: cliPythonURL,
                stateFileURL: stateFileURL,
                environment: environment
            )
        } catch is CancellationError {
            return
        } catch let err as ComputeBackendError where err == .cancelled {
            return
        } catch {
            if !Task.isCancelled && !isAppTerminating {
                lastNearExpiryTokenRefreshFailureByAccount[accountID] = NearExpiryFailureCooldownEntry(recordedAt: ContinuousClock.now, proxyFingerprint: proxyFP)
            }
            return
        }
        guard let worker else {
            if !Task.isCancelled && !isAppTerminating {
                lastNearExpiryTokenRefreshFailureByAccount[accountID] = NearExpiryFailureCooldownEntry(recordedAt: ContinuousClock.now, proxyFingerprint: proxyFP)
            }
            return
        }
        do {
            let resp = try await worker.send(.sessions, timeout: nearExpiryRefreshTimeout)
            guard resp.ok else {
                if !Task.isCancelled && !isAppTerminating {
                    lastNearExpiryTokenRefreshFailureByAccount[accountID] = NearExpiryFailureCooldownEntry(recordedAt: ContinuousClock.now, proxyFingerprint: proxyFP)
                }
                return
            }
            lastNearExpiryTokenRefreshFailureByAccount.removeValue(forKey: accountID)
            lastNearExpiryTokenRefreshByAccount[accountID] = ContinuousClock.now
            guard !resp.listedSessions.isEmpty else { return }
            _ = try? await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
                Self.refreshLocalProxyTokensAndReadMaps(stateFileURL: stateFileURL, listedSessions: resp.listedSessions)
            }
        } catch is AssignWorkerQueuedCancelError {
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
            }
        } catch is CancellationError {
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
            }
        } catch let err as ComputeBackendError where err == .cancelled {
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
            }
        } catch is AssignWorkerTimeoutError {
            if !Task.isCancelled && !isAppTerminating {
                lastNearExpiryTokenRefreshFailureByAccount[accountID] = NearExpiryFailureCooldownEntry(recordedAt: ContinuousClock.now, proxyFingerprint: proxyFP)
            }
            logCenter?.warning(
                category: logCategory,
                source: "Compute",
                "Near-expiry proxy token refresh timed out after \(Self.formatDurationSeconds(nearExpiryRefreshTimeout)) (account=\(accountID)); entering \(Self.formatDurationSeconds(nearExpiryRefreshCooldown)) cooldown"
            )
            await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
        } catch {
            if !Task.isCancelled && !isAppTerminating {
                lastNearExpiryTokenRefreshFailureByAccount[accountID] = NearExpiryFailureCooldownEntry(recordedAt: ContinuousClock.now, proxyFingerprint: proxyFP)
            }
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
            }
        }
    }

    private static func proxyRefreshFingerprint(for proxyConfig: ProxyConfig) -> String {
        "\(proxyConfig.routingMode.rawValue)|\(proxyConfig.portMode.rawValue)|\(proxyConfig.host)|\(proxyConfig.mixedPort)|\(proxyConfig.socksPort)|\(proxyConfig.httpPort)|\(proxyConfig.httpsPort)|\(proxyConfig.noProxy)"
    }

    internal static func classifyGuardedExecTimeout(
        operation: String,
        stdout: String,
        stderr: String,
        proxyConfig: ProxyConfig
    ) -> ComputeBackendError {
        let combined = "\(stdout)\n\(stderr)"
        if isLocalProxyRefusal(stderr: combined, proxyConfig: proxyConfig) {
            return .proxyOffline
        }
        let lower = combined.lowercased()
        let explicitNetworkMarkers = [
            "proxyerror", "unable to connect to proxy", "cannot connect to proxy", "failed to connect to proxy",
            "proxy connection failed", "407 proxy authentication",
            "socksproxyerror", "proxyconnectionerror", "general socks server failure",
            "socks connection", "socks5 connection", "error connecting to socks",
            "could not connect to socks", "socks authentication",
            "name or service not known", "nodename nor servname", "temporary failure in name resolution",
            "network is unreachable", "sslerror", "connectionreseterror"
        ]
        if explicitNetworkMarkers.contains(where: { lower.contains($0) }) {
            return .proxyOffline
        }
        let sanitizedOp = operation.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = sanitizedOp.isEmpty ? "colab" : sanitizedOp
        return .backendFailure(code: "\(prefix)_exec_timeout")
    }

    /// Unified guarded `colab exec` runner routing through `proxy_guard.py --himalaya-account-id`
    /// without holding `withAccountStateLock` across network I/O.
    private func runGuardedColabExec(
        accountID: String,
        cliPythonURL: URL,
        stateFileURL: URL,
        sessionName: String,
        operation: String = "colab",
        extraExecArguments: [String] = [],
        environment: [String: String],
        timeout: Duration? = nil,
        stdinPayload: String,
        onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        let effectiveTimeout = timeout ?? guardedExecTimeout
        await refreshLocalProxyTokenIfNearExpiry(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: nil,
            stateFileURL: stateFileURL,
            cliPythonURL: cliPythonURL,
            environment: environment
        )
        let proxyGuardURL = try ensureProxyGuardScriptOnDisk()
        var args = [
            proxyGuardURL.path,
            "--himalaya-account-id", accountID,
            "--config", stateFileURL.path,
            "exec", "-s", sessionName
        ]
        args.append(contentsOf: extraExecArguments)
        let result = try await Self.runStreamingCommand(
            executable: cliPythonURL,
            arguments: args,
            environment: environment,
            timeout: effectiveTimeout,
            abortOnNonInteractiveOAuthPrompt: true,
            stdinPayload: stdinPayload,
            onStdoutLine: onStdoutLine
        )
        if result.exit.timedOut {
            let classified = Self.classifyGuardedExecTimeout(
                operation: operation,
                stdout: result.stdout,
                stderr: result.stderr,
                proxyConfig: proxyConfigProvider()
            )
            let rawDiag = [result.stderr, result.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let tail = Self.sanitizeDiagnosticDetail(rawDiag, homeDirectory: homeDirectoryURL, maxCharacters: 512)
                .map { " | tail=\($0)" } ?? ""
            logCenter?.warning(
                category: logCategory,
                source: "Compute",
                "Guarded colab exec timed out (op=\(operation), session=\(sessionName), timeout=\(Self.formatDurationSeconds(effectiveTimeout)), classified=\(classified), stdoutBytes=\(result.stdout.utf8.count), stderrBytes=\(result.stderr.utf8.count))\(tail)"
            )
        }
        return result
    }

    private static func classifyProxyGuardExit(exitCode: Int32, combinedLower: String) -> ComputeBackendError? {
        if exitCode == 4 || combinedLower.contains("[himalaya-keyring-error]") {
            return .keyringUnavailable
        }
        if exitCode == 3 || combinedLower.contains("[himalaya-proxy-guard]") || combinedLower.contains("blocked forbidden client.assign") {
            return .proxyGuardBlockedAssign
        }
        return nil
    }

    /// Explicitly shuts down all resident dual-lane workers across all accounts so network/proxy transitions never reuse stale connections.
    public func resetAssignWorkerPool() async {
        lastNearExpiryTokenRefreshByAccount.removeAll()
        lastNearExpiryTokenRefreshFailureByAccount.removeAll()
        await shutdownAllWorkers()
    }

    /// Shuts down and clears ONLY the workers (`control` and `assign` lanes) belonging to `accountID`,
    /// leaving all other accounts' warm workers completely untouched.
    public func invalidateWorkers(forAccountID accountID: String) async {
        lastNearExpiryTokenRefreshByAccount.removeValue(forKey: accountID)
        lastNearExpiryTokenRefreshFailureByAccount.removeValue(forKey: accountID)
        assignWorkerImportUnsupportedKeys = assignWorkerImportUnsupportedKeys.filter { $0.accountID != accountID }
        var workersToShutdown: [AssignWorkerProcess] = []
        var tasksToDrain: [Task<AssignWorkerProcess, any Error>] = []
        for lane in WorkerLane.allCases {
            let slot = WorkerSlotID(accountID: accountID, lane: lane)
            workerGenerationBySlot[slot, default: 0] &+= 1
            if let inflight = inFlightWorkerStarts.removeValue(forKey: slot) {
                for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
                inflight.task.cancel()
                tasksToDrain.append(inflight.task)
            }
            if let active = removeWorkerEntry(for: slot) {
                workersToShutdown.append(active.worker)
            }
        }
        await Self.drainAndShutdownWorkers(activeWorkers: workersToShutdown, cancelledStartTasks: tasksToDrain)
    }

    private func shutdownAllWorkers() async {
        globalWorkerPoolEpoch &+= 1
        assignWorkerImportUnsupportedKeys.removeAll()
        let inflights = Array(inFlightWorkerStarts.values)
        inFlightWorkerStarts.removeAll()
        var tasksToDrain: [Task<AssignWorkerProcess, any Error>] = []
        tasksToDrain.reserveCapacity(inflights.count)
        for inflight in inflights {
            for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
            inflight.task.cancel()
            tasksToDrain.append(inflight.task)
        }
        var workersToShutdown: [AssignWorkerProcess] = []
        workersToShutdown.reserveCapacity(controlWorkers.count + assignWorkers.count)
        for entry in controlWorkers.values { workersToShutdown.append(entry.worker) }
        for entry in assignWorkers.values { workersToShutdown.append(entry.worker) }
        controlWorkers.removeAll()
        assignWorkers.removeAll()
        await Self.drainAndShutdownWorkers(activeWorkers: workersToShutdown, cancelledStartTasks: tasksToDrain)
    }

    private static func drainAndShutdownWorkers(
        activeWorkers: [AssignWorkerProcess],
        cancelledStartTasks: [Task<AssignWorkerProcess, any Error>]
    ) async {
        guard !activeWorkers.isEmpty || !cancelledStartTasks.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for worker in activeWorkers {
                group.addTask { await worker.shutdown() }
            }
            for task in cancelledStartTasks {
                group.addTask {
                    if let worker = try? await task.value {
                        await worker.shutdown()
                    }
                }
            }
        }
    }

    private func workerEntry(for slot: WorkerSlotID) -> WorkerPoolEntry? {
        switch slot.lane {
        case .control: return controlWorkers[slot.accountID]
        case .assign: return assignWorkers[slot.accountID]
        }
    }

    private func setWorkerEntry(_ entry: WorkerPoolEntry?, for slot: WorkerSlotID) {
        switch slot.lane {
        case .control: controlWorkers[slot.accountID] = entry
        case .assign: assignWorkers[slot.accountID] = entry
        }
    }

    @discardableResult
    private func removeWorkerEntry(for slot: WorkerSlotID) -> WorkerPoolEntry? {
        switch slot.lane {
        case .control: return controlWorkers.removeValue(forKey: slot.accountID)
        case .assign: return assignWorkers.removeValue(forKey: slot.accountID)
        }
    }

    private func invalidateAndTerminateWorker(slot: WorkerSlotID, expected: AssignWorkerProcess) async {
        if workerEntry(for: slot)?.worker === expected {
            setWorkerEntry(nil, for: slot)
            workerGenerationBySlot[slot, default: 0] &+= 1
        }
        await expected.terminateNow()
    }

    /// Authoritative double-check confirming whether `endpoint` is truly absent from Colab's control plane.
    /// Only returns `.confirmedGone` after TWO consecutive clean `list_assignments` calls exclude `endpoint`.
    /// Any network, proxy, OAuth, keyring, or cancellation failure returns `.inconclusive`.
    public func verifyEndpointAbsentTwice(accountID: String, endpoint: String) async -> ComputeEndpointPresenceResult {
        guard Self.isValidEndpoint(endpoint) else {
            return .inconclusive(reason: "invalid_endpoint")
        }
        for attempt in 1...2 {
            if Task.isCancelled { return .inconclusive(reason: "cancelled") }
            do {
                let sessions = try await listServerSessions(accountID: accountID)
                if sessions.contains(where: { $0.endpoint == endpoint }) {
                    return .present
                }
            } catch let err as ComputeBackendError {
                return .inconclusive(reason: "\(err)")
            } catch {
                return .inconclusive(reason: "error_\(type(of: error))")
            }
            if attempt == 1 && endpointAbsenceRecheckDelay > .zero {
                do { try await Task.sleep(for: endpointAbsenceRecheckDelay) }
                catch { return .inconclusive(reason: "cancelled") }
            }
        }
        return .confirmedGone
    }

    /// Cross-account restart recovery for a persisted `ActiveRunLease`.
    /// Queries the lease's owning account directly and ensures `colab-state.json` maps the endpoint so SSH/exec can reattach.
    public func recoverManagedSession(for lease: ActiveRunLease) async throws -> ColabServerSession? {
        guard lease.isValid, Self.isValidEndpoint(lease.endpoint) else { return nil }
        let sessions = try await listServerSessions(accountID: lease.accountID)
        guard let matched = sessions.first(where: { $0.endpoint == lease.endpoint }) else { return nil }
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: lease.accountID)
        let resolvedName: String
        if let existingName = matched.sessionName, !existingName.isEmpty {
            resolvedName = existingName
            try await withAccountStateFileLock(accountID: lease.accountID, stateFileURL: stateFileURL) {
                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                let alreadyMapped = rootObj.values.contains { ($0 as? [String: Any])?["endpoint"] as? String == lease.endpoint }
                if !alreadyMapped {
                    let incoming: [String: Any] = [
                        "name": existingName, "endpoint": lease.endpoint, "token": "", "url": "",
                        "variant": "GPU", "accelerator": (matched.accelerator ?? lease.accelerator).cliFlagValue,
                        "machine_shape": matched.isHighMem ? "HIGH_RAM" : "STANDARD"
                    ]
                    rootObj[existingName] = Self.mergeSessionEntry(existing: rootObj[existingName] as? [String: Any], incoming: incoming)
                    try Self.writeRawStateJSON(rootObj, to: stateFileURL)
                }
            }
        } else if let leaseName = lease.sessionName, !leaseName.isEmpty {
            resolvedName = leaseName
            try await withAccountStateFileLock(accountID: lease.accountID, stateFileURL: stateFileURL) {
                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                let incoming: [String: Any] = [
                    "name": leaseName, "endpoint": lease.endpoint, "token": "", "url": "",
                    "variant": "GPU", "accelerator": (matched.accelerator ?? lease.accelerator).cliFlagValue,
                    "machine_shape": matched.isHighMem ? "HIGH_RAM" : "STANDARD"
                ]
                rootObj[leaseName] = Self.mergeSessionEntry(existing: rootObj[leaseName] as? [String: Any], incoming: incoming)
                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
            }
        } else {
            resolvedName = try await adoptExternalSession(accountID: lease.accountID, endpoint: lease.endpoint)
        }
        lockedShutdownEndpoints.remove(lease.endpoint)
        return ColabServerSession(
            endpoint: matched.endpoint,
            sessionName: resolvedName,
            accelerator: matched.accelerator ?? lease.accelerator,
            hardwareLabel: matched.hardwareLabel,
            isHighMem: matched.isHighMem,
            origin: .managedByHimalaya,
            estimatedCUPerHour: matched.estimatedCUPerHour,
            ageMinutes: matched.ageMinutes,
            accountID: lease.accountID,
            runtimeRegion: matched.runtimeRegion
        )
    }

    // MARK: - Unified CLI Runner Helper

    private func runColabCLI(
        accountID: String,
        colabURL: URL,
        arguments: [String],
        environment: [String: String],
        timeout: Duration = .seconds(20),
        commandLabel: String,
        markAccountExpiredOnOAuth: Bool = false,
        stdinPayload: String? = nil
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        let result = try await Self.runStreamingCommand(
            executable: colabURL, arguments: arguments, environment: environment,
            timeout: timeout, abortOnNonInteractiveOAuthPrompt: true, stdinPayload: stdinPayload
        )
        if result.exit.oauthPromptDetected {
            await slotCoordinator.invalidateActiveSlotVerification()
            if markAccountExpiredOnOAuth { _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true) }
            throw ComputeBackendError.oauthAuthorizationRequired
        }
        if result.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if result.exit.timedOut { throw ComputeBackendError.proxyOffline }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(command: commandLabel, exitCode: result.exit.exitCode, stdout: result.stdout, stderr: result.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: result.stdout, stderr: result.stderr, exitCode: result.exit.exitCode)
            if mapped == .oauthAuthorizationRequired {
                await slotCoordinator.invalidateActiveSlotVerification()
                if markAccountExpiredOnOAuth { _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true) }
            }
            throw mapped
        }
        return result
    }

    // MARK: - Usage & Server Sessions (Warm Control-Plane Lane + CLI Fallback)

    private func sendWarmWorkerControlRPC(accountID: String, proxyConfig: ProxyConfig, certifi: String?, colabURL: URL, cliPythonURL: URL, stateFileURL: URL, env: [String: String], cmd: AssignWorkerCommand, ignoreAttributeError: Bool = false) async throws -> AssignWorkerResponse? {
        let key = makeWorkerKey(accountID: accountID, proxyConfig: proxyConfig, certifi: certifi, colabURL: colabURL, cliPythonURL: cliPythonURL)
        let slot = WorkerSlotID(accountID: accountID, lane: .control)
        let worker: AssignWorkerProcess?
        do {
            worker = try await ensureWorker(lane: .control, key: key, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env)
        } catch let err as ComputeBackendError {
            if err == .oauthAuthorizationRequired {
                await slotCoordinator.invalidateActiveSlotVerification()
                await invalidateWorkers(forAccountID: accountID)
                _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            }
            throw err
        }
        guard let worker else { return nil }
        do {
            let resp = try await worker.send(cmd, timeout: .seconds(20))
            if resp.ok { return resp }
            if ignoreAttributeError && resp.errorType == "AttributeError" { return nil }
            let mapped = AssignWorkerProcess.mapErrorResponse(resp)
            if mapped == .oauthAuthorizationRequired {
                await slotCoordinator.invalidateActiveSlotVerification()
                await invalidateWorkers(forAccountID: accountID)
                _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: true)
            }
            throw mapped
        } catch is AssignWorkerQueuedCancelError {
            // Cancelled while queued in `commandLock` (stdin never written): NEVER kill a healthy shared `.control` worker!
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: slot, expected: worker)
            }
            throw ComputeBackendError.cancelled
        } catch let err as ComputeBackendError {
            if case .backendFailure(let c) = err, c.hasPrefix("assign_worker_") {
                await invalidateAndTerminateWorker(slot: slot, expected: worker)
                return nil
            }
            if err == .cancelled, !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: slot, expected: worker)
            }
            throw err
        } catch is CancellationError {
            if !(await worker.isAlive) {
                await invalidateAndTerminateWorker(slot: slot, expected: worker)
            }
            throw ComputeBackendError.cancelled
        } catch is AssignWorkerTimeoutError {
            await invalidateAndTerminateWorker(slot: slot, expected: worker)
            return nil
        }
    }

    public func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifi) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifi)
        // Warm control worker authenticates via isolated Keychain slot (`--account-id`); zero global slot contention.
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)

        if let resp = try await sendWarmWorkerControlRPC(accountID: accountID, proxyConfig: proxyConfig, certifi: certifi, colabURL: colabURL, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, env: env, cmd: .usage, ignoreAttributeError: true),
           let bal = resp.balanceCU
        {
            let snap = ComputeUsageSnapshot(balanceCU: max(0.0, bal), usageRateCUPerHour: max(0.0, resp.burnRateCUPerHour ?? 0.0), activeAssignments: max(0, resp.activeAssignments ?? 0), fetchedAt: Date())
            _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: false, lastKnownBalanceCU: snap.balanceCU, lastSyncedAt: snap.fetchedAt)
            return snap
        }
        // Bare CLI fallback only: requires global active Keychain slot.
        // Isolate bare `colab usage` onto an empty disposable config file so it never touches live `colab-state.json`.
        _ = try await slotCoordinator.prepareAccountSlot(accountID: accountID)
        let readonlyUsageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-ro-usage-\(UUID().uuidString)", isDirectory: true)
        try ComputeInfraHelpers.ensurePrivateDirectory(readonlyUsageDir)
        defer { try? FileManager.default.removeItem(at: readonlyUsageDir) }
        let readonlyUsageStateURL = readonlyUsageDir.appendingPathComponent("colab-state.json", isDirectory: false)
        try AtomicFileStore.writeAtomically(Data("{}".utf8), to: readonlyUsageStateURL, permissions: 0o600)
        let result = try await runColabCLI(accountID: accountID, colabURL: colabURL, arguments: ["--config", readonlyUsageStateURL.path, "usage"], environment: env, commandLabel: "colab usage", markAccountExpiredOnOAuth: true)
        let snap = Self.parseUsageSnapshot(stdout: result.stdout, now: Date())
        _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: false, lastKnownBalanceCU: snap.balanceCU, lastSyncedAt: snap.fetchedAt)
        return snap
    }

    /// Single-RTT warm `.control` worker sync returning usage + server sessions while atomically refreshing
    /// local 1-hour runtime proxy tokens under `flock(LOCK_EX)` and excluding in-flight allocations.
    public func syncAccountUsageAndSessions(accountID: String) async throws -> (usage: ComputeUsageSnapshot, sessions: [ColabServerSession]) {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifi) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifi)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)

        if let resp = try await sendWarmWorkerControlRPC(accountID: accountID, proxyConfig: proxyConfig, certifi: certifi, colabURL: colabURL, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, env: env, cmd: .accountSync) {
            lastNearExpiryTokenRefreshFailureByAccount.removeValue(forKey: accountID)
            let (localManaged, localProxyURLs) = try await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
                Self.refreshLocalProxyTokensAndReadMaps(stateFileURL: stateFileURL, listedSessions: resp.listedSessions)
            }
            let allSessions = Self.buildServerSessions(
                from: resp.listedSessions,
                accountID: accountID,
                localManaged: localManaged,
                localProxyURLs: localProxyURLs
            )
            knownServerEndpointsByAccount[accountID] = Set(allSessions.map(\.endpoint))
            let visibleSessions = filterInFlightAllocations(allSessions, accountID: accountID)

            let usage: ComputeUsageSnapshot
            if let bal = resp.balanceCU {
                let snap = ComputeUsageSnapshot(
                    balanceCU: max(0.0, bal),
                    usageRateCUPerHour: max(0.0, resp.burnRateCUPerHour ?? 0.0),
                    activeAssignments: max(0, resp.activeAssignments ?? allSessions.count),
                    fetchedAt: Date()
                )
                _ = try? await slotCoordinator.updateAccountMetadata(accountID: accountID, isExpired: false, lastKnownBalanceCU: snap.balanceCU, lastSyncedAt: snap.fetchedAt)
                usage = snap
            } else {
                usage = try await fetchUsage(accountID: accountID)
            }
            return (usage, visibleSessions)
        }

        let usage = try await fetchUsage(accountID: accountID)
        let sessions = try await listServerSessions(accountID: accountID)
        return (usage, sessions)
    }

    public func listServerSessions(accountID: String) async throws -> [ColabServerSession] {
        try await listServerSessionsInternal(accountID: accountID, includeInFlightAllocations: false)
    }

    private func listServerSessionsInternal(accountID: String, includeInFlightAllocations: Bool) async throws -> [ColabServerSession] {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifi) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifi)
        // Warm control worker authenticates via isolated Keychain slot (`--account-id`); zero global slot contention.
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)

        if let resp = try await sendWarmWorkerControlRPC(accountID: accountID, proxyConfig: proxyConfig, certifi: certifi, colabURL: colabURL, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, env: env, cmd: .sessions) {
            lastNearExpiryTokenRefreshFailureByAccount.removeValue(forKey: accountID)
            let (localManaged, localProxyURLs) = try await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
                Self.refreshLocalProxyTokensAndReadMaps(stateFileURL: stateFileURL, listedSessions: resp.listedSessions)
            }
            let sessions = Self.buildServerSessions(
                from: resp.listedSessions,
                accountID: accountID,
                localManaged: localManaged,
                localProxyURLs: localProxyURLs
            )
            knownServerEndpointsByAccount[accountID] = Set(sessions.map(\.endpoint))
            return includeInFlightAllocations ? sessions : filterInFlightAllocations(sessions, accountID: accountID)
        }
        // Bare CLI fallback only: requires global active Keychain slot.
        // Snapshot `localManaged` and ALWAYS pass an isolated disposable copy of `colab-state.json` (even when live state
        // does not exist yet) to `colab sessions` so bare `colab_cli` can NEVER mutate or race against authoritative state.
        let fallbackStateFileURL = try await slotCoordinator.prepareAccountSlot(accountID: accountID)
        let readonlyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-ro-sessions-\(UUID().uuidString)", isDirectory: true)
        try ComputeInfraHelpers.ensurePrivateDirectory(readonlyDir)
        defer { try? FileManager.default.removeItem(at: readonlyDir) }
        let readonlyStateURL = readonlyDir.appendingPathComponent("colab-state.json", isDirectory: false)
        let (localManaged, localProxyURLs) = try await withAccountStateFileLock(accountID: accountID, stateFileURL: fallbackStateFileURL) {
            if FileManager.default.fileExists(atPath: fallbackStateFileURL.path),
               let raw = try? AtomicFileStore.readData(at: fallbackStateFileURL)
            {
                try AtomicFileStore.writeAtomically(raw, to: readonlyStateURL, permissions: 0o600)
            } else {
                try AtomicFileStore.writeAtomically(Data("{}".utf8), to: readonlyStateURL, permissions: 0o600)
            }
            return (Self.readLocalManagedSessionMap(stateFileURL: fallbackStateFileURL), Self.readLocalProxyURLMap(stateFileURL: fallbackStateFileURL))
        }
        let result = try await runColabCLI(accountID: accountID, colabURL: colabURL, arguments: ["--config", readonlyStateURL.path, "sessions"], environment: env, commandLabel: "colab sessions", markAccountExpiredOnOAuth: true)
        let parsed = Self.parseServerSessions(stdout: result.stdout, accountID: accountID, localManagedByEndpoint: localManaged, localProxyURLByEndpoint: localProxyURLs)
        knownServerEndpointsByAccount[accountID] = Set(parsed.map(\.endpoint))
        return includeInFlightAllocations ? parsed : filterInFlightAllocations(parsed, accountID: accountID)
    }

    private static func buildServerSessions(
        from listed: [AssignWorkerListedSession],
        accountID: String,
        localManaged: [String: String],
        localProxyURLs: [String: String]
    ) -> [ColabServerSession] {
        listed.map { row -> ColabServerSession in
            let accel = ColabAccelerator.parseCLIHardware(row.accelerator), managed = localManaged[row.endpoint]
            let origin: ColabSessionOrigin = managed != nil ? .managedByHimalaya : (row.name == nil ? .unnamedExternal : .externalTerminal)
            let region = ColabRuntimeRegion.parse(runtimeProxyURL: row.runtimeProxyURL ?? localProxyURLs[row.endpoint])
            return ColabServerSession(endpoint: row.endpoint, sessionName: managed ?? row.name, accelerator: accel, hardwareLabel: row.accelerator, isHighMem: row.machineShape.uppercased().contains("HIGH"), origin: origin, estimatedCUPerHour: accel?.estimatedCUPerHour ?? 0.0, ageMinutes: nil, accountID: accountID, runtimeRegion: region)
        }
    }

    private func filterInFlightAllocations(_ sessions: [ColabServerSession], accountID: String) -> [ColabServerSession] {
        let reservedNames = inFlightAllocatedSessionNames[accountID] ?? []
        let reservedEndpoints = inFlightAllocatedEndpoints[accountID] ?? []
        guard !reservedNames.isEmpty || !reservedEndpoints.isEmpty else { return sessions }
        return sessions.filter { session in
            if reservedEndpoints.contains(session.endpoint) { return false }
            if let name = session.sessionName, reservedNames.contains(name) { return false }
            return true
        }
    }

    // MARK: - Runtime Allocation

    public func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let effectiveHighMem = request.accelerator.effectiveHighMemFlag(requested: request.requestHighMem)

        var allocateExtraEnv: [String: String] = ["COLAB_CLI_ASSIGN_RETRIES": "0"]
        let existingReqTimeout = baseEnvironmentProvider()["COLAB_CLI_REQUEST_TIMEOUT"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestTimeoutSeconds = Int(existingReqTimeout).flatMap { $0 > 0 ? $0 : nil } ?? 50
        if existingReqTimeout.isEmpty { allocateExtraEnv["COLAB_CLI_REQUEST_TIMEOUT"] = "\(requestTimeoutSeconds)" }
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath, extraEnvironment: allocateExtraEnv)

        // Warm assign worker authenticates via isolated Keychain slot (`--account-id`); zero global slot contention.
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: request.accountID)
        let workerKey = makeWorkerKey(accountID: request.accountID, proxyConfig: proxyConfig, certifi: certifiBundlePath, colabURL: colabURL, cliPythonURL: cliPythonURL)

        // Track reserved session name + allocated endpoint across the ENTIRE `allocateSession` call
        // (including any blocking 30s 80GB VRAM probe) so concurrent `listServerSessions` / `account_sync`
        // NEVER exposes an in-flight allocation for a sibling slot to hijack (P0-3).
        var reservedSessionName: String?
        var reservedEndpoint: String?
        defer {
            if let name = reservedSessionName {
                var nameSet = self.inFlightAllocatedSessionNames[request.accountID] ?? []
                nameSet.remove(name)
                self.inFlightAllocatedSessionNames[request.accountID] = nameSet.isEmpty ? nil : nameSet
            }
            if let ep = reservedEndpoint {
                var epSet = self.inFlightAllocatedEndpoints[request.accountID] ?? []
                epSet.remove(ep)
                self.inFlightAllocatedEndpoints[request.accountID] = epSet.isEmpty ? nil : epSet
            }
        }

        // Serialize `assign` / `reconcile` per accountID while remaining completely parallel across distinct accounts
        // and completely non-blocking for same-account control-plane RPCs (`usage`, `sessions`, `unassign`).
        let allocatedInfo: (endpoint: String, sessionName: String, runtimeProxyURL: String?) = try await withAccountAssignLock(accountID: request.accountID) {
            let existingReserved = self.inFlightAllocatedSessionNames[request.accountID] ?? []
            let uniqueSessionName = try await self.withAccountStateFileLock(accountID: request.accountID, stateFileURL: stateFileURL) {
                try Self.resolveCollisionFreeSessionName(requested: request.sessionName, stateFileURL: stateFileURL, additionalReservedNames: existingReserved)
            }
            self.inFlightAllocatedSessionNames[request.accountID, default: []].insert(uniqueSessionName)
            reservedSessionName = uniqueSessionName

            let localEndpoints = try await self.withAccountStateFileLock(accountID: request.accountID, stateFileURL: stateFileURL) {
                Set(Self.readRawStateJSON(at: stateFileURL).values.compactMap { ($0 as? [String: Any])?["endpoint"] as? String }.filter { !$0.isEmpty })
            }
            var preAssignKnown = localEndpoints.union(self.knownServerEndpointsByAccount[request.accountID] ?? [])
            let notebookHash = UUID().uuidString

            let endpoint: String
            let allocatedProxyURL: String?
            if let worker = try await self.ensureWorker(lane: .assign, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env) {
                if await !worker.supportsNBHReconcile,
                   let snap = try? await worker.send(.reconcile(claimSessionName: nil, knownEndpoints: Array(preAssignKnown), expectedAccelerator: nil, expectedHighMem: false, notebookHash: nil, strictNBHOnly: true, persist: false), timeout: .seconds(10)),
                   snap.ok
                {
                    let serverSet = Set(snap.allEndpoints)
                    preAssignKnown.formUnion(serverSet)
                    self.knownServerEndpointsByAccount[request.accountID] = serverSet
                }
                let allocated = try await self.allocateViaPersistentWorker(
                    worker: worker, workerKey: workerKey, request: request, uniqueSessionName: uniqueSessionName,
                    effectiveHighMem: effectiveHighMem, requestTimeoutSeconds: requestTimeoutSeconds,
                    notebookHash: notebookHash, preAssignKnownEndpoints: preAssignKnown,
                    cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env
                )
                endpoint = allocated.endpoint
                allocatedProxyURL = allocated.runtimeProxyURL
            } else {
                // Bare CLI fallback only: requires global active Keychain slot.
                let fallbackStateFileURL = try await self.slotCoordinator.prepareAccountSlot(accountID: request.accountID)
                if let existingSessions = try? await self.listServerSessionsInternal(accountID: request.accountID, includeInFlightAllocations: true) {
                    preAssignKnown.formUnion(existingSessions.map(\.endpoint))
                }
                let allocated = try await self.allocateViaCLIFallback(
                    workerKey: workerKey, request: request, uniqueSessionName: uniqueSessionName, effectiveHighMem: effectiveHighMem,
                    preAssignKnownEndpoints: preAssignKnown, colabURL: colabURL, cliPythonURL: cliPythonURL,
                    stateFileURL: fallbackStateFileURL, environment: env
                )
                endpoint = allocated.endpoint
                allocatedProxyURL = allocated.runtimeProxyURL
            }

            self.inFlightAllocatedEndpoints[request.accountID, default: []].insert(endpoint)
            reservedEndpoint = endpoint
            self.knownServerEndpointsByAccount[request.accountID, default: []].insert(endpoint)
            return (endpoint, uniqueSessionName, allocatedProxyURL)
        }

        let endpoint = allocatedInfo.endpoint
        let uniqueSessionName = allocatedInfo.sessionName
        let allocatedProxyURL = allocatedInfo.runtimeProxyURL

        let measuredGB: Double
        if request.requiresBlockingVRAMProbe {
            let vramProbeScript = "import subprocess, sys\ntry:\n    out = subprocess.check_output(['nvidia-smi','--query-gpu=memory.total','--format=csv,noheader,nounits'],text=True,timeout=15).strip().splitlines()[0].strip()\n    print('HIMALAYA_VRAM_MIB:' + out)\nexcept Exception as exc:\n    print('HIMALAYA_VRAM_ERR:' + type(exc).__name__); sys.exit(1)\n"
            let vramExec: (stdout: String, stderr: String, exit: StreamingProcessExitResult)?
            do {
                vramExec = try await runGuardedColabExec(
                    accountID: request.accountID,
                    cliPythonURL: cliPythonURL,
                    stateFileURL: stateFileURL,
                    sessionName: uniqueSessionName,
                    operation: "vram_probe",
                    environment: env,
                    timeout: .seconds(30),
                    stdinPayload: vramProbeScript
                )
            } catch {
                if isAppTerminating {
                    logInfo("App terminating during 80GB VRAM probe for \(uniqueSessionName); preserving endpoint \(endpoint) without unassign")
                    throw ComputeBackendError.cancelled
                }
                logCenter?.warning(category: logCategory, source: "Compute", "80GB VRAM probe execution failed for \(uniqueSessionName); preserving allocated instance without 40GB fallback release")
                vramExec = nil
            }
            if let vramExec {
                if vramExec.exit.oauthPromptDetected {
                    await slotCoordinator.invalidateActiveSlotVerification()
                    if !isAppTerminating {
                        await unassignGhostEndpointsBounded(endpoints: [endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env)
                    }
                    throw ComputeBackendError.oauthAuthorizationRequired
                }
                if vramExec.exit.cancelled || Task.isCancelled {
                    if !isAppTerminating {
                        await unassignGhostEndpointsBounded(endpoints: [endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env)
                    } else {
                        logInfo("App terminating during 80GB VRAM probe cancel for \(uniqueSessionName); preserving endpoint \(endpoint)")
                    }
                    throw ComputeBackendError.cancelled
                }
                if let parsedGB = Self.parseMeasuredVRAMGB(stdout: vramExec.stdout) {
                    measuredGB = parsedGB
                } else {
                    // Phase 0 Red Line: never fall back to 40GB worst-case and trigger auto-release on probe parse failure/timeout.
                    logCenter?.warning(category: logCategory, source: "Compute", "80GB VRAM probe returned unparseable output for \(uniqueSessionName) (exit=\(vramExec.exit.exitCode), timedOut=\(vramExec.exit.timedOut)); preserving instance with nominal usable VRAM \(request.accelerator.usableVRAMGiB) GiB")
                    measuredGB = request.accelerator.usableVRAMGiB
                }
            } else {
                measuredGB = request.accelerator.usableVRAMGiB
            }
        } else {
            measuredGB = request.accelerator.conservativeUsableVRAMGiB
        }

        lockedShutdownEndpoints.remove(endpoint)
        measuredVRAMGBBySession[Self.vramSessionKey(accountID: request.accountID, sessionName: uniqueSessionName)] = measuredGB
        let runtimeRegion = ColabRuntimeRegion.parse(runtimeProxyURL: allocatedProxyURL)
        logInfo("Allocated Colab session \(uniqueSessionName) (\(request.accelerator.cliFlagValue), \(measuredGB) GiB)")
        return ComputeAllocationResult(endpoint: endpoint, sessionName: uniqueSessionName, accelerator: request.accelerator, measuredVRAMGB: measuredGB, isHighMem: effectiveHighMem, runtimeRegion: runtimeRegion)
    }

    private func makeWorkerKey(accountID: String, proxyConfig: ProxyConfig, certifi: String?, colabURL: URL, cliPythonURL: URL) -> AssignWorkerKey {
        let fp = "\(proxyConfig.routingMode.rawValue)|\(proxyConfig.portMode.rawValue)|\(proxyConfig.host)|\(proxyConfig.mixedPort)|\(proxyConfig.socksPort)|\(proxyConfig.httpPort)|\(proxyConfig.httpsPort)|\(proxyConfig.noProxy)|\(certifi ?? "")"
        return AssignWorkerKey(accountID: accountID, proxyConfigFingerprint: fp, colabExecutablePath: colabURL.standardizedFileURL.path, cliPythonPath: cliPythonURL.standardizedFileURL.path)
    }

    private func ensureWorker(lane: WorkerLane, key: AssignWorkerKey, cliPythonURL: URL, stateFileURL: URL, environment: [String: String]) async throws -> AssignWorkerProcess? {
        let slot = WorkerSlotID(accountID: key.accountID, lane: lane)
        while true {
            if Task.isCancelled { throw ComputeBackendError.cancelled }

            if let existing = workerEntry(for: slot), existing.key != key {
                setWorkerEntry(nil, for: slot)
                workerGenerationBySlot[slot, default: 0] &+= 1
                if let inflight = inFlightWorkerStarts[slot], inflight.key != key {
                    inFlightWorkerStarts.removeValue(forKey: slot)
                    for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
                    inflight.task.cancel()
                }
                await existing.worker.shutdown()
                continue
            }
            if let inflight = inFlightWorkerStarts[slot], inflight.key != key {
                inFlightWorkerStarts.removeValue(forKey: slot)
                workerGenerationBySlot[slot, default: 0] &+= 1
                for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
                inflight.task.cancel()
            }
            if assignWorkerImportUnsupportedKeys.contains(key) { return nil }

            if let existing = workerEntry(for: slot), existing.key == key {
                if await existing.worker.isAlive {
                    if let current = workerEntry(for: slot), current.key == key, current.worker === existing.worker {
                        return existing.worker
                    }
                    continue
                }
                if workerEntry(for: slot)?.worker === existing.worker {
                    setWorkerEntry(nil, for: slot)
                }
                await existing.worker.terminateNow()
                continue
            }

            let waiter = WorkerStartWaiter()
            let startGen: UInt64
            let startEpoch: UInt64
            if var inflight = inFlightWorkerStarts[slot], inflight.key == key {
                startGen = inflight.generation
                startEpoch = inflight.epoch
                inflight.waiters[waiter.id] = waiter
                inFlightWorkerStarts[slot] = inflight
            } else {
                workerGenerationBySlot[slot, default: 0] &+= 1
                startGen = workerGenerationBySlot[slot] ?? 1
                startEpoch = globalWorkerPoolEpoch
                let startTimeout = workerStartupTimeout
                let task = Task<AssignWorkerProcess, any Error> {
                    let worker = try AssignWorkerProcess(cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, accountID: key.accountID, environment: environment)
                    do {
                        switch try await worker.startAndWaitReady(timeout: startTimeout) {
                        case .ready:
                            if Task.isCancelled {
                                await worker.terminateNow()
                                throw CancellationError()
                            }
                            return worker
                        case .importUnavailable:
                            await worker.terminateNow()
                            throw AssignWorkerImportUnavailableError()
                        }
                    } catch {
                        await worker.terminateNow()
                        throw error
                    }
                }
                inFlightWorkerStarts[slot] = InFlightWorkerStart(key: key, generation: startGen, epoch: startEpoch, task: task, waiters: [waiter.id: waiter])
                Task { [weak self] in
                    let result = await task.result
                    if let self {
                        await self.completeInFlightWorkerStart(slot: slot, key: key, generation: startGen, epoch: startEpoch, result: result)
                    } else if case .success(let worker) = result {
                        await worker.shutdown()
                    }
                }
            }

            do {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { cont in
                        waiter.install(cont)
                    }
                } onCancel: {
                    waiter.settle(.failure(ComputeBackendError.cancelled))
                    Task {
                        await self.pruneCancelledWorkerStartWaiter(slot: slot, generation: startGen, epoch: startEpoch, waiterID: waiter.id)
                    }
                }
            } catch is CancellationError {
                throw ComputeBackendError.cancelled
            } catch let err as ComputeBackendError {
                if err == .oauthAuthorizationRequired {
                    await slotCoordinator.invalidateActiveSlotVerification()
                    await invalidateWorkers(forAccountID: key.accountID)
                }
                throw err
            }
        }
    }

    private func pruneCancelledWorkerStartWaiter(slot: WorkerSlotID, generation: UInt64, epoch: UInt64, waiterID: UUID) {
        guard var inflight = inFlightWorkerStarts[slot], inflight.generation == generation, inflight.epoch == epoch else { return }
        inflight.waiters.removeValue(forKey: waiterID)
        if inflight.waiters.isEmpty {
            inFlightWorkerStarts.removeValue(forKey: slot)
            workerGenerationBySlot[slot, default: 0] &+= 1
            inflight.task.cancel()
        } else {
            inFlightWorkerStarts[slot] = inflight
        }
    }

    private func completeInFlightWorkerStart(
        slot: WorkerSlotID,
        key: AssignWorkerKey,
        generation: UInt64,
        epoch: UInt64,
        result: Result<AssignWorkerProcess, any Error>
    ) async {
        guard let inflight = inFlightWorkerStarts[slot], inflight.generation == generation, inflight.epoch == epoch else {
            if case .success(let worker) = result { await worker.shutdown() }
            return
        }
        inFlightWorkerStarts.removeValue(forKey: slot)
        switch result {
        case .success(let worker):
            guard globalWorkerPoolEpoch == epoch,
                  workerGenerationBySlot[slot] == generation,
                  !inflight.waiters.isEmpty
            else {
                for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
                await worker.shutdown()
                return
            }
            let displaced = workerEntry(for: slot)
            setWorkerEntry(WorkerPoolEntry(key: key, worker: worker), for: slot)
            for waiter in inflight.waiters.values { waiter.settle(.success(worker)) }
            if let displaced, displaced.worker !== worker {
                await displaced.worker.shutdown()
            }
        case .failure(let error):
            if error is AssignWorkerImportUnavailableError {
                assignWorkerImportUnsupportedKeys.insert(key)
                for waiter in inflight.waiters.values { waiter.settle(.success(nil)) }
            } else if error is AssignWorkerTimeoutError {
                for waiter in inflight.waiters.values { waiter.settle(.success(nil)) }
            } else if error is CancellationError {
                for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
            } else {
                for waiter in inflight.waiters.values { waiter.settle(.failure(error)) }
            }
        }
    }

    private func allocateViaPersistentWorker(
        worker: AssignWorkerProcess, workerKey: AssignWorkerKey, request: ComputeAllocationRequest,
        uniqueSessionName: String, effectiveHighMem: Bool, requestTimeoutSeconds: Int,
        notebookHash: String, preAssignKnownEndpoints: Set<String>,
        cliPythonURL: URL, stateFileURL: URL, environment: [String: String]
    ) async throws -> (endpoint: String, runtimeProxyURL: String?) {
        let assignSlot = WorkerSlotID(accountID: request.accountID, lane: .assign)
        let cmdTimeout = Duration.seconds(Int64(max(20, requestTimeoutSeconds + 15)))
        let hmFlag = effectiveHighMem && request.accelerator.supportsHighMem
        let cmd = AssignWorkerCommand.assign(
            sessionName: uniqueSessionName, accelerator: request.accelerator.cliFlagValue,
            variant: "GPU", highMem: hmFlag, requestTimeoutSeconds: requestTimeoutSeconds, notebookHash: notebookHash
        )
        do {
            let resp = try await worker.send(cmd, timeout: cmdTimeout)
            if resp.ok, let payload = resp.session {
                if Task.isCancelled {
                    if isAppTerminating {
                        await persistSessionRecordDirectly(accountID: request.accountID, payload: payload, stateFileURL: stateFileURL)
                        logInfo("App terminating after GPU allocation \(payload.endpoint); persisted session \(payload.sessionName) for restart reattach (zero unassign)")
                        throw ComputeBackendError.cancelled
                    }
                    await unassignGhostEndpointsBounded(endpoints: [payload.endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
                    throw ComputeBackendError.cancelled
                }
                do {
                    try await withAccountStateLock(accountID: request.accountID) {
                        let p = try await worker.send(.persistSession(payload), timeout: .seconds(10))
                        if !p.ok { throw AssignWorkerProcess.mapErrorResponse(p) }
                    }
                } catch let e where (e is CancellationError || (e as? ComputeBackendError) == .cancelled || Task.isCancelled) {
                    await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                    if isAppTerminating {
                        await persistSessionRecordDirectly(accountID: request.accountID, payload: payload, stateFileURL: stateFileURL)
                        logInfo("App terminating during GPU persist for \(payload.endpoint); persisted session \(payload.sessionName) for restart reattach (zero unassign)")
                    } else {
                        await unassignGhostEndpointsBounded(endpoints: [payload.endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
                    }
                    throw ComputeBackendError.cancelled
                } catch let err as ComputeBackendError where {
                    if case .backendFailure(let c) = err, c.hasPrefix("assign_worker_") { return true }
                    return false
                }() {
                    await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                    await persistSessionRecordDirectly(accountID: request.accountID, payload: payload, stateFileURL: stateFileURL)
                } catch is AssignWorkerTimeoutError {
                    await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                    await persistSessionRecordDirectly(accountID: request.accountID, payload: payload, stateFileURL: stateFileURL)
                }
                let url = payload.runtimeProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                return (payload.endpoint, url.isEmpty ? nil : url)
            }
            let mapped = AssignWorkerProcess.mapErrorResponse(resp)
            let excerptSummary = resp.bodyExcerpt.flatMap { Self.sanitizeDiagnosticDetail($0, maxCharacters: 180) } ?? ""
            let codesSummary = resp.bodyCodes.isEmpty ? "none" : resp.bodyCodes.joined(separator: ",")
            logWarning("AssignWorker assign failed (acc=\(request.accelerator.cliFlagValue), status=\(resp.statusCode.map(String.init) ?? "none"), elapsedMs=\(resp.elapsedMs.map(String.init) ?? "unknown"), readTimeout=\(resp.isReadTimeout), proxyErr=\(resp.isProxyError), errorType=\(resp.errorType ?? "none"), bodyCodes=\(codesSummary), mapped=\(mapped)\(excerptSummary.isEmpty ? "" : ", excerpt=\(excerptSummary)"))")
            if mapped == .oauthAuthorizationRequired {
                await slotCoordinator.invalidateActiveSlotVerification()
                await invalidateWorkers(forAccountID: request.accountID)
                throw mapped
            }
            let is412: Bool = { if case .precondition412 = mapped { return true }; return false }()
            guard resp.isReadTimeout || resp.statusCode == 502 || resp.statusCode == 504 || mapped == .gatewayTimeout502_504 || is412 || Task.isCancelled else {
                throw mapped
            }
            if Task.isCancelled {
                await reconcileAndUnassignOnCancel(workerKey: workerKey, accountID: request.accountID, pendingSessionName: uniqueSessionName, expectedAccelerator: request.accelerator, expectedHighMem: hmFlag, notebookHash: notebookHash, knownEndpoints: preAssignKnownEndpoints, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
                throw ComputeBackendError.cancelled
            }
            if let rec = try await reconcileWithWorker(
                worker: worker, workerKey: workerKey, accountID: request.accountID,
                claimSessionName: is412 ? nil : uniqueSessionName, knownEndpoints: preAssignKnownEndpoints,
                expectedAccelerator: request.accelerator, expectedHighMem: hmFlag, notebookHash: is412 ? nil : notebookHash,
                cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment
            ) {
                if !is412, let claimed = rec.claimedEndpoint { return (claimed, rec.runtimeProxyURL) }
                if is412 { throw ComputeBackendError.precondition412(activeAssignments: rec.activeAssignments) }
            }
            throw mapped
        } catch let e where (e is CancellationError || (e as? ComputeBackendError) == .cancelled || Task.isCancelled) {
            await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
            await reconcileAndUnassignOnCancel(workerKey: workerKey, accountID: request.accountID, pendingSessionName: uniqueSessionName, expectedAccelerator: request.accelerator, expectedHighMem: hmFlag, notebookHash: notebookHash, knownEndpoints: preAssignKnownEndpoints, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
            throw ComputeBackendError.cancelled
        } catch is AssignWorkerTimeoutError {
            await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
            if let fresh = try? await ensureWorker(lane: .assign, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment),
               let rec = try? await reconcileWithWorker(worker: fresh, workerKey: workerKey, accountID: request.accountID, claimSessionName: uniqueSessionName, knownEndpoints: preAssignKnownEndpoints, expectedAccelerator: request.accelerator, expectedHighMem: hmFlag, notebookHash: notebookHash, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment),
               let claimed = rec.claimedEndpoint { return (claimed, rec.runtimeProxyURL) }
            if Task.isCancelled { throw ComputeBackendError.cancelled }
            logWarning("AssignWorker IPC timed out after \(max(20, requestTimeoutSeconds + 15))s (acc=\(request.accelerator.cliFlagValue)); reconcile found no orphaned endpoint")
            throw ComputeBackendError.gatewayTimeout502_504
        } catch let err as ComputeBackendError {
            if case .backendFailure(let c) = err, c.hasPrefix("assign_worker_") {
                await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
            }
            throw err
        }
    }

    private func reconcileWithWorker(
        worker: AssignWorkerProcess, workerKey: AssignWorkerKey, accountID: String, claimSessionName: String?, knownEndpoints: Set<String>,
        expectedAccelerator: ColabAccelerator, expectedHighMem: Bool, notebookHash: String?,
        cliPythonURL: URL, stateFileURL: URL, environment: [String: String]
    ) async throws -> (claimedEndpoint: String?, runtimeProxyURL: String?, activeAssignments: Int?)? {
        let assignSlot = WorkerSlotID(accountID: accountID, lane: .assign)
        let supportsNBH = await worker.supportsNBHReconcile
        // Fail-closed strictNBHOnly whenever worker supports `_get_assignment` (with a notebookHash)
        // or when doing a read-only count check (e.g. HTTP 412), so sibling VMs on the same account can never be hijacked.
        let strictNBH = (claimSessionName == nil && notebookHash == nil) || (supportsNBH && notebookHash != nil)
        let resp = try await worker.send(
            .reconcile(
                claimSessionName: claimSessionName,
                knownEndpoints: Array(knownEndpoints),
                expectedAccelerator: expectedAccelerator.cliFlagValue,
                expectedHighMem: expectedHighMem,
                notebookHash: notebookHash,
                strictNBHOnly: strictNBH,
                persist: false
            ),
            timeout: .seconds(15)
        )
        guard resp.ok else {
            if resp.errorCode == "oauth_authorization_required" || resp.statusCode == 401 {
                await slotCoordinator.invalidateActiveSlotVerification()
                await invalidateWorkers(forAccountID: accountID)
                throw ComputeBackendError.oauthAuthorizationRequired
            }
            return nil
        }
        if !resp.allEndpoints.isEmpty { knownServerEndpointsByAccount[accountID] = Set(resp.allEndpoints) }
        if let claimed = resp.session, claimSessionName != nil {
            guard !knownEndpoints.contains(claimed.endpoint) else {
                return (nil, nil, resp.activeAssignments)
            }
            if Task.isCancelled {
                if isAppTerminating {
                    await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
                    logInfo("App terminating after reconcile claim \(claimed.endpoint); persisted session \(claimed.sessionName) for restart reattach (zero unassign)")
                } else {
                    await unassignGhostEndpointsBounded(endpoints: [claimed.endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
                }
                throw ComputeBackendError.cancelled
            }
            do {
                try await withAccountStateLock(accountID: accountID) {
                    let p = try await worker.send(.persistSession(claimed), timeout: .seconds(10))
                    if !p.ok { throw AssignWorkerProcess.mapErrorResponse(p) }
                }
            } catch let e where (e is CancellationError || (e as? ComputeBackendError) == .cancelled || Task.isCancelled) {
                await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                if isAppTerminating {
                    await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
                    logInfo("App terminating during reconcile persist for \(claimed.endpoint); persisted session \(claimed.sessionName) for restart reattach (zero unassign)")
                } else {
                    await unassignGhostEndpointsBounded(endpoints: [claimed.endpoint], workerKey: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
                }
                throw ComputeBackendError.cancelled
            } catch let err as ComputeBackendError where {
                if case .backendFailure(let c) = err, c.hasPrefix("assign_worker_") { return true }
                return false
            }() {
                await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
            } catch is AssignWorkerTimeoutError {
                await invalidateAndTerminateWorker(slot: assignSlot, expected: worker)
                await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
            } catch {
                await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
            }
            let proxyURL = claimed.runtimeProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
            return (claimed.endpoint, proxyURL.isEmpty ? nil : proxyURL, resp.activeAssignments)
        }
        return (nil, nil, resp.activeAssignments)
    }

    private func persistSessionRecordDirectly(accountID: String, payload: AssignWorkerSessionPayload, stateFileURL: URL) async {
        // Run inside an uncancelled Task so app-termination and cancellation-fallback writes are never dropped by CancellableAsyncMutex.
        await Task {
            _ = try? await self.withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                var incoming: [String: Any] = [
                    "name": payload.sessionName,
                    "endpoint": payload.endpoint,
                    "token": payload.runtimeProxyToken,
                    "url": payload.runtimeProxyURL,
                    "variant": payload.variant,
                    "accelerator": payload.accelerator,
                    "machine_shape": payload.machineShape
                ]
                if let exp = payload.tokenExpiresAtISO { incoming["token_expires_at"] = exp }
                rootObj[payload.sessionName] = Self.mergeSessionEntry(existing: rootObj[payload.sessionName] as? [String: Any], incoming: incoming)
                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
            }
        }.value
    }

    private func reconcileAndUnassignOnCancel(
        workerKey: AssignWorkerKey, accountID: String, pendingSessionName: String, expectedAccelerator: ColabAccelerator, expectedHighMem: Bool,
        notebookHash: String?, knownEndpoints: Set<String>, cliPythonURL: URL, stateFileURL: URL, environment: [String: String]
    ) async {
        await Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    await self.performReconcileAndUnassignOnCancel(
                        workerKey: workerKey, accountID: accountID, pendingSessionName: pendingSessionName,
                        expectedAccelerator: expectedAccelerator, expectedHighMem: expectedHighMem,
                        notebookHash: notebookHash, knownEndpoints: knownEndpoints,
                        cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment
                    )
                }
                group.addTask { try? await Task.sleep(for: .seconds(10)) }
                _ = await group.next()
                group.cancelAll()
            }
        }.value
    }

    private func performReconcileAndUnassignOnCancel(
        workerKey: AssignWorkerKey, accountID: String, pendingSessionName: String, expectedAccelerator: ColabAccelerator, expectedHighMem: Bool,
        notebookHash: String?, knownEndpoints: Set<String>, cliPythonURL: URL, stateFileURL: URL, environment: [String: String]
    ) async {
        // Phase 0 Hard Red Line: when the app is terminating (e.g. update restart), NEVER unassign a freshly acquired GPU.
        // Instead, claim/persist the endpoint into `colab-state.json` so the restarted app automatically reattaches.
        if isAppTerminating {
            if !assignWorkerImportUnsupportedKeys.contains(workerKey),
               let worker = try? await ensureWorker(lane: .control, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
            {
                let supportsNBH = await worker.supportsNBHReconcile
                if let resp = try? await worker.send(
                    .reconcile(
                        claimSessionName: pendingSessionName,
                        knownEndpoints: Array(knownEndpoints),
                        expectedAccelerator: expectedAccelerator.cliFlagValue,
                        expectedHighMem: expectedHighMem,
                        notebookHash: notebookHash,
                        strictNBHOnly: supportsNBH && notebookHash != nil,
                        pendingSessionPrefix: pendingSessionName,
                        persist: false
                    ),
                    timeout: .seconds(4)
                ), resp.ok, let claimed = resp.session, !knownEndpoints.contains(claimed.endpoint) {
                    await persistSessionRecordDirectly(accountID: accountID, payload: claimed, stateFileURL: stateFileURL)
                    logInfo("App terminating during allocation cancel: persisted endpoint \(claimed.endpoint) as \(pendingSessionName) for restart reattach (zero unassign)")
                }
            }
            return
        }

        if !assignWorkerImportUnsupportedKeys.contains(workerKey),
           let worker = try? await ensureWorker(lane: .control, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
        {
            let supportsNBH = await worker.supportsNBHReconcile
            if let resp = try? await worker.send(
                .reconcile(
                    claimSessionName: nil,
                    knownEndpoints: Array(knownEndpoints),
                    expectedAccelerator: expectedAccelerator.cliFlagValue,
                    expectedHighMem: expectedHighMem,
                    notebookHash: notebookHash,
                    strictNBHOnly: supportsNBH && notebookHash != nil,
                    pendingSessionPrefix: pendingSessionName,
                    persist: false
                ),
                timeout: .seconds(8)
            ), resp.ok {
                for ep in resp.newMatchingEndpoints where !knownEndpoints.contains(ep) {
                    guard !isAppTerminating else { return }
                    if let uResp = try? await worker.send(.unassign(endpoint: ep), timeout: .seconds(6)), uResp.ok {
                        await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: ep, stateFileURL: stateFileURL, adoptedOnly: false)
                    }
                    knownServerEndpointsByAccount[accountID]?.remove(ep)
                }
                return
            }
        }
        // Narrowed fallback: ONLY match sessions whose name equals the exact reserved `pendingSessionName`.
        // NEVER prefix-match sibling slots (e.g. `"slot-a"` vs `"slot-a-1"`) or blind-match unnamed sessions by accelerator.
        guard !isAppTerminating else { return }
        if let sessions = try? await listServerSessionsInternal(accountID: accountID, includeInFlightAllocations: true) {
            for s in sessions where !knownEndpoints.contains(s.endpoint) {
                guard !isAppTerminating else { return }
                guard let name = s.sessionName, name == pendingSessionName else { continue }
                if let res = try? await runUnassignEndpointBridge(cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, endpoint: s.endpoint, accountID: accountID, environment: environment, skipUnassign: false, skipVerify: true, verifyTimeout: .seconds(0), verifyPollInterval: .milliseconds(200)), res.ok {
                    await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: s.endpoint, stateFileURL: stateFileURL, adoptedOnly: false)
                }
                knownServerEndpointsByAccount[accountID]?.remove(s.endpoint)
            }
        }
    }

    private func unassignGhostEndpointsBounded(endpoints: [String], workerKey: AssignWorkerKey, cliPythonURL: URL, stateFileURL: URL, environment: [String: String]) async {
        guard !isAppTerminating else {
            logInfo("App terminating: suppressed unassignGhostEndpointsBounded for \(endpoints.count) endpoint(s)")
            return
        }
        await Task {
            for ep in endpoints where Self.isValidEndpoint(ep) {
                guard !self.isAppTerminating else { return }
                var unassigned = false
                if let worker = try? await self.ensureWorker(lane: .control, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment),
                   let resp = try? await worker.send(.unassign(endpoint: ep), timeout: .seconds(6)),
                   resp.ok
                {
                    unassigned = true
                } else if let res = try? await self.runUnassignEndpointBridge(cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, endpoint: ep, accountID: workerKey.accountID, environment: environment, skipUnassign: false, skipVerify: true, verifyTimeout: .seconds(0), verifyPollInterval: .milliseconds(200)),
                          res.ok
                {
                    unassigned = true
                }
                if unassigned {
                    await self.pruneLocalStateEntriesForEndpoint(accountID: workerKey.accountID, endpoint: ep, stateFileURL: stateFileURL, adoptedOnly: false)
                }
                self.knownServerEndpointsByAccount[workerKey.accountID]?.remove(ep)
            }
        }.value
    }

    private func allocateViaCLIFallback(
        workerKey: AssignWorkerKey, request: ComputeAllocationRequest, uniqueSessionName: String, effectiveHighMem: Bool,
        preAssignKnownEndpoints: Set<String>, colabURL: URL, cliPythonURL: URL, stateFileURL: URL, environment: [String: String]
    ) async throws -> (endpoint: String, runtimeProxyURL: String?) {
        // P1-5: Isolate bare `colab new` to a disposable temp config so unpatched CLI writes NEVER race
        // with live `colab-state.json` or drop sibling slots; merge the allocated session atomically under `.himalaya.lock`.
        let isolatedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-cli-alloc-\(UUID().uuidString)", isDirectory: true)
        try ComputeInfraHelpers.ensurePrivateDirectory(isolatedDir)
        defer { try? FileManager.default.removeItem(at: isolatedDir) }
        let isolatedStateURL = isolatedDir.appendingPathComponent("colab-state.json", isDirectory: false)
        try AtomicFileStore.writeAtomically(Data("{}".utf8), to: isolatedStateURL, permissions: 0o600)

        var args = ["--config", isolatedStateURL.path, "new", "--gpu", request.accelerator.cliFlagValue]
        if effectiveHighMem && request.accelerator.supportsHighMem { args.append("--high-mem") }
        args.append(contentsOf: ["-s", uniqueSessionName])

        let newResult = try await Self.runStreamingCommand(executable: colabURL, arguments: args, environment: environment, timeout: .seconds(60), abortOnNonInteractiveOAuthPrompt: true)
        if newResult.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if newResult.exit.cancelled || Task.isCancelled {
            // Harvest any endpoint already written to the isolated temp config before `defer` removes it
            // so cancel NEVER leaks an unassigned billing GPU and app termination preserves it for restart reattach.
            let isolatedObj = Self.readRawStateJSON(at: isolatedStateURL)
            let isolatedEntry = (isolatedObj[uniqueSessionName] as? [String: Any])
                ?? isolatedObj.values.compactMap { $0 as? [String: Any] }.first { entry in
                    guard let ep = entry["endpoint"] as? String else { return false }
                    return Self.isValidEndpoint(ep)
                }
            let harvestedEndpoint: String? = {
                if let ep = isolatedEntry?["endpoint"] as? String, Self.isValidEndpoint(ep) { return ep }
                if let parsed = Self.parseAllocatedEndpoint(stdout: newResult.stdout, stderr: newResult.stderr, sessionName: uniqueSessionName, stateFileURL: isolatedStateURL),
                   Self.isValidEndpoint(parsed)
                {
                    return parsed
                }
                return nil
            }()
            if let ep = harvestedEndpoint, !preAssignKnownEndpoints.contains(ep) {
                if isAppTerminating {
                    let proxyURL = ((isolatedEntry?["url"] as? String) ?? (isolatedEntry?["runtime_proxy_url"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let payload = isolatedEntry ?? ["name": uniqueSessionName, "endpoint": ep, "token": "", "url": proxyURL ?? ""]
                    if let payloadData = try? JSONSerialization.data(withJSONObject: payload, options: []) {
                        await Task {
                            try? await self.withAccountStateFileLock(accountID: request.accountID, stateFileURL: stateFileURL) {
                                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                                var incoming = (try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any]) ?? [:]
                                incoming["name"] = uniqueSessionName
                                incoming["endpoint"] = ep
                                rootObj[uniqueSessionName] = Self.mergeSessionEntry(existing: rootObj[uniqueSessionName] as? [String: Any], incoming: incoming)
                                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
                            }
                        }.value
                    }
                    logInfo("App terminating during bare CLI allocation cancel: persisted isolated endpoint \(ep) as \(uniqueSessionName) for restart reattach (zero unassign)")
                } else {
                    await unassignGhostEndpointsBounded(
                        endpoints: [ep],
                        workerKey: workerKey,
                        cliPythonURL: cliPythonURL,
                        stateFileURL: stateFileURL,
                        environment: environment
                    )
                }
            }
            await reconcileAndUnassignOnCancel(workerKey: workerKey, accountID: request.accountID, pendingSessionName: uniqueSessionName, expectedAccelerator: request.accelerator, expectedHighMem: effectiveHighMem && request.accelerator.supportsHighMem, notebookHash: nil, knownEndpoints: preAssignKnownEndpoints, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: environment)
            throw ComputeBackendError.cancelled
        }

        let mergeIsolatedEntryIfPresent: () async throws -> (endpoint: String, runtimeProxyURL: String?)? = {
            let isolatedObj = Self.readRawStateJSON(at: isolatedStateURL)
            let rawEntry = (isolatedObj[uniqueSessionName] as? [String: Any])
                ?? isolatedObj.values.compactMap { $0 as? [String: Any] }.first { entry in
                    guard let ep = entry["endpoint"] as? String else { return false }
                    return Self.isValidEndpoint(ep)
                }
            guard let rawEntry,
                  let ep = rawEntry["endpoint"] as? String,
                  Self.isValidEndpoint(ep)
            else {
                return nil
            }
            let proxyURL = ((rawEntry["url"] as? String) ?? (rawEntry["runtime_proxy_url"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedProxyURL = (proxyURL?.isEmpty == false) ? proxyURL : nil
            let entryJSONData = try JSONSerialization.data(withJSONObject: rawEntry, options: [])
            try await self.withAccountStateFileLock(accountID: request.accountID, stateFileURL: stateFileURL) {
                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                var incoming = (try? JSONSerialization.jsonObject(with: entryJSONData) as? [String: Any]) ?? [:]
                incoming["name"] = uniqueSessionName
                incoming["endpoint"] = ep
                rootObj[uniqueSessionName] = Self.mergeSessionEntry(existing: rootObj[uniqueSessionName] as? [String: Any], incoming: incoming)
                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
            }
            return (ep, normalizedProxyURL)
        }

        if newResult.exit.timedOut {
            if let merged = try await mergeIsolatedEntryIfPresent() { return merged }
            let rec = try await reconcileViaCLIFallback(accountID: request.accountID, sessionName: uniqueSessionName, stateFileURL: stateFileURL, knownEndpoints: preAssignKnownEndpoints, expectedAccelerator: request.accelerator)
            if let claimed = rec.claimedEndpoint { return (claimed, rec.runtimeProxyURL) }
            throw ComputeBackendError.allocationCapacity503
        }
        guard newResult.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab new", exitCode: newResult.exit.exitCode, stdout: newResult.stdout, stderr: newResult.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: newResult.stdout, stderr: newResult.stderr, exitCode: newResult.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification(); throw mapped }
            if mapped == .allocationRefused412 {
                if let sessions = try? await listServerSessions(accountID: request.accountID) { throw ComputeBackendError.precondition412(activeAssignments: sessions.count) }
                throw mapped
            }
            if mapped == .gatewayTimeout502_504 {
                if let merged = try? await mergeIsolatedEntryIfPresent() { return merged }
                if let rec = try? await reconcileViaCLIFallback(accountID: request.accountID, sessionName: uniqueSessionName, stateFileURL: stateFileURL, knownEndpoints: preAssignKnownEndpoints, expectedAccelerator: request.accelerator),
                   let claimed = rec.claimedEndpoint { return (claimed, rec.runtimeProxyURL) }
            }
            throw mapped
        }
        let parsedEndpoint = Self.parseAllocatedEndpoint(stdout: newResult.stdout, stderr: newResult.stderr, sessionName: uniqueSessionName, stateFileURL: isolatedStateURL)
        let parsedProxyURL = Self.parseAllocatedRuntimeProxyURL(stdout: newResult.stdout, sessionName: uniqueSessionName, stateFileURL: isolatedStateURL)
        guard let endpoint = parsedEndpoint, Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "allocate_endpoint_unparsed") }
        let isolatedObj = Self.readRawStateJSON(at: isolatedStateURL)
        let isolatedEntry: [String: Any] = (isolatedObj[uniqueSessionName] as? [String: Any])
            ?? isolatedObj.values.compactMap { $0 as? [String: Any] }.first { ($0["endpoint"] as? String) == endpoint }
            ?? ["name": uniqueSessionName, "endpoint": endpoint, "token": "", "url": parsedProxyURL ?? ""]
        let isolatedEntryData = try JSONSerialization.data(withJSONObject: isolatedEntry, options: [])
        try await withAccountStateFileLock(accountID: request.accountID, stateFileURL: stateFileURL) {
            var rootObj = Self.readRawStateJSON(at: stateFileURL)
            var incoming = (try? JSONSerialization.jsonObject(with: isolatedEntryData) as? [String: Any]) ?? [:]
            incoming["name"] = uniqueSessionName
            if (incoming["endpoint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                incoming["endpoint"] = endpoint
            }
            if let parsedProxyURL, !parsedProxyURL.isEmpty,
               (incoming["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            {
                incoming["url"] = parsedProxyURL
            }
            rootObj[uniqueSessionName] = Self.mergeSessionEntry(existing: rootObj[uniqueSessionName] as? [String: Any], incoming: incoming)
            try Self.writeRawStateJSON(rootObj, to: stateFileURL)
        }
        return (endpoint, parsedProxyURL)
    }

    private func reconcileViaCLIFallback(accountID: String, sessionName: String, stateFileURL: URL, knownEndpoints: Set<String>, expectedAccelerator: ColabAccelerator) async throws -> (claimedEndpoint: String?, runtimeProxyURL: String?, activeAssignments: Int) {
        let sessions = try await listServerSessionsInternal(accountID: accountID, includeInFlightAllocations: true)
        if let matched = sessions.first(where: { !knownEndpoints.contains($0.endpoint) && ($0.accelerator == nil || $0.accelerator == expectedAccelerator) }) {
            let proxyURL = try await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) { () -> String? in
                var rootObj = Self.readRawStateJSON(at: stateFileURL)
                let existingURL = (rootObj[sessionName] as? [String: Any])?["url"] as? String
                let incoming: [String: Any] = [
                    "name": sessionName, "endpoint": matched.endpoint, "token": "", "url": existingURL ?? "",
                    "variant": "GPU", "accelerator": (matched.accelerator ?? expectedAccelerator).cliFlagValue,
                    "machine_shape": matched.isHighMem ? "HIGH_RAM" : "STANDARD"
                ]
                rootObj[sessionName] = Self.mergeSessionEntry(existing: rootObj[sessionName] as? [String: Any], incoming: incoming)
                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
                return existingURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? existingURL : nil
            }
            return (matched.endpoint, proxyURL, sessions.count)
        }
        return (nil, nil, sessions.count)
    }

    // MARK: - External Session Adoption, Reattach Unlock & Verified Stop

    public func adoptExternalSession(accountID: String, endpoint: String) async throws -> String {
        guard Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        let syntheticName = try Self.makeSyntheticSessionName(for: endpoint)
        try await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
            var rootObj = Self.readRawStateJSON(at: stateFileURL)
            let incoming: [String: Any] = ["name": syntheticName, "endpoint": endpoint, "token": "", "url": ""]
            rootObj[syntheticName] = Self.mergeSessionEntry(existing: rootObj[syntheticName] as? [String: Any], incoming: incoming)
            try Self.writeRawStateJSON(rootObj, to: stateFileURL)
        }
        lockedShutdownEndpoints.remove(endpoint)
        logInfo("Adopted external endpoint into isolated synthetic session \(syntheticName)")
        return syntheticName
    }

    public func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async {
        await closeLocalTunnel(endpoint: endpoint)
        guard let stateFileURL = try? await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID) else { return }
        await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: endpoint, stateFileURL: stateFileURL, adoptedOnly: true)
    }

    /// Mode A shuttle park/yield teardown (Carbon P1-2): closes only local SSH forwarding and active sync tasks
    /// while preserving the local `colab-state.json` entry and its `kernel_id`/`session_id` so subsequent heartbeats
    /// or reattaches reuse the existing remote Jupyter kernel with zero kernel leak.
    public func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async {
        await closeLocalTunnel(endpoint: endpoint)
        for (token, entry) in activeArtifactSyncSessions where entry.endpoint == endpoint {
            activeArtifactSyncSessions.removeValue(forKey: token)
            entry.session.terminate(gracePeriodMs: 200)
        }
        guard Self.isValidEndpoint(endpoint),
              (try? ColabHistoryRedactor.validateSessionName(sessionName)) != nil,
              let stateFileURL = try? await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        else {
            return
        }
        _ = try? await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
            var rootObj = Self.readRawStateJSON(at: stateFileURL)
            let hasSessionEntry = rootObj[sessionName] is [String: Any]
            let hasEndpointEntry = rootObj.values.contains { ($0 as? [String: Any])?["endpoint"] as? String == endpoint }
            // Never overwrite an existing entry (would drop `kernel_id`/`session_id`). Only seed a minimal record if missing.
            if !hasSessionEntry && !hasEndpointEntry {
                rootObj[sessionName] = ["name": sessionName, "endpoint": endpoint, "token": "", "url": ""]
                try Self.writeRawStateJSON(rootObj, to: stateFileURL)
            }
        }
    }

    public func unlockEndpointForReattach(_ endpoint: String) async {
        lockedShutdownEndpoints.remove(endpoint)
    }

    public func stopAndVerifySession(
        accountID: String,
        endpoint: String,
        sessionName: String?,
        saveToDrive: Bool,
        releaseToken: UserReleaseToken
    ) async throws -> ComputeStopVerificationResult {
        if isAppTerminating {
            await closeLocalTunnel(endpoint: endpoint)
            logInfo("App terminating: blocked remote unassign in stopAndVerifySession(releaseToken:) for \(endpoint)")
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        guard releaseToken.authorizes(endpoint: endpoint) else {
            throw ComputeBackendError.backendFailure(code: "release_token_endpoint_mismatch")
        }
        return try await performStopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }

    public func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        if isAppTerminating {
            await closeLocalTunnel(endpoint: endpoint)
            logInfo("App terminating: blocked remote unassign in stopAndVerifySession for \(endpoint)")
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        return try await performStopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive)
    }

    private func performStopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
        guard !isAppTerminating else {
            await closeLocalTunnel(endpoint: endpoint)
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }
        guard Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        await lockTunnelForShutdown(endpoint: endpoint)
        knownServerEndpointsByAccount[accountID]?.remove(endpoint)
        if let sessionName {
            measuredVRAMGBBySession.removeValue(forKey: Self.vramSessionKey(accountID: accountID, sessionName: sessionName))
            await cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)
        }
        guard !isAppTerminating else {
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }

        let proxyConfig = proxyConfigProvider()
        let (colabURL, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let activeAccount = try? await slotCoordinator.activeAccount()
        let isCrossAccount = activeAccount?.id != accountID
        let isOAuthPending = await slotCoordinator.isOAuthInProgress
        let useDirectBridge = (sessionName == nil) || isCrossAccount || isOAuthPending

        if saveToDrive, let sessionName, !isOAuthPending, !isAppTerminating,
           let stateFileURL = try? await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        {
            _ = try? await runGuardedColabExec(
                accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
                sessionName: sessionName, operation: "drive_sync", environment: env, timeout: .seconds(8),
                stdinPayload: "import os\nos.sync()\n"
            )
        }
        guard !isAppTerminating else {
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
        }

        // Fast path: reuse per-account warm control-plane worker (never blocked by assign lane, never touches global Keychain slot).
        let verifySec = Self.durationSeconds(stopVerificationTimeout)
        let pollSec = max(0.05, Self.durationSeconds(stopVerificationPollInterval))
        if !isOAuthPending {
            let workerKey = makeWorkerKey(accountID: accountID, proxyConfig: proxyConfig, certifi: certifiBundlePath, colabURL: colabURL, cliPythonURL: cliPythonURL)
            let controlSlot = WorkerSlotID(accountID: accountID, lane: .control)
            if let stateFileURL = try? await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID),
               let worker = try? await ensureWorker(lane: .control, key: workerKey, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, environment: env)
            {
                let cmdTimeout = Duration.seconds(Int64(max(25.0, ceil(verifySec) + 15.0)))
                guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
                do {
                    let resp = try await worker.send(.unassignAndVerify(endpoint: endpoint, skipUnassign: false, skipVerify: false, verifyTimeoutSeconds: verifySec, verifyPollIntervalSeconds: pollSec), timeout: cmdTimeout)
                    if resp.ok {
                        await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: endpoint, stateFileURL: stateFileURL, adoptedOnly: false)
                        if resp.verifiedAbsent { logInfo("Verified remote endpoint stopped via persistent control-plane worker") }
                        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: resp.verifiedAbsent)
                    }
                    let mapped = AssignWorkerProcess.mapErrorResponse(resp)
                    if mapped == .oauthAuthorizationRequired {
                        await slotCoordinator.invalidateActiveSlotVerification()
                        await invalidateWorkers(forAccountID: accountID)
                        throw mapped
                    }
                    if case .keyringUnavailable = mapped { throw mapped }
                } catch is AssignWorkerQueuedCancelError {
                    if !(await worker.isAlive) {
                        await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
                    }
                    throw ComputeBackendError.cancelled
                } catch let err as ComputeBackendError {
                    if case .backendFailure(let c) = err, c.hasPrefix("assign_worker_") {
                        await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
                    } else if err == .cancelled {
                        if !(await worker.isAlive) {
                            await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
                        }
                        throw err
                    } else if err == .oauthAuthorizationRequired || err == .keyringUnavailable {
                        throw err
                    }
                } catch is AssignWorkerTimeoutError {
                    await invalidateAndTerminateWorker(slot: controlSlot, expected: worker)
                } catch {
                    // Fall through cleanly to isolated direct bridge / CLI fallback
                }
            }
        }

        guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
        if Task.isCancelled { throw ComputeBackendError.cancelled }
        if useDirectBridge {
            let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
            let bridgeResult = try await runUnassignEndpointBridge(
                cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, endpoint: endpoint, accountID: accountID,
                environment: env, skipUnassign: false, skipVerify: false,
                verifyTimeout: stopVerificationTimeout, verifyPollInterval: stopVerificationPollInterval
            )
            if !bridgeResult.ok { throw Self.mapUnassignBridgeError(bridgeResult) }
            await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: endpoint, stateFileURL: stateFileURL, adoptedOnly: false)
            if bridgeResult.verifiedAbsent { logInfo("Verified remote endpoint stopped via isolated single-process unassign bridge") }
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: bridgeResult.verifiedAbsent)
        } else if let sessionName {
            let stateFileURL = try await slotCoordinator.prepareAccountSlot(accountID: accountID)
            guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
            // P1-5: Isolate bare `colab stop` to a disposable snapshot config so unpatched CLI writes
            // NEVER race against live `colab-state.json` or drop concurrent sibling slots.
            let isolatedStopDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-cli-stop-\(UUID().uuidString)", isDirectory: true)
            try ComputeInfraHelpers.ensurePrivateDirectory(isolatedStopDir)
            defer { try? FileManager.default.removeItem(at: isolatedStopDir) }
            let isolatedStopStateURL = isolatedStopDir.appendingPathComponent("colab-state.json", isDirectory: false)
            try await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
                var snapshotObj = Self.readRawStateJSON(at: stateFileURL)
                if snapshotObj[sessionName] == nil {
                    snapshotObj[sessionName] = ["name": sessionName, "endpoint": endpoint, "token": "", "url": ""]
                }
                try Self.writeRawStateJSON(snapshotObj, to: isolatedStopStateURL)
            }
            guard !isAppTerminating else { return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false) }
            let stopOutcome = try await Self.runStreamingCommand(
                executable: colabURL, arguments: ["--config", isolatedStopStateURL.path, "stop", "-s", sessionName],
                environment: env, timeout: .seconds(25), abortOnNonInteractiveOAuthPrompt: true
            )
            if stopOutcome.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
            if stopOutcome.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }

            let combined = "\(stopOutcome.stdout)\n\(stopOutcome.stderr)".lowercased()
            let stopOK = stopOutcome.exit.exitCode == 0 || combined.contains("404") || combined.contains("not found")
            if stopOK {
                await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: endpoint, stateFileURL: stateFileURL, adoptedOnly: false)
            } else {
                let mappedCLI = ColabSlotCoordinator.mapCLIError(stdout: stopOutcome.stdout, stderr: stopOutcome.stderr, exitCode: stopOutcome.exit.exitCode)
                if mappedCLI == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification(); throw mappedCLI }
                if let fb = try? await runUnassignEndpointBridge(
                    cliPythonURL: cliPythonURL, stateFileURL: stateFileURL, endpoint: endpoint, accountID: accountID,
                    environment: env, skipUnassign: false, skipVerify: false,
                    verifyTimeout: stopVerificationTimeout, verifyPollInterval: stopVerificationPollInterval
                ), fb.ok {
                    await pruneLocalStateEntriesForEndpoint(accountID: accountID, endpoint: endpoint, stateFileURL: stateFileURL, adoptedOnly: false)
                    return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: fb.verifiedAbsent)
                }
                if stopOutcome.exit.timedOut { throw ComputeBackendError.proxyOffline }
            }
            let verified = try await pollUntilEndpointAbsentViaSessions(accountID: accountID, endpoint: endpoint)
            return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: verified)
        }
        return ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: false)
    }

    private func pruneLocalStateEntriesForEndpoint(accountID: String, endpoint: String, stateFileURL: URL, adoptedOnly: Bool) async {
        try? await withAccountStateFileLock(accountID: accountID, stateFileURL: stateFileURL) {
            var rootObj = Self.readRawStateJSON(at: stateFileURL)
            var changed = false
            for (name, rawEntry) in rootObj {
                if adoptedOnly && !name.hasPrefix(Self.adoptedExternalSessionPrefix) { continue }
                if let entry = rawEntry as? [String: Any], (entry["endpoint"] as? String) == endpoint {
                    rootObj.removeValue(forKey: name)
                    changed = true
                }
            }
            if changed { try Self.writeRawStateJSON(rootObj, to: stateFileURL) }
        }
    }

    // MARK: - Google Drive Consent & Dual Verification

    private static func gracefulCancelDriveSession(_ session: StreamingProcessSession, drainTask: Task<Void, Never>?, graceDuration: Duration = .milliseconds(1800)) async {
        _ = try? session.writeStdinLine("cancel")
        session.closeStdin()
        let exited = await Task.detached(priority: .userInitiated) {
            (try? await ComputeInfraHelpers.waitForExit(session, timeout: graceDuration, timeoutError: { CancellationError() })) != nil
        }.value
        if !exited && session.isSameProcessAlive() {
            session.terminate()
            _ = await Task.detached(priority: .userInitiated) { await session.waitUntilExited() }.value
        }
        if let drainTask {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await drainTask.value }
                group.addTask { try? await Task.sleep(for: .milliseconds(250)) }
                _ = await group.next()
                drainTask.cancel()
                group.cancelAll()
            }
        }
    }

    public func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        await cancelPendingDriveMount(accountID: accountID, sessionName: sessionName)

        let key = "\(accountID)::\(sessionName)"
        driveMountGenerationByKey[key, default: 0] &+= 1
        let generation = driveMountGenerationByKey[key] ?? 1

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        if Task.isCancelled || driveMountGenerationByKey[key] != generation { throw ComputeBackendError.cancelled }

        let process: StreamingProcessSession
        do {
            process = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: cliPythonURL,
                arguments: ["-c", ColabPythonBridgeScripts.driveMountBridge, "--config", stateFileURL.path, "-s", sessionName, "--mount-path", "/content/drive", "--timeout", "120", "--account-id", accountID],
                environment: env, enableStdin: true, timeout: .seconds(150), abortOnNonInteractiveOAuthPrompt: true
            ), inspector: processInspector)
        } catch { throw ComputeBackendError.toolchainMissing }
        inFlightDriveSessions[key] = process
        defer { if inFlightDriveSessions[key]?.pid == process.pid { inFlightDriveSessions.removeValue(forKey: key) } }

        let collector = DriveMountEventCollector()
        let stderrTail = TunnelLifecycleCollector()
        let drainTask = Task {
            for await event in process.events {
                switch event {
                case .stdoutLine(let line): collector.handleStdoutLine(line)
                case .stderrLine(let line): stderrTail.appendStderr(line)
                case .exited(let res): collector.markExited(res)
                }
            }
        }

        let outcome: DriveMountEventCollector.DriveChallengeOutcome
        do {
            outcome = try await collector.waitForChallenge(timeout: driveChallengeTimeout)
        } catch {
            await Self.gracefulCancelDriveSession(process, drainTask: drainTask)
            if driveMountGenerationByKey[key] != generation || Task.isCancelled { throw ComputeBackendError.cancelled }
            let snap = collector.snapshot()
            let errDetail = Self.sanitizeDiagnosticDetail(stderrTail.joinedStderr(), homeDirectory: homeDirectoryURL, maxCharacters: 400)
            let codeSummary = snap.errorCode ?? snap.errorType ?? "challenge_timeout"
            let statusPart = snap.httpStatus.map { " http=\($0)" } ?? ""
            let stderrPart = errDetail.map { " | \($0)" } ?? ""
            logCenter?.warning(category: logCategory, source: "Compute", "Drive mount auth request failed (session=\(sessionName), code=\(codeSummary), type=\(snap.errorType ?? "none")\(statusPart))\(stderrPart)")
            if let backendErr = error as? ComputeBackendError {
                if backendErr == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
                throw backendErr
            }
            throw ComputeBackendError.driveMountUnverified
        }
        if Task.isCancelled || driveMountGenerationByKey[key] != generation {
            await Self.gracefulCancelDriveSession(process, drainTask: drainTask)
            throw ComputeBackendError.cancelled
        }

        switch outcome {
        case .authURL(let url):
            pendingDriveMounts[key] = PendingDriveMountEntry(session: process, collector: collector, stderrTail: stderrTail, drainTask: drainTask, completedImmediately: false, driveCheck: nil)
            return ComputeDriveMountChallenge(authorizationURL: url, expiresAt: Date().addingTimeInterval(120))
        case .completedImmediately(let inlineCheck):
            pendingDriveMounts[key] = PendingDriveMountEntry(session: process, collector: collector, stderrTail: stderrTail, drainTask: drainTask, completedImmediately: true, driveCheck: inlineCheck)
            return ComputeDriveMountChallenge(
                authorizationURL: nil,
                expiresAt: Date().addingTimeInterval(120),
                completedImmediately: true,
                immediateResult: inlineCheck
            )
        }
    }

    public func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }

        let key = "\(accountID)::\(sessionName)"
        if let pending = pendingDriveMounts.removeValue(forKey: key) {
            if !pending.completedImmediately {
                do { try pending.session.writeStdinLine("continue") } catch {
                    await Self.gracefulCancelDriveSession(pending.session, drainTask: pending.drainTask)
                    throw ComputeBackendError.driveMountUnverified
                }
            }
            let exitResult: StreamingProcessExitResult
            do {
                exitResult = try await ComputeInfraHelpers.waitForExit(pending.session, timeout: driveConfirmTimeout, timeoutError: { ComputeBackendError.driveMountUnverified })
            } catch {
                await Self.gracefulCancelDriveSession(pending.session, drainTask: pending.drainTask)
                if Task.isCancelled || error is CancellationError { throw ComputeBackendError.cancelled }
                throw ComputeBackendError.driveMountUnverified
            }
            await pending.drainTask.value
            let snap = pending.collector.snapshot()
            if exitResult.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
            if snap.cancelled || exitResult.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
            if snap.errorCode != nil || snap.httpStatus != nil || snap.errorType != nil || !snap.completed || exitResult.exitCode != 0 {
                let codeSummary = snap.errorCode ?? snap.errorType ?? "exit_\(exitResult.exitCode)"
                let statusPart = snap.httpStatus.map { " http=\($0)" } ?? ""
                let errDetail = Self.sanitizeDiagnosticDetail(pending.stderrTail.joinedStderr(), homeDirectory: homeDirectoryURL, maxCharacters: 400)
                let stderrPart = errDetail.map { " | \($0)" } ?? ""
                logCenter?.warning(category: logCategory, source: "Compute", "Drive mount verification failed (session=\(sessionName), code=\(codeSummary), type=\(snap.errorType ?? "none"), exit=\(exitResult.exitCode)\(statusPart))\(stderrPart)")
                let mapped = DriveMountEventCollector.mapDriveError(code: snap.errorCode, type: snap.errorType, httpStatus: snap.httpStatus)
                switch mapped {
                case .oauthAuthorizationRequired: await slotCoordinator.invalidateActiveSlotVerification(); throw mapped
                case .keyringUnavailable, .sessionLost404, .proxyOffline, .cancelled: throw mapped
                default: return ComputeDriveMountResult(isMounted: false, mountPoint: nil, verifiedViaProcMounts: false, hasMyDriveDirectory: false)
                }
            }
            if let inlineCheck = snap.driveCheck ?? pending.driveCheck { return inlineCheck }
        }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        let verifyScript = ColabPythonBridgeScripts.verifyFuseDriveMountScript(mountPoint: "/content/drive")
        let checkResult = try await runGuardedColabExec(
            accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
            sessionName: sessionName, operation: "drive_verify", environment: env, timeout: guardedExecTimeout, stdinPayload: verifyScript
        )
        if checkResult.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if checkResult.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: checkResult.exit.exitCode, combinedLower: "\(checkResult.stdout)\n\(checkResult.stderr)".lowercased()) {
            throw guardErr
        }
        if checkResult.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "drive_verify", stdout: checkResult.stdout, stderr: checkResult.stderr, proxyConfig: proxyConfig)
        }
        if checkResult.stdout.contains("HIMALAYA_DRIVE_CHECK:") { return Self.parseDriveVerificationResult(stdout: checkResult.stdout) }
        if checkResult.exit.exitCode != 0 { throw ColabSlotCoordinator.mapCLIError(stdout: checkResult.stdout, stderr: checkResult.stderr, exitCode: checkResult.exit.exitCode) }
        return Self.parseDriveVerificationResult(stdout: checkResult.stdout)
    }

    public func cancelPendingDriveMount(accountID: String, sessionName: String) async {
        let key = "\(accountID)::\(sessionName)"
        driveMountGenerationByKey[key, default: 0] &+= 1
        if let inFlight = inFlightDriveSessions.removeValue(forKey: key) {
            await Self.gracefulCancelDriveSession(inFlight, drainTask: nil)
        }
        guard let pending = pendingDriveMounts.removeValue(forKey: key) else { return }
        pending.collector.cancelPendingWaiter(with: .cancelled, markTaskCancelled: true)
        await Self.gracefulCancelDriveSession(pending.session, drainTask: pending.drainTask, graceDuration: .seconds(2))
    }

    // MARK: - Remote Workload Bootstrap, Watchdog & Kernel Heartbeat

    @discardableResult
    public func bootstrapWorkload(
        accountID: String,
        sessionName: String,
        config: ComputeDraftConfig,
        maxRunMinutesOverride: Int? = nil,
        preserveWatchdogDeadline: Bool = false,
        onProgress: @Sendable (ComputeWorkloadProgress) -> Void
    ) async throws -> RemoteWorkloadSnapshot? {
        let historyFileURL: URL
        do { historyFileURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: homeDirectoryURL, sessionName: sessionName) }
        catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }

        let extraLlamaArgs: [String]
        do {
            extraLlamaArgs = try ColabLlamaArgsSanitizer.tokenize(config.extraLlamaArgs)
        } catch {
            throw ComputeBackendError.backendFailure(code: "invalid_extra_llama_args")
        }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        var injectedEnv: [String: String] = [:]
        if let hf = try? secretStore.token(for: .huggingFaceToken), !hf.isEmpty { injectedEnv["HF_TOKEN"] = hf }
        let secretValues = Array(injectedEnv.values)
        let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["HF_TOKEN"], injectedEnv: injectedEnv)
        // `<= 0` means "no max-run limit" (ComputeGuardsConfig.unlimitedMaxRunMinutes); finite values keep the 15 min floor.
        let maxRunMinutes = maxRunMinutesOverride.map { $0 <= 0 ? ComputeGuardsConfig.unlimitedMaxRunMinutes : max(15, min($0, ComputeGuardsConfig.maxRunMinutesLimit)) }
            ?? min(Self.readPersistedMaxRunMinutes(historyFileURL: paths.computeHistoryFileURL), ComputeGuardsConfig.maxRunMinutesLimit)
        let vramKey = Self.vramSessionKey(accountID: accountID, sessionName: sessionName)
        let swapdScript = Self.buildRemoteWorkloadScript(
            prelude: "_himalaya_env = {}", config: config, maxRunMinutes: maxRunMinutes,
            measuredVRAMGB: measuredVRAMGBBySession[vramKey], preserveWatchdogDeadline: preserveWatchdogDeadline
        )
        let launcherScript = Self.buildDetachedSwapLauncherScript(prelude: prelude, swapdScript: swapdScript, extraLlamaArgs: extraLlamaArgs)
        let proxyGuardURL = try ensureProxyGuardScriptOnDisk()

        onProgress(ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.05))
        let (progressStream, progressCont) = AsyncStream.makeStream(of: ComputeWorkloadProgress.self)
        let coord = slotCoordinator, lc = logCenter, cat = logCategory
        let launchTask = Task<Int?, any Error> {
            defer { progressCont.finish() }
            return try await ColabHistoryRedactor.withGuaranteedRedaction(historyFileURL: historyFileURL, secrets: secretValues) {
                let stateFileURL = try await coord.ensureAccountExistsAndStateFileURL(accountID: accountID)
                let out = try await Self.runStreamingCommand(
                    executable: cliPythonURL,
                    arguments: [proxyGuardURL.path, "--himalaya-account-id", accountID, "--config", stateFileURL.path, "exec", "-s", sessionName, "--timeout", "30"],
                    environment: env, timeout: .seconds(45), abortOnNonInteractiveOAuthPrompt: true, stdinPayload: launcherScript,
                    onStdoutLine: { line in
                        if let p = Self.parseWorkloadProgress(from: line) { progressCont.yield(p) }
                        else if let v = Self.parseMeasuredVRAMGB(stdout: line) {
                            progressCont.yield(ComputeWorkloadProgress(stage: .installingWatchdog, fractionCompleted: 0.06, measuredVRAMGB: v))
                        }
                    }
                )
                if out.exit.oauthPromptDetected { await coord.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
                if out.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
                if let guardErr = Self.classifyProxyGuardExit(exitCode: out.exit.exitCode, combinedLower: "\(out.stdout)\n\(out.stderr)".lowercased()) {
                    throw guardErr
                }
                if out.exit.timedOut { throw ComputeBackendError.backendFailure(code: "workload_bootstrap_timeout") }
                let hasRemoteErr = Self.parseStructuredWorkloadError(stdout: out.stdout, stderr: out.stderr, extraSecrets: secretValues) != nil
                    || Self.hasRemoteExecutionErrorOutput(stdout: out.stdout, stderr: out.stderr)
                guard out.exit.exitCode == 0 && !hasRemoteErr else {
                    lc?.warning(category: cat, source: "Compute", Self.formatCLIErrorLog(command: "colab exec (bootstrap)", exitCode: out.exit.exitCode, stdout: out.stdout, stderr: out.stderr))
                    let mapped = Self.classifyBootstrapFailure(stdout: out.stdout, stderr: out.stderr, exitCode: out.exit.exitCode, extraSecrets: secretValues)
                    if mapped == .oauthAuthorizationRequired { await coord.invalidateActiveSlotVerification() }
                    throw mapped
                }
                return Self.parseSwapdLaunchedEpoch(stdout: out.stdout)
            }
        }

        var sawOldServerStopped = false
        await withTaskCancellationHandler {
            for await update in progressStream {
                if let vram = update.measuredVRAMGB { measuredVRAMGBBySession[vramKey] = vram }
                if update.oldServerStopped { sawOldServerStopped = true }
                onProgress((sawOldServerStopped && !update.oldServerStopped)
                    ? ComputeWorkloadProgress(stage: update.stage, fractionCompleted: update.fractionCompleted, downloadedGB: update.downloadedGB, totalGB: update.totalGB, measuredVRAMGB: update.measuredVRAMGB, oldServerStopped: true)
                    : update)
            }
        } onCancel: { launchTask.cancel() }

        let launchedEpoch = try await launchTask.value
        var finalReadySnapshot: RemoteWorkloadSnapshot? = nil

        // Detached mode: poll `/tmp/himalaya/workload.json` with short execs & no-progress idle timeout (frees Jupyter queue).
        if let launchedEpoch {
            var lastProgressAt = ContinuousClock.now
            var lastSignature = ""
            while true {
                if Task.isCancelled {
                    if !isAppTerminating {
                        try? await requestCancelRemoteSwap(accountID: accountID, endpoint: "", sessionName: sessionName)
                    }
                    throw ComputeBackendError.cancelled
                }
                if ContinuousClock.now - lastProgressAt >= workloadIdleTimeout {
                    if !isAppTerminating {
                        try? await requestCancelRemoteSwap(accountID: accountID, endpoint: "", sessionName: sessionName)
                    }
                    throw ComputeBackendError.backendFailure(code: "workload_bootstrap_idle_timeout")
                }

                let snapshot: RemoteWorkloadSnapshot?
                do {
                    snapshot = try await reconcileRemoteWorkload(accountID: accountID, endpoint: "", sessionName: sessionName)
                } catch let err as ComputeBackendError {
                    switch err {
                    case .cancelled:
                        if !isAppTerminating {
                            try? await requestCancelRemoteSwap(accountID: accountID, endpoint: "", sessionName: sessionName)
                        }
                        throw err
                    case .oauthAuthorizationRequired, .keyringUnavailable, .proxyGuardBlockedAssign, .sessionLost404:
                        throw err
                    default:
                        // Transient poll error: keep waiting within idle budget without killing healthy remote swapd.
                        snapshot = nil
                    }
                }

                if let snap = snapshot {
                    if let vram = snap.measuredVRAMGB ?? snap.serving?.measuredVRAMGB {
                        measuredVRAMGBBySession[vramKey] = vram
                    }
                    if snap.oldServerStopped { sawOldServerStopped = true }
                    if snap.epoch > launchedEpoch {
                        throw ComputeBackendError.cancelled
                    }
                    if snap.epoch == launchedEpoch {
                        let sig = "\(snap.phase)|\(snap.stage ?? "")|\(String(format: "%.3f", snap.progress))|\(snap.downloadedGB.map { String(format: "%.3f", $0) } ?? "")|\(snap.oldServerStopped)"
                        if sig != lastSignature {
                            lastSignature = sig
                            lastProgressAt = ContinuousClock.now
                            let stage = snap.stage.flatMap(ComputeWorkloadStage.init(rawValue:)) ?? Self.stageForSwapPhase(snap.phase)
                            onProgress(ComputeWorkloadProgress(
                                stage: stage,
                                fractionCompleted: snap.progress,
                                downloadedGB: snap.downloadedGB,
                                totalGB: snap.totalGB,
                                measuredVRAMGB: snap.measuredVRAMGB ?? snap.serving?.measuredVRAMGB,
                                oldServerStopped: sawOldServerStopped || snap.oldServerStopped
                            ))
                        }
                        if snap.phase == "ready" {
                            finalReadySnapshot = snap
                            break
                        }
                        if snap.phase == "cancelled" {
                            throw ComputeBackendError.cancelled
                        }
                        if snap.phase == "failed" {
                            let rawErr = snap.error ?? "workload_failed"
                            let sanitizedErr = Self.sanitizeDiagnosticDetail(
                                rawErr,
                                homeDirectory: homeDirectoryURL,
                                extraSecrets: secretValues,
                                maxCharacters: 600
                            ) ?? "workload_failed"
                            let code = snap.rolledBack ? "\(sanitizedErr) | rolled_back=true" : sanitizedErr
                            throw ComputeBackendError.backendFailure(code: code)
                        }
                    }
                }

                do { try await Task.sleep(for: workloadPollInterval) }
                catch {
                    if !isAppTerminating {
                        try? await requestCancelRemoteSwap(accountID: accountID, endpoint: "", sessionName: sessionName)
                    }
                    throw ComputeBackendError.cancelled
                }
            }
        }

        onProgress(ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: sawOldServerStopped))
        return finalReadySnapshot
    }

    /// Reads authoritative remote `/tmp/himalaya/workload.json` + live PID/health verification in a fast (<1s) guarded exec.
    public func reconcileRemoteWorkload(accountID: String, endpoint: String, sessionName: String) async throws -> RemoteWorkloadSnapshot? {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        if !endpoint.isEmpty, lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)

        let res = try await runGuardedColabExec(
            accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
            sessionName: sessionName, operation: "workload_reconcile", extraExecArguments: ["--timeout", "15"],
            environment: env, timeout: min(guardedExecTimeout, .seconds(20)),
            stdinPayload: Self.remoteWorkloadReconcileScript
        )
        if res.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if res.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: res.exit.exitCode, combinedLower: "\(res.stdout)\n\(res.stderr)".lowercased()) {
            throw guardErr
        }
        if res.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "workload_reconcile", stdout: res.stdout, stderr: res.stderr, proxyConfig: proxyConfig)
        }
        guard res.exit.exitCode == 0 else {
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        return Self.parseRemoteWorkloadSnapshot(stdout: res.stdout)
    }

    /// Signals remote `swapd.py` to cancel cleanly at its next boundary by writing `/tmp/himalaya/swap.cancel`.
    /// Runs inside an uncancelled bounded `Task` (8s) guarded by `!isAppTerminating` so cancellation of
    /// `bootstrapWorkload` / hot-swap downloads actually delivers `/tmp/himalaya/swap.cancel` to the VM.
    public func requestCancelRemoteSwap(accountID: String, endpoint: String, sessionName: String) async throws {
        guard !isAppTerminating else { return }
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        try await Task<Void, any Error> {
            guard !self.isAppTerminating else { return }
            let proxyConfig = self.proxyConfigProvider()
            let (_, cliPythonURL, certifiBundlePath) = try await self.resolveValidatedToolchain(for: proxyConfig)
            let env = try self.makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
            let stateFileURL = try await self.slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
            guard !self.isAppTerminating else { return }

            let res = try await self.runGuardedColabExec(
                accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
                sessionName: sessionName, operation: "swap_cancel", extraExecArguments: ["--timeout", "6"],
                environment: env, timeout: min(self.guardedExecTimeout, .seconds(8)),
                stdinPayload: Self.remoteSwapCancelScript
            )
            if res.exit.oauthPromptDetected { await self.slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
            if res.exit.cancelled { throw ComputeBackendError.cancelled }
            if let guardErr = Self.classifyProxyGuardExit(exitCode: res.exit.exitCode, combinedLower: "\(res.stdout)\n\(res.stderr)".lowercased()) {
                throw guardErr
            }
            if res.exit.timedOut {
                throw Self.classifyGuardedExecTimeout(operation: "swap_cancel", stdout: res.stdout, stderr: res.stderr, proxyConfig: proxyConfig)
            }
            if res.exit.exitCode != 0 {
                throw ColabSlotCoordinator.mapCLIError(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
            }
        }.value
    }

    private static func stageForSwapPhase(_ phase: String) -> ComputeWorkloadStage {
        switch phase {
        case "downloading": return .pullingModel
        case "stopping_old", "starting": return .startingServer
        case "health_checking", "ready": return .healthChecking
        default: return .installingWatchdog
        }
    }

    static func parseSwapdLaunchedEpoch(stdout: String) -> Int? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_SWAPD_LAUNCHED:"),
                  let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let epoch = (obj["epoch"] as? NSNumber)?.intValue, epoch > 0 else { continue }
            return epoch
        }
        return nil
    }

    static func parseRemoteWorkloadSnapshot(stdout: String) -> RemoteWorkloadSnapshot? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_WORKLOAD_STATE:"),
                  let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if (obj["absent"] as? Bool) == true { return nil }
            return RemoteWorkloadSnapshot.parse(fromJSONObject: obj)
        }
        return nil
    }

    static let remoteWorkloadReconcileScript: String = #"""
import json, os, socket, urllib.request
STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
PROC_ROOT = os.environ.get("HIMALAYA_PROC_ROOT", "/proc")
WL_PATH = os.path.join(STATE_DIR, "workload.json")
def _read_st(pid):
    try:
        raw = open(f"{PROC_ROOT}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
        rp = raw.rfind(")")
        if rp >= 0:
            fs = raw[rp + 2:].split()
            if len(fs) > 19: return fs[19]
    except OSError: pass
    return None
def _is_alive(pid, expected_st=None):
    if not isinstance(pid, int) or pid <= 1: return False
    try:
        raw = open(f"{PROC_ROOT}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
        rp = raw.rfind(")")
        if rp >= 0:
            fs = raw[rp + 2:].split()
            if fs and fs[0] == "Z": return False
            if expected_st and len(fs) > 19 and fs[19] != str(expected_st): return False
    except OSError: pass
    try: os.kill(pid, 0); return True
    except PermissionError: return True
    except OSError: return False
if not os.path.isfile(WL_PATH):
    print('HIMALAYA_WORKLOAD_STATE:{"absent":true}', flush=True)
else:
    data = json.load(open(WL_PATH, "r", encoding="utf-8"))
    srv = data.get("serving") if isinstance(data.get("serving"), dict) else None
    alive = _is_alive(srv.get("pid"), srv.get("starttime")) if srv else False
    healthy = False
    if alive and srv and isinstance(srv.get("port"), int) and srv["port"] > 0:
        port = int(srv["port"])
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1.5):
                if srv.get("recipe") == "llm":
                    with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=2.0) as r:
                        if r.status == 200:
                            alias = srv.get("alias")
                            if alias:
                                with urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/models", timeout=2.0) as mr:
                                    mj = json.loads(mr.read().decode("utf-8", errors="replace"))
                                    ids = [m.get("id") for m in (mj.get("data") or []) if isinstance(m, dict)]
                                    healthy = (alias in ids) if ids else True
                            else:
                                healthy = True
                else:
                    healthy = True
        except Exception:
            healthy = False
    data["is_process_alive"] = alive
    data["is_healthy"] = healthy
    print("HIMALAYA_WORKLOAD_STATE:" + json.dumps(data, separators=(",", ":")), flush=True)
"""#

    static let remoteSwapCancelScript: String = #"""
import fcntl, json, os
STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
os.makedirs(STATE_DIR, exist_ok=True)
EPOCH_FILE = os.path.join(STATE_DIR, "swap.epoch")
CANCEL_FILE = os.path.join(STATE_DIR, "swap.cancel")
META_LOCK = os.path.join(STATE_DIR, "epoch.lock")
with open(META_LOCK, "a+", encoding="utf-8") as lfh:
    fcntl.flock(lfh.fileno(), fcntl.LOCK_EX)
    cur = 0
    if os.path.isfile(EPOCH_FILE):
        try: cur = int(open(EPOCH_FILE, "r", encoding="utf-8").read().strip())
        except Exception: cur = 0
    tmp = CANCEL_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8") as cfh:
        cfh.write(f"{cur}\n"); cfh.flush(); os.fsync(cfh.fileno())
    os.replace(tmp, CANCEL_FILE)
print("HIMALAYA_SWAP_CANCELLED:" + json.dumps({"epoch": cur}, separators=(",", ":")), flush=True)
"""#

    static func buildDetachedSwapLauncherScript(prelude: String, swapdScript: String, extraLlamaArgs: [String] = []) -> String {
        let b64 = Data(swapdScript.utf8).base64EncodedString()
        let extraArgsData = (try? JSONSerialization.data(withJSONObject: extraLlamaArgs, options: [])) ?? Data("[]".utf8)
        let extraArgsB64 = extraArgsData.base64EncodedString()
        return """
        \(prelude)
        import base64, fcntl, json, os, subprocess, sys
        STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
        LOGS_DIR = os.path.join(STATE_DIR, "logs")
        os.makedirs(LOGS_DIR, exist_ok=True)
        os.chmod(STATE_DIR, 0o700)
        EPOCH_FILE = os.path.join(STATE_DIR, "swap.epoch")
        META_LOCK = os.path.join(STATE_DIR, "epoch.lock")
        SWAPD_FILE = os.path.join(STATE_DIR, "swapd.py")
        SWAPD_PID_FILE = os.path.join(STATE_DIR, "swapd.pid")
        with open(META_LOCK, "a+", encoding="utf-8") as _lfh:
            fcntl.flock(_lfh.fileno(), fcntl.LOCK_EX)
            _cur = 0
            if os.path.isfile(EPOCH_FILE):
                try: _cur = int(open(EPOCH_FILE, "r", encoding="utf-8").read().strip())
                except Exception: _cur = 0
            _epoch = _cur + 1
            _etmp = EPOCH_FILE + ".tmp"
            with open(_etmp, "w", encoding="utf-8") as _efh:
                _efh.write(f"{_epoch}\\n"); _efh.flush(); os.fsync(_efh.fileno())
            os.replace(_etmp, EPOCH_FILE)
            _stmp = SWAPD_FILE + f".tmp.{_epoch}"
            with open(_stmp, "wb") as _sfh:
                _sfh.write(base64.b64decode("\(b64)")); _sfh.flush(); os.fsync(_sfh.fileno())
            os.chmod(_stmp, 0o700)
            os.replace(_stmp, SWAPD_FILE)
        try:
            _old_logs = sorted(
                (os.path.join(LOGS_DIR, _n) for _n in os.listdir(LOGS_DIR) if _n.endswith(".log")),
                key=lambda _p: os.path.getmtime(_p)
            )
            for _stale_log in _old_logs[:-24]:
                try: os.remove(_stale_log)
                except OSError: pass
        except OSError: pass
        _env_payload = dict(_himalaya_env)
        _env_payload["EXTRA_LLAMA_ARGS"] = json.loads(base64.b64decode("\(extraArgsB64)").decode("utf-8"))
        _env_path = os.path.join(STATE_DIR, f".env.{_epoch}.json")
        _fd = os.open(_env_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(_fd, "w", encoding="utf-8") as _efh:
            json.dump(_env_payload, _efh)
            _efh.flush(); os.fsync(_efh.fileno())
        _dlog = os.path.join(LOGS_DIR, f"swapd-epoch-{_epoch}.log")
        try:
            with open(_dlog, "a", encoding="utf-8") as _dlfh:
                _proc = subprocess.Popen(
                    [sys.executable, SWAPD_FILE, "--daemon", "--epoch", str(_epoch), "--env-file", _env_path],
                    stdin=subprocess.DEVNULL, stdout=_dlfh, stderr=subprocess.STDOUT, start_new_session=True
                )
        except BaseException:
            try: os.remove(_env_path)
            except OSError: pass
            raise
        try:
            _ptmp = SWAPD_PID_FILE + f".tmp.{_epoch}"
            with open(_ptmp, "w", encoding="utf-8") as _pfh:
                _pfh.write(f"{_proc.pid}\\n"); _pfh.flush(); os.fsync(_pfh.fileno())
            os.replace(_ptmp, SWAPD_PID_FILE)
        except OSError: pass
        print("HIMALAYA_SWAPD_LAUNCHED:" + json.dumps({"epoch": _epoch, "pid": _proc.pid}, separators=(",", ":")), flush=True)
        """
    }

    public func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        let clamped = max(60, min(additionalSeconds, 43_200))
        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        let script = """
        import json, os, time
        dp, hp, cp = "/tmp/himalaya-watchdog.deadline", "/tmp/himalaya-heartbeat", "/tmp/himalaya-watchdog.json"
        now = time.time()
        try: wcfg = json.load(open(cp, "r", encoding="utf-8")) if os.path.isfile(cp) else None
        except Exception: wcfg = None
        unlimited = isinstance(wcfg, dict) and (bool(wcfg.get("unlimited")) or (wcfg.get("deadline_epoch") is None and not os.path.isfile(dp)))
        try: open(hp, "w", encoding="utf-8").write(f"{now:.2f}\\n")
        except Exception: pass
        if unlimited:
            print("HIMALAYA_WATCHDOG_DEADLINE:none")
        else:
            try: cur = float(open(dp, "r", encoding="utf-8").read().strip())
            except Exception: cur = now
            upd = max(cur, now) + \(clamped)
            open(dp, "w", encoding="utf-8").write(f"{upd:.2f}\\n")
            try:
                cfg = wcfg if isinstance(wcfg, dict) else {}
                cfg["deadline_epoch"] = upd
                cfg["unlimited"] = False
                with open(cp + ".tmp", "w", encoding="utf-8") as cfh:
                    json.dump(cfg, cfh, separators=(",", ":"), sort_keys=True)
                    cfh.flush(); os.fsync(cfh.fileno())
                os.replace(cp + ".tmp", cp)
            except Exception: pass
            print(f"HIMALAYA_WATCHDOG_DEADLINE:{upd:.2f}")
        """
        let res = try await runGuardedColabExec(
            accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
            sessionName: sessionName, operation: "watchdog_extend", environment: env, timeout: min(guardedExecTimeout, .seconds(20)), stdinPayload: script
        )
        if res.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if res.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: res.exit.exitCode, combinedLower: "\(res.stdout)\n\(res.stderr)".lowercased()) {
            throw guardErr
        }
        if res.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "watchdog_extend", stdout: res.stdout, stderr: res.stderr, proxyConfig: proxyConfig)
        }
        guard res.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab exec (watchdog)", exitCode: res.exit.exitCode, stdout: res.stdout, stderr: res.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        if Self.hasRemoteExecutionErrorOutput(stdout: res.stdout, stderr: res.stderr) {
            throw Self.classifyBootstrapFailure(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
        }
    }

    public func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult {
        guard Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        guard !lockedShutdownEndpoints.contains(endpoint) else { throw ComputeBackendError.cancelled }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        if Task.isCancelled || lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }

        // Phase 1: NEVER hold `withAccountStateLock` across network `colab exec` (prevents 20s state lock starvation).
        let result = try await runGuardedColabExec(
            accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
            sessionName: sessionName, operation: "kernel_heartbeat", extraExecArguments: ["--timeout", "15"],
            environment: env, timeout: min(guardedExecTimeout, .seconds(20)), stdinPayload: ColabPythonBridgeScripts.kernelHeartbeatPayload
        )
        if result.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if result.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        let lower = "\(result.stdout)\n\(result.stderr)".lowercased()
        if let guardErr = Self.classifyProxyGuardExit(exitCode: result.exit.exitCode, combinedLower: lower) {
            throw guardErr
        }
        if result.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "kernel_heartbeat", stdout: result.stdout, stderr: result.stderr, proxyConfig: proxyConfig)
        }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab exec (kernel heartbeat)", exitCode: result.exit.exitCode, stdout: result.stdout, stderr: result.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: result.stdout, stderr: result.stderr, exitCode: result.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        guard result.stdout.contains("HIMALAYA_KERNEL_HEARTBEAT_OK") else { throw ComputeBackendError.backendFailure(code: "kernel_heartbeat_unverified") }
        return ComputeKernelHeartbeatResult(endpoint: endpoint, timestamp: Date())
    }

    /// Mode A single-round-trip atomic shuttle lease claim/park/inspect + 5-in-1 remote truth snapshot.
    /// Executes 100% through `runGuardedColabExec` (`proxy_guard.py --himalaya-account-id`, zero `Client.assign`).
    public func claimOrInspectRemoteShuttle(
        accountID: String,
        sessionName: String,
        mode: ColabShuttleClaimMode,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?,
        handoffGraceSeconds: Int?
    ) async throws -> RemoteShuttleTruthSnapshot {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)

        let script = ColabPythonBridgeScripts.remoteShuttleClaimOrInspectScript(
            mode: mode,
            device: device,
            expectedEpoch: expectedEpoch,
            handoffGraceSeconds: handoffGraceSeconds
        )
        let res = try await runGuardedColabExec(
            accountID: accountID,
            cliPythonURL: cliPythonURL,
            stateFileURL: stateFileURL,
            sessionName: sessionName,
            operation: "shuttle_\(mode.rawValue)",
            extraExecArguments: ["--timeout", "15"],
            environment: env,
            timeout: guardedExecTimeout,
            stdinPayload: script
        )
        if res.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if res.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: res.exit.exitCode, combinedLower: "\(res.stdout)\n\(res.stderr)".lowercased()) {
            throw guardErr
        }
        if res.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "shuttle_\(mode.rawValue)", stdout: res.stdout, stderr: res.stderr, proxyConfig: proxyConfig)
        }
        guard res.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab exec (shuttle \(mode.rawValue))", exitCode: res.exit.exitCode, stdout: res.stdout, stderr: res.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        guard let snapshot = Self.parseRemoteShuttleTruthSnapshot(stdout: res.stdout) else {
            throw ComputeBackendError.backendFailure(code: "shuttle_truth_unparsed")
        }
        return snapshot
    }

    /// Lightweight kernel heartbeat through `proxy_guard.py` that simultaneously touches `/tmp/himalaya-heartbeat`
    /// and returns the current remote `RemoteOwnerLease` (if present) so parked/active Macs detect takeover immediately.
    public func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        if Task.isCancelled { throw ComputeBackendError.cancelled }

        let result = try await runGuardedColabExec(
            accountID: accountID,
            cliPythonURL: cliPythonURL,
            stateFileURL: stateFileURL,
            sessionName: sessionName,
            operation: "kernel_heartbeat_owner",
            extraExecArguments: ["--timeout", "15"],
            environment: env,
            timeout: min(guardedExecTimeout, .seconds(20)),
            stdinPayload: ColabPythonBridgeScripts.kernelHeartbeatPayload
        )
        if result.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if result.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        let lower = "\(result.stdout)\n\(result.stderr)".lowercased()
        if let guardErr = Self.classifyProxyGuardExit(exitCode: result.exit.exitCode, combinedLower: lower) {
            throw guardErr
        }
        if result.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "kernel_heartbeat_owner", stdout: result.stdout, stderr: result.stderr, proxyConfig: proxyConfig)
        }
        guard result.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab exec (kernel heartbeat owner)", exitCode: result.exit.exitCode, stdout: result.stdout, stderr: result.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: result.stdout, stderr: result.stderr, exitCode: result.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        guard result.stdout.contains("HIMALAYA_KERNEL_HEARTBEAT_OK") else { throw ComputeBackendError.backendFailure(code: "kernel_heartbeat_unverified") }
        return Self.parseRemoteOwnerLease(stdout: result.stdout)
    }

    /// Reaps orphaned remote `sshd` child session processes blocking Colab's single `/colab/ssh` slot (`HTTP 429`),
    /// after atomically verifying `owner.json` under `owner.lock` so another Mac's live shuttle session is never stolen.
    public func reapStaleRemoteSSHSessions(
        accountID: String,
        sessionName: String,
        endpoint: String,
        device: ColabDeviceIdentity,
        expectedEpoch: Int?
    ) async throws -> RemoteSSHReapResult {
        guard !isAppTerminating else { throw ComputeBackendError.cancelled }
        guard Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        do { try ColabHistoryRedactor.validateSessionName(sessionName) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        guard !lockedShutdownEndpoints.contains(endpoint) else { throw ComputeBackendError.cancelled }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        if Task.isCancelled || isAppTerminating || lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }

        let script = ColabPythonBridgeScripts.remoteReapStaleSSHSessionsScript(
            device: device,
            expectedEpoch: expectedEpoch
        )
        let res = try await runGuardedColabExec(
            accountID: accountID,
            cliPythonURL: cliPythonURL,
            stateFileURL: stateFileURL,
            sessionName: sessionName,
            operation: "ssh_reap",
            extraExecArguments: ["--timeout", "15"],
            environment: env,
            timeout: min(guardedExecTimeout, .seconds(20)),
            stdinPayload: script
        )
        if res.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if res.exit.cancelled || Task.isCancelled || isAppTerminating || lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: res.exit.exitCode, combinedLower: "\(res.stdout)\n\(res.stderr)".lowercased()) {
            throw guardErr
        }
        if res.exit.timedOut {
            throw Self.classifyGuardedExecTimeout(operation: "ssh_reap", stdout: res.stdout, stderr: res.stderr, proxyConfig: proxyConfig)
        }
        guard res.exit.exitCode == 0 else {
            logCLIErrorSummary(command: "colab exec (reap stale ssh)", exitCode: res.exit.exitCode, stdout: res.stdout, stderr: res.stderr)
            let mapped = ColabSlotCoordinator.mapCLIError(stdout: res.stdout, stderr: res.stderr, exitCode: res.exit.exitCode)
            if mapped == .oauthAuthorizationRequired { await slotCoordinator.invalidateActiveSlotVerification() }
            throw mapped
        }
        guard let parsed = RemoteSSHReapResult.parse(stdout: res.stdout) else {
            throw ComputeBackendError.backendFailure(code: "ssh_reap_unparsed")
        }
        return parsed
    }

    public static func parseRemoteShuttleTruthSnapshot(stdout: String) -> RemoteShuttleTruthSnapshot? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_SHUTTLE_TRUTH:"),
                  let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let snapshot = RemoteShuttleTruthSnapshot.parse(fromJSONData: data)
            else { continue }
            return snapshot
        }
        return nil
    }

    public static func parseRemoteOwnerLease(stdout: String) -> RemoteOwnerLease? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_OWNER_LEASE:"),
                  let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let lease = RemoteOwnerLease.parse(fromJSONObject: obj)
            else { continue }
            return lease
        }
        return nil
    }

    // MARK: - Guarded Incremental Artifact Sync (SSH ControlMaster Multiplexing + Compression)

    public func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult {
        guard Self.isValidEndpoint(request.endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        if let sn = request.sessionName {
            do { try ColabHistoryRedactor.validateSessionName(sn) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        }
        let remoteDir = request.remoteDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let localDirPath = request.localDirectoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard remoteDir.hasPrefix("/"), !remoteDir.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }),
              !localDirPath.isEmpty, !localDirPath.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else { throw ComputeBackendError.backendFailure(code: "invalid_artifact_sync_path") }
        guard !lockedShutdownEndpoints.contains(request.endpoint) else { throw ComputeBackendError.cancelled }

        let localRootURL = URL(fileURLWithPath: localDirPath, isDirectory: true)
        if FileManager.default.fileExists(atPath: localRootURL.path) {
            do { try AtomicFileStore.rejectIfSymlink(at: localRootURL) } catch { throw ComputeBackendError.backendFailure(code: "artifact_sync_local_symlink") }
        }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: request.accountID)
        await refreshLocalProxyTokenIfNearExpiry(
            accountID: request.accountID,
            sessionName: request.sessionName,
            endpoint: request.endpoint,
            stateFileURL: stateFileURL,
            cliPythonURL: cliPythonURL,
            environment: env
        )
        let proxyGuardURL = try ensureProxyGuardScriptOnDisk()
        if Task.isCancelled || lockedShutdownEndpoints.contains(request.endpoint) { throw ComputeBackendError.cancelled }

        let knownManifest = await Task.detached(priority: .utility) { Self.scanLocalArtifactManifest(rootURL: localRootURL) }.value
        if Task.isCancelled || lockedShutdownEndpoints.contains(request.endpoint) { throw ComputeBackendError.cancelled }

        let targetSessionArg = request.sessionName ?? request.endpoint
        let identityFilePath = Self.resolveSupportedSSHIdentityPath(homeDirectory: homeDirectoryURL)
        let rawProxyCommand = Self.buildProxyGuardCommand(cliPythonURL: cliPythonURL, proxyGuardURL: proxyGuardURL, accountID: request.accountID, stateFileURL: stateFileURL, targetSessionArg: targetSessionArg, identityFilePath: identityFilePath)
        let encodedRemoteScript = Data(ColabPythonBridgeScripts.remoteArtifactSyncScript.utf8).base64EncodedString()
        let remoteCommand = "python3 -c \"import base64;exec(base64.b64decode('\(encodedRemoteScript)').decode('utf-8'))\""

        let manifestData: Data
        do {
            manifestData = try JSONSerialization.data(withJSONObject: [
                "root": remoteDir, "known": knownManifest, "exclude_dirs": request.excludedDirectories,
                "max_file_bytes": request.maxFileBytes, "min_age_seconds": request.minFileAgeSeconds
            ], options: [])
        } catch { throw ComputeBackendError.backendFailure(code: "artifact_sync_manifest_encode_failed") }

        let liveControlPath: String? = {
            guard let cp = activeTunnels[request.endpoint]?.controlSocketPath,
                  FileManager.default.fileExists(atPath: cp) else { return nil }
            return cp
        }()

        // Attempt multiplexed sync over the live SSH ControlMaster socket first (~40-100ms, capped at 8s),
        // falling back gracefully to direct compressed SSH on exit_255, timeout, or .proxyOffline.
        var directTimeoutSeconds = request.timeoutSeconds
        if let ctrlPath = liveControlPath {
            let muxStart = ContinuousClock.now
            let muxTimeout = max(1, min(request.timeoutSeconds, 8))
            do {
                return try await executeArtifactSyncSSH(
                    request: request, remoteDir: remoteDir, localRootURL: localRootURL,
                    rawProxyCommand: rawProxyCommand, remoteCommand: remoteCommand,
                    identityFilePath: identityFilePath, env: env, manifestData: manifestData,
                    controlMaster: "no", controlPath: ctrlPath, timeoutSecondsOverride: muxTimeout
                )
            } catch let err as ComputeBackendError {
                let isMuxFailure: Bool = {
                    if err == .proxyOffline { return true }
                    if case .backendFailure(let code) = err, code == "artifact_sync_exit_255" { return true }
                    return false
                }()
                if isMuxFailure {
                    _ = Darwin.unlink(ctrlPath)
                    invalidatedTunnelEndpoints.insert(request.endpoint)
                    if var entry = activeTunnels[request.endpoint] {
                        entry.controlMasterInvalidated = true
                        activeTunnels[request.endpoint] = entry
                    }
                    logCenter?.warning(category: logCategory, source: "ComputeTunnel", "Detected dead SSH ControlMaster socket during artifact sync for \(request.endpoint); flagged tunnel for rebuild")
                    let elapsed = Int(Self.durationSeconds(ContinuousClock.now - muxStart).rounded(.down))
                    directTimeoutSeconds = max(1, request.timeoutSeconds - elapsed)
                } else { throw err }
            }
        }
        return try await executeArtifactSyncSSH(
            request: request, remoteDir: remoteDir, localRootURL: localRootURL,
            rawProxyCommand: rawProxyCommand, remoteCommand: remoteCommand,
            identityFilePath: identityFilePath, env: env, manifestData: manifestData,
            controlMaster: nil, controlPath: nil, timeoutSecondsOverride: directTimeoutSeconds
        )
    }

    private func executeArtifactSyncSSH(
        request: ComputeArtifactSyncRequest, remoteDir: String, localRootURL: URL,
        rawProxyCommand: String, remoteCommand: String, identityFilePath: String?,
        env: [String: String], manifestData: Data, controlMaster: String?, controlPath: String?,
        timeoutSecondsOverride: Int? = nil
    ) async throws -> ComputeArtifactSyncResult {
        let sshArgs: [String]
        do {
            sshArgs = try OpenSSHTunnelCommandBuilder.buildExecArguments(spec: OpenSSHExecSpec(
                proxyCommand: rawProxyCommand, remoteCommand: remoteCommand,
                identityFilePath: identityFilePath, sshExecutableURL: sshExecutableURL,
                controlMaster: controlMaster, controlPath: controlPath, compression: true
            ))
        } catch { throw ComputeBackendError.backendFailure(code: "invalid_ssh_sync_spec") }

        let session: StreamingProcessSession
        do {
            session = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
                executable: sshExecutableURL, arguments: sshArgs, environment: env, enableStdin: true,
                timeout: .seconds(timeoutSecondsOverride ?? request.timeoutSeconds), abortOnNonInteractiveOAuthPrompt: true
            ), inspector: processInspector)
        } catch { throw ComputeBackendError.toolchainMissing }

        let syncToken = UUID()
        activeArtifactSyncSessions[syncToken] = (endpoint: request.endpoint, session: session)
        defer { activeArtifactSyncSessions.removeValue(forKey: syncToken) }

        let stdinWriter = Task.detached(priority: .utility) {
            try? session.writeStdin(manifestData)
            session.closeStdin()
        }
        let receiver = ArtifactSyncFrameReceiver(localRootURL: localRootURL, maxFileBytes: request.maxFileBytes)
        var stderrLines: [String] = []
        var exitResult: StreamingProcessExitResult?

        do {
            try await withTaskCancellationHandler {
                for await event in session.events {
                    switch event {
                    case .stdoutLine(let line): try receiver.handleLine(line)
                    case .stderrLine(let line): if stderrLines.count < 120 { stderrLines.append(line) }
                    case .exited(let exit): exitResult = exit
                    }
                }
            } onCancel: { session.terminate(gracePeriodMs: 200) }
        } catch {
            session.terminate(gracePeriodMs: 200); stdinWriter.cancel(); receiver.cleanupActiveTempFile()
            throw Task.isCancelled ? ComputeBackendError.cancelled : error
        }
        stdinWriter.cancel(); receiver.cleanupActiveTempFile()

        let finalExit: StreamingProcessExitResult
        if let exitResult { finalExit = exitResult } else { finalExit = await session.waitUntilExited() }
        let stderrText = stderrLines.joined(separator: "\n")
        if finalExit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if finalExit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        let lowerStderr = stderrText.lowercased()
        if let guardErr = Self.classifyProxyGuardExit(exitCode: finalExit.exitCode, combinedLower: lowerStderr) {
            throw guardErr
        }
        if finalExit.timedOut { throw ComputeBackendError.proxyOffline }
        guard finalExit.exitCode == 0 else {
            logCLIErrorSummary(command: "ssh artifact sync", exitCode: finalExit.exitCode, stdout: "", stderr: stderrText)
            if ComputeInfraHelpers.matchesContextualColab404(lowerStderr) { throw ComputeBackendError.sessionLost404 }
            if ComputeInfraHelpers.matchesHTTPStatusCode(lowerStderr, code: "429") || lowerStderr.contains("too many requests") || lowerStderr.contains("rate limit") { throw ComputeBackendError.sshConcurrencyLimit429 }
            throw ComputeBackendError.backendFailure(code: "artifact_sync_exit_\(finalExit.exitCode)")
        }
        guard let summary = receiver.summary, summary.ok else { throw ComputeBackendError.backendFailure(code: "artifact_sync_unverified") }
        return ComputeArtifactSyncResult(
            remoteDirectory: remoteDir, localDirectoryPath: localRootURL.path,
            scannedFiles: summary.scanned, downloadedFiles: receiver.committedFilesCount,
            skippedUpToDateFiles: summary.skipped, skippedActiveFiles: summary.skippedActive,
            skippedOversizeFiles: summary.skippedOversize, downloadedBytes: receiver.committedBytesCount,
            remoteDirectoryMissing: summary.missingRoot, completedAt: Date()
        )
    }

    // MARK: - Hardened Local SSH Tunnel (FD-3 Guard + ControlMaster + `proxy_guard.py`)

    internal static func makeControlSocketPath(
        homeDirectory: URL,
        endpoint: String,
        generation: UInt64? = nil,
        baseDirectory: String = "/tmp"
    ) -> String? {
        let uid = Darwin.getuid()
        let dirPath = "\(baseDirectory)/hm-\(uid)"
        if Darwin.mkdir(dirPath, 0o700) != 0, errno != EEXIST { return nil }
        var st = stat()
        guard Darwin.lstat(dirPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == uid else { return nil }
        if (st.st_mode & 0o777) != 0o700, Darwin.chmod(dirPath, 0o700) != 0 { return nil }
        let hash = SHA256.hash(data: Data("\(homeDirectory.path)|\(endpoint)".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let suffix = generation.map { "-\($0)" } ?? ""
        let path = "\(dirPath)/hc-\(hash)\(suffix).sock"
        return path.utf8.count < 95 ? path : nil
    }

    private static func buildProxyGuardCommand(cliPythonURL: URL, proxyGuardURL: URL, accountID: String, stateFileURL: URL, targetSessionArg: String, identityFilePath: String?) -> String {
        var parts = [
            posixShellQuote(cliPythonURL.path), posixShellQuote(proxyGuardURL.path),
            "--himalaya-account-id", posixShellQuote(accountID),
            "--config", posixShellQuote(stateFileURL.path),
            "ssh", "--proxy-mode", "-s", posixShellQuote(targetSessionArg)
        ]
        if let id = identityFilePath, !id.isEmpty { parts.append(contentsOf: ["-i", posixShellQuote(id)]) }
        return parts.joined(separator: " ")
    }

    public func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
        guard Self.isValidEndpoint(endpoint) else { throw ComputeBackendError.backendFailure(code: "invalid_endpoint") }
        if let sn = sessionName {
            do { try ColabHistoryRedactor.validateSessionName(sn) } catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        }
        guard !lockedShutdownEndpoints.contains(endpoint) else { throw ComputeBackendError.cancelled }
        guard ComputeDraftConfig.validatePort(localPort) == nil else { throw ComputeBackendError.localPortInUse(localPort) }
        guard ComputeDraftConfig.validatePort(remotePort) == nil else { throw ComputeBackendError.backendFailure(code: "forbidden_remote_port") }

        let hasPortConflict = activeTunnels.contains(where: { $0.key != endpoint && $0.value.record.localPort == localPort })
            || inFlightTunnelPortsByEndpoint.contains(where: { $0.key != endpoint && $0.value.port == localPort })
        guard !hasPortConflict else { throw ComputeBackendError.localPortInUse(localPort) }

        tunnelOpenGenerationByEndpoint[endpoint, default: 0] &+= 1
        let openGen = tunnelOpenGenerationByEndpoint[endpoint] ?? 1
        inFlightTunnelPortsByEndpoint[endpoint] = (generation: openGen, port: localPort)
        defer {
            if inFlightTunnelPortsByEndpoint[endpoint]?.generation == openGen {
                inFlightTunnelPortsByEndpoint.removeValue(forKey: endpoint)
            }
        }
        await closeLocalTunnel(endpoint: endpoint)
        if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }
        guard Self.isLoopbackPortAvailable(localPort) else { throw ComputeBackendError.localPortInUse(localPort) }

        let proxyConfig = proxyConfigProvider()
        if proxyConfig.usesExternalProxy {
            let proxyHost = proxyConfig.normalizedHost.isEmpty ? "127.0.0.1" : proxyConfig.normalizedHost
            if Self.isLoopbackProxyHost(proxyHost) {
                let proxyPort = proxyConfig.portMode == .split && proxyConfig.supportsHTTPProxy
                    ? proxyConfig.effectiveHttpsPort
                    : proxyConfig.effectiveSocksPort
                let reachable = await Task.detached(priority: .userInitiated) {
                    ComputeInfraHelpers.isTCPPortReachable(host: proxyHost, port: proxyPort, timeoutMs: 500)
                }.value
                guard reachable else {
                    logCenter?.warning(category: logCategory, source: "ComputeTunnel", "Local loopback proxy failed 500ms TCP preflight (\(Self.formatTunnelRoutingSummary(proxyConfig))); failing fast with proxyOffline")
                    throw ComputeBackendError.proxyOffline
                }
            }
        }
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        await refreshLocalProxyTokenIfNearExpiry(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: endpoint,
            stateFileURL: stateFileURL,
            cliPythonURL: cliPythonURL,
            environment: env
        )
        if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) { throw ComputeBackendError.cancelled }

        let proxyGuardURL = try ensureProxyGuardScriptOnDisk()
        let targetSessionArg = sessionName ?? endpoint
        let identityFilePath = Self.resolveSupportedSSHIdentityPath(homeDirectory: homeDirectoryURL)
        let rawProxyCommand = Self.buildProxyGuardCommand(cliPythonURL: cliPythonURL, proxyGuardURL: proxyGuardURL, accountID: accountID, stateFileURL: stateFileURL, targetSessionArg: targetSessionArg, identityFilePath: identityFilePath)

        // Enable SSH ControlMaster multiplexing with a per-generation short (<95 bytes) socket path when using real OpenSSH
        // so concurrent reentrant `openLocalTunnel` generations can never unlink a newer generation's live socket.
        let controlSocketPath: String? = (sshExecutableURL.path == "/usr/bin/ssh")
            ? Self.makeControlSocketPath(homeDirectory: homeDirectoryURL, endpoint: endpoint, generation: openGen)
            : nil
        if let cp = controlSocketPath { _ = Darwin.unlink(cp) }

        let guardedConfig: StreamingProcessConfiguration
        do {
            guardedConfig = try OpenSSHTunnelCommandBuilder.buildGuardedConfiguration(
                spec: OpenSSHTunnelSpec(
                    localPort: localPort, remotePort: remotePort, proxyCommand: rawProxyCommand,
                    identityFilePath: identityFilePath, sshExecutableURL: sshExecutableURL,
                    controlMaster: controlSocketPath != nil ? "yes" : nil, controlPath: controlSocketPath
                ),
                environment: env, gracePeriodMs: 400
            )
        } catch { throw ComputeBackendError.backendFailure(code: "invalid_ssh_tunnel_spec") }

        let session: StreamingProcessSession
        do { session = try StreamingProcessSession.launch(configuration: guardedConfig, inspector: processInspector) }
        catch { throw ComputeBackendError.toolchainMissing }

        let lifecycleCollector = TunnelLifecycleCollector()
        let lc = logCenter, cat = logCategory, home = homeDirectoryURL
        let routingSummary = Self.formatTunnelRoutingSummary(proxyConfig)
        let startupBanner = "Starting local SSH tunnel: 127.0.0.1:\(localPort) -> remote:\(remotePort) | session=\(targetSessionArg) endpoint=\(endpoint) | \(routingSummary) | grace=\(Self.formatDurationSeconds(tunnelStartupGracePeriod)) | pid=\(session.pid)"
        Self.logger.info("\(startupBanner, privacy: .public)")
        lc?.info(category: cat, source: "ComputeTunnel", startupBanner)

        let drainTask = Task { [weak self] in
            for await event in session.events {
                switch event {
                case .stderrLine(let line):
                    if lifecycleCollector.isIntentionalClose(), Self.isIntentionalTeardownSignalLine(line) { break }
                    lifecycleCollector.appendStderr(line)
                    if let summary = Self.sanitizeDiagnosticDetail(line, homeDirectory: home, maxCharacters: 1_024) {
                        lc?.warning(category: cat, source: "ComputeTunnel", "SSH tunnel stderr: \(summary)")
                    }
                case .exited(let result):
                    if !lifecycleCollector.isIntentionalClose(), let cp = controlSocketPath { _ = Darwin.unlink(cp) }
                    lifecycleCollector.markExited(result)
                    if !lifecycleCollector.isIntentionalClose() {
                        await self?.markTunnelProcessExitedUnexpectedly(endpoint: endpoint, generation: openGen)
                    }
                    if !result.cancelled && !lifecycleCollector.isIntentionalClose() && result.exitCode != 0 {
                        let s = Self.sanitizeDiagnosticDetail(lifecycleCollector.joinedStderr(), homeDirectory: home, maxCharacters: 1_024) ?? ""
                        lc?.warning(category: cat, source: "ComputeTunnel", "SSH tunnel exited unexpectedly with code \(result.exitCode)\(s.isEmpty ? "" : " (\(s))")")
                    }
                case .stdoutLine: break
                }
            }
        }

        // Track in-flight tunnel immediately (zero suspension point since launch) so concurrent
        // `openLocalTunnel`, `closeLocalTunnel`, and `shutdownLocalSubprocessesOnly` always reap it!
        inFlightTunnelSessions[endpoint] = InFlightTunnelEntry(
            generation: openGen,
            session: session,
            lifecycleCollector: lifecycleCollector,
            drainTask: drainTask,
            controlSocketPath: controlSocketPath
        )
        defer {
            if inFlightTunnelSessions[endpoint]?.generation == openGen {
                inFlightTunnelSessions.removeValue(forKey: endpoint)
            }
        }

        func abortTunnelSession() async -> StreamingProcessExitResult {
            lifecycleCollector.markIntentionalClose()
            session.closeStdin(); session.terminate(gracePeriodMs: isAppTerminating ? 150 : 200)
            let ex = await Task.detached(priority: .userInitiated) { await session.waitUntilExited() }.value
            if let cp = controlSocketPath { _ = Darwin.unlink(cp) }
            return ex
        }

        let startupOutcome = await Self.waitForTunnelStartupOutcome(collector: lifecycleCollector, localPort: localPort, gracePeriod: tunnelStartupGracePeriod)
        switch startupOutcome {
        case .cancelled:
            _ = await abortTunnelSession(); drainTask.cancel()
            throw ComputeBackendError.cancelled
        case .exited(let earlyExit):
            await drainTask.value
            if let cp = controlSocketPath { _ = Darwin.unlink(cp) }
            if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) || lifecycleCollector.isIntentionalClose() {
                throw ComputeBackendError.cancelled
            }
            let earlyStderr = lifecycleCollector.joinedStderr()
            if let specific = Self.mapSpecificTunnelFailure(exitResult: earlyExit, stderr: earlyStderr, localPort: localPort) { throw specific }
            if Self.isLocalProxyRefusal(stderr: earlyStderr, proxyConfig: proxyConfig) { throw ComputeBackendError.proxyOffline }
            throw Self.mapTunnelFailure(exitResult: earlyExit, stderr: earlyStderr, localPort: localPort, homeDirectory: homeDirectoryURL)
        case .graceElapsed where !Self.isLoopbackPortReachable(localPort):
            let exitResult = await abortTunnelSession()
            await drainTask.value
            if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) {
                throw ComputeBackendError.cancelled
            }
            let stderrText = lifecycleCollector.joinedStderr()
            if let specific = Self.mapSpecificTunnelFailure(exitResult: exitResult, stderr: stderrText, localPort: localPort) { throw specific }
            if Self.isLocalProxyRefusal(stderr: stderrText, proxyConfig: proxyConfig) { throw ComputeBackendError.proxyOffline }
            let graceSecs = max(1, Int(Self.durationSeconds(tunnelStartupGracePeriod).rounded(.up)))
            let sanitized = Self.sanitizeDiagnosticDetail(stderrText, homeDirectory: homeDirectoryURL, maxCharacters: ComputeDiagnosticBundleFormatter.maxDetailCharacters)
            let logDet = Self.sanitizeDiagnosticDetail(stderrText, homeDirectory: homeDirectoryURL, maxCharacters: 1_024).map { " (\($0))" } ?? ""
            lc?.warning(category: cat, source: "ComputeTunnel", "Local SSH tunnel startup timed out after \(graceSecs)s on 127.0.0.1:\(localPort) -> remote:\(remotePort) | \(routingSummary)\(logDet)")
            throw ComputeBackendError.tunnelStartupTimedOut(seconds: graceSecs, detail: sanitized)
        default: break
        }

        if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) {
            _ = await abortTunnelSession(); drainTask.cancel()
            throw ComputeBackendError.cancelled
        }
        if !session.isSameProcessAlive() {
            let ex = await session.waitUntilExited(); await drainTask.value
            if let cp = controlSocketPath { _ = Darwin.unlink(cp) }
            throw Self.mapTunnelFailure(exitResult: ex, stderr: lifecycleCollector.joinedStderr(), localPort: localPort, homeDirectory: homeDirectoryURL)
        }

        // Promote from `inFlightTunnelSessions` to `activeTunnels` atomically (closing any displaced active entry first).
        if inFlightTunnelSessions[endpoint]?.generation == openGen {
            inFlightTunnelSessions.removeValue(forKey: endpoint)
        }
        if let displaced = activeTunnels.removeValue(forKey: endpoint) {
            await Self.teardownTunnelProcess(
                session: displaced.session,
                lifecycleCollector: displaced.lifecycleCollector,
                drainTask: displaced.drainTask,
                controlSocketPath: displaced.controlSocketPath,
                fastShutdown: isAppTerminating
            )
            if Task.isCancelled || tunnelOpenGenerationByEndpoint[endpoint] != openGen || lockedShutdownEndpoints.contains(endpoint) {
                _ = await abortTunnelSession(); drainTask.cancel()
                throw ComputeBackendError.cancelled
            }
        }
        invalidatedTunnelEndpoints.remove(endpoint)
        let record = ActiveColabTunnelRecord(endpoint: endpoint, localPort: localPort, remotePort: remotePort, pid: session.pid, identitySnapshot: session.identitySnapshot)
        activeTunnels[endpoint] = ActiveTunnelEntry(
            generation: openGen,
            record: record,
            session: session,
            lifecycleCollector: lifecycleCollector,
            drainTask: drainTask,
            controlSocketPath: controlSocketPath,
            controlMasterInvalidated: false,
            processExited: lifecycleCollector.hasExited()
        )
        guard let localURL = URL(string: "http://127.0.0.1:\(localPort)") else {
            await closeLocalTunnel(endpoint: endpoint)
            throw ComputeBackendError.localPortInUse(localPort)
        }
        logInfo("Opened hardened local SSH tunnel on 127.0.0.1:\(localPort) -> remote:\(remotePort) (pid \(session.pid))")
        return ComputeTunnelHandle(endpoint: endpoint, localPort: localPort, remotePort: remotePort, localURL: localURL, publicURL: nil, publicExpiresAt: nil, tunnelPID: session.pid)
    }

    private func markTunnelProcessExitedUnexpectedly(endpoint: String, generation: UInt64) {
        if var entry = activeTunnels[endpoint], entry.generation == generation {
            entry.processExited = true
            activeTunnels[endpoint] = entry
        }
    }

    private static func teardownTunnelProcess(
        session: StreamingProcessSession,
        lifecycleCollector: TunnelLifecycleCollector,
        drainTask: Task<Void, Never>,
        controlSocketPath: String?,
        fastShutdown: Bool
    ) async {
        lifecycleCollector.markIntentionalClose()
        session.closeStdin()
        if session.isSameProcessAlive() {
            let eofGrace: Duration = fastShutdown ? .milliseconds(300) : .seconds(2)
            let exited = await Task.detached(priority: .userInitiated) {
                (try? await ComputeInfraHelpers.waitForExit(session, timeout: eofGrace, timeoutError: { CancellationError() })) != nil
            }.value
            if !exited && session.isSameProcessAlive() {
                session.terminate(gracePeriodMs: fastShutdown ? 150 : 200)
                _ = await Task.detached(priority: .userInitiated) { await session.waitUntilExited() }.value
            }
        } else {
            _ = await Task.detached(priority: .userInitiated) { await session.waitUntilExited() }.value
        }
        drainTask.cancel()
        if let cp = controlSocketPath { _ = Darwin.unlink(cp) }
    }

    public func closeLocalTunnel(endpoint: String) async {
        invalidatedTunnelEndpoints.remove(endpoint)
        let active = activeTunnels.removeValue(forKey: endpoint)
        let inFlight = inFlightTunnelSessions.removeValue(forKey: endpoint)
        guard active != nil || inFlight != nil else { return }
        let fast = isAppTerminating
        await withTaskGroup(of: Void.self) { group in
            if let entry = active {
                group.addTask {
                    await Self.teardownTunnelProcess(
                        session: entry.session,
                        lifecycleCollector: entry.lifecycleCollector,
                        drainTask: entry.drainTask,
                        controlSocketPath: entry.controlSocketPath,
                        fastShutdown: fast
                    )
                }
            }
            if let pending = inFlight {
                group.addTask {
                    await Self.teardownTunnelProcess(
                        session: pending.session,
                        lifecycleCollector: pending.lifecycleCollector,
                        drainTask: pending.drainTask,
                        controlSocketPath: pending.controlSocketPath,
                        fastShutdown: fast
                    )
                }
            }
        }
    }

    /// Event-driven, zero-subprocess tunnel liveness check (`0 /usr/bin/ssh -O check` spawns/min):
    /// combines `StreamingProcessSession` `.exited` observation + `isSameProcessAlive()` + loopback port reachability
    /// + ControlMaster socket existence + artifact-sync mux invalidation signal.
    public func isLocalTunnelAlive(endpoint: String) async -> Bool {
        guard let entry = activeTunnels[endpoint] else { return false }
        if entry.controlMasterInvalidated
            || entry.processExited
            || entry.lifecycleCollector.hasExited()
            || invalidatedTunnelEndpoints.contains(endpoint)
        {
            await closeLocalTunnel(endpoint: endpoint)
            return false
        }
        guard entry.session.isSameProcessAlive() && Self.isLoopbackPortReachable(entry.record.localPort) else {
            await closeLocalTunnel(endpoint: endpoint)
            return false
        }
        if let ctrlPath = entry.controlSocketPath, !FileManager.default.fileExists(atPath: ctrlPath) {
            await closeLocalTunnel(endpoint: endpoint)
            return false
        }
        return true
    }

    public func consumeTunnelInvalidationSignal(endpoint: String) async -> Bool {
        invalidatedTunnelEndpoints.remove(endpoint) != nil
    }

    public func lockTunnelForShutdown(endpoint: String) async {
        tunnelOpenGenerationByEndpoint[endpoint, default: 0] &+= 1
        inFlightTunnelPortsByEndpoint.removeValue(forKey: endpoint)
        lockedShutdownEndpoints.insert(endpoint)
        await closeLocalTunnel(endpoint: endpoint)
        for (token, entry) in activeArtifactSyncSessions where entry.endpoint == endpoint {
            activeArtifactSyncSessions.removeValue(forKey: token)
            entry.session.terminate(gracePeriodMs: 200)
        }
    }

    public func activeTunnelRecord(for endpoint: String) async -> ActiveColabTunnelRecord? { activeTunnels[endpoint]?.record }
    public func isTunnelLockedForShutdown(endpoint: String) async -> Bool { lockedShutdownEndpoints.contains(endpoint) }

    // MARK: - Optional Remote Cloudflare Exposure (Quick Tunnel default + Optional Named Tunnel Token)

    public func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
        let historyFileURL: URL
        do { historyFileURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: homeDirectoryURL, sessionName: sessionName) }
        catch { throw ComputeBackendError.backendFailure(code: "invalid_session_name") }
        guard ComputeDraftConfig.validatePort(remotePort) == nil else { throw ComputeBackendError.backendFailure(code: "forbidden_remote_port") }

        let proxyConfig = proxyConfigProvider()
        let (_, cliPythonURL, certifiBundlePath) = try await resolveValidatedToolchain(for: proxyConfig)
        let env = try makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifiBundlePath)

        let cfToken = (try? secretStore.token(for: .cloudflareTunnelToken)).flatMap { $0.isEmpty ? nil : $0 }
        let hasToken = cfToken != nil
        let injectedSecrets = cfToken.map { [$0] } ?? []
        let preludeSection = cfToken.map {
            ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["CF_TUNNEL_TOKEN"], injectedEnv: ["CF_TUNNEL_TOKEN": $0]) + "\n"
        } ?? ""

        let normalizedMinutes = ComputeGuardsConfig.clampCloudflareMinutes(exposureMinutes)
        let isSessionLifetime = normalizedMinutes == ComputeGuardsConfig.sessionLifetimeCloudflareMinutes
        let lifetimeLabel = isSessionLifetime ? "session" : "\(normalizedMinutes)m"
        let modeLabel = hasToken ? "Named Tunnel" : "Quick Tunnel"
        let banner = "Starting Cloudflare \(modeLabel): remotePort=\(remotePort) session=\(sessionName) lifetime=\(lifetimeLabel)"
        Self.logger.info("\(banner, privacy: .public)")
        logCenter?.info(category: logCategory, source: "ComputeTunnel", banner)

        let expiryTimerSection = isSessionLifetime ? "" : """
        EXPOSURE_SECONDS = \(normalizedMinutes * 60)
        timer_code = "import os,signal,sys,time\\npf,ep,ds,sf=sys.argv[1],int(sys.argv[2]),float(sys.argv[3]),sys.argv[4]\\ntime.sleep(max(1.0,ds))\\ntry: cp=int(open(pf).read().strip())\\nexcept Exception: sys.exit(0)\\nif cp!=ep or ep<=1: sys.exit(0)\\ntry: os.kill(ep,signal.SIGTERM)\\nexcept ProcessLookupError: sys.exit(0)\\ndl=time.monotonic()+3.0\\nwhile time.monotonic()<dl:\\n try: os.kill(ep,0)\\n except ProcessLookupError: break\\n time.sleep(0.1)\\nelse:\\n try: os.kill(ep,signal.SIGKILL)\\n except ProcessLookupError: pass\\nfor _p in (pf, sf):\\n try:\\n  if _p: os.remove(_p)\\n except OSError: pass\\n"
        subprocess.Popen([sys.executable, "-c", timer_code, PID_FILE, str(proc.pid), str(EXPOSURE_SECONDS), CF_STATE_FILE], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        """

        let namedLaunchSection = hasToken ? """
        _cf_token = _himalaya_env.get("CF_TUNNEL_TOKEN") or ""
        is_named = bool(_cf_token)
        cf_env = dict(os.environ)
        cf_env.pop("CF_TUNNEL_TOKEN", None)
        if is_named:
            cf_env["TUNNEL_TOKEN"] = _cf_token
            attempts = [
                ([cf_bin, "tunnel", "--no-autoupdate", "run"], _cf_wait_s("HIMALAYA_CF_NAMED_ATTEMPT1_WAIT_S", 18.0)),
                ([cf_bin, "tunnel", "--no-autoupdate", "--protocol", "http2", "run"], _cf_wait_s("HIMALAYA_CF_NAMED_ATTEMPT2_WAIT_S", 18.0)),
            ]
        else:
            attempts = [
                ([cf_bin, "tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(remotePort)"], _cf_wait_s("HIMALAYA_CF_ATTEMPT1_WAIT_S", 14.0)),
                ([cf_bin, "tunnel", "--no-autoupdate", "--protocol", "http2", "--url", "http://127.0.0.1:\(remotePort)"], _cf_wait_s("HIMALAYA_CF_ATTEMPT2_WAIT_S", 16.0)),
            ]
        """ : """
        _cf_token = ""
        is_named = False
        cf_env = None
        attempts = [
            ([cf_bin, "tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(remotePort)"], _cf_wait_s("HIMALAYA_CF_ATTEMPT1_WAIT_S", 14.0)),
            ([cf_bin, "tunnel", "--no-autoupdate", "--protocol", "http2", "--url", "http://127.0.0.1:\(remotePort)"], _cf_wait_s("HIMALAYA_CF_ATTEMPT2_WAIT_S", 16.0)),
        ]
        """

        let remoteScriptBody = """
        import json, os, re, shutil, signal, subprocess, sys, time
        PID_FILE = os.environ.get("HIMALAYA_CLOUDFLARE_PID_FILE", "/tmp/himalaya-cloudflared.pid")
        LOG_FILE = os.environ.get("HIMALAYA_CLOUDFLARE_LOG_FILE", "/tmp/himalaya-cloudflared.log")
        CF_STATE_FILE = os.environ.get("HIMALAYA_CLOUDFLARE_STATE_FILE", "/tmp/himalaya-cloudflare.json")
        BIN_FALLBACK = "/tmp/cloudflared"
        REMOTE_PORT = \(remotePort)
        def _remove_cf_state():
            try:
                if os.path.exists(CF_STATE_FILE): os.remove(CF_STATE_FILE)
            except OSError: pass
        def _write_cf_state(pid, url, expires_epoch, named=False):
            parent = os.path.dirname(CF_STATE_FILE) or "."
            os.makedirs(parent, exist_ok=True)
            tmp = f"{CF_STATE_FILE}.tmp.{os.getpid()}"
            payload = {
                "pid": int(pid),
                "public_url": url,
                "remote_port": REMOTE_PORT,
                "updated_at": round(time.time(), 3),
                "expires_at_epoch": expires_epoch,
            }
            if named:
                payload["is_named"] = True
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "w", encoding="utf-8") as sfh:
                json.dump(payload, sfh, separators=(",", ":"), sort_keys=True)
                sfh.flush()
                os.fsync(sfh.fileno())
            os.chmod(tmp, 0o600)
            os.replace(tmp, CF_STATE_FILE)
        def _is_zombie(pid):
            try:
                wp, _ = os.waitpid(pid, os.WNOHANG)
                if wp == pid: return True
            except (ChildProcessError, OSError): pass
            try:
                raw = open(f"/proc/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                return rp >= 0 and raw[rp + 2:].lstrip().startswith("Z")
            except OSError: return False
        def _stop_old_pid(p, g=3.0):
            if not os.path.isfile(p): return
            try: pid = int(open(p, "r", encoding="utf-8").read().strip())
            except Exception: return
            if pid <= 1 or pid == os.getpid(): return
            if not _is_zombie(pid):
                try: os.kill(pid, signal.SIGTERM)
                except (ProcessLookupError, PermissionError):
                    try: os.remove(p)
                    except OSError: pass
                    return
                dl = time.monotonic() + g
                while time.monotonic() < dl:
                    if _is_zombie(pid): break
                    try: os.kill(pid, 0)
                    except (ProcessLookupError, PermissionError): break
                    time.sleep(0.1)
                else:
                    if not _is_zombie(pid):
                        try: os.kill(pid, signal.SIGKILL)
                        except (ProcessLookupError, PermissionError): pass
            try: os.remove(p)
            except OSError: pass
        def _ensure_cf():
            found = shutil.which("cloudflared")
            if found: return found
            if os.path.isfile(BIN_FALLBACK) and os.access(BIN_FALLBACK, os.X_OK): return BIN_FALLBACK
            subprocess.run(["curl", "-fsSL", "--connect-timeout", "8", "--max-time", "15", "--retry", "1", "-o", BIN_FALLBACK, "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64"], check=True)
            os.chmod(BIN_FALLBACK, 0o755); return BIN_FALLBACK
        def _emit_cloudflared_failure(reason, err_code="", prior_tail="", tok=""):
            if err_code:
                sys.stderr.write(f"HIMALAYA_CF_ERROR_CODE: {err_code}\\n")
            safe_reason = reason.replace(tok, "[REDACTED]") if tok else reason
            sys.stderr.write(f"HIMALAYA_CF_ERROR: {safe_reason}\\n")
            parts = []
            if prior_tail and prior_tail.strip(): parts.append("[attempt 1]\\n" + prior_tail.strip())
            try:
                if os.path.isfile(LOG_FILE):
                    tail = open(LOG_FILE, "r", encoding="utf-8", errors="replace").read()[-4096:]
                    if tail.strip(): parts.append(("[attempt 2]\\n" if parts else "") + tail.strip())
            except OSError: pass
            combined = "\\n".join(parts)[-8192:]
            if tok: combined = combined.replace(tok, "[REDACTED]")
            if combined.strip(): sys.stderr.write(combined + ("" if combined.endswith("\\n") else "\\n"))
            sys.stderr.flush()
        def _extract_public_url(txt, named=False, remote_port=\(remotePort)):
            if not named:
                for m in re.finditer(r"https://[A-Za-z0-9-]+\\.trycloudflare\\.com", txt or ""):
                    url = m.group(0)
                    if url.lower() != "https://api.trycloudflare.com":
                        return url
                return None
            import json as _json
            def _valid_host(h):
                h = (h or "").strip().rstrip(".,;:)]}'\\"").lower()
                if not h or "*" in h or "/" in h or " " in h or "." not in h: return False
                if h in ("localhost", "127.0.0.1") or h.endswith(".local"): return False
                return not any(h == d or h.endswith("." + d) for d in ("cloudflare.com", "argotunnel.com", "github.com", "trycloudflare.com"))
            raw = txt or ""
            entries = []
            for cm in re.finditer(r'config\\s*=\\s*"((?:[^"\\\\]|\\\\.)*)"', raw):
                blob = cm.group(1)
                try:
                    decoded = _json.loads('"' + blob + '"')
                    cfg = _json.loads(decoded)
                    if isinstance(cfg, dict) and isinstance(cfg.get("ingress"), list):
                        for item in cfg["ingress"]:
                            if isinstance(item, dict) and isinstance(item.get("hostname"), str):
                                entries.append((item["hostname"], str(item.get("service") or "")))
                except Exception:
                    pass
            for cm in re.finditer(r'config\\s*=\\s*"?(\\{[^\\n]*\\})"?', raw):
                try:
                    cfg = _json.loads(cm.group(1))
                    if isinstance(cfg, dict) and isinstance(cfg.get("ingress"), list):
                        for item in cfg["ingress"]:
                            if isinstance(item, dict) and isinstance(item.get("hostname"), str):
                                entries.append((item["hostname"], str(item.get("service") or "")))
                except Exception:
                    pass
            port_re = re.compile(rf":{int(remote_port)}(?:$|/|\\s)")
            for h, svc in entries:
                if _valid_host(h) and port_re.search(svc):
                    return "https://" + h.strip().rstrip(".,;:)]}'\\"")
            for h, _ in entries:
                if _valid_host(h):
                    return "https://" + h.strip().rstrip(".,;:)]}'\\"")
            for hm in re.finditer(r'(?:\\\\?"hostname\\\\?"\\s*:\\s*\\\\?"|\\bhostname=)([A-Za-z0-9.-]+\\.[A-Za-z]{2,})', raw):
                h = hm.group(1).strip().rstrip(".,;:)]}'\\"")
                if _valid_host(h):
                    return "https://" + h
            return None
        def _is_tunnel_registered(txt):
            return "registered tunnel connection" in (txt or "").lower()
        def _is_rate_limited_tail(txt):
            low = (txt or "").lower()
            return any(m in low for m in (
                "status 429", "429 too many requests", "too many requests",
                "tunnelstore", "rate limit", "error code: 1015", "retry-after",
                "http 429", "code 429", "429:"
            ))
        def _is_named_auth_error_tail(txt):
            low = (txt or "").lower()
            return any(m in low for m in (
                "provided tunnel token is not valid", "invalid tunnel token",
                "invalid token", "failed to decode", "unauthorized",
                "authentication failed", "tunnel not found"
            ))
        def _cf_wait_s(env_key, default_s):
            raw = os.environ.get(env_key, "").strip()
            if raw:
                try:
                    val = float(raw)
                    if val > 0: return val
                except Exception: pass
            return default_s
        _stop_old_pid(PID_FILE)
        _remove_cf_state()
        print("HIMALAYA_CF_PROGRESS:ensure_bin", flush=True)
        try: cf_bin = _ensure_cf()
        except Exception as exc: _emit_cloudflared_failure(f"cloudflared binary unavailable: {exc}"); sys.exit(1)
        \(namedLaunchSection)
        proc, found_url, last_reason, last_err_code, prior_tail = None, None, "timed out waiting for cloudflared public URL", "", ""
        named_hostname_grace = _cf_wait_s("HIMALAYA_CF_NAMED_HOSTNAME_GRACE_S", 4.0)
        for idx, (cmd, wait_s) in enumerate(attempts):
            if idx > 0:
                _stop_old_pid(PID_FILE, 1.0)
                time.sleep(0.5)
            print(f"HIMALAYA_CF_PROGRESS:attempt_{idx + 1}", flush=True)
            try:
                with open(LOG_FILE, "w", encoding="utf-8") as lfh:
                    proc = subprocess.Popen(cmd, env=cf_env, stdin=subprocess.DEVNULL, stdout=lfh, stderr=subprocess.STDOUT, start_new_session=True)
            except Exception as exc:
                last_reason = f"failed to launch cloudflared: {exc}"
                _emit_cloudflared_failure(last_reason, last_err_code, prior_tail, _cf_token); sys.exit(1)
            open(PID_FILE, "w", encoding="utf-8").write(f"{proc.pid}\\n")
            dl, exited_early, seen_url, registered, registered_since, missing_hostname = time.monotonic() + wait_s, False, None, False, None, False
            while time.monotonic() < dl:
                if proc.poll() is not None:
                    last_reason = f"cloudflared exited with code {proc.returncode}"
                    exited_early = True
                    break
                try:
                    txt = open(LOG_FILE, "r", encoding="utf-8", errors="replace").read()
                    seen_url = _extract_public_url(txt, is_named, REMOTE_PORT)
                    reg_now = _is_tunnel_registered(txt)
                    if reg_now and registered_since is None:
                        registered_since = time.monotonic()
                    if seen_url and reg_now and proc.poll() is None:
                        found_url = seen_url
                        registered = True
                        break
                    if is_named and reg_now and not seen_url and registered_since is not None and (time.monotonic() - registered_since) >= named_hostname_grace:
                        missing_hostname = True
                        last_err_code = "named_no_hostname"
                        last_reason = f"named tunnel connected but no Public Hostname is configured in Cloudflare Zero Trust Dashboard (expected service http://127.0.0.1:{REMOTE_PORT})"
                        break
                except OSError: pass
                time.sleep(0.2)
            if found_url and registered and proc.poll() is None: break
            found_url = None
            try: cur_tail = open(LOG_FILE, "r", encoding="utf-8", errors="replace").read()[-4096:]
            except OSError: cur_tail = ""
            low_tail = cur_tail.lower()
            if missing_hostname:
                break
            if not is_named and _is_rate_limited_tail(cur_tail):
                last_err_code = "rate_limited_429"
                last_reason = "quick tunnel provisioning rate-limited by Cloudflare (status 429)"
                break
            if is_named and _is_named_auth_error_tail(cur_tail):
                last_err_code = "named_token_invalid"
                last_reason = "Cloudflare Tunnel Token is invalid or unauthorized"
                break
            if not exited_early:
                if is_named and registered_since is not None and not seen_url:
                    last_err_code = "named_no_hostname"
                    last_reason = f"named tunnel connected but no Public Hostname is configured in Cloudflare Zero Trust Dashboard (expected service http://127.0.0.1:{REMOTE_PORT})"
                    break
                last_reason = "timed out waiting for cloudflared edge registration" if seen_url else "timed out waiting for cloudflared public URL"
            if idx + 1 < len(attempts) and any(m in low_tail for m in ("exec format error", "permission denied")):
                break
            if idx + 1 < len(attempts): prior_tail = cur_tail
        if not found_url:
            _emit_cloudflared_failure(last_reason, last_err_code, prior_tail, _cf_token)
            _stop_old_pid(PID_FILE, 1.0); _remove_cf_state(); sys.exit(1)
        \(expiryTimerSection)
        _cf_exp = None if \(isSessionLifetime ? "True" : "False") else round(time.time() + \(normalizedMinutes * 60), 3)
        _write_cf_state(proc.pid, found_url, _cf_exp, is_named)
        print("HIMALAYA_CF_URL:" + found_url)
        """
        let remoteScript = preludeSection + remoteScriptBody

        let coord = slotCoordinator
        let proxyGuardURL = try ensureProxyGuardScriptOnDisk()
        let stateFileURL = try await coord.ensureAccountExistsAndStateFileURL(accountID: accountID)
        await refreshLocalProxyTokenIfNearExpiry(
            accountID: accountID,
            sessionName: sessionName,
            endpoint: nil,
            stateFileURL: stateFileURL,
            cliPythonURL: cliPythonURL,
            environment: env
        )
        let runExec: () async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) = {
            try await Self.runStreamingCommand(
                executable: cliPythonURL,
                arguments: [proxyGuardURL.path, "--himalaya-account-id", accountID, "--config", stateFileURL.path, "exec", "-s", sessionName, "--timeout", "60"],
                environment: env, timeout: .seconds(75), abortOnNonInteractiveOAuthPrompt: true, stdinPayload: remoteScript
            )
        }
        let execOutcome: (stdout: String, stderr: String, exit: StreamingProcessExitResult)
        if injectedSecrets.isEmpty {
            execOutcome = try await runExec()
        } else {
            execOutcome = try await ColabHistoryRedactor.withGuaranteedRedaction(historyFileURL: historyFileURL, secrets: injectedSecrets) {
                try await runExec()
            }
        }
        if execOutcome.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if execOutcome.exit.cancelled || Task.isCancelled {
            if !isAppTerminating {
                await closeCloudflareExposureUncancelled(accountID: accountID, sessionName: sessionName, timeout: .seconds(8))
            }
            throw ComputeBackendError.cancelled
        }
        if let guardErr = Self.classifyProxyGuardExit(exitCode: execOutcome.exit.exitCode, combinedLower: "\(execOutcome.stdout)\n\(execOutcome.stderr)".lowercased()) {
            throw guardErr
        }

        let errTrim = execOutcome.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let outTrim = execOutcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawDiag = (!errTrim.isEmpty && !outTrim.isEmpty) ? "\(errTrim)\n\(outTrim)" : (!errTrim.isEmpty ? errTrim : outTrim)
        let sanitized = Self.extractCloudflareDiagnosticDetail(
            stdout: execOutcome.stdout,
            stderr: execOutcome.stderr,
            homeDirectory: homeDirectoryURL,
            extraSecrets: injectedSecrets,
            maxCharacters: ComputeDiagnosticBundleFormatter.maxDetailCharacters
        )
        let logDet = Self.extractCloudflareDiagnosticDetail(
            stdout: execOutcome.stdout,
            stderr: execOutcome.stderr,
            homeDirectory: homeDirectoryURL,
            extraSecrets: injectedSecrets,
            maxCharacters: 1_024
        ).map { ": \($0)" } ?? ""

        if execOutcome.exit.timedOut {
            if !isAppTerminating {
                await closeCloudflareExposureUncancelled(accountID: accountID, sessionName: sessionName, timeout: .seconds(8))
            }
            if Self.isLocalProxyRefusal(stderr: rawDiag, proxyConfig: proxyConfig) { throw ComputeBackendError.proxyOffline }
            logCenter?.warning(category: logCategory, source: "ComputeTunnel", "Cloudflare \(modeLabel) startup timed out (session=\(sessionName))\(logDet)")
            throw ComputeBackendError.cloudflareTunnelFailed(detail: sanitized ?? "Timed out waiting for cloudflared tunnel startup")
        }
        guard execOutcome.exit.exitCode == 0, let url = Self.parseCloudflareURL(stdout: execOutcome.stdout) else {
            if ColabSlotCoordinator.mapCLIError(stdout: execOutcome.stdout, stderr: execOutcome.stderr, exitCode: execOutcome.exit.exitCode) == .sessionLost404 {
                throw ComputeBackendError.sessionLost404
            }
            let errorCode = Self.parseCloudflareErrorCode(stdout: execOutcome.stdout, stderr: execOutcome.stderr)
            let isRateLimited = (errorCode == "rate_limited_429")
                || (!hasToken && Self.isCloudflareRateLimitOutput(stdout: execOutcome.stdout, stderr: execOutcome.stderr))
            logCenter?.warning(category: logCategory, source: "ComputeTunnel", "Cloudflare \(modeLabel) failed (session=\(sessionName), exit=\(execOutcome.exit.exitCode)\(isRateLimited ? ", rateLimited429=true" : ""))\(logDet)")
            if isRateLimited {
                throw ComputeBackendError.cloudflareRateLimited429(detail: sanitized)
            }
            throw ComputeBackendError.cloudflareTunnelFailed(detail: sanitized)
        }
        logCenter?.info(category: logCategory, source: "ComputeTunnel", "Opened Cloudflare \(modeLabel): \(url.absoluteString) (lifetime=\(lifetimeLabel))")
        return ComputePublicExposureHandle(publicURL: url, expiresAt: isSessionLifetime ? nil : Date().addingTimeInterval(Double(normalizedMinutes) * 60.0))
    }

    public func closeCloudflareExposure(accountID: String, sessionName: String) async {
        // Isolate cleanup from caller Task cancellation so CF-4 stale-guard teardowns reliably kill remote `cloudflared`.
        await closeCloudflareExposureUncancelled(accountID: accountID, sessionName: sessionName, timeout: .seconds(15))
    }

    private func closeCloudflareExposureUncancelled(accountID: String, sessionName: String, timeout: Duration) async {
        guard !isAppTerminating else { return }
        await Task {
            await self.performCloseCloudflareExposure(accountID: accountID, sessionName: sessionName, timeout: timeout)
        }.value
    }

    private func performCloseCloudflareExposure(accountID: String, sessionName: String, timeout: Duration) async {
        // Phase 0/1: never close remote Cloudflare tunnel during app termination (local-only teardown).
        guard !isAppTerminating else { return }
        guard (try? ColabHistoryRedactor.validateSessionName(sessionName)) != nil else { return }
        let proxyConfig = proxyConfigProvider()
        guard let (_, cliPythonURL, certifi) = try? await resolveValidatedToolchain(for: proxyConfig),
              let env = try? makeSubprocessEnv(proxyConfig: proxyConfig, certifiBundlePath: certifi),
              let stateFileURL = try? await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID) else { return }
        guard !isAppTerminating else { return }
        let baseEnv = baseEnvironmentProvider()
        let pidFile = (baseEnv["HIMALAYA_CLOUDFLARE_PID_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/himalaya-cloudflared.pid"
        let stateFile = (baseEnv["HIMALAYA_CLOUDFLARE_STATE_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp/himalaya-cloudflare.json"
        _ = try? await runGuardedColabExec(
            accountID: accountID, cliPythonURL: cliPythonURL, stateFileURL: stateFileURL,
            sessionName: sessionName, operation: "cloudflare_close", extraExecArguments: ["--timeout", "6"],
            environment: env, timeout: timeout,
            stdinPayload: ColabPythonBridgeScripts.remoteStopByPidFileScript(pidFilePath: pidFile, graceSeconds: 2.0, cleanupPaths: [stateFile])
        )
    }

    // MARK: - Local SSH Keys, Version Probe & Local-Only Shutdown

    public static let dedicatedSSHKeyFilename = "himalaya_colab_ed25519"

    public func inspectSSHKeyStatus() async -> ComputeSSHKeyStatus { Self.inspectSSHKeyStatusOnDisk(homeDirectory: homeDirectoryURL) }

    public func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
        let sshDir = homeDirectoryURL.appendingPathComponent(".ssh", isDirectory: true).standardizedFileURL
        try ComputeInfraHelpers.ensurePrivateDirectory(sshDir)
        let privURL = sshDir.appendingPathComponent(Self.dedicatedSSHKeyFilename, isDirectory: false)
        let pubURL = sshDir.appendingPathComponent("\(Self.dedicatedSSHKeyFilename).pub", isDirectory: false)
        try AtomicFileStore.rejectIfSymlink(at: privURL); try AtomicFileStore.rejectIfSymlink(at: pubURL)
        if !regenerate,
           FileManager.default.isReadableFile(atPath: privURL.path),
           FileManager.default.isReadableFile(atPath: pubURL.path) {
            return .ed25519Ready
        }
        // Only manage Himalaya's dedicated key pair; never overwrite or delete default ~/.ssh/id_ed25519, id_ecdsa, or id_rsa.
        try? FileManager.default.removeItem(at: privURL); try? FileManager.default.removeItem(at: pubURL)
        var env = baseEnvironmentProvider(); env["HOME"] = homeDirectoryURL.path
        let out = await AsyncProcessRunner.run(executable: sshKeygenExecutableURL, arguments: ["-t", "ed25519", "-N", "", "-C", "himalaya-colab", "-f", privURL.path], environment: env, timeout: .seconds(10))
        guard out.exitCode == 0, !out.timedOut else { throw ComputeBackendError.backendFailure(code: "ssh_keygen_failed") }
        return Self.inspectSSHKeyStatusOnDisk(homeDirectory: homeDirectoryURL)
    }

    public func probeColabVersion() async -> String? {
        let toolchain = await toolchainProvider()
        guard let colabURL = toolchain.colabExecutableURL else { return nil }
        let env = (try? makeSubprocessEnv(proxyConfig: proxyConfigProvider(), certifiBundlePath: toolchain.certifiBundlePath)) ?? baseEnvironmentProvider()
        let out = await AsyncProcessRunner.run(executable: colabURL, arguments: ["version"], environment: env, timeout: .seconds(5))
        guard out.exitCode == 0, !out.timedOut else { return nil }
        let lines = out.stdout.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && !$0.lowercased().hasPrefix("[colab]") }
        let cand = lines.first(where: { $0.lowercased().hasPrefix("version:") }) ?? lines.first ?? ""
        guard !cand.isEmpty else { return nil }
        if cand.lowercased().hasPrefix("version:") {
            let s = cand.dropFirst("version:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty ? nil : s
        }
        return cand
    }

    public func shutdownLocalSubprocessesOnly() async {
        let fast = isAppTerminating
        let tunnels = Array(activeTunnels.values); activeTunnels.removeAll()
        let inFlightTunnels = Array(inFlightTunnelSessions.values); inFlightTunnelSessions.removeAll()
        let inFlightPortEndpoints = Array(inFlightTunnelPortsByEndpoint.keys)
        inFlightTunnelPortsByEndpoint.removeAll()
        for ep in Set(inFlightPortEndpoints).union(tunnels.map(\.record.endpoint)) {
            tunnelOpenGenerationByEndpoint[ep, default: 0] &+= 1
        }
        invalidatedTunnelEndpoints.removeAll()

        let syncs = Array(activeArtifactSyncSessions.values); activeArtifactSyncSessions.removeAll()

        var inFlightDrives: [StreamingProcessSession] = []
        for key in Array(inFlightDriveSessions.keys) {
            driveMountGenerationByKey[key, default: 0] &+= 1
            if let proc = inFlightDriveSessions.removeValue(forKey: key) {
                inFlightDrives.append(proc)
            }
        }
        let pendingDrives = Array(pendingDriveMounts.values); pendingDriveMounts.removeAll()
        for entry in pendingDrives {
            entry.collector.cancelPendingWaiter(with: .cancelled, markTaskCancelled: true)
        }

        // Snapshot & clear all resident workers synchronously before parallel teardown.
        globalWorkerPoolEpoch &+= 1
        assignWorkerImportUnsupportedKeys.removeAll()
        let inflightStarts = Array(inFlightWorkerStarts.values); inFlightWorkerStarts.removeAll()
        var cancelledStartTasks: [Task<AssignWorkerProcess, any Error>] = []
        cancelledStartTasks.reserveCapacity(inflightStarts.count)
        for inflight in inflightStarts {
            for waiter in inflight.waiters.values { waiter.settle(.failure(ComputeBackendError.cancelled)) }
            inflight.task.cancel()
            cancelledStartTasks.append(inflight.task)
        }
        var workersToShutdown: [AssignWorkerProcess] = []
        workersToShutdown.reserveCapacity(controlWorkers.count + assignWorkers.count)
        for entry in controlWorkers.values { workersToShutdown.append(entry.worker) }
        for entry in assignWorkers.values { workersToShutdown.append(entry.worker) }
        controlWorkers.removeAll()
        assignWorkers.removeAll()

        let driveGrace: Duration = fast ? .milliseconds(300) : .milliseconds(500)
        let coord = slotCoordinator
        await withTaskGroup(of: Void.self) { group in
            for entry in tunnels {
                group.addTask {
                    await Self.teardownTunnelProcess(
                        session: entry.session,
                        lifecycleCollector: entry.lifecycleCollector,
                        drainTask: entry.drainTask,
                        controlSocketPath: entry.controlSocketPath,
                        fastShutdown: fast
                    )
                }
            }
            for entry in inFlightTunnels {
                group.addTask {
                    await Self.teardownTunnelProcess(
                        session: entry.session,
                        lifecycleCollector: entry.lifecycleCollector,
                        drainTask: entry.drainTask,
                        controlSocketPath: entry.controlSocketPath,
                        fastShutdown: fast
                    )
                }
            }
            for entry in syncs {
                group.addTask {
                    entry.session.terminate(gracePeriodMs: fast ? 150 : 200)
                    _ = await entry.session.waitUntilExited()
                }
            }
            for proc in inFlightDrives {
                group.addTask {
                    await Self.gracefulCancelDriveSession(proc, drainTask: nil, graceDuration: driveGrace)
                }
            }
            for entry in pendingDrives {
                group.addTask {
                    await Self.gracefulCancelDriveSession(entry.session, drainTask: entry.drainTask, graceDuration: driveGrace)
                }
            }
            for worker in workersToShutdown {
                group.addTask { await worker.shutdown(fastShutdown: fast) }
            }
            for task in cancelledStartTasks {
                group.addTask {
                    if let worker = try? await task.value {
                        await worker.shutdown(fastShutdown: fast)
                    }
                }
            }
            group.addTask {
                await coord.shutdownLocalSubprocessesOnly()
            }
        }
    }

    // MARK: - Internal Helpers

    private func resolveValidatedToolchain(for proxyConfig: ProxyConfig) async throws -> (colabURL: URL, cliPythonURL: URL, certifiBundlePath: String?) {
        let snapshot = await toolchainProvider()
        let (colabURL, cliPythonURL) = try ComputeInfraHelpers.validateToolchainForNetwork(snapshot, proxyConfig: proxyConfig)
        return (colabURL, cliPythonURL, snapshot.certifiBundlePath)
    }

    private func makeSubprocessEnv(proxyConfig: ProxyConfig, certifiBundlePath: String? = nil, extraEnvironment: [String: String] = [:]) throws -> [String: String] {
        try Self.buildSubprocessEnvironment(proxyConfig: proxyConfig, baseEnvironment: baseEnvironmentProvider(), homeDirectory: homeDirectoryURL, certifiBundlePath: certifiBundlePath, extraEnvironment: extraEnvironment)
    }

    private func ensureProxyGuardScriptOnDisk() throws -> URL {
        if let cached = cachedProxyGuard {
            var st = stat()
            if lstat(cached.url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
               st.st_dev == cached.dev, st.st_ino == cached.ino, st.st_size == cached.size,
               st.st_mtimespec.tv_sec == cached.mtimeSec, st.st_mtimespec.tv_nsec == cached.mtimeNsec
            {
                return cached.url
            }
        }
        try paths.ensureBaseDirectories()
        let scriptsDir = paths.computeDirectoryURL.appendingPathComponent("scripts", isDirectory: true)
        try ComputeInfraHelpers.ensurePrivateDirectory(scriptsDir)
        let guardURL = scriptsDir.appendingPathComponent("proxy_guard.py", isDirectory: false)
        try AtomicFileStore.writeAtomically(Data(ColabPythonBridgeScripts.proxyGuard.utf8), to: guardURL, permissions: 0o600)
        var st = stat()
        if lstat(guardURL.path, &st) == 0 {
            cachedProxyGuard = ProxyGuardDiskCache(url: guardURL, dev: st.st_dev, ino: st.st_ino, size: st.st_size, mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
        }
        return guardURL
    }

    private struct UnassignBridgeOutcome: Sendable { let ok: Bool; let verifiedAbsent: Bool; let errorCode: String?; let errorType: String?; let httpStatus: Int? }

    private static func mapUnassignBridgeError(_ o: UnassignBridgeOutcome) -> ComputeBackendError {
        switch o.errorCode {
        case "slot_not_found", "keyring_unavailable", "invalid_slot_payload": return .keyringUnavailable
        case "keyring_timeout": return .proxyOffline
        case "invalid_endpoint", "invalid_arguments": return .backendFailure(code: o.errorCode!)
        default: break
        }
        if let st = o.httpStatus {
            if st == 401 || st == 403 { return .oauthAuthorizationRequired }
            if st == 429 || (500...599).contains(st) { return .proxyOffline }
        }
        if let lower = o.errorType?.lowercased() {
            if ["timeout", "proxy", "connection", "ssl", "socks", "urlerror"].contains(where: { lower.contains($0) }) { return .proxyOffline }
            if lower.contains("keyring") { return .keyringUnavailable }
        }
        return .backendFailure(code: o.errorCode ?? o.errorType ?? "unassign_bridge_failed")
    }

    private func runUnassignEndpointBridge(
        cliPythonURL: URL, stateFileURL: URL, endpoint: String, accountID: String, environment: [String: String],
        skipUnassign: Bool, skipVerify: Bool, verifyTimeout: Duration, verifyPollInterval: Duration
    ) async throws -> UnassignBridgeOutcome {
        let vt = max(0.0, Self.durationSeconds(verifyTimeout))
        let pi = max(0.05, Self.durationSeconds(verifyPollInterval))
        var args = ["-c", ColabPythonBridgeScripts.unassignEndpointBridge, "--config", stateFileURL.path, "--endpoint", endpoint, "--account-id", accountID, "--timeout", "10", "--skip-state-remove", "--verify-timeout", String(format: "%.3f", vt), "--verify-poll-interval", String(format: "%.3f", pi)]
        if skipUnassign { args.append("--skip-unassign") }
        if skipVerify { args.append("--skip-verify") }

        let cmd = try await Self.runStreamingCommand(executable: cliPythonURL, arguments: args, environment: environment, timeout: .seconds(Int64(max(25.0, ceil(vt) + 15.0))), abortOnNonInteractiveOAuthPrompt: true)
        if cmd.exit.oauthPromptDetected { await slotCoordinator.invalidateActiveSlotVerification(); throw ComputeBackendError.oauthAuthorizationRequired }
        if cmd.exit.cancelled || Task.isCancelled { throw ComputeBackendError.cancelled }
        if cmd.exit.timedOut { throw ComputeBackendError.proxyOffline }
        if let lastLine = cmd.stdout.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).last(where: { !$0.isEmpty }),
           let data = lastLine.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        {
            let ok = (obj["ok"] as? Bool) ?? false
            let httpStatus = obj["http_status"] as? Int
            if httpStatus == 401 || httpStatus == 403 { await slotCoordinator.invalidateActiveSlotVerification() }
            return UnassignBridgeOutcome(ok: ok, verifiedAbsent: ok && ((obj["verified_absent"] as? Bool) ?? false), errorCode: obj["error_code"] as? String, errorType: obj["error_type"] as? String, httpStatus: httpStatus)
        }
        if cmd.exit.exitCode != 0 { throw ColabSlotCoordinator.mapCLIError(stdout: cmd.stdout, stderr: cmd.stderr, exitCode: cmd.exit.exitCode) }
        return UnassignBridgeOutcome(ok: false, verifiedAbsent: false, errorCode: "bridge_unparsed", errorType: nil, httpStatus: nil)
    }

    private func pollUntilEndpointAbsentViaSessions(accountID: String, endpoint: String) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: stopVerificationTimeout)
        var delay = max(.milliseconds(50), stopVerificationPollInterval)
        var firstAttempt = true, sawSuccess = false
        var lastError: (any Error)?
        while firstAttempt || ContinuousClock.now < deadline {
            firstAttempt = false
            if Task.isCancelled { throw ComputeBackendError.cancelled }
            do {
                let sessions = try await listServerSessions(accountID: accountID)
                sawSuccess = true; lastError = nil
                if !sessions.contains(where: { $0.endpoint == endpoint }) { return true }
            } catch let err as ComputeBackendError {
                switch err { case .cancelled, .oauthAuthorizationRequired, .keyringUnavailable: throw err; default: lastError = err }
            } catch is CancellationError { throw ComputeBackendError.cancelled }
            catch { lastError = error }
            if ContinuousClock.now >= deadline { break }
            try await Task.sleep(for: delay)
            delay = .milliseconds(max(50, min(2000, Int64(Self.durationSeconds(delay) * 1500.0))))
        }
        if !sawSuccess, let lastError { throw lastError }
        return false
    }

    private static func runStreamingCommand(
        executable: URL, arguments: [String], environment: [String: String], timeout: Duration?,
        abortOnNonInteractiveOAuthPrompt: Bool, stdinPayload: String? = nil, onStdoutLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> (stdout: String, stderr: String, exit: StreamingProcessExitResult) {
        let session = try StreamingProcessSession.launch(configuration: StreamingProcessConfiguration(
            executable: executable, arguments: arguments, environment: environment,
            enableStdin: stdinPayload != nil, timeout: timeout, abortOnNonInteractiveOAuthPrompt: abortOnNonInteractiveOAuthPrompt
        ))
        if let stdinPayload {
            if !stdinPayload.isEmpty { _ = try? session.writeStdin(Data(stdinPayload.utf8)) }
            session.closeStdin()
        }
        return await withTaskCancellationHandler {
            let maxOut = (onStdoutLine != nil) ? 256 : 16_384
            let maxErr = (onStdoutLine != nil) ? 512 : 16_384
            var outLines: [String] = [], errLines: [String] = []
            var exitResult = StreamingProcessExitResult(exitCode: -1)
            for await event in session.events {
                switch event {
                case .stdoutLine(let line):
                    outLines.append(line)
                    if outLines.count > maxOut * 2 { outLines.removeFirst(outLines.count - maxOut) }
                    onStdoutLine?(line)
                case .stderrLine(let line):
                    errLines.append(line)
                    if errLines.count > maxErr * 2 { errLines.removeFirst(errLines.count - maxErr) }
                case .exited(let res): exitResult = res
                }
            }
            if outLines.count > maxOut { outLines.removeFirst(outLines.count - maxOut) }
            if errLines.count > maxErr { errLines.removeFirst(errLines.count - maxErr) }
            let finalExit = await session.waitUntilExited()
            if finalExit.exitCode != -1 || exitResult.exitCode == -1 { exitResult = finalExit }
            return (outLines.joined(separator: "\n"), errLines.joined(separator: "\n"), exitResult)
        } onCancel: { session.terminate() }
    }

    private func logInfo(_ message: String) { Self.logger.info("\(message, privacy: .public)"); logCenter?.info(category: logCategory, source: "Compute", message) }
    private func logWarning(_ message: String) { Self.logger.warning("\(message, privacy: .public)"); logCenter?.warning(category: logCategory, source: "Compute", message) }
    private func logCLIErrorSummary(command: String, exitCode: Int32, stdout: String, stderr: String) {
        let msg = Self.formatCLIErrorLog(command: command, exitCode: exitCode, stdout: stdout, stderr: stderr)
        Self.logger.warning("\(msg, privacy: .public)"); logCenter?.warning(category: logCategory, source: "Compute", msg)
    }

    private static func formatCLIErrorLog(command: String, exitCode: Int32, stdout: String, stderr: String) -> String {
        let primary = sanitizeLogSummary(stderr)
        let fb = primary.isEmpty ? sanitizeLogSummary(stdout) : primary
        return fb.isEmpty ? "\(command) failed with exit code \(exitCode)" : "\(command) failed (exit \(exitCode)): \(fb)"
    }

    private static func replaceRegex(_ regex: NSRegularExpression?, in text: String, template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text), withTemplate: template)
    }

    public static func sanitizeDiagnosticDetail(
        _ raw: String, homeDirectory: URL? = nil, extraSecrets: [String] = [],
        maxCharacters: Int = ComputeDiagnosticBundleFormatter.maxDetailCharacters
    ) -> String? {
        var text = raw
        for secret in extraSecrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[REDACTED]")
            let b64 = Data(secret.utf8).base64EncodedString()
            if !b64.isEmpty { text = text.replacingOccurrences(of: b64, with: "[REDACTED]") }
        }
        text = replaceRegex(tunnelTokenRegex, in: text, template: "$1[REDACTED]")
        if let homePath = homeDirectory?.standardizedFileURL.path, !homePath.isEmpty, homePath != "/" {
            text = text.replacingOccurrences(of: homePath, with: "~")
        }
        text = replaceRegex(macOSUserHomeRegex, in: text, template: "~")
        return ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(text, maxCharacters: maxCharacters)
    }

    private static func durationSeconds(_ d: Duration) -> Double { Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 }
    private static func formatDurationSeconds(_ d: Duration) -> String {
        let s = durationSeconds(d)
        return abs(s - s.rounded()) < 0.005 ? "\(Int(s.rounded()))s" : String(format: "%.2fs", s)
    }

    static func isLoopbackProxyHost(_ host: String) -> Bool {
        let lower = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "127.0.0.1" || lower == "localhost" || lower == "::1" || lower == "[::1]" || lower.hasPrefix("127.")
    }

    private static func formatTunnelRoutingSummary(_ cfg: ProxyConfig) -> String {
        switch cfg.routingMode {
        case .direct: return "routing=direct proxy=none"
        case .externalProxy:
            let host = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(cfg.normalizedHost.isEmpty ? "127.0.0.1" : cfg.normalizedHost, maxCharacters: 128) ?? "[REDACTED_HOST]"
            switch cfg.portMode {
            case .mixed: return "routing=externalProxy proxy=\(host):\(cfg.effectiveSocksPort) (mixed)"
            case .socks5Only: return "routing=externalProxy proxy=socks5://\(host):\(cfg.effectiveSocksPort) (socks5Only)"
            case .split: return "routing=externalProxy proxy=\(host) (socks=\(cfg.effectiveSocksPort),http=\(cfg.effectiveHttpPort),https=\(cfg.effectiveHttpsPort))"
            }
        }
    }

    private static func scrubSensitiveText(_ raw: String) -> String {
        var s = replaceRegex(cliTokenFlagRegex, in: raw, template: "$1[REDACTED]")
        s = replaceRegex(bearerRegex, in: s, template: "Bearer [REDACTED]")
        s = replaceRegex(jsonSecretRegex, in: s, template: "$1\"[REDACTED]\"")
        s = replaceRegex(kvSecretRegex, in: s, template: "$1$2[REDACTED]")
        s = replaceRegex(hfTokenRegex, in: s, template: "[REDACTED]")
        return replaceRegex(macOSUserHomeRegex, in: s, template: "~")
    }

    public static func sanitizeLogSummary(_ raw: String, maxChars: Int = 240) -> String {
        guard maxChars > 0 else { return "" }
        let scrubbed = scrubSensitiveText(raw)
        let isTraceback = scrubbed.contains("Traceback (most recent call last)") || scrubbed.contains("╭") || scrubbed.contains("╰")
        let collapsed = scrubbed.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " | ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "" }
        if collapsed.count <= maxChars { return collapsed }
        if isTraceback {
            let boxChars = CharacterSet(charactersIn: "╭╮╰╯│─━┌┐└┘┃ \t\r\n")
            let lines = scrubbed.components(separatedBy: .newlines).compactMap { line -> String? in
                let st = line.trimmingCharacters(in: boxChars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                return st.isEmpty ? nil : st
            }
            if !lines.isEmpty {
                let tail = lines.suffix(2).joined(separator: " | ")
                if tail.count >= maxChars { return maxChars <= 4 ? String(tail.suffix(maxChars)) : "... " + String(tail.suffix(maxChars - 4)) }
                let head = lines.first ?? ""
                let avail = maxChars - tail.count - 5
                if lines.count > 2, !head.isEmpty, avail >= 16 { return "\(String(head.prefix(avail))) ... \(tail)" }
                return tail
            }
        }
        return String(collapsed.prefix(maxChars)) + "..."
    }

    private enum TunnelStartupOutcome: Sendable { case exited(StreamingProcessExitResult), portListening, graceElapsed, cancelled }

    private static func waitForTunnelStartupOutcome(collector: TunnelLifecycleCollector, localPort: Int, gracePeriod: Duration) async -> TunnelStartupOutcome {
        if Task.isCancelled { return .cancelled }
        return await withTaskGroup(of: TunnelStartupOutcome.self) { group in
            group.addTask {
                if let early = await collector.waitForEarlyExit(gracePeriod: gracePeriod) { return .exited(early) }
                return Task.isCancelled ? .cancelled : .graceElapsed
            }
            group.addTask {
                while !Task.isCancelled {
                    if Self.isLoopbackPortReachable(localPort) { return .portListening }
                    do { try await Task.sleep(for: .milliseconds(80)) } catch { return .cancelled }
                }
                return .cancelled
            }
            let first = await group.next() ?? .graceElapsed
            group.cancelAll()
            return first
        }
    }

    // MARK: - Pure Parsers, State Helpers & Socket Probes

    public static func isValidEndpoint(_ endpoint: String) -> Bool {
        let scalars = Array(endpoint.unicodeScalars)
        guard scalars.count >= 3, scalars.count <= 256, !endpoint.contains("..") else { return false }
        let isAN: (UnicodeScalar) -> Bool = { ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") }
        guard isAN(scalars.first!), isAN(scalars.last!),
              scalars.allSatisfy({ isAN($0) || $0 == "." || $0 == "_" || $0 == ":" || $0 == "-" })
        else { return false }
        guard !scalars.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return false }
        return scalars.contains(where: { $0 == "-" || $0 == "_" || $0 == ":" || ($0 >= "0" && $0 <= "9") })
    }

    private static func posixShellQuote(_ raw: String) -> String { "'" + raw.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static func isLoopbackPortAvailable(_ port: Int) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        var reuse: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian); addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        return withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
    }

    private static func isLoopbackPortReachable(_ port: Int, timeoutMs: Int32 = 25) -> Bool {
        guard (1...65_535).contains(port) else { return false }
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian); addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, timeoutMs) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else { return false }
        var soError: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &len) == 0 && soError == 0
    }

    static func resolveSupportedSSHIdentityPath(homeDirectory: URL) -> String? {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        for name in [Self.dedicatedSSHKeyFilename, "id_ed25519", "id_ecdsa"] {
            let p = sshDir.appendingPathComponent(name, isDirectory: false).path
            if FileManager.default.isReadableFile(atPath: p) { return p }
        }
        return nil
    }

    static func inspectSSHKeyStatusOnDisk(homeDirectory: URL) -> ComputeSSHKeyStatus {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: sshDir.appendingPathComponent(Self.dedicatedSSHKeyFilename).path) { return .ed25519Ready }
        if fm.fileExists(atPath: sshDir.appendingPathComponent("id_ed25519").path) { return .ed25519Ready }
        if fm.fileExists(atPath: sshDir.appendingPathComponent("id_ecdsa").path) { return .ecdsaReady }
        if fm.fileExists(atPath: sshDir.appendingPathComponent("id_rsa").path) { return .rsaOnly }
        return .missing
    }

    private static func mapSpecificTunnelFailure(exitResult: StreamingProcessExitResult, stderr: String, localPort: Int) -> ComputeBackendError? {
        if exitResult.oauthPromptDetected { return .oauthAuthorizationRequired }
        let lower = stderr.lowercased()
        if let guardErr = classifyProxyGuardExit(exitCode: exitResult.exitCode, combinedLower: lower) { return guardErr }
        if lower.contains("address already in use") || lower.contains("could not request local forwarding") || lower.contains("cannot listen to port") { return .localPortInUse(localPort) }
        if ComputeInfraHelpers.matchesHTTPStatusCode(lower, code: "403") || lower.contains("forbidden") { return .backendFailure(code: "ssh_tunnel_forbidden_403") }
        if ComputeInfraHelpers.matchesContextualColab404(lower) {
            return .sessionLost404
        }
        if ComputeInfraHelpers.matchesHTTPStatusCode(lower, code: "429") || lower.contains("too many requests") || lower.contains("rate limit") { return .sshConcurrencyLimit429 }
        return nil
    }

    private static func isLocalProxyRefusal(stderr: String, proxyConfig: ProxyConfig) -> Bool {
        guard proxyConfig.usesExternalProxy else { return false }
        let lower = stderr.lowercased()
        return ["unable to connect to proxy", "cannot connect to proxy", "failed to connect to proxy", "proxyerror",
                "proxy connection failed", "407 proxy authentication",
                "socksproxyerror", "proxyconnectionerror", "general socks server failure",
                "socks connection", "socks5 connection", "error connecting to socks",
                "could not connect to socks", "socks authentication",
                "connection refused", "connectionrefusederror", "econnrefused"].contains(where: { lower.contains($0) })
    }

    private static func mapTunnelFailure(exitResult: StreamingProcessExitResult, stderr: String, localPort: Int, homeDirectory: URL? = nil) -> ComputeBackendError {
        if let specific = mapSpecificTunnelFailure(exitResult: exitResult, stderr: stderr, localPort: localPort) { return specific }
        return .sshTunnelFailed(exitCode: exitResult.exitCode, detail: sanitizeDiagnosticDetail(stderr, homeDirectory: homeDirectory, maxCharacters: ComputeDiagnosticBundleFormatter.maxDetailCharacters))
    }

    private static func readRawStateJSON(at url: URL) -> [String: Any] {
        guard (try? AtomicFileStore.rejectIfSymlink(at: url)) != nil, FileManager.default.fileExists(atPath: url.path),
              let data = try? AtomicFileStore.readData(at: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj
    }

    private static func writeRawStateJSON(_ object: [String: Any], to url: URL) throws {
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), to: url, permissions: 0o600)
    }

    private static func readLocalManagedSessionMap(stateFileURL: URL) -> [String: String] {
        extractLocalManagedSessionMap(from: readRawStateJSON(at: stateFileURL))
    }

    private static func extractLocalManagedSessionMap(from rawMap: [String: Any]) -> [String: String] {
        var byEp: [String: String] = [:]
        // First pass: native managed session names; second pass: include `himalaya-adopt-` entries so restart recovery preserves adopted instances.
        for (name, raw) in rawMap where !name.hasPrefix(adoptedExternalSessionPrefix) {
            if let d = raw as? [String: Any], let ep = d["endpoint"] as? String, !ep.isEmpty { byEp[ep] = name }
        }
        for (name, raw) in rawMap where name.hasPrefix(adoptedExternalSessionPrefix) {
            if let d = raw as? [String: Any], let ep = d["endpoint"] as? String, !ep.isEmpty, byEp[ep] == nil {
                byEp[ep] = name
            }
        }
        return byEp
    }

    private static func readLocalProxyURLMap(stateFileURL: URL) -> [String: String] {
        extractLocalProxyURLMap(from: readRawStateJSON(at: stateFileURL))
    }

    private static func extractLocalProxyURLMap(from rawMap: [String: Any]) -> [String: String] {
        var byEp: [String: String] = [:]
        for (_, raw) in rawMap {
            guard let d = raw as? [String: Any],
                  let ep = d["endpoint"] as? String, !ep.isEmpty,
                  let rawURL = (d["url"] as? String) ?? (d["runtime_proxy_url"] as? String)
            else { continue }
            let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { byEp[ep] = trimmed }
        }
        return byEp
    }

    private static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: trimmed) { return d }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    private static func isLocalProxyTokenNearExpiry(stateFileURL: URL, sessionName: String?, endpoint: String?) -> Bool {
        let rootObj = readRawStateJSON(at: stateFileURL)
        guard !rootObj.isEmpty else { return false }
        let entry: [String: Any]?
        if let sn = sessionName, let byName = rootObj[sn] as? [String: Any] {
            entry = byName
        } else if let ep = endpoint, !ep.isEmpty {
            entry = rootObj.values.compactMap { $0 as? [String: Any] }.first { ($0["endpoint"] as? String) == ep }
        } else {
            entry = nil
        }
        guard let entry else { return false }
        // Empty/missing proxy token (e.g. from adoptExternalSession, recoverManagedSession, retainLocalSessionBinding)
        // MUST trigger pre-refresh so `proxy_guard.py` does not hit `Client.assign` -> exit 3!
        let token = (entry["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if token.isEmpty { return true }
        guard let expDate = parseISO8601Date(entry["token_expires_at"] as? String) else { return false }
        return expDate.timeIntervalSinceNow < proxyTokenNearExpiryLeadSeconds
    }

    /// Key-level session entry merger matching Python `_himalaya_merge_session_entry`:
    /// preserves `kernel_id`, `session_id`, `url`, and strictly fresher `token`/`token_expires_at`
    /// whenever the endpoint matches (never rolling back a newer token or dropping Jupyter kernel IDs).
    private static func mergeSessionEntry(existing: [String: Any]?, incoming: [String: Any]) -> [String: Any] {
        guard let prev = existing else { return incoming }
        let prevEp = (prev["endpoint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incEp = (incoming["endpoint"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !prevEp.isEmpty && !incEp.isEmpty && prevEp != incEp {
            return incoming
        }
        var out = prev
        for (k, v) in incoming {
            if k == "kernel_id" || k == "session_id" || k == "url" || k == "endpoint" {
                if let s = v as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out[k] = s
                }
            } else if k == "token" || k == "token_expires_at" {
                continue
            } else {
                out[k] = v
            }
        }
        let prevTok = (prev["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let incTok = (incoming["token"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prevExpRaw = prev["token_expires_at"] as? String
        let incExpRaw = incoming["token_expires_at"] as? String
        let prevExp = parseISO8601Date(prevExpRaw)
        let incExp = parseISO8601Date(incExpRaw)
        var keepPrevToken = false
        if !prevTok.isEmpty && incTok.isEmpty {
            keepPrevToken = true
        } else if !prevTok.isEmpty && !incTok.isEmpty, let pe = prevExp, let ie = incExp, pe > ie {
            keepPrevToken = true
        }
        if keepPrevToken {
            out["token"] = prev["token"] ?? ""
            if let prevExpRaw { out["token_expires_at"] = prevExpRaw }
        } else {
            if let t = incoming["token"] { out["token"] = t }
            if let incExpRaw { out["token_expires_at"] = incExpRaw }
            else if let prevExpRaw, incTok == prevTok { out["token_expires_at"] = prevExpRaw }
        }
        return out
    }

    /// Atomically refreshes `token`, `url`, and `token_expires_at` for existing local sessions matching live
    /// `list_assignments()` endpoints (preventing 1-hour runtime proxy token expiry zombie billing), while
    /// preserving `kernel_id`/`session_id`, strictly fresher tokens, and NEVER pruning missing entries.
    private static func refreshLocalProxyTokensAndReadMaps(
        stateFileURL: URL,
        listedSessions: [AssignWorkerListedSession]
    ) -> (managed: [String: String], proxyURLs: [String: String]) {
        var rootObj = readRawStateJSON(at: stateFileURL)
        if !rootObj.isEmpty && !listedSessions.isEmpty {
            var freshByEndpoint: [String: AssignWorkerListedSession] = [:]
            for row in listedSessions where !row.endpoint.isEmpty {
                freshByEndpoint[row.endpoint] = row
            }
            var changed = false
            for (name, rawEntry) in rootObj {
                guard let entry = rawEntry as? [String: Any],
                      let ep = entry["endpoint"] as? String,
                      let fresh = freshByEndpoint[ep]
                else { continue }
                var incoming: [String: Any] = ["endpoint": ep]
                if let tok = fresh.runtimeProxyToken, !tok.isEmpty { incoming["token"] = tok }
                if let url = fresh.runtimeProxyURL, !url.isEmpty { incoming["url"] = url }
                if let exp = fresh.tokenExpiresAtISO, !exp.isEmpty { incoming["token_expires_at"] = exp }
                let merged = mergeSessionEntry(existing: entry, incoming: incoming)
                if (merged["token"] as? String) != (entry["token"] as? String)
                    || (merged["url"] as? String) != (entry["url"] as? String)
                    || (merged["token_expires_at"] as? String) != (entry["token_expires_at"] as? String)
                {
                    rootObj[name] = merged
                    changed = true
                }
            }
            if changed {
                try? writeRawStateJSON(rootObj, to: stateFileURL)
            }
        }
        return (extractLocalManagedSessionMap(from: rootObj), extractLocalProxyURLMap(from: rootObj))
    }

    private static func resolveCollisionFreeSessionName(requested: String, stateFileURL: URL, additionalReservedNames: Set<String> = []) throws -> String {
        let base = sanitizeSessionNameBase(requested)
        let existing = Set(readRawStateJSON(at: stateFileURL).compactMap { ($1 is [String: Any]) ? $0 : nil }).union(additionalReservedNames)
        if !existing.contains(base) { try ColabHistoryRedactor.validateSessionName(base); return base }
        for attempt in 1...99 {
            let suffix = "-\(attempt)"
            let candidate = String(base.prefix(max(1, 63 - suffix.count))) + suffix
            if !existing.contains(candidate) { try ColabHistoryRedactor.validateSessionName(candidate); return candidate }
        }
        let rand = "-" + String(UUID().uuidString.prefix(6)).lowercased()
        let fallback = String(base.prefix(63 - rand.count)) + rand
        try ColabHistoryRedactor.validateSessionName(fallback)
        return fallback
    }

    private static func sanitizeSessionNameBase(_ raw: String) -> String {
        let filtered = String(raw.unicodeScalars.map { s -> Character in
            let ok = (s >= "a" && s <= "z") || (s >= "A" && s <= "Z") || (s >= "0" && s <= "9") || s == "." || s == "_" || s == "-"
            return ok ? Character(s) : "-"
        }).replacingOccurrences(of: "..", with: "-")
        var trimmed = filtered.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
        if trimmed.isEmpty { trimmed = "session" }
        if let f = trimmed.unicodeScalars.first, !((f >= "a" && f <= "z") || (f >= "A" && f <= "Z") || (f >= "0" && f <= "9")) { trimmed = "s-\(trimmed)" }
        return String(trimmed.prefix(56))
    }

    private static func makeSyntheticSessionName(for endpoint: String) throws -> String {
        let base = sanitizeSessionNameBase("\(adoptedExternalSessionPrefix)\(endpoint)")
        try ColabHistoryRedactor.validateSessionName(base)
        return base
    }

    static func parseUsageSnapshot(stdout: String, now: Date) -> ComputeUsageSnapshot {
        let cleaned = ComputeInfraHelpers.stripColabBannerLines(stdout)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return ComputeUsageSnapshot(
                balanceCU: max(0.0, doubleField(obj["balance_cu"] ?? obj["balance"] ?? obj["compute_units"]) ?? 0.0),
                usageRateCUPerHour: max(0.0, doubleField(obj["usage_rate_cu_per_hour"] ?? obj["rate"] ?? obj["consumption_rate"]) ?? 0.0),
                activeAssignments: max(0, intField(obj["active_assignments"] ?? obj["assignments"]) ?? 0),
                fetchedAt: now
            )
        }
        var balance = 0.0, rate = 0.0, active = 0
        for line in cleaned.components(separatedBy: .newlines) {
            let lower = line.lowercased()
            if lower.contains("balance") || lower.contains("remaining") { if let v = firstDouble(in: line) { balance = v } }
            else if lower.contains("rate") || lower.contains("/h") || lower.contains("per hour") { if let v = firstDouble(in: line) { rate = v } }
            else if lower.contains("assignment") || lower.contains("active") { if let v = firstInt(in: line) { active = v } }
        }
        return ComputeUsageSnapshot(balanceCU: max(0.0, balance), usageRateCUPerHour: max(0.0, rate), activeAssignments: max(0, active), fetchedAt: now)
    }

    public static func parseServerSessions(
        stdout: String,
        accountID: String,
        localManagedByEndpoint: [String: String],
        localProxyURLByEndpoint: [String: String] = [:]
    ) -> [ColabServerSession] {
        let cleaned = ComputeInfraHelpers.stripColabBannerLines(stdout, keepPipedSessionRows: true)
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if (trimmed.hasPrefix("[") || trimmed.hasPrefix("{")), let data = trimmed.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: data) {
            let rows = (parsed as? [[String: Any]]) ?? ((parsed as? [String: Any]).flatMap { ($0["sessions"] ?? $0["assignments"]) as? [[String: Any]] }) ?? []
            return rows.compactMap { row in
                guard let endpoint = row["endpoint"] as? String, !endpoint.isEmpty else { return nil }
                let rawName = ((row["name"] as? String) ?? (row["session_name"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normName = (rawName?.isEmpty == false && rawName != "[?]" && rawName != "?") ? rawName : nil
                let hwLabel = (row["accelerator"] as? String) ?? (row["gpu"] as? String) ?? (row["hardware"] as? String) ?? "GPU"
                let accel = ColabAccelerator.parseCLIHardware(hwLabel)
                let managedName = localManagedByEndpoint[endpoint]
                let origin: ColabSessionOrigin = managedName != nil ? .managedByHimalaya : (normName == nil ? .unnamedExternal : ((row["origin"] as? String)?.lowercased() == "browser" ? .externalBrowser : .externalTerminal))
                let rawProxyURL = (row["runtime_proxy_url"] as? String) ?? (row["url"] as? String) ?? localProxyURLByEndpoint[endpoint]
                let region = ColabRuntimeRegion.parse(runtimeProxyURL: rawProxyURL)
                return ColabServerSession(
                    endpoint: endpoint, sessionName: normName ?? managedName, accelerator: accel, hardwareLabel: hwLabel,
                    isHighMem: (row["high_mem"] as? Bool) ?? (row["is_high_mem"] as? Bool) ?? false,
                    origin: origin, estimatedCUPerHour: accel?.estimatedCUPerHour ?? 0.0, ageMinutes: intField(row["age_minutes"]), accountID: accountID,
                    runtimeRegion: region
                )
            }
        }

        var sessions: [ColabServerSession] = []
        for rawLine in cleaned.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowerLine = line.lowercased()
            guard !line.isEmpty, !lowerLine.hasPrefix("name"), !lowerLine.hasPrefix("no active"), !line.hasPrefix("---") else { continue }
            let pipeSegments = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            let headerTokens = (pipeSegments.first ?? line).split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard headerTokens.count >= 2 else { continue }
            let rawToken = headerTokens[0]
            let allTokens = line.split(whereSeparator: { $0.isWhitespace || $0 == "|" }).map(String.init)
            guard (rawToken.hasPrefix("[") && rawToken.hasSuffix("]") && rawToken.count >= 2) || line.contains("|") || allTokens.contains(where: { $0.hasPrefix("m-s-") || $0.hasPrefix("ep-") }) else { continue }

            let strippedName = (rawToken.hasPrefix("[") && rawToken.hasSuffix("]") && rawToken.count >= 2) ? String(rawToken.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces) : rawToken
            let isUnnamed = strippedName.isEmpty || strippedName == "?"
            let endpoint = headerTokens.dropFirst().first(where: { isValidEndpoint($0) }) ?? allTokens.first(where: { $0.hasPrefix("m-s-") || $0.hasPrefix("ep-") }) ?? headerTokens[1]
            guard isValidEndpoint(endpoint) else { continue }

            let hwFromPipe = pipeSegments.dropFirst().first(where: { $0.lowercased().hasPrefix("hardware:") }).map { $0.dropFirst("hardware:".count).trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
            let hwToken = hwFromPipe ?? allTokens.first(where: { ColabAccelerator.parseCLIHardware($0) != nil }) ?? "GPU"
            let accel = ColabAccelerator.parseCLIHardware(hwToken)
            let managedName = localManagedByEndpoint[endpoint]
            let origin: ColabSessionOrigin = managedName != nil ? .managedByHimalaya : (isUnnamed ? .unnamedExternal : .externalTerminal)
            let inlineProxyToken = allTokens.first(where: { $0.contains("://") || $0.contains(".colab.dev") })
            let region = ColabRuntimeRegion.parse(runtimeProxyURL: inlineProxyToken ?? localProxyURLByEndpoint[endpoint])
            sessions.append(ColabServerSession(
                endpoint: endpoint, sessionName: managedName ?? (isUnnamed ? nil : strippedName), accelerator: accel, hardwareLabel: hwToken,
                isHighMem: lowerLine.contains("high-ram") || lowerLine.contains("high-mem") || lowerLine.contains("highmem"),
                origin: origin, estimatedCUPerHour: accel?.estimatedCUPerHour ?? 0.0, ageMinutes: nil, accountID: accountID,
                runtimeRegion: region
            ))
        }
        return sessions
    }

    private static func parseAllocatedRuntimeProxyURL(stdout: String, sessionName: String, stateFileURL: URL) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let u = ((obj["runtime_proxy_url"] as? String) ?? (obj["url"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !u.isEmpty
        {
            return u
        }
        if let entry = readRawStateJSON(at: stateFileURL)[sessionName] as? [String: Any],
           let u = ((entry["url"] as? String) ?? (entry["runtime_proxy_url"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
           !u.isEmpty
        {
            return u
        }
        return nil
    }

    private static func parseAllocatedEndpoint(stdout: String, stderr: String, sessionName: String, stateFileURL: URL) -> String? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let ep = obj["endpoint"] as? String, !ep.isEmpty { return ep }
        for line in "\(stdout)\n\(stderr)".components(separatedBy: .newlines) {
            if let m = allocatedEndpointRegex?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)), let r = Range(m.range(at: 1), in: line) {
                let c = String(line[r]).trimmingCharacters(in: CharacterSet(charactersIn: ",;\"'"))
                if isValidEndpoint(c) { return c }
            }
            for token in line.split(whereSeparator: { $0.isWhitespace }) {
                let c = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ",;\"'()[]"))
                if (c.hasPrefix("m-s-") || c.hasPrefix("ep-")) && isValidEndpoint(c) { return c }
            }
        }
        if let entry = readRawStateJSON(at: stateFileURL)[sessionName] as? [String: Any], let ep = entry["endpoint"] as? String, isValidEndpoint(ep) { return ep }
        return nil
    }

    private static func parseMeasuredVRAMGB(stdout: String) -> Double? {
        for line in stdout.components(separatedBy: .newlines) {
            if let r = line.range(of: "HIMALAYA_VRAM_MIB:"), let mib = Double(String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)), mib.isFinite, mib > 0 {
                return (mib / 1024.0 * 10.0).rounded() / 10.0
            }
        }
        return nil
    }

    private static func parseDriveVerificationResult(stdout: String) -> ComputeDriveMountResult {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_DRIVE_CHECK:"),
                  let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            return ComputeDriveMountResult(
                isMounted: (obj["mounted"] as? Bool) ?? false, mountPoint: obj["mount_point"] as? String,
                verifiedViaProcMounts: (obj["fuse_present"] as? Bool) ?? false, hasMyDriveDirectory: (obj["my_drive_present"] as? Bool) ?? false
            )
        }
        return ComputeDriveMountResult(isMounted: false, mountPoint: nil, verifiedViaProcMounts: false, hasMyDriveDirectory: false)
    }

    static func parseWorkloadProgress(from line: String) -> ComputeWorkloadProgress? {
        guard let r = line.range(of: "HIMALAYA_WORKLOAD_PROGRESS:"),
              let data = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawStage = obj["stage"] as? String, let stage = ComputeWorkloadStage(rawValue: rawStage) else { return nil }
        return ComputeWorkloadProgress(
            stage: stage, fractionCompleted: doubleField(obj["fraction"]) ?? 0.0,
            downloadedGB: doubleField(obj["downloaded_gb"]), totalGB: doubleField(obj["total_gb"]),
            oldServerStopped: (obj["old_server_stopped"] as? Bool) ?? false
        )
    }

    static func hasRemoteExecutionErrorOutput(stdout: String, stderr: String) -> Bool {
        if stdout.contains("HIMALAYA_WORKLOAD_ERR:") || stderr.contains("HIMALAYA_WORKLOAD_ERR:") { return true }
        if stdout.contains("HIMALAYA_WORKLOAD_READY") { return false }
        let errLower = stderr.lowercased()
        let markers = ["traceback (most recent call last):", "syntaxerror:", "indentationerror:", "systemexit:", "an exception has occurred, use %tb"]
        return markers.contains { errLower.contains($0) }
    }

    static func parseStructuredWorkloadError(stdout: String, stderr: String, extraSecrets: [String] = []) -> (code: String, detail: String?)? {
        for line in (stdout + "\n" + stderr).components(separatedBy: .newlines).reversed() {
            guard let r = line.range(of: "HIMALAYA_WORKLOAD_ERR:") else { continue }
            let rem = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rem.isEmpty else { continue }
            let end = rem.firstIndex(where: { !($0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")) }) ?? rem.endIndex
            let token = String(rem[..<end]).lowercased()
            guard !token.isEmpty else { continue }
            var detail = String(rem[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.hasPrefix("|") || detail.hasPrefix(":") { detail = String(detail.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
            return (token, detail.isEmpty ? nil : sanitizeDiagnosticDetail(detail, extraSecrets: extraSecrets, maxCharacters: 600))
        }
        return nil
    }

    static func classifyBootstrapFailure(stdout: String, stderr: String, exitCode: Int32, extraSecrets: [String] = []) -> ComputeBackendError {
        if let s = parseStructuredWorkloadError(stdout: stdout, stderr: stderr, extraSecrets: extraSecrets) {
            return .backendFailure(code: (s.detail?.isEmpty == false) ? "\(s.code) | \(s.detail!)" : s.code)
        }
        let combined = "\(stdout)\n\(stderr)".lowercased()
        let isLost = combined.contains("appears to be lost") || (combined.contains("session") && (combined.contains("404/401") || combined.contains("not found")))
            || combined.contains("no such session") || combined.contains("runtime disconnected") || combined.contains("runtime has been disconnected")
            || (combined.contains("/tun/m/") && (combined.contains("404") || combined.contains("401") || combined.contains("not found") || combined.contains("gone")))
            || ((combined.contains("colab.research.google.com") || combined.contains("colab.pa.googleapis.com")) && (combined.contains("404") || combined.contains("not_found")))
        if isLost { return .sessionLost404 }

        let isOAuth = combined.contains("to authorize colab-cli") || combined.contains("invalid_grant")
            || (combined.contains("refresh token") && (combined.contains("expired") || combined.contains("revoked") || combined.contains("invalid")))
            || ((combined.contains("colab.research.google.com") || combined.contains("colab.pa.googleapis.com") || combined.contains("oauth2.googleapis.com") || combined.contains("colab-cli")) && (combined.contains("401") || combined.contains("unauthorized")))
        if isOAuth { return .oauthAuthorizationRequired }

        let primaryRaw = stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? stdout : stderr
        func makeBackendFailure(_ code: String) -> ComputeBackendError {
            if let s = sanitizeDiagnosticDetail(primaryRaw, extraSecrets: extraSecrets, maxCharacters: 600), !s.isEmpty { return .backendFailure(code: "\(code) | \(s)") }
            return .backendFailure(code: code)
        }

        let remoteCrashMarkers = ["huggingface.co", "urllib.error.httperror", "urllib.error.urlerror", "traceback (most recent call last)",
                                  "workload_exited_early", "workload_warmup_timeout", "workload_warmup_failed", "workload_healthcheck_timeout",
                                  "no_gguf_files_in_repo", "incomplete_gguf_shards", "no_comfyui_checkpoint_in_repo", "unable_to_download_prebuilt_llama_server",
                                  "incomplete_download", "no space left on device"]
        if remoteCrashMarkers.contains(where: { combined.contains($0) }) {
            let code: String
            if combined.contains("no space left on device") { code = "disk_insufficient" }
            else if combined.contains("http error 401") { code = "hf_auth_401" }
            else if combined.contains("http error 403") { code = "hf_auth_403" }
            else if combined.contains("incomplete_gguf_shards") { code = "incomplete_gguf_shards" }
            else if combined.contains("http error 404") || combined.contains("no_gguf_files_in_repo") || combined.contains("no_comfyui_checkpoint_in_repo") { code = "hf_not_found_404" }
            else if combined.contains("workload_warmup_timeout") || combined.contains("workload_healthcheck_timeout") { code = "warmup_timeout" }
            else if combined.contains("timed out") || combined.contains("timeouterror") { code = "download_timeout" }
            else if combined.contains("out of memory") || combined.contains("cudamalloc") || combined.contains("cuda error") { code = "server_start_oom" }
            else if combined.contains("workload_exited_early") { code = "workload_exited_early" }
            else if combined.contains("workload_warmup_failed") { code = "workload_warmup_failed" }
            else { code = "remote_workload_exit_\(exitCode)" }
            return makeBackendFailure(code)
        }

        let fallback = ColabSlotCoordinator.mapCLIError(stdout: stdout, stderr: stderr, exitCode: exitCode)
        switch fallback {
        case .sessionLost404, .oauthAuthorizationRequired, .allocationCapacity503:
            return makeBackendFailure((combined.contains("timed out") || combined.contains("readtimeout")) ? "download_timeout" : "remote_workload_exit_\(exitCode)")
        default: return fallback
        }
    }

    static func estimatedKVCacheBudgetGB(forContextWindow cw: Int) -> Double {
        if cw <= 16_384 { return 1.5 }
        if cw <= 32_768 { return 3.0 }
        if cw <= 65_536 { return 6.0 }
        let scaled = 6.0 * (Double(cw) / 65_536.0)
        return (scaled * 10.0).rounded() / 10.0
    }
    static func computeVRAMBudgetGB(capacityGB: Double, contextWindow: Int) -> Double {
        max(1.0, ComputeVRAMEstimator.maxWeightsBudgetGiB(
            capacityGiB: capacityGB,
            kvCacheGiB: estimatedKVCacheBudgetGB(forContextWindow: contextWindow)
        ))
    }

    private static func parseCloudflareURL(stdout: String) -> URL? {
        for line in stdout.components(separatedBy: .newlines).reversed() {
            if let r = line.range(of: "HIMALAYA_CF_URL:"),
               let url = URL(string: String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)),
               url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty { return url }
        }
        return nil
    }

    static func parseCloudflareErrorCode(stdout: String, stderr: String) -> String? {
        for raw in [stderr, stdout] {
            for line in raw.components(separatedBy: .newlines).reversed() {
                if let r = line.range(of: "HIMALAYA_CF_ERROR_CODE:") {
                    let code = String(line[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !code.isEmpty { return code }
                }
            }
        }
        return nil
    }

    static func isCloudflareRateLimitOutput(stdout: String, stderr: String) -> Bool {
        let lower = "\(stderr)\n\(stdout)".lowercased()
        let markers = [
            "status 429", "429 too many requests", "too many requests",
            "tunnelstore", "rate limit", "error code: 1015",
            "http 429", "code 429", "429:"
        ]
        return markers.contains(where: { lower.contains($0) })
    }

    /// Extracts actionable `cloudflared` error output by filtering `[colab]` upgrade banners,
    /// `HIMALAYA_CF_PROGRESS` markers, and IPython `SystemExit` boilerplate before truncation so
    /// tail-truncated logs and 256-char timeline entries always retain the root cause.
    public static func extractCloudflareDiagnosticDetail(
        stdout: String,
        stderr: String,
        homeDirectory: URL? = nil,
        extraSecrets: [String] = [],
        maxCharacters: Int = ComputeDiagnosticBundleFormatter.maxDetailCharacters
    ) -> String? {
        func isNoiseLine(_ trimmed: String) -> Bool {
            if trimmed.isEmpty { return true }
            let low = trimmed.lowercased()
            if low.hasPrefix("[colab]") { return true }
            if trimmed.hasPrefix("HIMALAYA_CF_PROGRESS:") || trimmed.hasPrefix("HIMALAYA_CF_ERROR_CODE:") { return true }
            if low.hasPrefix("an exception has occurred, use %tb") { return true }
            if low == "systemexit: 1" || low == "systemexit: 0" { return true }
            if low.contains("interactiveshell.py:") && low.contains("userwarning: to exit:") { return true }
            if low.hasPrefix("warn(\"to exit: use 'exit'") || low.hasPrefix("warn('to exit: use \"exit\"") { return true }
            return false
        }

        var cfErrorHeadline: String?
        var bodyLines: [String] = []
        for raw in [stderr, stdout] {
            for line in raw.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if isNoiseLine(trimmed) { continue }
                if let r = trimmed.range(of: "HIMALAYA_CF_ERROR:") {
                    let msg = String(trimmed[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !msg.isEmpty { cfErrorHeadline = msg }
                    continue
                }
                bodyLines.append(trimmed)
            }
        }

        // Preserve any high-signal `cloudflared` failure lines at the tail so suffix truncation never drops them.
        var signalLines: [String] = []
        let signalMarkers = [
            "status 429", "tunnelstore", "429", "err ", "failed", "error",
            "invalid", "unauthorized", "timed out", "refused", "permission denied", "exec format"
        ]
        for line in bodyLines {
            let low = line.lowercased()
            if signalMarkers.contains(where: { low.contains($0) }) {
                if signalLines.last != line { signalLines.append(line) }
            }
        }

        var ordered: [String] = []
        if !bodyLines.isEmpty {
            ordered.append(contentsOf: bodyLines)
        }
        if let headline = cfErrorHeadline {
            let formatted = "HIMALAYA_CF_ERROR: \(headline)"
            if ordered.last != formatted { ordered.append(formatted) }
        } else if let topSignal = signalLines.last, ordered.last != topSignal {
            ordered.append(topSignal)
        }

        let fallbackRaw = ordered.isEmpty ? "\(stderr)\n\(stdout)" : ordered.joined(separator: "\n")
        return sanitizeDiagnosticDetail(fallbackRaw, homeDirectory: homeDirectory, extraSecrets: extraSecrets, maxCharacters: maxCharacters)
    }

    static func readPersistedMaxRunMinutes(historyFileURL: URL) -> Int {
        let fb = ComputeGuardsConfig().maxRunMinutes
        guard (try? AtomicFileStore.rejectIfSymlink(at: historyFileURL)) != nil, FileManager.default.fileExists(atPath: historyFileURL.path),
              let data = try? AtomicFileStore.readData(at: historyFileURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let guards = obj["guardsConfig"] as? [String: Any],
              let raw = intField(guards["maxRunMinutes"]), raw <= 0 || raw >= 15 else { return fb }
        return raw <= 0 ? ComputeGuardsConfig.unlimitedMaxRunMinutes : raw
    }

    static func resolveGGUFRepoID(_ rawRepo: String) -> String {
        rawRepo.lowercased() == "meta-llama/llama-3.1-8b-instruct" ? "bartowski/Meta-Llama-3.1-8B-Instruct-GGUF" : rawRepo
    }

    // MARK: - Remote Workload Bootstrap Script Builder (Recipe-Targeted, Child-PID Protected, Parallel Multi-Range DL)

    static func buildRemoteWorkloadScript(
        prelude: String,
        config: ComputeDraftConfig,
        maxRunMinutes: Int = ComputeGuardsConfig().maxRunMinutes,
        measuredVRAMGB: Double? = nil,
        preserveWatchdogDeadline: Bool = false
    ) -> String {
        let customTrim = config.customModelRepoID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let builtInRepo = ComputeModelCatalog.model(id: config.modelID)?.hfRepoID.flatMap { $0.isEmpty ? nil : $0 }
        let resolvedRepo = resolveGGUFRepoID(!customTrim.isEmpty ? customTrim : (builtInRepo ?? config.modelID))
        let sanitizePyStr: (String) -> String = { $0.replacingOccurrences(of: "\\", with: "").replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: "\r", with: "") }
        let safeRepo = sanitizePyStr(resolvedRepo)
        let builtInModel = customTrim.isEmpty ? ComputeModelCatalog.model(id: config.modelID) : nil
        let safeModelID = sanitizePyStr(config.modelID)
        let fallbackDisplayName = resolvedRepo.split(separator: "/").last.map(String.init) ?? resolvedRepo
        let safeDisplayName = sanitizePyStr(builtInModel?.displayName ?? fallbackDisplayName)
        let safeAlias = sanitizePyStr(CodingAgentEndpointDescriptor.makeModelAlias(for: config))
        let sanitizedExtraArgs = (try? ColabLlamaArgsSanitizer.tokenize(config.extraLlamaArgs)) ?? []
        let extraArgsB64 = ((try? JSONSerialization.data(withJSONObject: sanitizedExtraArgs, options: [])) ?? Data("[]".utf8)).base64EncodedString()
        let requestedContextTokens = config.contextLength.tokenCount
        let contextWindow = config.resolvedTargetContextWindow(
            measuredVRAMGB: measuredVRAMGB,
            modelMaxContextTokens: builtInModel?.maxContextTokens
        )
        let effectiveQuant: QuantizationPreset = {
            if config.recipe == .llm && config.quantization == .auto, let m = builtInModel,
               let b = ComputeVRAMEstimator.estimate(config: config, model: m, actualMeasuredVRAMGB: measuredVRAMGB).breakdown { return b.selectedQuantization }
            return config.quantization
        }()
        let vramCap: Double = (measuredVRAMGB.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
            ?? ((config.accelerator.supports80GBStrictFilter && !config.effectiveRequire80GB) ? config.accelerator.conservativeUsableVRAMGiB : config.accelerator.usableVRAMGiB)
        let vramBudgetGB = computeVRAMBudgetGB(capacityGB: vramCap, contextWindow: contextWindow)
        let safeQuant = effectiveQuant.rawValue.replacingOccurrences(of: "\"", with: "")

        let commonScript = """
        \(prelude)
        import base64, concurrent.futures, errno, fcntl, json, math, os, re, shutil, signal, socket, struct, subprocess, sys, textwrap, threading, time, urllib.error, urllib.parse, urllib.request, zipfile

        STATE_DIR = os.environ.get("HIMALAYA_STATE_DIR", "/tmp/himalaya")
        PROC_ROOT = os.environ.get("HIMALAYA_PROC_ROOT", "/proc")
        LOGS_DIR = os.path.join(STATE_DIR, "logs")
        SWAP_LOCK_FILE = os.path.join(STATE_DIR, "swap.lock")
        SWAP_EPOCH_FILE = os.path.join(STATE_DIR, "swap.epoch")
        SWAP_CANCEL_FILE = os.path.join(STATE_DIR, "swap.cancel")
        SWAPD_PID_FILE = os.path.join(STATE_DIR, "swapd.pid")
        WORKLOAD_JSON_FILE = os.path.join(STATE_DIR, "workload.json")
        PREV_SPEC_FILE = os.path.join(STATE_DIR, "prev_spec.json")
        BILLING_START_FILE = os.path.join(STATE_DIR, "billing_start.json")

        WATCHDOG_PID_FILE = "/tmp/himalaya-watchdog.pid"
        WATCHDOG_CFG_FILE = "/tmp/himalaya-watchdog.json"
        WATCHDOG_DEADLINE_FILE = "/tmp/himalaya-watchdog.deadline"
        WATCHDOG_SCRIPT_FILE = "/tmp/himalaya-watchdog.py"
        WATCHDOG_LOG_FILE = "/tmp/himalaya-watchdog.log"
        HEARTBEAT_FILE = "/tmp/himalaya-heartbeat"
        WORKLOAD_READY_FILE = "/tmp/himalaya-workload.ready"
        RECIPE_READY_MARKERS = {"llm": ".himalaya-llama.ready", "comfyui": ".himalaya-comfyui.ready"}
        WORKLOAD_PID_FILE = "/tmp/himalaya-workload.pid"
        WORKLOAD_LOG_FILE = "/tmp/himalaya-workload.log"

        RECIPE = "\(config.recipe.rawValue)"
        MODEL_ID = "\(safeModelID)"
        DISPLAY_NAME = "\(safeDisplayName)"
        MODEL_REPO = "\(safeRepo)"
        MODEL_ALIAS = "\(safeAlias)"
        REQUESTED_CONTEXT_WINDOW = \(requestedContextTokens.map(String.init) ?? "None")
        CONTEXT_WINDOW = \(contextWindow)
        QUANT_PREF = "\(safeQuant)"
        QUANT_IS_AUTO = \((config.recipe == .llm && config.quantization == .auto) ? "True" : "False")
        SELECTED_QUANT = QUANT_PREF
        SELECTED_MMPROJ = None
        SELECTED_MMPROJ_SIZE = 0
        DEFAULT_EXTRA_LLAMA_ARGS = json.loads(base64.b64decode("\(extraArgsB64)").decode("utf-8"))
        VRAM_BUDGET_GB = \(String(format: "%.2f", vramBudgetGB))
        SYSTEM_OVERHEAD_GB = \(String(format: "%.2f", ComputeVRAMEstimator.baseSystemOverheadGiB))
        WEIGHTS_OVERHEAD_RATIO = \(String(format: "%.2f", ComputeVRAMEstimator.weightsOverheadRatio))
        AUTO_HEADROOM_RATIO = \(String(format: "%.2f", ComputeVRAMEstimator.autoQuantSafetyHeadroomRatio))
        MOUNT_DRIVE = \(config.mountDrive ? "True" : "False")
        PORT = \(config.localPort)
        IDLE_TIMEOUT_S = \(config.idleShutdownMinutes <= 0 ? 0 : max(300, config.idleShutdownMinutes * 60))
        MAX_RUN_SECONDS = \(maxRunMinutes <= 0 ? 0 : max(15, maxRunMinutes) * 60)
        PRESERVE_WATCHDOG_DEADLINE = \(preserveWatchdogDeadline ? "True" : "False")
        DISK_SAFETY_MARGIN_BYTES = 4 * 1024 * 1024 * 1024
        DOWNLOAD_PROGRESS_POLL_S = 1.5
        DOWNLOAD_HEARTBEAT_INTERVAL_S = 20.0
        MULTI_RANGE_MIN_BYTES = 64 * 1024 * 1024
        STOP_WAIT_TIMEOUT_S = 30.0
        GPU_MEM_RELEASED_MIB = 1500.0
        FALLBACK_LLAMA_TAGS = ("b13190", "b13186", "b13046")
        NVIDIA_LIB_DIR = "/usr/lib64-nvidia"

        _EMIT_LOCK = threading.Lock()
        _OLD_SERVER_STOPPED = False
        _MY_EPOCH = 0
        _MEASURED_VRAM_GB = None
        _GPU_COMPUTE_CAP = None
        _MEASURED_TOK_PER_SEC = None
        _ACTUAL_CONTEXT_WINDOW = None
        _VM_BOOT_AT_EPOCH = None
        _BILLING_STARTED_AT_EPOCH = None
        _RECIPE_HANDLED_READY = False
        _LAST_KV_TYPE = None
        _LAST_MTP_ENABLED = False
        _LAST_FAILED_PROC = None
        _PREV_SERVING_SPEC = None
        _CURRENT_SERVING_SPEC = None
        _CURRENT_CANDIDATE_SPEC = None
        _LAST_STAGE = "installingWatchdog"
        _LAST_FRACTION = 0.0
        _LAST_DL_GB = None
        _LAST_TOTAL_GB = None

        class _SwapPreemptedError(Exception): pass
        class _SwapCancelledError(Exception): pass
        class _WorkloadFailureError(Exception):
            def __init__(self, code, detail=""):
                super().__init__(detail or code)
                self.code = code
                self.detail = detail

        def _atomic_write_json(path, obj):
            os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
            tmp = f"{path}.tmp.{os.getpid()}.{threading.get_ident()}"
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            try: os.chmod(tmp, 0o600)
            except Exception: pass
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(obj, fh, separators=(",", ":"), sort_keys=True)
                fh.flush()
                os.fsync(fh.fileno())
            os.replace(tmp, path)

        def _read_json_safe(path):
            if not os.path.isfile(path): return None
            try:
                val = json.load(open(path, "r", encoding="utf-8"))
                return val if isinstance(val, dict) else None
            except Exception: return None

        def _read_int_file(path, default=0):
            if not os.path.isfile(path): return default
            try: return int(open(path, "r", encoding="utf-8").read().strip())
            except Exception: return default

        def _is_preempted(my_epoch=None):
            ep = _MY_EPOCH if my_epoch is None else int(my_epoch)
            if ep <= 0: return False
            return _read_int_file(SWAP_EPOCH_FILE, 0) > ep

        def _is_cancelled(my_epoch=None):
            ep = _MY_EPOCH if my_epoch is None else int(my_epoch)
            if ep <= 0: return False
            if os.path.isfile(f"{SWAP_CANCEL_FILE}.{ep}"): return True
            return _read_int_file(SWAP_CANCEL_FILE, 0) >= ep

        def _check_epoch_or_cancel(my_epoch=None):
            if _is_preempted(my_epoch): raise _SwapPreemptedError("epoch_preempted")
            if _is_cancelled(my_epoch): raise _SwapCancelledError("swap_cancelled")

        def _read_proc_starttime(pid):
            if pid is None or pid <= 1: return None
            proc_root = globals().get("PROC_ROOT", "/proc")
            try:
                raw = open(f"{proc_root}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                if rp >= 0:
                    fs = raw[rp + 2:].split()
                    if len(fs) > 19: return fs[19]
            except OSError: pass
            return None

        def _read_proc_pgid(pid):
            if pid is None or pid <= 1: return None
            proc_root = globals().get("PROC_ROOT", "/proc")
            try:
                raw = open(f"{proc_root}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                if rp >= 0:
                    fs = raw[rp + 2:].split()
                    if len(fs) >= 3: return int(fs[2])
            except Exception: pass
            try: return os.getpgid(pid)
            except OSError: return None

        def _query_gpu_memory_used_mib():
            try:
                out = subprocess.check_output(["nvidia-smi", "--query-gpu=memory.used", "--format=csv,noheader,nounits"], text=True, timeout=5).strip()
                vals = [float(ln.strip()) for ln in out.splitlines() if ln.strip()]
                return max(vals) if vals else None
            except Exception: return None

        def _query_gpu_compute_capability():
            try:
                out = subprocess.check_output(["nvidia-smi", "--query-gpu=compute_cap", "--format=csv,noheader,nounits"], text=True, timeout=5).strip()
                vals = [float(ln.strip()) for ln in out.splitlines() if ln.strip()]
                return min(vals) if vals else None
            except Exception: return None

        def _read_vm_boot_epoch(now_ts=None):
            now_v = time.time() if now_ts is None else float(now_ts)
            proc_root = globals().get("PROC_ROOT", "/proc")
            try:
                with open(f"{proc_root}/stat", "r", encoding="utf-8", errors="ignore") as fh:
                    for ln in fh:
                        if ln.startswith("btime "):
                            v = float(ln.split()[1])
                            if math.isfinite(v) and v > 0: return round(v, 3)
            except Exception: pass
            try:
                with open(f"{proc_root}/uptime", "r", encoding="utf-8", errors="ignore") as fh:
                    up = float(fh.read().split()[0])
                    if math.isfinite(up) and up >= 0 and now_v > up: return round(now_v - up, 3)
            except Exception: pass
            return None

        def _ensure_billing_started_at_epoch(now_ts=None):
            now_v = time.time() if now_ts is None else float(now_ts)
            bpath = globals().get("BILLING_START_FILE")
            existing = _read_json_safe(bpath) if bpath else None
            if isinstance(existing, dict):
                raw = existing.get("billing_started_at_epoch")
                if isinstance(raw, (int, float)) and not isinstance(raw, bool) and math.isfinite(raw) and raw > 0:
                    return round(float(raw), 3)
            wl_cur = _read_json_safe(WORKLOAD_JSON_FILE) or {}
            wcfg_cur = _read_json_safe(WATCHDOG_CFG_FILE) or {}
            chosen = None
            for cand in (wl_cur.get("billing_started_at_epoch"), wcfg_cur.get("started"), globals().get("_VM_BOOT_AT_EPOCH"), now_v):
                if isinstance(cand, (int, float)) and not isinstance(cand, bool) and math.isfinite(cand) and cand > 0:
                    chosen = round(float(cand), 3)
                    break
            if bpath and chosen is not None:
                try: _atomic_write_json(bpath, {"billing_started_at_epoch": chosen})
                except Exception: pass
            return chosen

        def _can_bind_loopback_port(port):
            try:
                with socket.create_connection(("127.0.0.1", int(port)), timeout=0.15):
                    return False
            except OSError:
                pass
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                s.bind(("127.0.0.1", int(port)))
                return True
            except OSError:
                return False
            finally:
                try: s.close()
                except OSError: pass

        def _write_workload_state(phase, stage=None, progress=None, serving=None, candidate=None, error=None, rolled_back=False):
            if _MY_EPOCH > 0 and _is_preempted(_MY_EPOCH): return
            cur = _read_json_safe(WORKLOAD_JSON_FILE) or {}
            eff_serving = cur.get("serving") if serving is None else (None if serving is False else serving)
            srv_dict = eff_serving if isinstance(eff_serving, dict) else {}
            if rolled_back and srv_dict:
                eff_model_id = srv_dict.get("model_id") or cur.get("model_id") or globals().get("MODEL_ID")
                eff_display_name = srv_dict.get("display_name") or cur.get("display_name") or globals().get("DISPLAY_NAME")
                eff_quant_pref = srv_dict.get("quant_pref") or srv_dict.get("quant") or globals().get("SELECTED_QUANT") or QUANT_PREF
                eff_tps = srv_dict.get("measured_tok_per_sec")
                eff_ctx = srv_dict.get("actual_context_window") or srv_dict.get("context_window") or CONTEXT_WINDOW
                eff_mmproj = srv_dict.get("mmproj_file")
            else:
                eff_model_id = globals().get("MODEL_ID") or srv_dict.get("model_id")
                eff_display_name = globals().get("DISPLAY_NAME") or srv_dict.get("display_name")
                eff_quant_pref = globals().get("SELECTED_QUANT") or QUANT_PREF
                eff_tps = globals().get("_MEASURED_TOK_PER_SEC") if globals().get("_MEASURED_TOK_PER_SEC") is not None else srv_dict.get("measured_tok_per_sec")
                eff_ctx = globals().get("_ACTUAL_CONTEXT_WINDOW") or srv_dict.get("actual_context_window") or srv_dict.get("context_window") or CONTEXT_WINDOW
                eff_mmproj = globals().get("SELECTED_MMPROJ") if globals().get("SELECTED_MMPROJ") is not None else srv_dict.get("mmproj_file")
            payload = {
                "epoch": _MY_EPOCH,
                "phase": phase,
                "stage": stage or _LAST_STAGE,
                "progress": round(max(0.0, min(1.0, float(_LAST_FRACTION if progress is None else progress))), 4),
                "downloaded_gb": _LAST_DL_GB,
                "total_gb": _LAST_TOTAL_GB,
                "old_server_stopped": bool(_OLD_SERVER_STOPPED),
                "measured_vram_gb": _MEASURED_VRAM_GB,
                "serving": eff_serving,
                "candidate": candidate,
                "error": error,
                "rolled_back": bool(rolled_back),
                "updated_at": round(time.time(), 3),
                "model_id": eff_model_id,
                "display_name": eff_display_name,
                "quant_pref": eff_quant_pref,
                "measured_tok_per_sec": eff_tps,
                "actual_context_window": eff_ctx,
                "mmproj_file": eff_mmproj,
                "vm_boot_at_epoch": globals().get("_VM_BOOT_AT_EPOCH") or cur.get("vm_boot_at_epoch"),
                "billing_started_at_epoch": globals().get("_BILLING_STARTED_AT_EPOCH") or cur.get("billing_started_at_epoch"),
            }
            _atomic_write_json(WORKLOAD_JSON_FILE, payload)

        def _sanitize_err_detail(detail, limit=600):
            if not detail: return ""
            text = str(detail).replace("\\r", " ").replace("\\n", " ")
            secrets = []
            def _collect_secrets(obj, depth=0):
                if depth > 4 or obj is None: return
                if isinstance(obj, str):
                    if len(obj) >= 6: secrets.append(obj)
                elif isinstance(obj, dict):
                    for v in obj.values(): _collect_secrets(v, depth + 1)
                elif isinstance(obj, (list, tuple, set)):
                    for v in obj: _collect_secrets(v, depth + 1)
            _collect_secrets(globals().get("_himalaya_env"))
            for ek, ev in os.environ.items():
                eku = str(ek).upper()
                if any(m in eku for m in ("PROXY", "TOKEN", "KEY", "SECRET", "PASS", "AUTH")) and isinstance(ev, str) and len(ev) >= 6:
                    secrets.append(ev)
            for val in sorted(set(secrets), key=len, reverse=True):
                text = text.replace(val, "[REDACTED]")
            text = re.sub(r"([a-zA-Z][a-zA-Z0-9+.-]{0,15}://)([^/\\s:@]+:[^/\\s@]+)@", r"\\1[REDACTED]@", text)
            text = re.sub(r'(?i)([?&](?:token|access_token|refresh_token|api_key|key|code|secret|password|auth|x-amz-signature|x-amz-security-token|x-amz-credential|signature|sig)=)[^&\\s\\x27"#,;]+', r"\\1[REDACTED]", text)
            text = re.sub(r"(?i)(Bearer\\s+|Basic\\s+)[A-Za-z0-9._~+/=-]{6,}", r"\\1[REDACTED]", text)
            text = re.sub(r"hf_[A-Za-z0-9]{6,}", "hf_[REDACTED]", text)
            return " ".join(text.split())[:limit]

        def _fail(code, detail=""):
            sc = re.sub(r"[^a-z0-9_-]", "_", str(code or "workload_failed").lower()).strip("_") or "workload_failed"
            sd = _sanitize_err_detail(detail)
            if globals().get("_SWAP_MANAGED_MODE", False):
                raise _WorkloadFailureError(sc, sd)
            sys.stderr.write(f"HIMALAYA_WORKLOAD_ERR:{sc}" + (f" | {sd}" if sd else "") + "\\n")
            sys.stderr.flush(); sys.exit(1)

        def _is_oom_failure(returncode=None, text=""):
            if returncode in (-9, 137): return True
            lower = str(text or "").lower()
            return any(m in lower for m in (
                "out of memory", "not enough memory", "insufficient memory",
                "cudamalloc", "cuda error", "cuda_error_out_of_memory", "vk_error_out_of_device_memory",
                "failed to allocate", "failed to allocate buffer",
                "cublas_status_alloc_failed", "ggml_backend_cuda_buffer_type_alloc_buffer",
                "exit:-9", "exit:137",
            ))

        def _classify_exception_code(exc):
            if isinstance(exc, _WorkloadFailureError): return exc.code, exc.detail
            if isinstance(exc, urllib.error.HTTPError):
                c, r = getattr(exc, "code", None), getattr(exc, "reason", "") or str(exc)
                return {401: "hf_auth_401", 403: "hf_auth_403", 404: "hf_not_found_404"}.get(c, "download_failed"), f"HTTP {c} {r}"
            if isinstance(exc, (TimeoutError, socket.timeout, urllib.error.URLError)):
                return "download_timeout", f"{type(exc).__name__}: {exc}"
            if isinstance(exc, OSError) and (getattr(exc, "errno", None) == errno.ENOSPC or "no space left on device" in str(exc).lower()):
                return "disk_insufficient", str(exc)
            msg, lower, en = str(exc or ""), str(exc or "").lower(), type(exc).__name__.lower()
            if "stuck_old_server" in lower: return "stuck_old_server", msg
            if "incomplete_gguf_shards" in lower: return "incomplete_gguf_shards", msg
            if any(k in lower for k in ("no_gguf_files_in_repo", "no_gguf_in_repo", "no_comfyui_checkpoint_in_repo")): return "hf_not_found_404", msg
            if "disk_insufficient" in lower or "no space left on device" in lower: return "disk_insufficient", msg
            if _is_oom_failure(None, msg): return "server_start_oom", msg
            if "timed out" in lower or "timeout" in lower: return "download_timeout", f"{type(exc).__name__}: {msg}"
            if any(k in lower for k in ("unable_to_download_prebuilt_llama_server", "incomplete_download", "download")) or en in ("incompleteread", "remotedisconnected", "badstatusline"):
                return "download_failed", msg or type(exc).__name__
            return "workload_failed", f"{type(exc).__name__}: {msg}"

        def _fail_from_exception(exc):
            code, detail = _classify_exception_code(exc)
            _fail(code, detail)

        def _emit(stage, fraction, downloaded_gb=None, total_gb=None, old_server_stopped=None):
            global _OLD_SERVER_STOPPED, _LAST_STAGE, _LAST_FRACTION, _LAST_DL_GB, _LAST_TOTAL_GB
            with _EMIT_LOCK:
                cur = bool(globals().get("_OLD_SERVER_STOPPED", False))
                if old_server_stopped is True: _OLD_SERVER_STOPPED = True; cur = True
                _LAST_STAGE = stage
                _LAST_FRACTION = max(0.0, min(1.0, float(fraction)))
                if downloaded_gb is not None: _LAST_DL_GB = round(float(downloaded_gb), 2)
                if total_gb is not None: _LAST_TOTAL_GB = round(float(total_gb), 2)
                pl = {"stage": stage, "fraction": _LAST_FRACTION}
                if downloaded_gb is not None: pl["downloaded_gb"] = round(float(downloaded_gb), 2)
                if total_gb is not None: pl["total_gb"] = round(float(total_gb), 2)
                if cur: pl["old_server_stopped"] = True
                sys.stdout.write("HIMALAYA_WORKLOAD_PROGRESS:" + json.dumps(pl, separators=(",", ":")) + "\\n")
                sys.stdout.flush()
                if globals().get("_SWAP_MANAGED_MODE", False):
                    phase_map = {"installingWatchdog": "downloading", "pullingModel": "downloading", "startingServer": "starting", "healthChecking": "health_checking"}
                    try: _write_workload_state(phase_map.get(stage, "downloading"), stage=stage, progress=_LAST_FRACTION, candidate=_CURRENT_CANDIDATE_SPEC)
                    except Exception: pass

        def _touch_heartbeat():
            try: open(HEARTBEAT_FILE, "w", encoding="utf-8").write(f"{time.time():.2f}\\n")
            except OSError: pass

        def _remove_workload_ready_file():
            try:
                if os.path.exists(WORKLOAD_READY_FILE): os.remove(WORKLOAD_READY_FILE)
            except OSError: pass

        def _read_pid_file(pid_path):
            if not os.path.isfile(pid_path): return None
            try:
                pid = int(open(pid_path, "r", encoding="utf-8").read().strip())
                return pid if pid > 1 else None
            except Exception: return None

        def _is_pid_alive(pid, expected_starttime=None):
            if pid is None or pid <= 1: return False
            proc_root = globals().get("PROC_ROOT", "/proc")
            try:
                wp, _ = os.waitpid(pid, os.WNOHANG)
                if wp == pid: return False
            except (ChildProcessError, OSError): pass
            try:
                raw = open(f"{proc_root}/{pid}/stat", "r", encoding="utf-8", errors="ignore").read()
                rp = raw.rfind(")")
                if rp >= 0:
                    fs = raw[rp + 2:].split()
                    if fs and fs[0] == "Z": return False
                    if expected_starttime is not None and len(fs) > 19 and fs[19] != str(expected_starttime):
                        return False
            except OSError: pass
            try: os.kill(pid, 0); return True
            except PermissionError: return True
            except OSError: return False

        def _is_pgroup_alive(pgid):
            if pgid is None or pgid <= 1: return False
            try:
                os.killpg(pgid, 0)
                return True
            except PermissionError:
                return True
            except ProcessLookupError:
                return False
            except OSError:
                return False

        def _read_existing_watchdog_deadline():
            if not os.path.isfile(WATCHDOG_DEADLINE_FILE): return None
            try:
                v = float(open(WATCHDOG_DEADLINE_FILE, "r", encoding="utf-8").read().strip())
                return v if (v > 0 and v == v and v != float("inf")) else None
            except Exception: return None

        def _stop_process_group_verified(pid, pgid=None, expected_starttime=None, port=None, grace_s=3.0, wait_timeout_s=None, check_gpu_mem=True):
            my_pid, my_pgid = os.getpid(), os.getpgrp()
            if pid is None or pid <= 1 or pid == my_pid: return True
            # PID-reuse protection: if starttime is known and /proc/<pid>/stat reports a different starttime, refuse to signal.
            if expected_starttime is not None:
                actual_st = _read_proc_starttime(pid)
                if actual_st is not None and str(actual_st) != str(expected_starttime):
                    return True
            target_pgid = pgid if (isinstance(pgid, int) and pgid > 1 and pgid != my_pgid) else _read_proc_pgid(pid)
            if target_pgid == my_pgid: target_pgid = None
            pre_gpu_mib = _query_gpu_memory_used_mib() if check_gpu_mem else None
            def _send_sig(sig):
                if target_pgid and target_pgid > 1 and target_pgid != my_pgid:
                    try: os.killpg(target_pgid, sig); return
                    except ProcessLookupError: return
                    except PermissionError: pass
                try: os.kill(pid, sig)
                except (ProcessLookupError, PermissionError): pass
            if _is_pid_alive(pid, expected_starttime) or (target_pgid and _is_pgroup_alive(target_pgid)):
                _send_sig(signal.SIGTERM)
                dl = time.monotonic() + max(0.2, float(grace_s))
                while time.monotonic() < dl:
                    if not _is_pid_alive(pid, expected_starttime) and (not target_pgid or not _is_pgroup_alive(target_pgid)):
                        break
                    time.sleep(0.1)
                if _is_pid_alive(pid, expected_starttime) or (target_pgid and _is_pgroup_alive(target_pgid)):
                    _send_sig(signal.SIGKILL)
            # 3-condition release wait (<=30s): (1) process group gone, (2) port bindable, (3) GPU memory dropped.
            budget = float(globals().get("STOP_WAIT_TIMEOUT_S", 30.0) if wait_timeout_s is None else wait_timeout_s)
            wait_dl = time.monotonic() + max(0.5, budget)
            mem_threshold = float(globals().get("GPU_MEM_RELEASED_MIB", 1500.0))
            while True:
                pg_gone = (not _is_pid_alive(pid, expected_starttime)) and (not target_pgid or not _is_pgroup_alive(target_pgid))
                port_free = True if (not port or port <= 0) else _can_bind_loopback_port(port)
                gpu_ok = True
                if check_gpu_mem and pre_gpu_mib is not None and pre_gpu_mib > mem_threshold:
                    cur_mib = _query_gpu_memory_used_mib()
                    if cur_mib is not None and cur_mib > mem_threshold and cur_mib > (pre_gpu_mib * 0.75):
                        gpu_ok = False
                if pg_gone and port_free and gpu_ok:
                    return True
                if time.monotonic() >= wait_dl:
                    return False
                time.sleep(0.15)

        def _stop_pid_file(pid_path, grace_s=3.0, verify_port=None, verify_gpu=False, expected_starttime=None, pgid=None):
            old_pid = _read_pid_file(pid_path)
            if old_pid is None or old_pid == os.getpid(): return True
            ok = _stop_process_group_verified(
                old_pid, pgid=pgid, expected_starttime=expected_starttime,
                port=verify_port, grace_s=grace_s, check_gpu_mem=verify_gpu
            )
            if ok:
                try: os.remove(pid_path)
                except OSError: pass
            return ok

        def _open_file_paths_for_pid(pid):
            open_paths = set()
            if pid is None or pid <= 1: return open_paths
            def _read_pgrp(p):
                try:
                    raw = open(f"/proc/{p}/stat", "r", encoding="utf-8", errors="ignore").read()
                    rparen = raw.rfind(")")
                    if rparen >= 0:
                        fields = raw[rparen + 2:].split()
                        if len(fields) >= 3: return int(fields[2])
                except Exception: pass
                return None
            target_pids = {pid}
            target_pgrp = _read_pgrp(pid)
            if target_pgrp is not None and target_pgrp > 1:
                try:
                    for entry in os.listdir("/proc"):
                        if entry.isdigit():
                            cpid = int(entry)
                            if cpid > 1 and cpid not in target_pids and _read_pgrp(cpid) == target_pgrp:
                                target_pids.add(cpid)
                except OSError: pass
            def _add_path(target):
                if target.endswith(" (deleted)"): target = target[:-10]
                if target.startswith("/"):
                    open_paths.add(os.path.abspath(target))
                    open_paths.add(os.path.realpath(target))
            for cur_pid in target_pids:
                fd_dir = f"/proc/{cur_pid}/fd"
                if os.path.isdir(fd_dir):
                    try:
                        for entry in os.listdir(fd_dir):
                            try: _add_path(os.readlink(os.path.join(fd_dir, entry)))
                            except OSError: continue
                    except OSError: pass
                maps_file = f"/proc/{cur_pid}/maps"
                if os.path.isfile(maps_file):
                    try:
                        with open(maps_file, "r", encoding="utf-8", errors="ignore") as fh:
                            for line in fh:
                                parts = line.strip().split(None, 5)
                                if len(parts) == 6: _add_path(parts[5].strip())
                    except OSError: pass
            return open_paths

        def _reclaim_disk_space_if_needed(target_dir, keep_rel_files, extensions, missing_bytes, stage_fraction, safety_margin_bytes=None):
            if not os.path.isdir(target_dir): return
            margin = DISK_SAFETY_MARGIN_BYTES if safety_margin_bytes is None else int(safety_margin_bytes)
            required_free = max(0, int(missing_bytes)) + max(0, margin)
            def _enough():
                try: return shutil.disk_usage(target_dir).free >= required_free
                except OSError: return True
            if _enough(): return
            keep_paths = set()
            for rel in keep_rel_files:
                full = os.path.abspath(os.path.join(target_dir, rel))
                variants = [full, full + ".part"] + [f"{full}.part.{_ci}" for _ci in range(8)]
                for p in variants:
                    keep_paths.add(p)
                    keep_paths.add(os.path.realpath(p))
            base_exts = tuple(e for e in extensions if e != ".part")
            def _matches_reclaimable_name(low_name):
                if low_name.endswith(extensions): return True
                if base_exts and ".part." in low_name:
                    prefix, suffix = low_name.rsplit(".part.", 1)
                    if suffix.isdigit() and prefix.endswith(base_exts): return True
                return False
            def _scan_candidates(excluded_paths):
                found = []
                for root, _, names in os.walk(target_dir, followlinks=False):
                    for name in names:
                        if not _matches_reclaimable_name(name.lower()): continue
                        full = os.path.abspath(os.path.join(root, name))
                        if os.path.islink(full): continue
                        real = os.path.realpath(full)
                        if full in keep_paths or real in keep_paths or full in excluded_paths or real in excluded_paths: continue
                        try: found.append((os.lstat(full).st_mtime, full))
                        except OSError: continue
                found.sort(key=lambda item: (item[0], item[1]))
                return [p for _, p in found]
            old_pid = _read_pid_file(WORKLOAD_PID_FILE)
            active_open = _open_file_paths_for_pid(old_pid) if _is_pid_alive(old_pid) else set()
            for cand in _scan_candidates(active_open):
                if _enough(): return
                try: os.remove(cand)
                except OSError: pass
            if _enough(): return
            if _is_pid_alive(old_pid):
                rjs = globals().get("_read_json_safe")
                wjf = globals().get("WORKLOAD_JSON_FILE")
                psf = globals().get("PREV_SPEC_FILE")
                awj = globals().get("_atomic_write_json")
                if globals().get("_PREV_SERVING_SPEC") is None and callable(rjs) and wjf:
                    existing_state = rjs(wjf) or {}
                    prev_srv = existing_state.get("serving") if isinstance(existing_state.get("serving"), dict) else None
                    if prev_srv:
                        globals()["_PREV_SERVING_SPEC"] = dict(prev_srv)
                        if callable(awj) and psf:
                            try: awj(psf, globals()["_PREV_SERVING_SPEC"])
                            except Exception: pass
                _emit("pullingModel", stage_fraction, old_server_stopped=True)
                _remove_workload_ready_file()
                _stop_pid_file(WORKLOAD_PID_FILE, grace_s=3.0)
            for cand in _scan_candidates(set()):
                if _enough(): return
                try: os.remove(cand)
                except OSError: pass
            try: final_free = shutil.disk_usage(target_dir).free
            except OSError: return
            if final_free < required_free:
                detail = f"free:{final_free}B < need:{required_free}B"
                ff = globals().get("_fail")
                if ff is not None: ff("disk_insufficient", detail)
                raise RuntimeError(f"disk_insufficient:{detail}")

        def _discover_runtime_addr():
            addr = os.environ.get("TBE_RUNTIME_ADDR")
            if addr: return addr
            try:
                for entry in os.listdir("/proc"):
                    if not entry.isdigit(): continue
                    try:
                        for kv in open(f"/proc/{entry}/environ", "rb").read().split(bytes([0])):
                            if kv.startswith(b"TBE_RUNTIME_ADDR="):
                                v = kv.split(b"=", 1)[1].decode("utf-8", errors="ignore").strip()
                                if v: return v
                    except OSError: continue
            except OSError: pass
            return None

        def _install_watchdog():
            _emit("installingWatchdog", 0.08)
            now, existing_dl, existing_cfg = time.time(), None, None
            if os.path.isfile(WATCHDOG_CFG_FILE):
                try:
                    raw_ec = json.load(open(WATCHDOG_CFG_FILE, "r", encoding="utf-8"))
                    if isinstance(raw_ec, dict): existing_cfg = raw_ec
                except Exception: existing_cfg = None
            unlimited = MAX_RUN_SECONDS <= 0
            existing_grace = None
            if isinstance(existing_cfg, dict):
                raw_g = existing_cfg.get("handoff_grace_until")
                if raw_g is None: raw_g = existing_cfg.get("handoff_grace_until_epoch")
                if isinstance(raw_g, (int, float)) and not isinstance(raw_g, bool) and raw_g > 0 and raw_g == raw_g and raw_g != float("inf"):
                    existing_grace = float(raw_g)
            existing_unlimited = False
            if PRESERVE_WATCHDOG_DEADLINE:
                existing_dl = _read_existing_watchdog_deadline()
                if isinstance(existing_cfg, dict):
                    if bool(existing_cfg.get("unlimited")):
                        existing_unlimited = True
                    elif "deadline_epoch" in existing_cfg and existing_cfg.get("deadline_epoch") is None and existing_dl is None:
                        existing_unlimited = True
                if _is_pid_alive(_read_pid_file(WATCHDOG_PID_FILE)) and (existing_dl is not None or existing_unlimited):
                    _touch_heartbeat(); _emit("installingWatchdog", 0.2); return
                _stop_pid_file(WATCHDOG_PID_FILE, grace_s=2.0)
                if existing_unlimited:
                    effective_unlimited = True
                    deadline_epoch = None
                elif existing_dl is not None:
                    effective_unlimited = False
                    deadline_epoch = existing_dl
                else:
                    effective_unlimited = unlimited
                    deadline_epoch = None if unlimited else now + MAX_RUN_SECONDS
            else:
                _stop_pid_file(WATCHDOG_PID_FILE, grace_s=2.0)
                _remove_workload_ready_file()
                effective_unlimited = unlimited
                deadline_epoch = None if unlimited else now + MAX_RUN_SECONDS
            if not PRESERVE_WATCHDOG_DEADLINE or existing_dl is None or effective_unlimited:
                if effective_unlimited or deadline_epoch is None:
                    try: os.remove(WATCHDOG_DEADLINE_FILE)
                    except OSError: pass
                else:
                    open(WATCHDOG_DEADLINE_FILE, "w", encoding="utf-8").write(f"{deadline_epoch:.2f}\\n")
            _touch_heartbeat()
            started_ts = float(existing_cfg.get("started")) if (PRESERVE_WATCHDOG_DEADLINE and isinstance(existing_cfg, dict) and isinstance(existing_cfg.get("started"), (int, float)) and not isinstance(existing_cfg.get("started"), bool) and existing_cfg.get("started") > 0) else now
            cfg = {
                "deadline_epoch": deadline_epoch,
                "unlimited": bool(effective_unlimited),
                "idle_timeout_s": IDLE_TIMEOUT_S,
                "handoff_grace_until": existing_grace,
                "cancelled": False,
                "runtime_addr": _discover_runtime_addr(),
                "heartbeat": HEARTBEAT_FILE,
                "ready_file": WORKLOAD_READY_FILE,
                "deadline_file": WATCHDOG_DEADLINE_FILE,
                "log": WATCHDOG_LOG_FILE,
                "poll_s": 15,
                "started": started_ts,
            }
            wcfg_tmp = WATCHDOG_CFG_FILE + f".tmp.{os.getpid()}"
            with open(wcfg_tmp, "w", encoding="utf-8") as wcfh:
                json.dump(cfg, wcfh, separators=(",", ":"), sort_keys=True)
                wcfh.flush(); os.fsync(wcfh.fileno())
            os.replace(wcfg_tmp, WATCHDOG_CFG_FILE)
            watchdog_src = textwrap.dedent('''
            #!/usr/bin/env python3
            import json, os, subprocess, sys, time, urllib.request
            def _find_addr(cfg):
                a = cfg.get("runtime_addr") or os.environ.get("TBE_RUNTIME_ADDR")
                if a: return a
                try:
                    for e in os.listdir("/proc"):
                        if not e.isdigit(): continue
                        try:
                            for kv in open(f"/proc/{e}/environ", "rb").read().split(bytes([0])):
                                if kv.startswith(b"TBE_RUNTIME_ADDR="): return kv.split(b"=", 1)[1].decode("utf-8", errors="ignore").strip()
                        except OSError: continue
                except OSError: pass
                return None
            def _gpu_util():
                try:
                    out = subprocess.run(["nvidia-smi", "--query-gpu=utilization.gpu", "--format=csv,noheader,nounits"], capture_output=True, text=True, timeout=15, check=True).stdout
                    vals = [float(x.strip()) for x in out.splitlines() if x.strip()]
                    return max(vals) if vals else None
                except Exception: return None
            def _unassign(addr):
                if not addr: return False
                for _ in range(3):
                    try:
                        with urllib.request.urlopen(urllib.request.Request(f"http://{addr}/unassign", data=b"", method="POST"), timeout=20) as r:
                            if r.status == 200: return True
                    except Exception: time.sleep(5)
                return False
            def main():
                cp, last_busy = sys.argv[1], time.time()
                while True:
                    try: cfg = json.load(open(cp, "r", encoding="utf-8"))
                    except Exception: time.sleep(15); continue
                    if cfg.get("cancelled"): return 0
                    now = time.time()
                    if not bool(cfg.get("unlimited")):
                        dl, df = cfg.get("deadline_epoch"), cfg.get("deadline_file")
                        if isinstance(dl, bool): dl = None
                        if df and os.path.isfile(df):
                            try:
                                fdl = float(open(df, "r", encoding="utf-8").read().strip())
                                if not isinstance(dl, (int, float)) or isinstance(dl, bool) or fdl > dl: dl = fdl
                            except Exception: pass
                        if isinstance(dl, (int, float)) and not isinstance(dl, bool) and now >= dl: _unassign(_find_addr(cfg)); return 0
                    grace = cfg.get("handoff_grace_until")
                    if grace is None: grace = cfg.get("handoff_grace_until_epoch")
                    in_handoff_grace = isinstance(grace, (int, float)) and not isinstance(grace, bool) and now < float(grace)
                    idle, rf = cfg.get("idle_timeout_s"), cfg.get("ready_file")
                    if rf and not os.path.exists(rf): last_busy = now
                    elif (not in_handoff_grace) and isinstance(idle, (int, float)) and not isinstance(idle, bool) and idle > 0:
                        raw_st = cfg.get("started")
                        last = float(raw_st) if isinstance(raw_st, (int, float)) and not isinstance(raw_st, bool) and raw_st > 0 else now
                        hb = cfg.get("heartbeat")
                        if hb and os.path.exists(hb):
                            try: last = max(last, os.path.getmtime(hb))
                            except OSError: pass
                        u = _gpu_util()
                        if u is not None and u >= 5.0: last_busy = now
                        if (now - max(last, last_busy)) >= idle: _unassign(_find_addr(cfg)); return 0
                    raw_ps = cfg.get("poll_s")
                    poll_s = float(raw_ps) if isinstance(raw_ps, (int, float)) and not isinstance(raw_ps, bool) and raw_ps > 0 else 15.0
                    time.sleep(max(0.05, poll_s))
            if __name__ == "__main__": sys.exit(main())
            ''').lstrip()
            open(WATCHDOG_SCRIPT_FILE, "w", encoding="utf-8").write(watchdog_src)
            os.chmod(WATCHDOG_SCRIPT_FILE, 0o700)
            with open(WATCHDOG_LOG_FILE, "a", encoding="utf-8") as wlog:
                wd_proc = subprocess.Popen([sys.executable, WATCHDOG_SCRIPT_FILE, WATCHDOG_CFG_FILE], stdin=subprocess.DEVNULL, stdout=wlog, stderr=subprocess.STDOUT, start_new_session=True)
            time.sleep(0.15)
            if wd_proc.poll() is not None:
                ff = globals().get("_fail")
                if ff is not None: ff("watchdog_exited_early", f"exit:{wd_proc.returncode}")
                sys.stderr.write(f"watchdog_exited_early:{wd_proc.returncode}\\n"); sys.exit(1)
            open(WATCHDOG_PID_FILE, "w", encoding="utf-8").write(f"{wd_proc.pid}\\n")
            _emit("installingWatchdog", 0.2)

        def _parse_content_range_total(header_val):
            if not header_val: return None
            m = re.search(r"/(\\d+)\\s*$", str(header_val).strip())
            return int(m.group(1)) if (m and int(m.group(1)) > 0) else None

        def _parse_content_range_start(header_val):
            if not header_val: return None
            m = re.match(r"^bytes\\s+(\\d+)-", str(header_val).strip(), re.I)
            return int(m.group(1)) if m else None

        def _download_file_resumable(url, dest, hf_token=None, expected_size=None):
            if os.path.isfile(dest):
                cs = os.path.getsize(dest)
                if (expected_size and expected_size > 0 and cs == expected_size) or ((not expected_size or expected_size <= 0) and cs > 0): return
            if os.path.dirname(dest): os.makedirs(os.path.dirname(dest), exist_ok=True)
            tmp_dest = dest + ".part"
            existing = os.path.getsize(tmp_dest) if os.path.isfile(tmp_dest) else 0
            if expected_size and expected_size > 0:
                if existing == expected_size: os.replace(tmp_dest, dest); return
                if existing > expected_size:
                    try: os.remove(tmp_dest)
                    except OSError: pass
                    existing = 0
            base_headers = {"User-Agent": "Himalaya/Compute"}
            if hf_token: base_headers["Authorization"] = f"Bearer {hf_token}"

            # Parallel 4-range resumable download for large files (>=64 MB) using per-shard `.part.<idx>` files.
            # Interruption preserves completed/partial `.part.<idx>` shards so retries resume instead of restarting from 0.
            min_multi = int(globals().get("MULTI_RANGE_MIN_BYTES", 64 * 1024 * 1024))
            chunk_paths_candidate = [f"{dest}.part.{i}" for i in range(4)]
            has_existing_shards = any(os.path.isfile(p) for p in chunk_paths_candidate)
            if (existing == 0 or has_existing_shards) and expected_size and expected_size >= min_multi:
                supports_ranges = False
                try:
                    hreq = urllib.request.Request(url, headers=base_headers, method="HEAD")
                    with urllib.request.urlopen(hreq, timeout=20) as hresp:
                        ar = (hresp.headers.get("Accept-Ranges") or "").lower() if hresp.headers else ""
                        supports_ranges = ("bytes" in ar)
                except Exception: supports_ranges = False
                if supports_ranges:
                    n_workers = 4
                    chunk_span = expected_size // n_workers
                    ranges = [(i * chunk_span, (expected_size - 1) if i == n_workers - 1 else ((i + 1) * chunk_span - 1)) for i in range(n_workers)]
                    chunk_paths = [f"{dest}.part.{i}" for i in range(n_workers)]
                    assembled = dest + ".assembled"
                    try: os.remove(assembled)
                    except OSError: pass
                    try:
                        def _dl_range(idx, s, e):
                            cpath, exp_len = chunk_paths[idx], e - s + 1
                            cur_have = os.path.getsize(cpath) if os.path.isfile(cpath) else 0
                            if cur_have == exp_len: return
                            if cur_have > exp_len:
                                try: os.remove(cpath)
                                except OSError: pass
                                cur_have = 0
                            req_start = s + cur_have
                            rh = dict(base_headers); rh["Range"] = f"bytes={req_start}-{e}"
                            with urllib.request.urlopen(urllib.request.Request(url, headers=rh), timeout=120) as r:
                                if getattr(r, "status", None) != 206: raise RuntimeError("range_not_206")
                                cr = r.headers.get("Content-Range") if getattr(r, "headers", None) else None
                                if _parse_content_range_start(cr) != req_start: raise RuntimeError(f"range_start_mismatch:{cr}")
                                written = cur_have
                                mode = "ab" if cur_have > 0 else "wb"
                                chk_fn = globals().get("_check_epoch_or_cancel")
                                with open(cpath, mode) as wfh:
                                    while True:
                                        if callable(chk_fn): chk_fn()
                                        buf = r.read(1_048_576)
                                        if not buf: break
                                        wfh.write(buf); written += len(buf)
                                    wfh.flush()
                                if written != exp_len: raise RuntimeError(f"incomplete_range:{written}/{exp_len}")
                        with concurrent.futures.ThreadPoolExecutor(max_workers=n_workers) as pool:
                            for fut in [pool.submit(_dl_range, i, s, e) for i, (s, e) in enumerate(ranges)]: fut.result()
                        total_written = 0
                        with open(assembled, "wb") as out_fh:
                            for i, (s, e) in enumerate(ranges):
                                cpath, exp_len = chunk_paths[i], e - s + 1
                                if not os.path.isfile(cpath) or os.path.getsize(cpath) != exp_len:
                                    raise RuntimeError(f"chunk_size_mismatch:{i}")
                                with open(cpath, "rb") as in_fh: shutil.copyfileobj(in_fh, out_fh, 1_048_576)
                                total_written += exp_len
                            out_fh.flush()
                            os.fsync(out_fh.fileno())
                        if total_written != expected_size or os.path.getsize(assembled) != expected_size:
                            raise RuntimeError(f"assembled_size_mismatch:{total_written}/{expected_size}")
                        for p in chunk_paths:
                            try: os.remove(p)
                            except OSError: pass
                        os.replace(assembled, dest); return
                    except (_SwapPreemptedError, _SwapCancelledError):
                        try: os.remove(assembled)
                        except OSError: pass
                        raise
                    except Exception:
                        # Preserve `.part.<idx>` shards for resumable retry; only discard partial assembled file.
                        try: os.remove(assembled)
                        except OSError: pass
                        if any(os.path.isfile(p) and os.path.getsize(p) > 0 for p in chunk_paths):
                            raise
                        existing = 0

            def _fetch(offset):
                rh = dict(base_headers)
                if offset > 0: rh["Range"] = f"bytes={offset}-"
                return urllib.request.urlopen(urllib.request.Request(url, headers=rh), timeout=120)
            try: resp_ctx = _fetch(existing)
            except urllib.error.HTTPError as exc:
                if exc.code == 416 and existing > 0:
                    crt = _parse_content_range_total(exc.headers.get("Content-Range") if exc.headers else None)
                    if (crt and existing == crt) or (expected_size and existing == expected_size): os.replace(tmp_dest, dest); return
                    try: os.remove(tmp_dest)
                    except OSError: pass
                    existing = 0; resp_ctx = _fetch(0)
                else: raise
            with resp_ctx as resp:
                st, hdrs = getattr(resp, "status", None), getattr(resp, "headers", None)
                cr = hdrs.get("Content-Range") if hdrs else None
                cl = hdrs.get("Content-Length") if hdrs else None
                crt, crs = _parse_content_range_total(cr), _parse_content_range_start(cr)
                cln = int(cl) if (cl and str(cl).isdigit()) else None
                resuming = existing > 0 and (st == 206 or (st is None and cr is not None)) and (crs is None or crs == existing)
                exp_total = expected_size if (expected_size and expected_size > 0) else (crt if (resuming and crt) else (cln if (not resuming and cln and cln > 0) else ((existing + cln) if (resuming and cln and cln > 0) else None)))
                chk_fn = globals().get("_check_epoch_or_cancel")
                with open(tmp_dest, "ab" if resuming else "wb") as out_fh:
                    while True:
                        if callable(chk_fn): chk_fn()
                        chunk = resp.read(1_048_576)
                        if not chunk: break
                        out_fh.write(chunk)
                    out_fh.flush()
            final_sz = os.path.getsize(tmp_dest) if os.path.isfile(tmp_dest) else 0
            if exp_total and exp_total > 0 and final_sz < exp_total:
                raise RuntimeError(f"incomplete_download:{dest}:{final_sz}/{exp_total}")
            os.replace(tmp_dest, dest)
            for _ci in range(8):
                _stale_part = f"{dest}.part.{_ci}"
                if os.path.exists(_stale_part):
                    try: os.remove(_stale_part)
                    except OSError: pass

        def _try_download_gguf_via_hf_hub(repo_id, files, models_dir, hf_token, file_sizes=None, on_file_complete=None):
            if os.environ.get("HIMALAYA_DISABLE_HF_XET"): return False
            chk_fn = globals().get("_check_epoch_or_cancel")
            if callable(chk_fn): chk_fn()
            sm = dict(file_sizes or {})
            has_xet = False
            try:
                import importlib.util as _ilu
                has_xet = _ilu.find_spec("hf_xet") is not None
            except Exception:
                has_xet = False
            force_hub = os.environ.get("HIMALAYA_FORCE_HF_HUB") == "1"
            if not has_xet and not force_hub:
                return False
            try:
                import huggingface_hub as _hfhub
            except Exception:
                _hfhub = None
            hf_bin = shutil.which("hf") or shutil.which("huggingface-cli")
            if _hfhub is None and not hf_bin:
                return False
            os.makedirs(models_dir, exist_ok=True)
            try:
                if _hfhub is not None and callable(getattr(_hfhub, "hf_hub_download", None)):
                    for f in files:
                        if callable(chk_fn): chk_fn()
                        _hfhub.hf_hub_download(repo_id=repo_id, filename=f, local_dir=models_dir, token=hf_token or None)
                        fp = os.path.join(models_dir, f)
                        exp = int(sm.get(f) or 0)
                        if not os.path.isfile(fp) or (exp > 0 and os.path.getsize(fp) != exp) or os.path.getsize(fp) <= 0:
                            return False
                        if callable(on_file_complete): on_file_complete()
                    return True
                if hf_bin:
                    dl_env = dict(os.environ)
                    if hf_token: dl_env["HF_TOKEN"] = hf_token
                    res = subprocess.run([hf_bin, "download", repo_id, *files, "--local-dir", models_dir], env=dl_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3600)
                    if res.returncode != 0: return False
                    for f in files:
                        fp = os.path.join(models_dir, f)
                        exp = int(sm.get(f) or 0)
                        if not os.path.isfile(fp) or (exp > 0 and os.path.getsize(fp) != exp) or os.path.getsize(fp) <= 0:
                            return False
                    if callable(on_file_complete): on_file_complete()
                    return True
            except (_SwapPreemptedError, _SwapCancelledError):
                raise
            except Exception:
                return False
            return False

        def _download_gguf_files(repo_id, files, models_dir, hf_token, file_sizes=None, on_file_complete=None):
            sm = dict(file_sizes or {})
            def _dl(f):
                _download_file_resumable(f"https://huggingface.co/{repo_id}/resolve/main/{urllib.parse.quote(f, safe='/')}", os.path.join(models_dir, f), hf_token=hf_token, expected_size=sm.get(f))
            missing = [f for f in files if not (os.path.isfile(os.path.join(models_dir, f)) and ((sm.get(f) and os.path.getsize(os.path.join(models_dir, f)) == sm[f]) or ((not sm.get(f)) and os.path.getsize(os.path.join(models_dir, f)) > 0)))]
            if not missing: return
            hf_fast_fn = globals().get("_try_download_gguf_via_hf_hub")
            if callable(hf_fast_fn):
                if hf_fast_fn(repo_id, missing, models_dir, hf_token, file_sizes=sm, on_file_complete=on_file_complete):
                    return
                missing = [f for f in files if not (os.path.isfile(os.path.join(models_dir, f)) and ((sm.get(f) and os.path.getsize(os.path.join(models_dir, f)) == sm[f]) or ((not sm.get(f)) and os.path.getsize(os.path.join(models_dir, f)) > 0)))]
                if not missing: return
            if len(missing) == 1: _dl(missing[0]); (on_file_complete() if on_file_complete else None); return
            try:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(missing))) as pool:
                    for fut in concurrent.futures.as_completed([pool.submit(_dl, f) for f in missing]):
                        fut.result()
                        if on_file_complete: on_file_complete()
            except RuntimeError:
                for f in missing:
                    _dl(f)
                    if on_file_complete: on_file_complete()

        def _epoch_log_file(suffix=""):
            ep = int(globals().get("_MY_EPOCH", 0) or 0)
            if ep > 0:
                os.makedirs(LOGS_DIR, exist_ok=True)
                tag = f"workload-epoch-{ep}" + (f"-{suffix}" if suffix else "") + ".log"
                return os.path.join(LOGS_DIR, tag)
            return WORKLOAD_LOG_FILE

        def _spawn_logged_proc(cmd, cwd=None, env=None, log_suffix=""):
            log_path = _epoch_log_file(log_suffix)
            os.makedirs(os.path.dirname(log_path) or ".", exist_ok=True)
            with open(log_path, "a", encoding="utf-8") as lfh:
                proc = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=lfh, stderr=subprocess.STDOUT, start_new_session=True)
            # Keep WORKLOAD_LOG_FILE pointing at current epoch log without truncating previous epoch logs.
            if log_path != WORKLOAD_LOG_FILE:
                try:
                    tmp_ln = WORKLOAD_LOG_FILE + ".ln.tmp"
                    if os.path.lexists(tmp_ln): os.remove(tmp_ln)
                    os.symlink(log_path, tmp_ln)
                    os.replace(tmp_ln, WORKLOAD_LOG_FILE)
                except OSError: pass
            return proc

        def _dump_workload_log_tail():
            for lp in (_epoch_log_file(), WORKLOAD_LOG_FILE):
                try:
                    tail = open(lp, "r", encoding="utf-8", errors="replace").readlines()[-40:]
                    if tail:
                        txt = "".join(tail); sys.stderr.write(txt + "\\n"); return txt
                except OSError: continue
            return ""

        def _extract_workload_error_summary(tail, limit=500):
            if not tail: return ""
            lines = [ln.strip() for ln in str(tail).splitlines() if ln and ln.strip()]
            if not lines: return ""
            markers = (
                "error", "failed", "unknown model", "unsupported", "invalid", "unrecognized",
                "out of memory", "cudamalloc", "cuda error", "fatal", "exception", "assert", "killed",
                "no such file", "cannot open", "missing", "corrupt", "incompatible",
            )
            sig = [ln for ln in lines if any(k in ln.lower() for k in markers)]
            chosen = sig[-8:] if sig else lines[-3:]
            def _is_generic_wrapper(ln):
                lo = ln.lower()
                return (
                    ("exiting due to model loading error" in lo)
                    or ("srv load_model: failed to load model" in lo)
                    or ("common_init_: failed to load model" in lo)
                    or ("common_init_from_params: failed to load model" in lo)
                    or lo.endswith("llama_model_load_from_file_impl: failed to load model")
                )
            indexed = [(i, " ".join(ln.split())) for i, ln in enumerate(chosen)]
            indexed = [(i, p) for i, p in indexed if p]
            if not indexed: return ""
            specific = [(i, p) for i, p in indexed if not _is_generic_wrapper(p)]
            wrappers = [(i, p) for i, p in indexed if _is_generic_wrapper(p)]
            picked, cur_len = [], 0
            for group in (specific, wrappers):
                for i, piece in reversed(group):
                    add_len = len(piece) + (3 if picked else 0)
                    if picked and cur_len + add_len > limit: continue
                    picked.append((i, piece))
                    cur_len += add_len
            picked.sort(key=lambda x: x[0])
            joined = " ; ".join(p for _, p in picked)
            if len(joined) > limit:
                joined = joined[:limit]
            return joined

        def _check_proc_alive_or_fail(proc):
            if proc.poll() is not None:
                tail = _dump_workload_log_tail()
                ex_fn = globals().get("_extract_workload_error_summary")
                summary = ex_fn(tail) if callable(ex_fn) else ""
                detail = f"workload_exited_early:{proc.returncode}" + (f" | {summary}" if summary else "")
                _fail("server_start_oom" if _is_oom_failure(proc.returncode, tail) else "workload_exited_early", detail)

        def _run_dl_with_progress(start_frac, span_frac, total_bytes, get_bytes_fn, download_fn):
            total_gb = total_bytes / 1_073_741_824.0 if (total_bytes and total_bytes > 0) else None
            done = threading.Event()
            hb_fn = globals().get("_touch_heartbeat")
            def _emit_now():
                got = get_bytes_fn()
                frac = start_frac + span_frac * (min(1.0, got / total_bytes) if (total_bytes and total_bytes > 0) else 0.5)
                _emit("pullingModel", frac, downloaded_gb=got / 1_073_741_824.0, total_gb=total_gb)
            def _loop():
                poll_s = float(globals().get("DOWNLOAD_PROGRESS_POLL_S", 1.5))
                hb_s = float(globals().get("DOWNLOAD_HEARTBEAT_INTERVAL_S", 20.0))
                last_hb = time.monotonic()
                while not done.wait(poll_s):
                    _emit_now()
                    now_m = time.monotonic()
                    if hb_fn is not None and (now_m - last_hb >= hb_s): hb_fn(); last_hb = now_m
            if hb_fn is not None: hb_fn()
            _emit("pullingModel", start_frac, downloaded_gb=get_bytes_fn() / 1_073_741_824.0, total_gb=total_gb)
            t = threading.Thread(target=_loop, daemon=True); t.start()
            try: download_fn(_emit_now)
            finally: done.set(); t.join(timeout=2.0)
            if hb_fn is not None: hb_fn()
            _emit("pullingModel", 0.78, downloaded_gb=total_gb, total_gb=total_gb)

        def _stop_old_and_prepare_start():
            global _PREV_SERVING_SPEC
            _check_epoch_or_cancel()
            existing_state = _read_json_safe(WORKLOAD_JSON_FILE) or {}
            prev_srv = existing_state.get("serving") if isinstance(existing_state.get("serving"), dict) else None
            if prev_srv:
                _PREV_SERVING_SPEC = dict(prev_srv)
                try: _atomic_write_json(PREV_SPEC_FILE, _PREV_SERVING_SPEC)
                except Exception: pass
            _emit("startingServer", 0.82, old_server_stopped=True)
            _remove_workload_ready_file()
            stopped_ok = True
            if prev_srv and isinstance(prev_srv.get("pid"), int):
                stopped_ok = _stop_process_group_verified(
                    int(prev_srv["pid"]),
                    pgid=prev_srv.get("pgid"),
                    expected_starttime=prev_srv.get("starttime"),
                    port=prev_srv.get("port") or PORT,
                    grace_s=3.0,
                    check_gpu_mem=True,
                )
                if stopped_ok:
                    try: os.remove(WORKLOAD_PID_FILE)
                    except OSError: pass
            else:
                stopped_ok = _stop_pid_file(WORKLOAD_PID_FILE, grace_s=3.0, verify_port=PORT, verify_gpu=True)
            if not stopped_ok:
                _fail("stuck_old_server", f"old server failed to release pid/port({PORT})/gpu within {STOP_WAIT_TIMEOUT_S}s")
            _touch_heartbeat()
        """

        let recipeSection: String
        switch config.recipe {
        case .llm:
            recipeSection = """

            def _find_llama_bindir(search_root, require_ready=True):
                if not os.path.isdir(search_root): return None
                found = []
                for r, _, fs in os.walk(search_root):
                    if "llama-server" in fs and (not require_ready or ".himalaya-llama.ready" in fs):
                        srv = os.path.join(r, "llama-server")
                        if os.path.isfile(srv):
                            os.chmod(srv, 0o755)
                            m = re.search(r"release-b(\\d+)", r)
                            found.append((int(m.group(1)) if m else -1, r))
                if not found: return None
                found.sort(key=lambda x: (x[0], x[1]), reverse=True)
                return found[0][1]

            def _extract_archive(ap, dest):
                if ap.lower().endswith(".zip"):
                    with zipfile.ZipFile(ap, "r") as zf: zf.extractall(dest)
                else: subprocess.run(["tar", "xzf", ap, "-C", dest], check=True)

            def _discover_llama_release_candidates():
                cands, seen = [], set()
                # Priority 1: git ls-remote (avoids GitHub REST API shared-egress IP rate limits on Colab)
                git_tags = []
                try:
                    out = subprocess.run(["git", "ls-remote", "--tags", "--refs", "https://github.com/ggml-org/llama.cpp", "b*"], capture_output=True, text=True, timeout=20).stdout
                    git_tags.extend(f"b{n}" for n in sorted({int(m.group(1)) for m in re.finditer(r"refs/tags/b(\\d+)$", out, re.M)}, reverse=True)[:5])
                except Exception: pass
                for tag in git_tags:
                    if tag in seen: continue
                    base = f"https://github.com/ggml-org/llama.cpp/releases/download/{tag}"
                    mn, rn = f"llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz", f"cudart-llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz"
                    cands.append((tag, [(mn, f"{base}/{mn}"), (rn, f"{base}/{rn}")])); seen.add(tag)
                # Priority 2: GitHub Releases API fallback (only if git ls-remote yielded nothing)
                if not cands:
                    try:
                        req = urllib.request.Request("https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=6", headers={"User-Agent": "Himalaya/Compute", "Accept": "application/vnd.github+json"})
                        with urllib.request.urlopen(req, timeout=15) as r: rels = json.loads(r.read().decode("utf-8"))
                        for rel in rels:
                            tag = str(rel.get("tag_name") or "").strip()
                            if not re.match(r"^b\\d+$", tag) or tag in seen: continue
                            by_name = {a["name"]: a["browser_download_url"] for a in (rel.get("assets") or []) if a.get("name") and a.get("browser_download_url")}
                            cb = []
                            for name, url in by_name.items():
                                m = re.match(r"^llama-" + re.escape(tag) + r"-bin-ubuntu-cuda-([0-9.]+)-x64\\.(tar\\.gz|zip)$", name)
                                if m:
                                    cv, ext = m.group(1), m.group(2)
                                    rt = f"cudart-llama-{tag}-bin-ubuntu-cuda-{cv}-x64.{ext}"
                                    pair = [(name, url)] + ([(rt, by_name[rt])] if rt in by_name else [])
                                    cb.append((0 if cv.startswith("12.") else 1, cv, pair))
                            if cb: cb.sort(key=lambda x: (x[0], x[1])); cands.append((tag, cb[0][2])); seen.add(tag)
                    except Exception: pass
                # Priority 3: Verified static fallback tags
                for tag in FALLBACK_LLAMA_TAGS:
                    if tag in seen: continue
                    base = f"https://github.com/ggml-org/llama.cpp/releases/download/{tag}"
                    mn, rn = f"llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz", f"cudart-llama-{tag}-bin-ubuntu-cuda-12.8-x64.tar.gz"
                    cands.append((tag, [(mn, f"{base}/{mn}"), (rn, f"{base}/{rn}")])); seen.add(tag)
                return cands

            def _install_prebuilt_llama(bin_root, force_refresh=False):
                os.makedirs(bin_root, exist_ok=True)
                if not force_refresh:
                    ex = _find_llama_bindir(bin_root)
                    if ex: return ex
                for tag, assets in _discover_llama_release_candidates():
                    tag_dir = os.path.join(bin_root, f"release-{tag}")
                    ex_tag = _find_llama_bindir(tag_dir)
                    if ex_tag: return ex_tag
                    os.makedirs(tag_dir, exist_ok=True)
                    def _dl_asset(item):
                        name, url = item
                        dst = os.path.join(tag_dir, name)
                        if subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", dst, url]).returncode != 0:
                            try: os.remove(dst)
                            except OSError: pass
                            return None
                        return dst
                    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, len(assets))) as pool:
                        results = list(pool.map(_dl_asset, assets))
                    if all(results):
                        try:
                            for dst in results:
                                _extract_archive(dst, tag_dir)
                                try: os.remove(dst)
                                except OSError: pass
                            bindir = _find_llama_bindir(tag_dir, require_ready=False)
                            if bindir:
                                for r, _, fs in os.walk(tag_dir):
                                    if r == bindir: continue
                                    for fn in fs:
                                        if ".so" in fn and not os.path.lexists(os.path.join(bindir, fn)):
                                            src, target = os.path.join(r, fn), os.path.join(bindir, fn)
                                            try:
                                                if os.path.islink(src): os.symlink(os.readlink(src), target)
                                                else: shutil.copy2(src, target)
                                            except OSError: pass
                                open(os.path.join(bindir, ".himalaya-llama.ready"), "w", encoding="utf-8").write("ready\\n")
                                return bindir
                        except OSError as exc:
                            if getattr(exc, "errno", None) == errno.ENOSPC or "no space left on device" in str(exc).lower(): raise
                        except Exception: pass
                raise RuntimeError("unable_to_download_prebuilt_llama_server")

            def _gguf_shard_stem(path):
                m = re.match(r"^(.*)-\\d{5}-of-\\d{5}\\.gguf$", path, re.I)
                return m.group(1) if m else (path[:-5] if path.lower().endswith(".gguf") else path)

            def _match_quant(ggufs, qt):
                pat = re.compile(r"(?:^|[-_./])" + re.escape(qt) + r"(?:-\\d{5}-of-\\d{5})?\\.gguf$", re.I)
                exact = [(p, s) for p, s in ggufs if pat.search(p)]
                if exact: return exact
                tok = re.compile(r"(?:^|[-_./])" + re.escape(qt) + r"(?:$|[-_./])", re.I)
                return [(p, s) for p, s in ggufs if tok.search(p)]

            def _is_mmproj_gguf(path):
                lo = path.lower().replace("\\\\", "/")
                if not lo.endswith(".gguf"): return False
                parts = [seg for seg in lo.split("/") if seg]
                base = parts[-1] if parts else lo
                return ("mmproj" in base) or any(seg == "mmproj" for seg in parts[:-1])

            def _pick_mmproj_file(mmproj_rows, compute_cap=None):
                if not mmproj_rows: return None, 0
                prefer_f16 = (compute_cap is None) or (float(compute_cap) < 8.0)
                def _rank(item):
                    p = item[0].lower()
                    is_f16 = bool(re.search(r"(?:^|[-_./])f16(?:$|[-_./])", p))
                    is_bf16 = bool(re.search(r"(?:^|[-_./])bf16(?:$|[-_./])", p))
                    is_f32 = bool(re.search(r"(?:^|[-_./])f32(?:$|[-_./])", p))
                    is_q8 = bool(re.search(r"(?:^|[-_./])q8_0(?:$|[-_./])", p))
                    if prefer_f16:
                        tier = 0 if is_f16 else (1 if is_bf16 else (2 if is_f32 else (3 if is_q8 else 4)))
                    else:
                        tier = 0 if is_bf16 else (1 if is_f16 else (2 if is_f32 else (3 if is_q8 else 4)))
                    return (tier, len(p), p)
                best = sorted(mmproj_rows, key=_rank)[0]
                return best[0], int(best[1] or 0)

            def _pick_gguf_files(repo_id, hf_token, quant_pref, vram_budget_gb=None, allow_budget_downgrade=False, compute_cap=None):
                def _is_mmproj_local(path):
                    lo = path.lower().replace("\\\\", "/")
                    if not lo.endswith(".gguf"): return False
                    parts = [seg for seg in lo.split("/") if seg]
                    base = parts[-1] if parts else lo
                    return ("mmproj" in base) or any(seg == "mmproj" for seg in parts[:-1])
                def _is_numbered_aux(tok, prefix, allow_bare):
                    if not tok.startswith(prefix): return False
                    suf = tok[len(prefix):]
                    if not suf: return allow_bare
                    return suf.isascii() and suf.isdigit()
                def _has_dir_vec_aux(toks):
                    has_dir = ("direction" in toks) or ("directions" in toks)
                    has_vec = ("vector" in toks) or ("vectors" in toks)
                    if ("refusal" in toks) and (has_dir or has_vec): return True
                    if ("control" in toks) and has_vec: return True
                    if (("abliterated" in toks) or ("abliteration" in toks)) and (has_dir or has_vec): return True
                    return False
                def _is_aux_gguf(path):
                    lo = path.lower().replace("\\\\", "/")
                    if _is_mmproj_local(path) or ("mmproj" in lo): return True
                    parts = [seg for seg in lo.split("/") if seg]
                    aux_dirs = {
                        "mtp", "draft", "eagle", "dflash", "dspark", "speculative", "medusa",
                        "lora", "adapter", "adapters", "projector", "mmproj", "vocab", "tokenizer",
                        "refusal", "refusal-direction", "refusal-directions", "refusal_direction", "refusal_directions",
                        "control-vector", "control-vectors", "control_vector", "control_vectors",
                        "eagle-head", "eagle_head",
                    }
                    for seg in parts[:-1]:
                        if seg in aux_dirs: return True
                        if any(k in seg for k in ("eagle-head", "eagle_head", "refusal-direction", "refusal_direction", "control-vector", "control_vector")): return True
                        dtoks = {t for t in re.split(r"[-_.]", seg) if t}
                        if any(_is_numbered_aux(t, "dflash", True) or _is_numbered_aux(t, "dspark", True) or _is_numbered_aux(t, "eagle", False) or _is_numbered_aux(t, "medusa", True) for t in dtoks): return True
                        if _has_dir_vec_aux(dtoks): return True
                    base = parts[-1] if parts else lo
                    if base == "imatrix.gguf" or base.endswith(".imatrix.gguf"): return True
                    stem = base[:-5] if base.endswith(".gguf") else base
                    if stem == "refusal" or stem.startswith(("mmproj", "ggml-vocab", "vocab-", "vocab_", "tokenizer-", "tokenizer_")): return True
                    if any(k in stem for k in ("eagle-head", "eagle_head", "refusal-direction", "refusal_direction", "control-vector", "control_vector")): return True
                    toks = {t for t in re.split(r"[-_.]", stem) if t}
                    if toks & {"mmproj", "mtp", "draft", "speculative", "lora", "adapter", "adapters", "projector", "vocab", "tokenizer"}: return True
                    if any(_is_numbered_aux(t, "dflash", True) or _is_numbered_aux(t, "dspark", True) or _is_numbered_aux(t, "eagle", False) or _is_numbered_aux(t, "medusa", True) for t in toks): return True
                    return _has_dir_vec_aux(toks)
                def _pick_mmproj_local(rows, cap):
                    fn = globals().get("_pick_mmproj_file")
                    if callable(fn): return fn(rows, compute_cap=cap)
                    if not rows: return None, 0
                    prefer_f16 = (cap is None) or (float(cap) < 8.0)
                    def _rk(it):
                        p = it[0].lower()
                        is_f16 = bool(re.search(r"(?:^|[-_./])f16(?:$|[-_./])", p))
                        is_bf16 = bool(re.search(r"(?:^|[-_./])bf16(?:$|[-_./])", p))
                        tier = (0 if is_f16 else (1 if is_bf16 else 2)) if prefer_f16 else (0 if is_bf16 else (1 if is_f16 else 2))
                        return (tier, len(p), p)
                    best = sorted(rows, key=_rk)[0]
                    return best[0], int(best[1] or 0)
                def _pick_best_stem(rows, max_budget=None):
                    groups = {}
                    for p, s in rows: groups.setdefault(_gguf_shard_stem(p), []).append((p, s))
                    totals = {k: sum(int(sz or 0) for _, sz in v) for k, v in groups.items()}
                    max_tot = max(totals.values()) if totals else 0
                    pool = [k for k in groups.keys() if totals[k] >= max_tot * 0.25] if max_tot > 0 else list(groups.keys())
                    if not pool: pool = list(groups.keys())
                    if max_budget is not None:
                        fitting = [k for k in pool if 0 < totals[k] <= max_budget]
                        if fitting:
                            best = sorted(fitting, key=lambda k: (-totals[k], len(groups[k]), len(k), k.lower()))[0]
                            return groups[best]
                    best = sorted(pool, key=lambda k: (len(groups[k]), len(k), k.lower()))[0]
                    return groups[best]
                headers = {"User-Agent": "Himalaya/Compute"}
                if hf_token: headers["Authorization"] = f"Bearer {hf_token}"
                with urllib.request.urlopen(urllib.request.Request(f"https://huggingface.co/api/models/{repo_id}/tree/main?recursive=true", headers=headers), timeout=30) as resp:
                    tree = json.loads(resp.read().decode("utf-8"))
                mmprojs = [(i["path"], int((i.get("lfs") or {}).get("size") or i.get("size") or 0)) for i in tree if i.get("type") == "file" and _is_mmproj_local(i.get("path", ""))]
                eff_cap = compute_cap if compute_cap is not None else globals().get("_GPU_COMPUTE_CAP")
                mm_file, mm_size = _pick_mmproj_local(mmprojs, eff_cap)
                globals()["SELECTED_MMPROJ"] = mm_file
                globals()["SELECTED_MMPROJ_SIZE"] = int(mm_size or 0)
                ggufs = [(i["path"], int((i.get("lfs") or {}).get("size") or i.get("size") or 0)) for i in tree if i.get("type") == "file" and i.get("path", "").lower().endswith(".gguf") and not _is_aux_gguf(i.get("path", ""))]
                if not ggufs: raise RuntimeError("no_gguf_files_in_repo")
                # Split-GGUF completeness guardrail (aligned with Swift `HuggingFaceCatalogClient.prepareCompleteGGUFWeightFiles`):
                # drop any `-NNNNN-of-MMMMM.gguf` group missing shards in `1..total` before size guardrails or quant selection.
                def _filter_complete_gguf_shards(rows):
                    unsplit, split_groups, incomplete_notes = [], {}, []
                    for p, s in rows:
                        m = re.match(r"^(.*)-(\\d{5})-of-(\\d{5})\\.gguf$", p, re.I)
                        if not m:
                            unsplit.append((p, s))
                            continue
                        stem_raw, idx, tot = m.group(1), int(m.group(2)), int(m.group(3))
                        if tot < 1 or idx < 1 or idx > tot:
                            incomplete_notes.append(f"{p.rsplit('/', 1)[-1]} (invalid {idx}/{tot})")
                            continue
                        grp = split_groups.setdefault((stem_raw.lower(), tot), {"stem": stem_raw, "by_idx": {}})
                        grp["by_idx"].setdefault(idx, (p, s))
                    complete = list(unsplit)
                    for (_, tot), grp in split_groups.items():
                        if len(grp["by_idx"]) == tot:
                            for i in range(1, tot + 1):
                                complete.append(grp["by_idx"][i])
                        else:
                            incomplete_notes.append(f"{grp['stem']} ({len(grp['by_idx'])}/{tot} shards)")
                    return complete, incomplete_notes
                ggufs, incomplete_shards = _filter_complete_gguf_shards(ggufs)
                if not ggufs:
                    raise RuntimeError("incomplete_gguf_shards:" + ", ".join(incomplete_shards[:3]))
                # Cross-stem relative size guardrail (aligned with Swift `HuggingFaceCatalogClient.extractGGUFWeights`)
                by_stem_all = {}
                for p, s in ggufs: by_stem_all.setdefault(_gguf_shard_stem(p), []).append((p, s))
                stem_totals_all = {k: sum(int(sz or 0) for _, sz in v) for k, v in by_stem_all.items()}
                max_stem_bytes = max(stem_totals_all.values()) if stem_totals_all else 0
                if max_stem_bytes >= 1_073_741_824:
                    min_rel = max_stem_bytes * 0.05
                    kept_ggufs = [item for k, rows in by_stem_all.items() if not (stem_totals_all[k] < min_rel and stem_totals_all[k] < 536_870_912) for item in rows]
                    if kept_ggufs: ggufs = kept_ggufs
                raw_budget = (vram_budget_gb * 1_073_741_824.0) if (vram_budget_gb and vram_budget_gb > 0) else None
                budget = max(0.0, raw_budget - float(mm_size or 0)) if raw_budget is not None else None
                auto_quant_priority = (
                    "Q8_0", "UD-Q8_K_XL", "Q6_K", "UD-Q6_K_XL",
                    "Q5_K_M", "UD-Q5_K_XL", "Q5_K_S",
                    "Q4_K_M", "UD-Q4_K_XL", "Q4_K_S",
                    "MXFP4_MOE", "MXFP4", "IQ4_NL", "IQ4_XS", "UD-IQ4_XS", "Q4_0",
                    "Q3_K_L", "Q3_K_M", "UD-Q3_K_XL", "Q3_K_S",
                    "IQ3_M", "IQ3_S", "IQ3_XS", "IQ3_XXS",
                    "Q2_K", "UD-Q2_K_XL", "IQ2_M", "IQ2_S", "IQ2_XS", "IQ2_XXS",
                    "IQ1_M", "IQ1_S",
                )
                explicit_quant_aliases = {
                    "Q8_0": ("Q8_0", "UD-Q8_K_XL", "Q8_K_XL", "Q8_K", "Q8_1", "IQ8_0", "BF16", "F16", "FP16"),
                    "Q6_K": ("Q6_K", "UD-Q6_K_XL", "Q6_K_XL", "Q6_K_L", "Q6_K_S", "Q6_0", "UD-Q5_K_XL", "Q5_K_XL", "Q5_K_M", "Q5_K_L", "Q5_K_S", "Q5_K", "Q5_0", "Q5_1", "IQ5_M", "IQ5_S", "IQ5_XS"),
                    "Q4_K_M": ("Q4_K_M", "UD-Q4_K_XL", "Q4_K_XL", "UD-Q4_K_M", "Q4_K_L", "Q4_K_S", "Q4_K", "MXFP4_MOE", "MXFP4", "IQ4_NL", "IQ4_XS", "UD-IQ4_NL", "UD-IQ4_XS", "Q4_0", "Q4_1"),
                }
                matched, chosen_quant = [], None
                is_auto_mode = (not quant_pref) or (quant_pref.lower() == "auto")
                if not is_auto_mode:
                    pref_upper = quant_pref.upper()
                    for alias_qt in explicit_quant_aliases.get(pref_upper, (pref_upper,)):
                        cand_rows = _match_quant(ggufs, alias_qt)
                        if not cand_rows: continue
                        grp = _pick_best_stem(cand_rows, max_budget=budget if allow_budget_downgrade else None)
                        # Phase 3 Red Line: NEVER silently downgrade an explicitly selected quantization unless allow_budget_downgrade is True (.auto).
                        if allow_budget_downgrade and budget is not None and sum(int(s or 0) for _, s in grp) > budget:
                            continue
                        matched = grp
                        chosen_quant = alias_qt
                        break
                if not matched and budget is not None and (is_auto_mode or allow_budget_downgrade):
                    for cq in auto_quant_priority:
                        cr = _match_quant(ggufs, cq)
                        if cr:
                            grp = _pick_best_stem(cr, max_budget=budget)
                            gb = sum(int(s or 0) for _, s in grp)
                            if 0 < gb <= budget: matched = grp; chosen_quant = cq; break
                if not matched and (budget is None or (not is_auto_mode and not allow_budget_downgrade)):
                    for fb in ("Q4_K_M", "Q6_K", "Q8_0", "Q4_0", "Q5_K_M"):
                        matched = _match_quant(ggufs, fb)
                        if matched: chosen_quant = fb; break
                if not matched:
                    by_stem = {}
                    for p, s in ggufs: by_stem.setdefault(_gguf_shard_stem(p), []).append((p, s))
                    totals = {k: sum(int(sz or 0) for _, sz in v) for k, v in by_stem.items()}
                    if budget is not None and (is_auto_mode or allow_budget_downgrade):
                        fitting = [k for k in by_stem.keys() if 0 < totals[k] <= budget]
                        if fitting:
                            best_fb = sorted(fitting, key=lambda k: (-totals[k], len(by_stem[k]), len(k), k.lower()))[0]
                        else:
                            best_fb = sorted(by_stem.keys(), key=lambda k: (totals[k] if totals[k] > 0 else (1 << 62), len(by_stem[k]), len(k), k.lower()))[0]
                    else:
                        best_fb = sorted(by_stem.keys(), key=lambda k: (len(by_stem[k]), len(k), k.lower()))[0]
                    matched = by_stem[best_fb]
                chosen = sorted(_pick_best_stem(matched, max_budget=budget if (is_auto_mode or allow_budget_downgrade) else None), key=lambda x: x[0])
                sm = {p: int(s or 0) for p, s in chosen}
                if chosen_quant: globals()["SELECTED_QUANT"] = chosen_quant
                return [p for p, _ in chosen], sum(sm.values()), sm

            GGUF_SCALARS = {0: "<B", 1: "<b", 2: "<H", 3: "<h", 4: "<I", 5: "<i", 6: "<f", 7: "<?", 10: "<Q", 11: "<q", 12: "<d"}

            class _GGUFTruncated(Exception):
                pass

            def _parse_gguf_metadata(data):
                pos = [0]
                def take(n):
                    if n < 0 or pos[0] + n > len(data): raise _GGUFTruncated()
                    b = data[pos[0]:pos[0] + n]; pos[0] += n; return b
                def unpack(fmt): return struct.unpack(fmt, take(struct.calcsize(fmt)))[0]
                def read_str(): return take(unpack("<Q")).decode("utf-8", "replace")
                def read_val(t):
                    if t in GGUF_SCALARS: return unpack(GGUF_SCALARS[t])
                    if t == 8: return read_str()
                    if t == 9:
                        et, n = unpack("<I"), unpack("<Q")
                        if n > 2_097_152: raise _GGUFTruncated()
                        if et == 8:
                            for _ in range(n): read_str()
                            return None
                        if et in GGUF_SCALARS and n <= 4096:
                            return [read_val(et) for _ in range(n)]
                        if et in GGUF_SCALARS:
                            take(n * struct.calcsize(GGUF_SCALARS[et]))
                            return None
                        raise _GGUFTruncated()
                    raise _GGUFTruncated()
                meta = {}
                try:
                    if take(4) != b"GGUF" or unpack("<I") < 2: return meta
                    unpack("<Q")
                    for _ in range(unpack("<Q")):
                        key = read_str()
                        meta[key] = read_val(unpack("<I"))
                except (_GGUFTruncated, struct.error, MemoryError):
                    pass
                return meta

            def _gguf_kv_params(meta):
                if not isinstance(meta, dict): return None, None, False
                arch = meta.get("general.architecture")
                has_mtp = False
                for k, v in meta.items():
                    lk = str(k).lower()
                    if "nextn_predict_layers" in lk or "mtp_num_hidden_layers" in lk:
                        if isinstance(v, bool):
                            if v: has_mtp = True
                        elif isinstance(v, (int, float)):
                            if v > 0: has_mtp = True
                        elif v is not None:
                            has_mtp = True
                if not isinstance(arch, str) or not arch:
                    return None, None, has_mtp
                g = lambda name: meta.get(f"{arch}.{name}")
                raw_ctx = g("context_length")
                ctx = int(raw_ctx) if isinstance(raw_ctx, (int, float)) and not isinstance(raw_ctx, bool) and raw_ctx > 0 else None
                blocks, heads, kv_heads, embd = g("block_count"), g("attention.head_count"), g("attention.head_count_kv"), g("embedding_length")
                if isinstance(heads, list):
                    heads = max((int(h) for h in heads if isinstance(h, (int, float)) and not isinstance(h, bool)), default=None)
                key_len = g("attention.key_length") or (int(embd) // int(heads) if embd and heads else None)
                val_len = g("attention.value_length") or key_len
                if not blocks or isinstance(blocks, bool) or not key_len or isinstance(key_len, bool):
                    return None, ctx, has_mtp
                if isinstance(kv_heads, list):
                    return sum(int(h) for h in kv_heads if isinstance(h, (int, float)) and not isinstance(h, bool)) * (int(key_len) + int(val_len)) * 2, ctx, has_mtp
                kv_heads = kv_heads or heads
                if not kv_heads or isinstance(kv_heads, bool):
                    return None, ctx, has_mtp
                interval = g("full_attention_interval")
                layers = (int(blocks) // int(interval)) if isinstance(interval, int) and not isinstance(interval, bool) and interval > 0 else int(blocks)
                return max(1, layers) * int(kv_heads) * (int(key_len) + int(val_len)) * 2, ctx, has_mtp

            def _read_gguf_header(repo_id, path, hf_token=None, nbytes=16 * 1024 * 1024):
                url = f"https://huggingface.co/{repo_id}/resolve/main/{urllib.parse.quote(path, safe='/')}"
                hdrs = {"User-Agent": "Himalaya/Compute", "Range": f"bytes=0-{int(nbytes) - 1}"}
                if hf_token: hdrs["Authorization"] = f"Bearer {hf_token}"
                try:
                    with urllib.request.urlopen(urllib.request.Request(url, headers=hdrs), timeout=30) as r:
                        return _parse_gguf_metadata(r.read(int(nbytes)))
                except Exception:
                    return {}

            def _choose_kv_fallback_order(supports_kv, total_model_bytes, kv_bpt_f16, context_window, measured_vram_gb):
                if not supports_kv: return [None]
                if measured_vram_gb and measured_vram_gb > 0 and kv_bpt_f16 and kv_bpt_f16 > 0:
                    mib = 1024.0 * 1024.0
                    w_mib = float(total_model_bytes) / mib
                    kv_f16_mib = (float(kv_bpt_f16) * float(context_window)) / mib
                    budget_mib = float(measured_vram_gb) * 1024.0 * float(globals().get("AUTO_HEADROOM_RATIO", 0.96))
                    overhead_mib = float(globals().get("SYSTEM_OVERHEAD_GB", 1.2)) * 1024.0 + w_mib * float(globals().get("WEIGHTS_OVERHEAD_RATIO", 0.03))
                    if (w_mib + kv_f16_mib + overhead_mib) <= budget_mib:
                        return ["f16", "q8_0"]
                    if context_window >= 524288:
                        kv_q8_mib = kv_f16_mib * 0.53125
                        if (w_mib + kv_q8_mib + overhead_mib) > budget_mib:
                            return ["q8_0", "q4_0"]
                    return ["q8_0"]
                return ["f16", "q8_0"]

            RESERVED_LLAMA_FLAGS = frozenset({
                "--host", "--port",
                "-m", "--model", "--model-url", "-mu",
                "-hf", "--hf-repo", "-hff", "--hf-file",
                "--mmproj", "-mmu", "--mmproj-url", "--no-mmproj",
                "-a", "--alias",
                "--api-key", "--api-key-file",
                "--ssl-key-file", "--ssl-cert-file",
                "-h", "--help", "--usage", "--version", "--list-devices",
            })

            def _build_llama_server_cmd(llama_bin, model_path, port, alias, context_window, mmproj_path=None, kv_type=None, use_mtp=False, extra_args=None):
                reserved = globals().get("RESERVED_LLAMA_FLAGS") or frozenset({
                    "--host", "--port",
                    "-m", "--model", "--model-url", "-mu",
                    "-hf", "--hf-repo", "-hff", "--hf-file",
                    "--mmproj", "-mmu", "--mmproj-url", "--no-mmproj",
                    "-a", "--alias",
                    "--api-key", "--api-key-file",
                    "--ssl-key-file", "--ssl-cert-file",
                    "-h", "--help", "--usage", "--version", "--list-devices",
                })
                cleaned_extra = []
                user_ctx_str = None
                has_user_ctk = False
                has_user_ctv = False
                if isinstance(extra_args, list):
                    raw_tokens = [tok for tok in extra_args if isinstance(tok, str) and tok.strip()]
                    ei = 0
                    while ei < len(raw_tokens):
                        tok = raw_tokens[ei]
                        stripped = tok.strip()
                        raw_flag = stripped.split("=", 1)[0]
                        flag = raw_flag.lower()
                        if flag in reserved:
                            _fail("invalid_extra_llama_args", f"reserved_flag:{flag}")
                        if raw_flag == "-c" or flag == "--ctx-size":
                            if "=" in stripped:
                                val_s = stripped.split("=", 1)[1].strip()
                                try:
                                    if int(val_s) >= 0:
                                        user_ctx_str = str(int(val_s))
                                        ei += 1
                                        continue
                                except ValueError:
                                    pass
                            elif ei + 1 < len(raw_tokens):
                                val_s = raw_tokens[ei + 1].strip()
                                try:
                                    if int(val_s) >= 0:
                                        user_ctx_str = str(int(val_s))
                                        ei += 2
                                        continue
                                except ValueError:
                                    pass
                        if flag in ("-ctk", "--cache-type-k"):
                            has_user_ctk = True
                        elif flag in ("-ctv", "--cache-type-v"):
                            has_user_ctv = True
                        cleaned_extra.append(tok)
                        ei += 1
                cmd = [llama_bin, "--host", "127.0.0.1", "--port", str(port), "-m", model_path, "--alias", alias, "--jinja", "-ngl", "999", "-c", str(context_window), "-fa", "on", "-np", "1"]
                if user_ctx_str is not None:
                    cmd[cmd.index("-c") + 1] = user_ctx_str
                if mmproj_path: cmd.extend(["--mmproj", mmproj_path])
                if kv_type and not has_user_ctk and not has_user_ctv: cmd.extend(["-ctk", kv_type, "-ctv", kv_type])
                else:
                    if kv_type and not has_user_ctk: cmd.extend(["-ctk", kv_type])
                    if kv_type and not has_user_ctv: cmd.extend(["-ctv", kv_type])
                if use_mtp: cmd.extend(["--spec-type", "draft-mtp"])
                cmd.extend(cleaned_extra)
                return cmd

            def _verify_llama_cuda_visible(llama_bin, srv_env):
                out = subprocess.run([llama_bin, "--list-devices"], env=srv_env, capture_output=True, text=True, timeout=15)
                combined = (out.stdout or "") + "\\n" + (out.stderr or "")
                if "CUDA0" not in combined:
                    _fail("cuda_device_not_visible", f"llama-server --list-devices missing CUDA0: {combined.strip()[-200:]}")

            def _verify_gpu_vram_loaded(model_bytes):
                used_mib = _query_gpu_memory_used_mib()
                if used_mib is None: return
                model_mib = int(max(0, int(model_bytes)) // (1024 * 1024))
                min_mib = min(1024, max(64, model_mib // 2))
                if used_mib < min_mib:
                    _fail("silent_cpu_fallback", f"gpu_used_mib:{int(used_mib)} < min:{min_mib}")

            def _compute_gguf_transfer_state(files, models_dir, size_map):
                tracked = missing = 0; has_missing = False
                for fn in files:
                    fp, exp = os.path.join(models_dir, fn), int((size_map or {}).get(fn) or 0)
                    if os.path.isfile(fp):
                        try:
                            cs = os.path.getsize(fp)
                            if (exp > 0 and cs == exp) or (exp <= 0 and cs > 0): tracked += cs; continue
                        except OSError: pass
                    has_missing = True
                    pp = fp + ".part"
                    pu = 0
                    if os.path.isfile(pp):
                        try:
                            ps = os.path.getsize(pp)
                            pu = min(ps, exp) if (exp > 0 and 0 < ps <= exp) else (ps if (exp <= 0 and ps > 0) else 0)
                        except OSError: pu = 0
                    mchunk_prefix = os.path.basename(fp) + ".mchunk."
                    part_shard_prefix = os.path.basename(fp) + ".part."
                    try:
                        fdir = os.path.dirname(fp) or "."
                        for entry in os.listdir(fdir):
                            if entry.startswith(mchunk_prefix) or entry.startswith(part_shard_prefix):
                                cp = os.path.join(fdir, entry)
                                if os.path.isfile(cp):
                                    try: pu += os.path.getsize(cp)
                                    except OSError: pass
                    except OSError: pass
                    if exp > 0 and pu > exp: pu = exp
                    tracked += pu
                    if exp > 0: missing += max(0, exp - pu)
                return tracked, missing, has_missing

            def _warmup_llm_inference(proc, port, timeout_s):
                _emit("healthChecking", 0.95)
                warmup_body = json.dumps({"model": MODEL_ALIAS, "messages": [{"role": "user", "content": "hi"}], "max_tokens": 16, "temperature": 0}).encode("utf-8")
                bench_body = json.dumps({"model": MODEL_ALIAS, "messages": [{"role": "user", "content": "Count from 1 to 20."}], "max_tokens": 64, "temperature": 0}).encode("utf-8")
                res = {"done": False, "ok": False, "err": None, "tps": None, "n_ctx": None}
                def _run():
                    try:
                        req = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", data=warmup_body, headers={"Content-Type": "application/json"}, method="POST")
                        with urllib.request.urlopen(req, timeout=timeout_s) as r:
                            raw = r.read()
                            res["ok"] = (r.status == 200)
                            if res["ok"]:
                                try:
                                    wj = json.loads(raw.decode("utf-8", errors="replace"))
                                    wtps = (wj.get("timings") or {}).get("predicted_per_second") if isinstance(wj, dict) else None
                                    if isinstance(wtps, (int, float)) and not isinstance(wtps, bool) and math.isfinite(wtps) and wtps > 0: res["tps"] = round(float(wtps), 2)
                                except Exception: pass
                        if res["ok"]:
                            try:
                                breq = urllib.request.Request(f"http://127.0.0.1:{port}/v1/chat/completions", data=bench_body, headers={"Content-Type": "application/json"}, method="POST")
                                with urllib.request.urlopen(breq, timeout=min(60.0, timeout_s)) as br:
                                    if br.status == 200:
                                        bj = json.loads(br.read().decode("utf-8", errors="replace"))
                                        btps = (bj.get("timings") or {}).get("predicted_per_second") if isinstance(bj, dict) else None
                                        if isinstance(btps, (int, float)) and not isinstance(btps, bool) and math.isfinite(btps) and btps > 0: res["tps"] = round(float(btps), 2)
                            except Exception: pass
                            try:
                                with urllib.request.urlopen(f"http://127.0.0.1:{port}/props", timeout=10.0) as pr:
                                    if pr.status == 200:
                                        pj = json.loads(pr.read().decode("utf-8", errors="replace"))
                                        dgs = pj.get("default_generation_settings") if isinstance(pj, dict) else None
                                        for cand_ctx in (dgs.get("n_ctx") if isinstance(dgs, dict) else None, pj.get("n_ctx") if isinstance(pj, dict) else None):
                                            if isinstance(cand_ctx, (int, float)) and not isinstance(cand_ctx, bool) and int(cand_ctx) > 0:
                                                res["n_ctx"] = int(cand_ctx)
                                                break
                            except Exception: pass
                    except Exception as exc: res["err"] = f"{type(exc).__name__}:{exc}"
                    finally: res["done"] = True
                threading.Thread(target=_run, daemon=True).start()
                dl, last_ka = time.monotonic() + timeout_s, time.monotonic()
                while not res["done"]:
                    _check_proc_alive_or_fail(proc)
                    now_m = time.monotonic()
                    if now_m >= dl:
                        tail = _dump_workload_log_tail()
                        ex_fn = globals().get("_extract_workload_error_summary")
                        summary = ex_fn(tail) if callable(ex_fn) else ""
                        _fail("warmup_timeout", "workload_warmup_timeout" + (f" | {summary}" if summary else ""))
                    if now_m - last_ka >= 3.0: _emit("healthChecking", 0.95); last_ka = now_m
                    time.sleep(0.2)
                _check_proc_alive_or_fail(proc)
                if not res["ok"]:
                    tail = _dump_workload_log_tail(); ed = res["err"] or "non_200"
                    ex_fn = globals().get("_extract_workload_error_summary")
                    summary = ex_fn(tail) if callable(ex_fn) else ""
                    detail = f"workload_warmup_failed:{ed}" + (f" | {summary}" if summary else "")
                    _fail("server_start_oom" if _is_oom_failure(None, f"{tail}\\n{ed}") else "workload_warmup_failed", detail)
                if res["tps"] is not None: globals()["_MEASURED_TOK_PER_SEC"] = res["tps"]
                globals()["_ACTUAL_CONTEXT_WINDOW"] = res["n_ctx"] if res["n_ctx"] is not None else CONTEXT_WINDOW

            def _start_recipe():
                global CONTEXT_WINDOW
                models_dir = os.environ.get("HIMALAYA_MODELS_DIR", "/content/models")
                bin_root = os.environ.get("HIMALAYA_LLAMA_BIN_ROOT", "/content/llama-bin")
                os.makedirs(models_dir, exist_ok=True)
                hf_token = _himalaya_env.get("HF_TOKEN")
                raw_extra = _himalaya_env.get("EXTRA_LLAMA_ARGS")
                extra_args = [str(x) for x in raw_extra if isinstance(x, str)] if isinstance(raw_extra, list) else list(globals().get("DEFAULT_EXTRA_LLAMA_ARGS") or [])
                extra_ctx, has_user_ctk, has_user_ctv = None, False, False
                _ei = 0
                while _ei < len(extra_args):
                    _et = extra_args[_ei].strip()
                    _erf = _et.split("=", 1)[0]
                    _ef = _erf.lower()
                    if _erf == "-c" or _ef == "--ctx-size":
                        if "=" in _et:
                            try:
                                _ev = int(_et.split("=", 1)[1].strip())
                                if _ev >= 0: extra_ctx = _ev
                            except ValueError: pass
                        elif _ei + 1 < len(extra_args):
                            try:
                                _ev = int(extra_args[_ei + 1].strip())
                                if _ev >= 0:
                                    extra_ctx = _ev
                                    _ei += 2
                                    continue
                            except ValueError: pass
                    elif _ef in ("-ctk", "--cache-type-k"):
                        has_user_ctk = True
                    elif _ef in ("-ctv", "--cache-type-v"):
                        has_user_ctv = True
                    _ei += 1
                _emit("pullingModel", 0.23)
                # Parallel install of prebuilt llama.cpp binary alongside model selection + download
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as prep_pool:
                    install_fut = prep_pool.submit(_install_prebuilt_llama, bin_root)
                    files, total_bytes, size_map = _pick_gguf_files(MODEL_REPO, hf_token, QUANT_PREF, VRAM_BUDGET_GB, allow_budget_downgrade=bool(globals().get("QUANT_IS_AUTO", False)), compute_cap=globals().get("_GPU_COMPUTE_CAP"))
                    mm_file = globals().get("SELECTED_MMPROJ")
                    mm_size = int(globals().get("SELECTED_MMPROJ_SIZE") or 0)
                    gguf_meta = _read_gguf_header(MODEL_REPO, files[0], hf_token=hf_token)
                    raw_split_count = gguf_meta.get("split.count") if isinstance(gguf_meta, dict) else None
                    raw_split_no = gguf_meta.get("split.no") if isinstance(gguf_meta, dict) else None
                    if isinstance(raw_split_no, int) and not isinstance(raw_split_no, bool) and raw_split_no > 0:
                        raise RuntimeError(f"incomplete_gguf_shards:{files[0]} (split.no={raw_split_no}, expected 0)")
                    if isinstance(raw_split_count, int) and not isinstance(raw_split_count, bool) and raw_split_count > 1 and len(files) < raw_split_count:
                        raise RuntimeError(f"incomplete_gguf_shards:{files[0]} (have {len(files)}/{raw_split_count} shards)")
                    kv_bpt_f16, model_ctx, has_mtp = _gguf_kv_params(gguf_meta)
                    if extra_ctx is not None:
                        if extra_ctx == 0:
                            if isinstance(model_ctx, int) and not isinstance(model_ctx, bool) and model_ctx > 0:
                                CONTEXT_WINDOW = model_ctx
                        else:
                            CONTEXT_WINDOW = extra_ctx
                    elif isinstance(model_ctx, int) and not isinstance(model_ctx, bool) and model_ctx > 0 and model_ctx < CONTEXT_WINDOW:
                        CONTEXT_WINDOW = model_ctx
                    if isinstance(globals().get("_CURRENT_CANDIDATE_SPEC"), dict):
                        globals()["_CURRENT_CANDIDATE_SPEC"]["context_window"] = CONTEXT_WINDOW
                    download_files = list(files) + ([mm_file] if mm_file and mm_file not in files else [])
                    download_size_map = dict(size_map)
                    if mm_file: download_size_map[mm_file] = mm_size
                    download_total = sum(int(download_size_map.get(f) or 0) for f in download_files)
                    _, missing_bytes, has_missing = _compute_gguf_transfer_state(download_files, models_dir, download_size_map)
                    if has_missing or missing_bytes > 0:
                        _reclaim_disk_space_if_needed(models_dir, download_files, (".gguf", ".part"), missing_bytes, stage_fraction=0.24)
                    _run_dl_with_progress(0.25, 0.50, download_total, lambda: _compute_gguf_transfer_state(download_files, models_dir, download_size_map)[0], lambda cb: _download_gguf_files(MODEL_REPO, download_files, models_dir, hf_token, file_sizes=download_size_map, on_file_complete=cb))
                    bindir = install_fut.result()

                has_gpu = bool(_MEASURED_VRAM_GB and _MEASURED_VRAM_GB > 0)
                def _prepare_llama_runtime(cur_bindir):
                    env = dict(os.environ)
                    env["LD_LIBRARY_PATH"] = ":".join(p for p in [cur_bindir, NVIDIA_LIB_DIR, "/usr/local/cuda/lib64", "/usr/local/cuda/targets/x86_64-linux/lib", env.get("LD_LIBRARY_PATH", "")] if p)
                    bin_path = os.path.join(cur_bindir, "llama-server")
                    if has_gpu:
                        _verify_llama_cuda_visible(bin_path, env)
                    return env, bin_path

                def _probe_llama_caps(bin_path, env):
                    s_kv, s_mtp = False, False
                    try:
                        ho = subprocess.run([bin_path, "--help"], env=env, capture_output=True, text=True, timeout=10)
                        ch = (ho.stdout or "") + "\\n" + (ho.stderr or "")
                        s_kv = ("-ctk" in ch) and ("-ctv" in ch)
                        s_mtp = ("--spec-type" in ch)
                    except Exception: pass
                    return s_kv, s_mtp

                def _should_refresh_llama_for_failure(exc):
                    if isinstance(exc, _WorkloadFailureError) and exc.code in (
                        "server_start_oom", "silent_cpu_fallback", "cuda_device_not_visible",
                        "invalid_extra_llama_args", "hf_auth_401", "hf_auth_403", "hf_not_found_404",
                        "incomplete_gguf_shards", "disk_insufficient", "stuck_old_server",
                    ):
                        return False
                    log_tail = ""
                    ep_fn = globals().get("_epoch_log_file")
                    wl_log = globals().get("WORKLOAD_LOG_FILE")
                    for lp in ([ep_fn()] if callable(ep_fn) else []) + ([wl_log] if wl_log else []):
                        try:
                            lines = open(lp, "r", encoding="utf-8", errors="replace").readlines()[-40:]
                            if lines:
                                log_tail = "".join(lines); break
                        except OSError: continue
                    combined = (str(exc or "") + "\\n" + log_tail).lower()
                    oom_fn = globals().get("_is_oom_failure")
                    if callable(oom_fn) and oom_fn(None, combined): return False
                    if any(k in combined for k in (
                        "permission denied", "eacces", "eperm", "operation not permitted", "unauthorized", "forbidden",
                        "no such file or directory", "failed to open gguf file", "incomplete_gguf_shards",
                    )):
                        return False
                    return any(k in combined for k in (
                        "unknown model architecture", "unsupported model", "unrecognized option",
                        "unknown argument", "invalid argument", "failed to load model",
                    ))

                srv_env, llama_bin = _prepare_llama_runtime(bindir)
                # Fail-closed validation of extra_args BEFORE stopping old server or entering retry loop
                _build_llama_server_cmd(llama_bin, os.path.join(models_dir, files[0]), PORT, MODEL_ALIAS, CONTEXT_WINDOW, mmproj_path=os.path.join(models_dir, mm_file) if mm_file else None, kv_type=None, use_mtp=False, extra_args=extra_args)

                _stop_old_and_prepare_start()
                mm_path = os.path.join(models_dir, mm_file) if mm_file else None
                did_force_refresh = False
                while True:
                    supports_kv, supports_mtp = _probe_llama_caps(llama_bin, srv_env)
                    if has_user_ctk and has_user_ctv:
                        kv_opts = [None]
                    else:
                        kv_opts = _choose_kv_fallback_order(supports_kv, download_total, kv_bpt_f16, CONTEXT_WINDOW, _MEASURED_VRAM_GB)
                    mtp_opts = [True, False] if (has_mtp and supports_mtp) else [False]
                    attempts = [(m, k) for m in mtp_opts for k in kv_opts]
                    last_exc = None
                    for idx, (use_mtp, kv_type) in enumerate(attempts):
                        _check_epoch_or_cancel()
                        cmd = _build_llama_server_cmd(llama_bin, os.path.join(models_dir, files[0]), PORT, MODEL_ALIAS, CONTEXT_WINDOW, mmproj_path=mm_path, kv_type=kv_type, use_mtp=use_mtp, extra_args=extra_args)
                        globals()["_LAST_LAUNCH_CMD"] = cmd
                        globals()["_LAST_LAUNCH_CWD"] = None
                        globals()["_LAST_LAUNCH_LD"] = srv_env.get("LD_LIBRARY_PATH")
                        globals()["_LAST_KV_TYPE"] = kv_type
                        globals()["_LAST_MTP_ENABLED"] = use_mtp
                        proc = _spawn_logged_proc(cmd, env=srv_env)
                        open(WORKLOAD_PID_FILE, "w", encoding="utf-8").write(f"{proc.pid}\\n")
                        try:
                            _wait_for_port_ready(proc, PORT, check_http_health=True, timeout_s=300.0, run_warmup=False, emit_ready=False)
                            if has_gpu:
                                _verify_gpu_vram_loaded(download_total)
                            _warmup_llm_inference(proc, PORT, 180.0)
                            _check_proc_alive_or_fail(proc)
                            _touch_heartbeat()
                            open(WORKLOAD_READY_FILE, "w", encoding="utf-8").write("ready\\n")
                            _emit("healthChecking", 1.0)
                            with _EMIT_LOCK: sys.stdout.write("HIMALAYA_WORKLOAD_READY\\n"); sys.stdout.flush()
                            globals()["_RECIPE_HANDLED_READY"] = True
                            globals()["_LAST_FAILED_PROC"] = None
                            return proc
                        except (_SwapPreemptedError, _SwapCancelledError):
                            _stop_process_group_verified(proc.pid, pgid=_read_proc_pgid(proc.pid), port=PORT, grace_s=1.0, wait_timeout_s=5.0, check_gpu_mem=False)
                            raise
                        except Exception as exc:
                            if isinstance(exc, _WorkloadFailureError) and exc.code in ("silent_cpu_fallback", "cuda_device_not_visible", "invalid_extra_llama_args"):
                                globals()["_LAST_FAILED_PROC"] = proc
                                raise
                            if idx + 1 < len(attempts):
                                _stop_process_group_verified(proc.pid, pgid=_read_proc_pgid(proc.pid), port=PORT, grace_s=1.0, wait_timeout_s=15.0, check_gpu_mem=True)
                                continue
                            globals()["_LAST_FAILED_PROC"] = proc
                            last_exc = exc
                    if not did_force_refresh and last_exc is not None and _should_refresh_llama_for_failure(last_exc):
                        did_force_refresh = True
                        p_fail = globals().get("_LAST_FAILED_PROC")
                        if p_fail is not None:
                            _stop_process_group_verified(p_fail.pid, pgid=_read_proc_pgid(p_fail.pid), port=PORT, grace_s=1.0, wait_timeout_s=15.0, check_gpu_mem=True)
                            globals()["_LAST_FAILED_PROC"] = None
                        _check_epoch_or_cancel()
                        new_bindir = None
                        try:
                            new_bindir = _install_prebuilt_llama(bin_root, force_refresh=True)
                        except (_SwapPreemptedError, _SwapCancelledError):
                            raise
                        except Exception:
                            new_bindir = None
                        if new_bindir and os.path.realpath(new_bindir) != os.path.realpath(bindir):
                            bindir = new_bindir
                            srv_env, llama_bin = _prepare_llama_runtime(bindir)
                            continue
                    if last_exc is not None:
                        raise last_exc
                    raise RuntimeError("llama_server_all_attempts_failed")
            """
        case .comfyui:
            recipeSection = """

            def _pick_comfyui_checkpoint(repo_id, hf_token):
                headers = {"User-Agent": "Himalaya/Compute"}
                if hf_token: headers["Authorization"] = f"Bearer {hf_token}"
                with urllib.request.urlopen(urllib.request.Request(f"https://huggingface.co/api/models/{repo_id}/tree/main?recursive=true", headers=headers), timeout=30) as resp:
                    tree = json.loads(resp.read().decode("utf-8"))
                cands = [(i["path"], int((i.get("lfs") or {}).get("size") or i.get("size") or 0)) for i in tree if i.get("type") == "file" and i.get("path", "").lower().endswith((".safetensors", ".ckpt"))]
                if not cands: raise RuntimeError("no_comfyui_checkpoint_in_repo")
                def _is_aux(path):
                    lo, base = path.lower(), os.path.basename(path.lower())
                    return any(p in lo for p in ("text_encoder", "tokenizer", "vae/", "unet/", "transformer/", "safety_checker", "feature_extractor", "clip/")) or base in ("ae.safetensors", "vae.safetensors") or base.startswith(("vae.", "vae_", "vae-", "clip_", "t5xxl"))
                def _rank(entry):
                    p, sz = entry; lo, base = p.lower(), os.path.basename(p.lower())
                    loc = 0 if "/" not in p else (1 if lo.startswith(("checkpoints/", "checkpoint/")) else 2)
                    return (1 if _is_aux(p) else 0, loc, 0 if lo.endswith(".safetensors") else 1, 1 if re.search(r"-\\d{5}-of-\\d{5}\\.(safetensors|ckpt)$", lo) else 0, -(sz or 0), len(base), lo)
                return sorted(cands, key=_rank)[0]

            def _ensure_comfyui_model(comfy_dir, repo_id, hf_token, drive_checkpoints_dir=None):
                repo = (repo_id or "").strip()
                if not repo: return None
                ckpt_dir = os.path.join(comfy_dir, "models", "checkpoints")
                os.makedirs(ckpt_dir, exist_ok=True)
                chosen_path, expected_size = _pick_comfyui_checkpoint(repo, hf_token)
                filename = os.path.basename(chosen_path)
                dest = os.path.join(ckpt_dir, filename)
                if os.path.isfile(dest):
                    cs = os.path.getsize(dest)
                    if (expected_size > 0 and cs == expected_size) or (expected_size <= 0 and cs > 0):
                        tg = cs / 1_073_741_824.0; _emit("pullingModel", 0.78, downloaded_gb=tg, total_gb=tg); return dest
                if drive_checkpoints_dir and os.path.isdir(drive_checkpoints_dir):
                    dc = os.path.join(drive_checkpoints_dir, filename)
                    if os.path.isfile(dc):
                        ds = os.path.getsize(dc)
                        if (expected_size > 0 and ds == expected_size) or (expected_size <= 0 and ds > 0):
                            try:
                                if os.path.lexists(dest): os.remove(dest)
                                os.symlink(dc, dest)
                                tg = ds / 1_073_741_824.0; _emit("pullingModel", 0.78, downloaded_gb=tg, total_gb=tg); return dest
                            except OSError: pass
                part_path = dest + ".part"
                existing_part = 0
                if os.path.isfile(part_path):
                    try:
                        ps = os.path.getsize(part_path)
                        if not (expected_size and expected_size > 0 and ps > expected_size): existing_part = ps
                    except OSError: pass
                rf = globals().get("_reclaim_disk_space_if_needed")
                if rf is not None: rf(ckpt_dir, [filename], (".safetensors", ".ckpt", ".part"), max(0, (expected_size or 0) - existing_part), stage_fraction=0.44)
                def _cur_bytes():
                    if os.path.isfile(dest):
                        try: return os.path.getsize(dest)
                        except OSError: pass
                    total = 0
                    if os.path.isfile(part_path):
                        try: total += os.path.getsize(part_path)
                        except OSError: pass
                    mchunk_prefix = os.path.basename(dest) + ".mchunk."
                    part_shard_prefix = os.path.basename(dest) + ".part."
                    try:
                        for entry in os.listdir(ckpt_dir):
                            if entry.startswith(mchunk_prefix) or entry.startswith(part_shard_prefix):
                                cp = os.path.join(ckpt_dir, entry)
                                if os.path.isfile(cp):
                                    try: total += os.path.getsize(cp)
                                    except OSError: pass
                    except OSError: pass
                    return min(total, expected_size) if (expected_size and expected_size > 0) else total
                url = f"https://huggingface.co/{repo}/resolve/main/{urllib.parse.quote(chosen_path, safe='/')}"
                # Support direct AST sandbox invocation of `_ensure_comfyui_model` even without `_run_dl_with_progress`.
                total_gb = expected_size / 1_073_741_824.0 if expected_size > 0 else None
                hb_fn = globals().get("_touch_heartbeat")
                done = threading.Event()
                def _report():
                    poll_s = float(globals().get("DOWNLOAD_PROGRESS_POLL_S", 1.5))
                    hb_s = float(globals().get("DOWNLOAD_HEARTBEAT_INTERVAL_S", 20.0))
                    last_hb = time.monotonic()
                    while not done.wait(poll_s):
                        got = _cur_bytes()
                        _emit("pullingModel", 0.45 + 0.30 * (min(1.0, got / expected_size) if expected_size > 0 else 0.5), downloaded_gb=got / 1_073_741_824.0, total_gb=total_gb)
                        now_m = time.monotonic()
                        if hb_fn is not None and (now_m - last_hb >= hb_s): hb_fn(); last_hb = now_m
                if hb_fn is not None: hb_fn()
                _emit("pullingModel", 0.45, downloaded_gb=existing_part / 1_073_741_824.0, total_gb=total_gb)
                t = threading.Thread(target=_report, daemon=True); t.start()
                try: _download_file_resumable(url, dest, hf_token=hf_token, expected_size=(expected_size if expected_size > 0 else None))
                finally: done.set(); t.join(timeout=2.0)
                if hb_fn is not None: hb_fn()
                _emit("pullingModel", 0.78, downloaded_gb=total_gb, total_gb=total_gb)
                return dest

            def _install_comfyui_requirements(req_path):
                uv = shutil.which("uv")
                if uv and subprocess.run([uv, "pip", "install", "--system", "-q", "-r", req_path]).returncode == 0:
                    return
                subprocess.run([sys.executable, "-m", "pip", "install", "-q", "-r", req_path], check=True)

            def _start_recipe():
                comfy_dir = "/content/ComfyUI"
                ready_marker = os.path.join(comfy_dir, ".himalaya-comfyui.ready")
                _emit("pullingModel", 0.35)
                if not os.path.isfile(ready_marker):
                    if not os.path.isdir(os.path.join(comfy_dir, ".git")):
                        shutil.rmtree(comfy_dir, ignore_errors=True)
                        subprocess.run(["git", "clone", "--depth", "1", "https://github.com/comfyanonymous/ComfyUI.git", comfy_dir], check=True)
                    req_f = os.path.join(comfy_dir, "requirements.txt")
                    if os.path.isfile(req_f): _install_comfyui_requirements(req_f)
                    open(ready_marker, "w", encoding="utf-8").write("ready\\n")
                dmd = "/content/drive/MyDrive"
                has_drive = bool(MOUNT_DRIVE and os.path.isdir(dmd))
                if MODEL_REPO.strip():
                    _ensure_comfyui_model(comfy_dir, MODEL_REPO, _himalaya_env.get("HF_TOKEN"), drive_checkpoints_dir=(os.path.join(dmd, "Himalaya", "ComfyUI", "checkpoints") if has_drive else None))
                else: _emit("pullingModel", 0.75)
                _stop_old_and_prepare_start()
                cmd = [sys.executable, os.path.join(comfy_dir, "main.py"), "--listen", "127.0.0.1", "--port", str(PORT)]
                if has_drive:
                    od = os.path.join(dmd, "Himalaya", "ComfyUI"); os.makedirs(od, exist_ok=True); cmd.extend(["--output-directory", od])
                globals()["_LAST_LAUNCH_CMD"] = cmd
                globals()["_LAST_LAUNCH_CWD"] = comfy_dir
                globals()["_LAST_LAUNCH_LD"] = None
                return _spawn_logged_proc(cmd, cwd=comfy_dir)
            """
        case .notebook:
            recipeSection = """

            def _start_recipe():
                _emit("pullingModel", 0.5)
                _stop_old_and_prepare_start()
                sub = "lab" if subprocess.run([sys.executable, "-m", "jupyter", "lab", "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0 else "notebook"
                cmd = [sys.executable, "-m", "jupyter", sub, "--ip=127.0.0.1", f"--port={PORT}", "--no-browser", "--allow-root", "--ServerApp.token=", "--NotebookApp.token=", "--notebook-dir=/content"]
                globals()["_LAST_LAUNCH_CMD"] = cmd
                globals()["_LAST_LAUNCH_CWD"] = "/content"
                globals()["_LAST_LAUNCH_LD"] = None
                return _spawn_logged_proc(cmd, cwd="/content")
            """
        }

        let tailScript = """

        def _verify_llm_models_alias(port, expected_alias):
            try:
                with urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/v1/models", method="GET"), timeout=3.0) as mr:
                    if mr.status != 200: return False
                    payload = json.loads(mr.read().decode("utf-8", errors="replace"))
                    items = payload.get("data") if isinstance(payload, dict) else None
                    if not isinstance(items, list) or not items: return False
                    ids = [it.get("id") for it in items if isinstance(it, dict) and isinstance(it.get("id"), str)]
                    return (expected_alias in ids) if expected_alias else bool(ids)
            except Exception:
                return False

        def _wait_for_port_ready(proc, port, check_http_health=False, timeout_s=300.0, expected_alias=None, run_warmup=True, emit_ready=True):
            _emit("healthChecking", 0.9)
            dl = time.monotonic() + timeout_s
            alias_to_check = MODEL_ALIAS if expected_alias is None else expected_alias
            while time.monotonic() < dl:
                _check_epoch_or_cancel()
                _check_proc_alive_or_fail(proc)
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=2.0):
                        pass
                    if check_http_health:
                        try:
                            with urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/health", method="GET"), timeout=2.0) as r:
                                if r.status != 200: time.sleep(0.2); continue
                        except Exception: time.sleep(0.2); continue
                        if not _verify_llm_models_alias(port, alias_to_check):
                            time.sleep(0.2); continue
                        if run_warmup and callable(globals().get("_warmup_llm_inference")):
                            _warmup_llm_inference(proc, port, max(30.0, min(180.0, dl - time.monotonic())))
                    _check_proc_alive_or_fail(proc)
                    if emit_ready:
                        _touch_heartbeat()
                        open(WORKLOAD_READY_FILE, "w", encoding="utf-8").write("ready\\n")
                        _emit("healthChecking", 1.0)
                        with _EMIT_LOCK: sys.stdout.write("HIMALAYA_WORKLOAD_READY\\n"); sys.stdout.flush()
                    return
                except OSError: time.sleep(0.2)
            tail = _dump_workload_log_tail()
            ex_fn = globals().get("_extract_workload_error_summary")
            summary = ex_fn(tail) if callable(ex_fn) else ""
            _fail("warmup_timeout", "workload_healthcheck_timeout" + (f" | {summary}" if summary else ""))

        def _probe_remote_vram_and_tune():
            global CONTEXT_WINDOW, VRAM_BUDGET_GB, _MEASURED_VRAM_GB, _GPU_COMPUTE_CAP, _VM_BOOT_AT_EPOCH, _BILLING_STARTED_AT_EPOCH
            now_ts = time.time()
            _VM_BOOT_AT_EPOCH = _read_vm_boot_epoch(now_ts)
            _BILLING_STARTED_AT_EPOCH = _ensure_billing_started_at_epoch(now_ts)
            _GPU_COMPUTE_CAP = _query_gpu_compute_capability()
            try:
                out = subprocess.check_output(["nvidia-smi", "--query-gpu=memory.total", "--format=csv,noheader,nounits"], text=True, timeout=15).strip().splitlines()[0].strip()
                mib = float(out)
                if mib > 0:
                    with _EMIT_LOCK: sys.stdout.write(f"HIMALAYA_VRAM_MIB:{out}\\n"); sys.stdout.flush()
                    mgb = round(mib / 1024.0, 1)
                    _MEASURED_VRAM_GB = mgb
                    auto_ctx = 16384 if mgb < 20.0 else (32768 if mgb < 38.0 else 65536)
                    req_ctx = globals().get("REQUESTED_CONTEXT_WINDOW")
                    env_dict = globals().get("_himalaya_env")
                    raw_extra = env_dict.get("EXTRA_LLAMA_ARGS") if isinstance(env_dict, dict) else None
                    extra_toks = [str(x) for x in raw_extra if isinstance(x, str)] if isinstance(raw_extra, list) else list(globals().get("DEFAULT_EXTRA_LLAMA_ARGS") or [])
                    extra_ctx = None
                    ei = 0
                    while ei < len(extra_toks):
                        et = extra_toks[ei].strip()
                        erf = et.split("=", 1)[0]
                        ef = erf.lower()
                        if erf == "-c" or ef == "--ctx-size":
                            if "=" in et:
                                try:
                                    ev = int(et.split("=", 1)[1].strip())
                                    if ev >= 0: extra_ctx = ev
                                except ValueError: pass
                            elif ei + 1 < len(extra_toks):
                                try:
                                    ev = int(extra_toks[ei + 1].strip())
                                    if ev >= 0:
                                        extra_ctx = ev
                                        ei += 2
                                        continue
                                except ValueError: pass
                        ei += 1
                    if extra_ctx is not None and extra_ctx > 0:
                        CONTEXT_WINDOW = extra_ctx
                    elif extra_ctx == 0:
                        CONTEXT_WINDOW = auto_ctx
                    elif isinstance(req_ctx, int) and not isinstance(req_ctx, bool) and req_ctx > 0:
                        CONTEXT_WINDOW = req_ctx
                    else:
                        CONTEXT_WINDOW = auto_ctx
                    if isinstance(globals().get("_CURRENT_CANDIDATE_SPEC"), dict):
                        globals()["_CURRENT_CANDIDATE_SPEC"]["context_window"] = CONTEXT_WINDOW
                    if CONTEXT_WINDOW <= 16384: kv = 1.5
                    elif CONTEXT_WINDOW <= 32768: kv = 3.0
                    elif CONTEXT_WINDOW <= 65536: kv = 6.0
                    else: kv = round(6.0 * (float(CONTEXT_WINDOW) / 65536.0), 1)
                    # Single-source VRAM budget formula aligned with Swift ComputeVRAMEstimator.maxWeightsBudgetGiB:
                    # weightsGiB + kvGiB + (1.2 + 0.03 * weightsGiB) <= capacityGiB * 0.96
                    headroom = float(globals().get("AUTO_HEADROOM_RATIO", 0.96))
                    w_ratio = float(globals().get("WEIGHTS_OVERHEAD_RATIO", 0.03))
                    remaining = (mgb * headroom) - kv - SYSTEM_OVERHEAD_GB
                    VRAM_BUDGET_GB = round(max(1.0, remaining / (1.0 + w_ratio)), 1)
            except Exception: pass

        def _build_serving_spec(proc, cmd=None, cwd=None, ld_path=None):
            pgid = _read_proc_pgid(proc.pid) or proc.pid
            eff_ctx = globals().get("_ACTUAL_CONTEXT_WINDOW") or CONTEXT_WINDOW
            eff_quant = globals().get("SELECTED_QUANT") or QUANT_PREF
            return {
                "recipe": RECIPE,
                "model_id": MODEL_ID,
                "display_name": DISPLAY_NAME,
                "repo": MODEL_REPO,
                "quant": eff_quant,
                "quant_pref": eff_quant,
                "alias": MODEL_ALIAS,
                "pid": proc.pid,
                "pgid": pgid,
                "starttime": _read_proc_starttime(proc.pid),
                "port": PORT,
                "measured_vram_gb": _MEASURED_VRAM_GB,
                "context_window": eff_ctx,
                "actual_context_window": eff_ctx,
                "measured_tok_per_sec": globals().get("_MEASURED_TOK_PER_SEC"),
                "mmproj_file": globals().get("SELECTED_MMPROJ"),
                "kv_type": globals().get("_LAST_KV_TYPE"),
                "mtp_enabled": bool(globals().get("_LAST_MTP_ENABLED", False)),
                "cmd": list(cmd) if cmd else None,
                "cwd": cwd,
                "env_ld_library_path": ld_path,
            }

        def _rollback_previous_server(failed_proc, prev_spec, wait_timeout_s=None):
            wt = float(globals().get("STOP_WAIT_TIMEOUT_S", 30.0) if wait_timeout_s is None else wait_timeout_s)
            if failed_proc is not None:
                _stop_process_group_verified(
                    failed_proc.pid, pgid=_read_proc_pgid(failed_proc.pid),
                    expected_starttime=_read_proc_starttime(failed_proc.pid),
                    port=PORT, grace_s=2.0, wait_timeout_s=wt, check_gpu_mem=True
                )
            if not isinstance(prev_spec, dict) or not prev_spec.get("cmd"):
                return None
            rb_env = dict(os.environ)
            if prev_spec.get("env_ld_library_path"):
                rb_env["LD_LIBRARY_PATH"] = str(prev_spec["env_ld_library_path"])
            try:
                rb_proc = _spawn_logged_proc(prev_spec["cmd"], cwd=prev_spec.get("cwd"), env=rb_env, log_suffix="rollback")
                open(WORKLOAD_PID_FILE, "w", encoding="utf-8").write(f"{rb_proc.pid}\\n")
                rb_port = int(prev_spec.get("port") or PORT)
                rb_recipe = str(prev_spec.get("recipe") or RECIPE)
                rb_alias = prev_spec.get("alias")
                dl = time.monotonic() + max(5.0, wt)
                while time.monotonic() < dl:
                    if rb_proc.poll() is not None: return None
                    try:
                        with socket.create_connection(("127.0.0.1", rb_port), timeout=1.5):
                            pass
                        if rb_recipe == "llm":
                            with urllib.request.urlopen(f"http://127.0.0.1:{rb_port}/health", timeout=2.0) as r:
                                if r.status != 200: time.sleep(0.2); continue
                            if rb_alias and not _verify_llm_models_alias(rb_port, rb_alias):
                                time.sleep(0.2); continue
                        restored = dict(prev_spec)
                        restored["pid"] = rb_proc.pid
                        restored["pgid"] = _read_proc_pgid(rb_proc.pid) or rb_proc.pid
                        restored["starttime"] = _read_proc_starttime(rb_proc.pid)
                        open(WORKLOAD_READY_FILE, "w", encoding="utf-8").write("ready\\n")
                        return restored
                    except Exception:
                        time.sleep(0.2)
                _stop_process_group_verified(rb_proc.pid, pgid=_read_proc_pgid(rb_proc.pid), port=rb_port, grace_s=1.0, wait_timeout_s=5.0, check_gpu_mem=False)
                return None
            except Exception:
                return None

        def _acquire_swap_lock(my_epoch):
            os.makedirs(STATE_DIR, exist_ok=True)
            lfh = open(SWAP_LOCK_FILE, "a+", encoding="utf-8")
            while True:
                _check_epoch_or_cancel(my_epoch)
                try:
                    fcntl.flock(lfh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                    _check_epoch_or_cancel(my_epoch)
                    return lfh
                except BlockingIOError:
                    time.sleep(0.1)
                except Exception:
                    try: lfh.close()
                    except OSError: pass
                    raise

        def _load_env_file_if_present(env_file):
            if not env_file: return
            try:
                if os.path.isfile(env_file):
                    loaded = json.load(open(env_file, "r", encoding="utf-8"))
                    if isinstance(loaded, dict): _himalaya_env.update(loaded)
            finally:
                try:
                    if os.path.exists(env_file): os.remove(env_file)
                except OSError: pass

        def _main(argv=None):
            global _MY_EPOCH, _CURRENT_CANDIDATE_SPEC, _CURRENT_SERVING_SPEC, _SWAP_MANAGED_MODE
            args = list(sys.argv[1:] if argv is None else argv)
            is_daemon = "--daemon" in args
            if "--epoch" in args:
                idx = args.index("--epoch")
                if idx + 1 < len(args): _MY_EPOCH = int(args[idx + 1])
            if "--env-file" in args:
                idx = args.index("--env-file")
                if idx + 1 < len(args): _load_env_file_if_present(args[idx + 1])
            _SWAP_MANAGED_MODE = bool(is_daemon or _MY_EPOCH > 0)
            lock_fh = None
            new_proc = None
            try:
                if _SWAP_MANAGED_MODE:
                    lock_fh = _acquire_swap_lock(_MY_EPOCH)
                    try:
                        _ptmp = SWAPD_PID_FILE + f".tmp.{os.getpid()}"
                        with open(_ptmp, "w", encoding="utf-8") as _pfh:
                            _pfh.write(f"{os.getpid()}\\n"); _pfh.flush(); os.fsync(_pfh.fileno())
                        os.replace(_ptmp, SWAPD_PID_FILE)
                    except OSError: pass
                    _CURRENT_CANDIDATE_SPEC = {"recipe": RECIPE, "repo": MODEL_REPO, "quant": QUANT_PREF, "alias": MODEL_ALIAS, "port": PORT, "context_window": CONTEXT_WINDOW}
                    _write_workload_state("downloading", stage="installingWatchdog", progress=0.05, candidate=_CURRENT_CANDIDATE_SPEC)
                if PORT == 8080: _fail("forbidden_colab_port_8080")
                _check_epoch_or_cancel()
                _probe_remote_vram_and_tune()
                _check_epoch_or_cancel()
                _install_watchdog()
                _check_epoch_or_cancel()
                new_proc = _start_recipe()
                if not globals().get("_RECIPE_HANDLED_READY", False):
                    open(WORKLOAD_PID_FILE, "w", encoding="utf-8").write(f"{new_proc.pid}\\n")
                    _wait_for_port_ready(new_proc, PORT, check_http_health=(RECIPE == "llm"))
                serving_spec = _build_serving_spec(
                    new_proc,
                    cmd=globals().get("_LAST_LAUNCH_CMD"),
                    cwd=globals().get("_LAST_LAUNCH_CWD"),
                    ld_path=globals().get("_LAST_LAUNCH_LD"),
                )
                _CURRENT_SERVING_SPEC = serving_spec
                if _SWAP_MANAGED_MODE:
                    _write_workload_state("ready", stage="healthChecking", progress=1.0, serving=serving_spec, candidate=None, error=None, rolled_back=False)
                return 0
            except _SwapPreemptedError:
                p_clean = new_proc or globals().get("_LAST_FAILED_PROC")
                if p_clean is not None and p_clean.poll() is None:
                    _stop_process_group_verified(p_clean.pid, pgid=_read_proc_pgid(p_clean.pid), port=PORT, grace_s=1.0, wait_timeout_s=5.0, check_gpu_mem=False)
                return 0
            except _SwapCancelledError:
                rolled_back = False
                restored = None
                p_clean = new_proc or globals().get("_LAST_FAILED_PROC")
                if _OLD_SERVER_STOPPED:
                    restored = _rollback_previous_server(p_clean, _PREV_SERVING_SPEC)
                    rolled_back = restored is not None
                elif p_clean is not None and p_clean.poll() is None:
                    _stop_process_group_verified(p_clean.pid, pgid=_read_proc_pgid(p_clean.pid), port=PORT, grace_s=1.0, wait_timeout_s=5.0, check_gpu_mem=False)
                if _SWAP_MANAGED_MODE:
                    _write_workload_state("cancelled", serving=(restored if restored is not None else (False if _OLD_SERVER_STOPPED else None)), candidate=None, error="cancelled", rolled_back=rolled_back)
                return 0
            except Exception as exc:
                code, detail = _classify_exception_code(exc)
                rolled_back = False
                restored = None
                p_clean = new_proc or globals().get("_LAST_FAILED_PROC")
                if _OLD_SERVER_STOPPED and code != "stuck_old_server":
                    restored = _rollback_previous_server(p_clean, _PREV_SERVING_SPEC)
                    rolled_back = restored is not None
                elif p_clean is not None and p_clean.poll() is None:
                    _stop_process_group_verified(p_clean.pid, pgid=_read_proc_pgid(p_clean.pid), port=PORT, grace_s=1.0, wait_timeout_s=5.0, check_gpu_mem=False)
                sd = _sanitize_err_detail(detail)
                err_str = f"{code} | {sd}" if sd else code
                if _SWAP_MANAGED_MODE:
                    _write_workload_state("failed", serving=(restored if restored is not None else (False if _OLD_SERVER_STOPPED else None)), candidate=None, error=err_str, rolled_back=rolled_back)
                sys.stderr.write(f"HIMALAYA_WORKLOAD_ERR:{err_str}\\n")
                sys.stderr.flush()
                if not _SWAP_MANAGED_MODE: sys.exit(1)
                return 1
            finally:
                if lock_fh is not None:
                    try: fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
                    except OSError: pass
                    try: lock_fh.close()
                    except OSError: pass

        if __name__ == "__main__":
            sys.exit(_main())
        """
        return commonScript + recipeSection + tailScript
    }

    private static func doubleField(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
    private static func intField(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap(Int.init) }
    private static func firstDouble(in line: String) -> Double? { line.split(whereSeparator: { !($0.isNumber || $0 == ".") }).compactMap { Double($0) }.first(where: \.isFinite) }
    private static func firstInt(in line: String) -> Int? { line.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }.first }

    private static func scanLocalArtifactManifest(rootURL: URL) -> [String: [Int64]] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootURL.path), (try? AtomicFileStore.rejectIfSymlink(at: rootURL)) != nil,
              let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey], options: [.skipsPackageDescendants]) else { return [:] }
        var manifest: [String: [Int64]] = [:]; let base = rootURL.standardizedFileURL.path
        for case let u as URL in enumerator where !u.lastPathComponent.hasPrefix(".himalaya-sync-") {
            var st = stat()
            guard lstat(u.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            let full = u.standardizedFileURL.path
            if full.hasPrefix(base + "/") { let rel = String(full.dropFirst(base.count + 1)); if !rel.isEmpty { manifest[rel] = [Int64(st.st_size), Int64(st.st_mtimespec.tv_sec)] } }
        }
        return manifest
    }
}

// MARK: - Streaming Fail-Closed Artifact Sync Receiver

private final class ArtifactSyncFrameReceiver {
    struct Summary: Sendable { let ok: Bool; let missingRoot: Bool; let scanned: Int; let sent: Int; let skipped: Int; let skippedActive: Int; let skippedOversize: Int; let bytes: Int64 }
    private struct ActiveFileWrite { let relPath: String; let destURL: URL; let tempURL: URL; let expectedSize: Int64; let remoteMtime: Int64; var fd: Int32; var receivedBytes: Int64; var hasher: SHA256 }

    private let localRootURL: URL; private let maxFileBytes: Int64; private var activeFile: ActiveFileWrite?
    private(set) var committedFilesCount = 0; private(set) var committedBytesCount: Int64 = 0; private(set) var summary: Summary?

    init(localRootURL: URL, maxFileBytes: Int64) { self.localRootURL = localRootURL.standardizedFileURL; self.maxFileBytes = maxFileBytes }
    deinit { cleanupActiveTempFile() }

    func handleLine(_ line: String) throws {
        if line.hasPrefix("HIMALAYA_SYNC_BEGIN:") {
            cleanupActiveTempFile()
            guard let o = Self.parseJSON(line, prefix: "HIMALAYA_SYNC_BEGIN:"), let rel = o["path"] as? String, let sz = (o["size"] as? NSNumber)?.int64Value, sz >= 0, sz <= maxFileBytes else { throw ComputeBackendError.backendFailure(code: "artifact_sync_malformed_begin") }
            try beginFile(relPath: rel, expectedSize: sz, remoteMtime: (o["mtime"] as? NSNumber)?.int64Value ?? 0)
        } else if line.hasPrefix("HIMALAYA_SYNC_CHUNK:") {
            guard activeFile != nil else { throw ComputeBackendError.backendFailure(code: "artifact_sync_unexpected_chunk") }
            guard let data = Data(base64Encoded: String(line.dropFirst(20))) else { cleanupActiveTempFile(); throw ComputeBackendError.backendFailure(code: "artifact_sync_invalid_base64") }
            try appendChunk(data)
        } else if line.hasPrefix("HIMALAYA_SYNC_END:") {
            guard let o = Self.parseJSON(line, prefix: "HIMALAYA_SYNC_END:"), let rel = o["path"] as? String, let b = (o["bytes"] as? NSNumber)?.int64Value, let sha = o["sha256"] as? String else { cleanupActiveTempFile(); throw ComputeBackendError.backendFailure(code: "artifact_sync_malformed_end") }
            try finishFile(relPath: rel, reportedBytes: b, expectedSHA256: sha)
        } else if line.hasPrefix("HIMALAYA_SYNC_ABORT:") {
            cleanupActiveTempFile()
        } else if line.hasPrefix("HIMALAYA_SYNC_SUMMARY:") {
            cleanupActiveTempFile()
            guard let o = Self.parseJSON(line, prefix: "HIMALAYA_SYNC_SUMMARY:") else { throw ComputeBackendError.backendFailure(code: "artifact_sync_malformed_summary") }
            summary = Summary(ok: (o["ok"] as? Bool) ?? false, missingRoot: (o["missing_root"] as? Bool) ?? false, scanned: (o["scanned"] as? NSNumber)?.intValue ?? 0, sent: (o["sent"] as? NSNumber)?.intValue ?? 0, skipped: (o["skipped"] as? NSNumber)?.intValue ?? 0, skippedActive: (o["skipped_active"] as? NSNumber)?.intValue ?? 0, skippedOversize: (o["skipped_oversize"] as? NSNumber)?.intValue ?? 0, bytes: (o["bytes"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    private static func parseJSON(_ line: String, prefix: String) -> [String: Any]? {
        String(line.dropFirst(prefix.count)).data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func cleanupActiveTempFile() {
        guard let cur = activeFile else { return }; activeFile = nil
        if cur.fd >= 0 { _ = Darwin.close(cur.fd) }; _ = Darwin.unlink(cur.tempURL.path)
    }

    private func beginFile(relPath: String, expectedSize: Int64, remoteMtime: Int64) throws {
        guard Self.isSafeRelativePath(relPath) else { throw ComputeBackendError.backendFailure(code: "artifact_sync_unsafe_path") }
        let fm = FileManager.default
        if !fm.fileExists(atPath: localRootURL.path) { try fm.createDirectory(at: localRootURL, withIntermediateDirectories: true) }
        try rejectIfSymlink(localRootURL)
        let segs = relPath.split(separator: "/").map(String.init); var cursor = localRootURL
        for d in segs.dropLast() {
            cursor = cursor.appendingPathComponent(d, isDirectory: true)
            if fm.fileExists(atPath: cursor.path) { try rejectIfSymlink(cursor) } else { try fm.createDirectory(at: cursor, withIntermediateDirectories: false) }
        }
        let dest = cursor.appendingPathComponent(segs[segs.count - 1], isDirectory: false)
        if fm.fileExists(atPath: dest.path) { try rejectIfSymlink(dest) }
        let tmp = cursor.appendingPathComponent(".himalaya-sync-\(UUID().uuidString).tmp", isDirectory: false)
        let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else { throw ComputeBackendError.backendFailure(code: "artifact_sync_open_temp_failed") }
        activeFile = ActiveFileWrite(relPath: relPath, destURL: dest, tempURL: tmp, expectedSize: expectedSize, remoteMtime: remoteMtime, fd: fd, receivedBytes: 0, hasher: SHA256())
    }

    private func appendChunk(_ data: Data) throws {
        guard var cur = activeFile else { return }
        guard cur.receivedBytes + Int64(data.count) <= maxFileBytes else { cleanupActiveTempFile(); throw ComputeBackendError.backendFailure(code: "artifact_sync_file_too_large") }
        if !data.isEmpty {
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }; var off = 0
                while off < raw.count { let w = Darwin.write(cur.fd, base.advanced(by: off), raw.count - off); if w > 0 { off += w } else if w < 0 && errno == EINTR { continue } else { return false } }
                return true
            }
            guard ok else { cleanupActiveTempFile(); throw ComputeBackendError.backendFailure(code: "artifact_sync_write_failed") }
            cur.hasher.update(data: data); cur.receivedBytes += Int64(data.count)
        }
        activeFile = cur
    }

    private func finishFile(relPath: String, reportedBytes: Int64, expectedSHA256: String) throws {
        guard var cur = activeFile else { throw ComputeBackendError.backendFailure(code: "artifact_sync_unexpected_end") }
        activeFile = nil
        if cur.fd >= 0 { _ = Darwin.close(cur.fd); cur.fd = -1 }
        guard cur.relPath == relPath, cur.receivedBytes == reportedBytes, cur.receivedBytes == cur.expectedSize else { _ = Darwin.unlink(cur.tempURL.path); throw ComputeBackendError.backendFailure(code: "artifact_sync_size_mismatch") }
        guard cur.hasher.finalize().map({ String(format: "%02x", $0) }).joined() == expectedSHA256.lowercased() else { _ = Darwin.unlink(cur.tempURL.path); throw ComputeBackendError.backendFailure(code: "artifact_sync_checksum_mismatch") }
        if cur.remoteMtime > 0 { try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(cur.remoteMtime))], ofItemAtPath: cur.tempURL.path) }
        do { try rejectIfSymlink(cur.destURL) } catch { _ = Darwin.unlink(cur.tempURL.path); throw error }
        guard Darwin.rename(cur.tempURL.path, cur.destURL.path) == 0 else { _ = Darwin.unlink(cur.tempURL.path); throw ComputeBackendError.backendFailure(code: "artifact_sync_rename_failed") }
        committedFilesCount += 1; committedBytesCount += cur.receivedBytes
    }

    private func rejectIfSymlink(_ url: URL) throws {
        var st = stat(); if Darwin.lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK { throw ComputeBackendError.backendFailure(code: "artifact_sync_local_symlink") }
    }

    private static func isSafeRelativePath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.hasPrefix("\\") else { return false }
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) }
    }
}
