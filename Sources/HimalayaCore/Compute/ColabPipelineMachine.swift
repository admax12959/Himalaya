/// Origin of a `.reattaching` lifecycle flow.
public enum ColabReattachOrigin: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    /// User explicitly took over a running external instance from the orphan banner.
    case externalTakeover
    /// Himalaya restarted and discovered its own previously running managed session.
    case appRestartRecovery
}

/// Discriminates pure local preflight cancel, in-flight allocation cancel, billed-session cancel, and non-destructive reattach detachment.
public enum ColabCancelKind: Sendable, Equatable, Hashable, Codable {
    /// Canceled during `.preflight` before any remote allocation request was issued.
    case newRunPreBilling
    /// Canceled during `.allocating` while `POST /tun/m/assign` may be in flight; must kill `colab new` and reconcile assignments.
    case inFlightAllocation
    /// Canceled after GPU allocation (`.mountingDrive`, `.bootstrapping`, `.exposing`); must unassign and verify.
    case newRunBilled(endpoint: String, failureAfterCleanup: ColabPipelineFailureReason? = nil)
    /// Canceled during `.reattaching`; MUST ONLY detach locally, NEVER unassign the remote VM, cost = 0.
    case reattachDetachment(endpoint: String, origin: ColabReattachOrigin)
}

/// Reason a live or recovering runtime was declared lost.
public enum ColabSessionLostReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case remoteNotFound404
    case tunnelReconnectExhausted
    case proxyGuardBlockedAssign
}

/// Reason a live runtime began winding down.
public enum ColabWindDownReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case manualStop
    case idleTimeout
    case balanceFloorReached
    case maxRunLimitReached
    case errorCleanup
}

/// Structured pipeline failure reason (finite, localized in UI layer).
public enum ColabPipelineFailureReason: Sendable, Equatable, Hashable, Codable {
    case preflightRejected
    case allocationCapacity503
    case allocationRateLimit429(retryAfterSeconds: Int?)
    case allocationPrecondition412(activeAssignments: Int?)
    case allocationAcceleratorRejected400
    case allocationAuthRequired
    case allocationQuotaOrDenylisted403(isDenylisted: Bool)
    case allocationProxyTransient
    case allocationExhausted
    case driveMountTimedOut
    case bootstrapFailed
    case exposeFailed
    case stopUnverified(endpoint: String)

    /// Only pre-billing GPU allocation outcomes handled by `ComputeSniperMachine` are eligible for sniper continuation.
    /// Auth (401) and Quota/Denylisted (403) failures MUST hard-halt immediately.
    public var supportsAutoRetry: Bool {
        switch self {
        case .allocationCapacity503,
             .allocationRateLimit429,
             .allocationPrecondition412,
             .allocationAcceleratorRejected400,
             .allocationProxyTransient,
             .allocationExhausted:
            return true
        case .preflightRejected,
             .allocationAuthRequired,
             .allocationQuotaOrDenylisted403,
             .driveMountTimedOut,
             .bootstrapFailed,
             .exposeFailed,
             .stopUnverified:
            return false
        }
    }

    /// Maps a backend allocation error into the exact pipeline failure reason for sniper routing.
    public static func fromAllocationError(_ error: ComputeBackendError) -> ColabPipelineFailureReason {
        switch error {
        case .allocationCapacity503, .gatewayTimeout502_504:
            return .allocationCapacity503
        case .assignRateLimit429(let retryAfter):
            return .allocationRateLimit429(retryAfterSeconds: retryAfter)
        case .sshConcurrencyLimit429:
            return .allocationRateLimit429(retryAfterSeconds: nil)
        case .precondition412(let activeAssignments):
            return .allocationPrecondition412(activeAssignments: activeAssignments)
        case .allocationRefused412:
            return .allocationPrecondition412(activeAssignments: nil)
        case .acceleratorRejected400:
            return .allocationAcceleratorRejected400
        case .oauthAuthorizationRequired,
             .oauthTimedOut,
             .oauthRejected,
             .keyringUnavailable,
             .activeAccountNotAdopted,
             .legacyTokenFileConflict:
            return .allocationAuthRequired
        case .denylisted403:
            return .allocationQuotaOrDenylisted403(isDenylisted: true)
        case .quotaExceeded403:
            return .allocationQuotaOrDenylisted403(isDenylisted: false)
        case .proxyOffline:
            return .allocationProxyTransient
        case .socks5MissingPySocks, .toolchainMissing:
            return .preflightRejected
        case .backendFailure(let code):
            let lower = code.lowercased()
            if lower.contains("denylist") {
                return .allocationQuotaOrDenylisted403(isDenylisted: true)
            }
            if lower.contains("403") || lower.contains("quota") || lower.contains("forbidden") {
                return .allocationQuotaOrDenylisted403(isDenylisted: false)
            }
            if lower.contains("500")
                || lower.contains("502")
                || lower.contains("503")
                || lower.contains("504")
                || lower.contains("service_unavailable")
                || lower.contains("gateway_timeout")
                || lower.contains("read_timeout")
            {
                return .allocationCapacity503
            }
            return .preflightRejected
        case .stopUnverified(let endpoint):
            return .stopUnverified(endpoint: endpoint)
        case .tunnelStartupTimedOut,
             .sshTunnelFailed,
             .cloudflareTunnelFailed:
            return .exposeFailed
        case .sessionLost404,
             .localPortInUse,
             .proxyGuardBlockedAssign,
             .driveMountUnverified,
             .cancelled:
            return .preflightRejected
        }
    }
}

/// Explicit 15-state `Sendable` finite state machine governing the entire Colab Pipeline stage lifecycle.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `CombinedColabSpec` and verified by BFS):
/// 1. **Anti-double-open**: `.startNewRun` and `.startReattach` are accepted ONLY when `!state.isBusy`
///    (`.idle`, `.sessionLost`, or `.failed`). Active/starting/running/channelUnavailable/receipt states NEVER emit `.allocateSession`.
/// 2. **Monotonic `runID` linearizability**: Every launch, reattach, wind-down, cancel, or loss allocates a
///    strictly increasing `runID`; any async completion carrying a mismatched `runID` is dropped as a strict no-op (`[]`).
///    Any `.allocationSucceeded` that does not match an active `.allocating(runID, _)` state and carries a distinct
///    non-empty `endpoint != activeEndpoint` immediately emits `.releaseRejectedEndpoint` without mutating state.
/// 3. **Cancel-reattach vs cancel-new separation**: Canceling `.reattaching` enters
///    `.canceling(_, kind: .reattachDetachment)` and NEVER emits `.stopAndVerifySession` or `.unassignEndpoint`;
///    completion restores the remote session to the external list with `costCU == 0`.
/// 4. **Pre-stop tunnel lock**: Entering `.windingDown` or `.canceling(.newRunBilled)` ALWAYS emits
///    `.lockTunnelClosed(endpoint:)` BEFORE `.stopAndVerifySession`.
/// 5. **Ready hitstop preemption**: Triggering `.tunnelDropped` or `.exposeFailed` during `.ready(_, _, readyConfirmationActive: true)`
///    clears `isReadyConfirmationActive` and emits `.clearReadyConfirmation`.
/// 6. **Zero-orphan billing**: Once a GPU is allocated (`isBilling == true`), the machine NEVER transitions to
///    `.idle`, `.receipt`, or `.failed` without verified teardown (or explicit `.stopUnverified` / `.sessionLost`
///    with external banner surfacing / non-destructive `.reattachDetachment` surfacing).
/// 7. **Preserve-GPU-First (`.channelUnavailable`)**: When `.exposing`, `.ready`, or `.recoveringTunnel` loses all
///    channels (NOT HTTP 404), the machine NEVER transitions to `.canceling` and NEVER emits `.stopAndVerifySession`.
///    It enters `.channelUnavailable(runID:endpoint:)`, keeping `activeEndpoint`, `isBilling == true` (`isRemoteBilled == true`),
///    `isRunning == true`, and `isBusy == true` so CU billing, 8-min kernel heartbeat, and `SniperPipelineMutex` remain active
///    until a channel recovers (`.exposeSucceeded`/`.tunnelRecovered`/`.retryExpose`), the user explicitly stops
///    (`.requestWindDown`/`.requestCancel`), or Google reclaims the VM (`.remoteSessionLost404`).
public struct ColabPipelineMachine: Sendable, Equatable, Hashable {
    public static let maxAllocationAttempts: Int = 3
    public static let maxTunnelReconnectAttempts: Int = 5
    public static let receiptHitstopMs: Int = 2_000

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case preflight(runID: UInt64)
        case allocating(runID: UInt64, attempt: Int)
        case mountingDrive(runID: UInt64, endpoint: String, afterBootstrap: Bool = false)
        case bootstrapping(runID: UInt64, endpoint: String, pendingDriveMount: Bool = false)
        case exposing(runID: UInt64, endpoint: String)
        /// Remote GPU is allocated and workload-ready (billed & protected by heartbeat), but all local/public channels are down.
        case channelUnavailable(runID: UInt64, endpoint: String)
        case ready(runID: UInt64, endpoint: String, readyConfirmationActive: Bool)
        case recoveringTunnel(runID: UInt64, endpoint: String, attempt: Int)
        case reattaching(runID: UInt64, endpoint: String, origin: ColabReattachOrigin)
        case windingDown(runID: UInt64, endpoint: String, saveToDrive: Bool)
        case canceling(runID: UInt64, kind: ColabCancelKind)
        case receipt(endpoint: String, durationSeconds: Int, costCU: Double, savedToDrive: Bool)
        case sessionLost(endpoint: String, reason: ColabSessionLostReason, costCU: Double)
        case failed(reason: ColabPipelineFailureReason)

        public var activeRunID: UInt64 {
            switch self {
            case .preflight(let runID),
                 .allocating(let runID, _),
                 .mountingDrive(let runID, _, _),
                 .bootstrapping(let runID, _, _),
                 .exposing(let runID, _),
                 .channelUnavailable(let runID, _),
                 .ready(let runID, _, _),
                 .recoveringTunnel(let runID, _, _),
                 .reattaching(let runID, _, _),
                 .windingDown(let runID, _, _),
                 .canceling(let runID, _):
                return runID
            case .idle, .receipt, .sessionLost, .failed:
                return 0
            }
        }

        public var activeEndpoint: String? {
            switch self {
            case .mountingDrive(_, let endpoint, _),
                 .bootstrapping(_, let endpoint, _),
                 .exposing(_, let endpoint),
                 .channelUnavailable(_, let endpoint),
                 .ready(_, let endpoint, _),
                 .recoveringTunnel(_, let endpoint, _),
                 .reattaching(_, let endpoint, _),
                 .windingDown(_, let endpoint, _):
                return endpoint
            case .canceling(_, .newRunBilled(let endpoint, _)),
                 .canceling(_, .reattachDetachment(let endpoint, _)):
                return endpoint
            case .idle, .preflight, .allocating,
                 .canceling(_, .newRunPreBilling),
                 .canceling(_, .inFlightAllocation),
                 .receipt, .sessionLost, .failed:
                return nil
            }
        }

        /// Pessimistic billing truth: `true` iff a remote billable GPU is currently held.
        public var isBilling: Bool {
            switch self {
            case .mountingDrive,
                 .bootstrapping,
                 .exposing,
                 .channelUnavailable,
                 .ready,
                 .recoveringTunnel,
                 .reattaching,
                 .windingDown,
                 .canceling(_, .newRunBilled):
                return true
            case .idle,
                 .preflight,
                 .allocating,
                 .canceling(_, .newRunPreBilling),
                 .canceling(_, .inFlightAllocation),
                 .canceling(_, .reattachDetachment),
                 .receipt,
                 .sessionLost,
                 .failed:
                return false
            }
        }

        /// Semantic alias for `isBilling` emphasizing active remote Colab CU billing.
        public var isRemoteBilled: Bool {
            isBilling
        }

        public var isStarting: Bool {
            switch self {
            case .preflight, .allocating, .mountingDrive, .bootstrapping,
                 .exposing, .reattaching:
                return true
            case .idle, .channelUnavailable, .ready, .recoveringTunnel, .windingDown, .canceling,
                 .receipt, .sessionLost, .failed:
                return false
            }
        }

        public var isCanceling: Bool {
            if case .canceling = self {
                return true
            }
            return false
        }

        public var isChannelUnavailable: Bool {
            if case .channelUnavailable = self {
                return true
            }
            return false
        }

        public var isRunning: Bool {
            switch self {
            case .ready, .recoveringTunnel, .channelUnavailable:
                return true
            default:
                return false
            }
        }

        public var isBusy: Bool {
            switch self {
            case .idle, .sessionLost, .failed:
                return false
            case .preflight, .allocating, .mountingDrive, .bootstrapping,
                 .exposing, .channelUnavailable, .ready, .recoveringTunnel, .reattaching,
                 .windingDown, .canceling, .receipt:
                return true
            }
        }

        public var isReadyConfirmationActive: Bool {
            if case .ready(_, _, let active) = self {
                return active
            }
            return false
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startNewRun
        case startReattach(endpoint: String, origin: ColabReattachOrigin)

        case preflightPassed(runID: UInt64)
        case preflightFailed(runID: UInt64)

        case allocationInsufficientVRAM(runID: UInt64, rejectedEndpoint: String)
        case allocationSucceeded(
            runID: UInt64,
            endpoint: String,
            requiresDriveMount: Bool,
            deferDriveMountAfterBootstrap: Bool = false
        )
        case allocationFailed(runID: UInt64, reason: ColabPipelineFailureReason = .allocationCapacity503)

        case driveMountVerified(runID: UInt64)
        case driveMountSkipped(runID: UInt64)
        case driveMountTimedOut(runID: UInt64)

        case bootstrapSucceeded(runID: UInt64)
        case bootstrapFailed(runID: UInt64)

        case exposeSucceeded(runID: UInt64)
        case exposeFailed(runID: UInt64)
        /// Re-enters `.exposing` from `.channelUnavailable` without re-allocating or reloading the model.
        case retryExpose(runID: UInt64)

        case reattachSucceeded(runID: UInt64)
        case reattachFailed(runID: UInt64, isNotFound404: Bool)

        case readyConfirmationElapsed(runID: UInt64)
        case tunnelDropped(runID: UInt64, manual: Bool)
        case tunnelRecovered(runID: UInt64)
        case tunnelReconnectFailed(runID: UInt64, isNotFound404: Bool, costCU: Double = 0.0)
        case proxyGuardBlockedAssign(runID: UInt64, costCU: Double)
        case remoteSessionLost404(runID: UInt64, costCU: Double)

        case requestWindDown(reason: ColabWindDownReason, saveToDrive: Bool)
        case windDownVerified(runID: UInt64, durationSeconds: Int, costCU: Double)
        case windDownUnverified(runID: UInt64)

        case requestCancel
        case cancelVerified(runID: UInt64, failureAfterCleanup: ColabPipelineFailureReason?)
        case cancelUnverified(runID: UInt64)

        case receiptDismissed
        case resetToIdle
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case runPreflight(runID: UInt64)
        case allocateSession(runID: UInt64, attempt: Int)
        case releaseRejectedEndpointAndRetryAllocate(runID: UInt64, rejectedEndpoint: String, nextAttempt: Int)
        case releaseRejectedEndpoint(endpoint: String)
        case startDriveMount(runID: UInt64, endpoint: String)
        case startBootstrapWorkload(runID: UInt64, endpoint: String)
        case openTunnel(runID: UInt64, endpoint: String)
        case reattachTunnel(runID: UInt64, endpoint: String, origin: ColabReattachOrigin)
        case reconnectTunnel(runID: UInt64, endpoint: String, attempt: Int, manual: Bool)
        case lockTunnelClosed(endpoint: String)
        case scheduleReadyConfirmationHitstop(runID: UInt64)
        case clearReadyConfirmation
        case markExternalSessionTakenOver(endpoint: String)
        case abortPreBillingLaunch(runID: UInt64)
        /// Kills in-flight `colab new`, reconciles server `assignments` to release any late-landed VM, and refreshes external sessions.
        case abortAllocationAndReconcile(runID: UInt64)
        case detachReattachWithoutUnassign(runID: UInt64, endpoint: String, origin: ColabReattachOrigin)
        case restoreExternalSessionAfterDetach(endpoint: String, origin: ColabReattachOrigin, costCU: Double)
        case stopAndVerifySession(runID: UInt64, endpoint: String, saveToDrive: Bool, reason: ColabWindDownReason)
        case scheduleReceiptHitstop(durationMs: Int)
        case recordSessionLost(endpoint: String, reason: ColabSessionLostReason, costCU: Double)
    }

    public private(set) var state: State
    public private(set) var nextRunID: UInt64

    public init(state: State = .idle, nextRunID: UInt64 = 1) {
        self.state = state
        let active = state.activeRunID
        if active > 0 {
            let minNext = active &+ 1 == 0 ? 1 : active &+ 1
            self.nextRunID = max(nextRunID, minNext)
        } else {
            self.nextRunID = nextRunID == 0 ? 1 : nextRunID
        }
    }

    public var activeRunID: UInt64 { state.activeRunID }
    public var activeEndpoint: String? { state.activeEndpoint }
    public var isBilling: Bool { state.isBilling }
    public var isRemoteBilled: Bool { state.isRemoteBilled }
    public var isStarting: Bool { state.isStarting }
    public var isCanceling: Bool { state.isCanceling }
    public var isChannelUnavailable: Bool { state.isChannelUnavailable }
    public var isRunning: Bool { state.isRunning }
    public var isBusy: Bool { state.isBusy }
    public var isReadyConfirmationActive: Bool { state.isReadyConfirmationActive }

    private mutating func allocateRunID() -> UInt64 {
        let current = nextRunID == 0 ? 1 : nextRunID
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextRunID = next
        return current
    }

    private static func sanitizedCost(_ value: Double) -> Double {
        value.isFinite ? max(0.0, value) : 0.0
    }

    private static func trimmedEndpoint(_ raw: String) -> String {
        var sub = raw[...]
        while let first = sub.first, first.isWhitespace {
            sub = sub.dropFirst()
        }
        while let last = sub.last, last.isWhitespace {
            sub = sub.dropLast()
        }
        return String(sub)
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        // Anti-orphan-billing guard: if ANY `.allocationSucceeded` lands when the machine is NOT
        // currently in a matching `.allocating(runID, _)` state (whether stale runID OR duplicate
        // same-runID after advancing to mountingDrive/bootstrapping/exposing/ready), preserve state
        // linearizability while immediately releasing any distinct non-empty late-allocated endpoint.
        if case .allocationSucceeded(let runID, let endpoint, _, _) = event {
            let isMatchingAllocating: Bool
            if case .allocating(let activeID, _) = state, runID == activeID {
                isMatchingAllocating = true
            } else {
                isMatchingAllocating = false
            }
            if !isMatchingAllocating {
                let normalizedEndpoint = Self.trimmedEndpoint(endpoint)
                if !normalizedEndpoint.isEmpty, normalizedEndpoint != state.activeEndpoint {
                    return [.releaseRejectedEndpoint(endpoint: normalizedEndpoint)]
                }
                return []
            }
        }

        switch (state, event) {
        // MARK: Launch & Reattach Entry
        case (.idle, .startNewRun),
             (.sessionLost, .startNewRun),
             (.failed, .startNewRun):
            let runID = allocateRunID()
            state = .preflight(runID: runID)
            return [.runPreflight(runID: runID)]

        case (.idle, .startReattach(let endpoint, let origin)),
             (.sessionLost, .startReattach(let endpoint, let origin)),
             (.failed, .startReattach(let endpoint, let origin)):
            let normalizedEndpoint = Self.trimmedEndpoint(endpoint)
            guard !normalizedEndpoint.isEmpty else { return [] }
            let runID = allocateRunID()
            state = .reattaching(runID: runID, endpoint: normalizedEndpoint, origin: origin)
            return [.reattachTunnel(runID: runID, endpoint: normalizedEndpoint, origin: origin)]

        // MARK: Preflight
        case (.preflight(let activeID), .preflightPassed(let runID)):
            guard runID == activeID else { return [] }
            state = .allocating(runID: activeID, attempt: 1)
            return [.allocateSession(runID: activeID, attempt: 1)]

        case (.preflight(let activeID), .preflightFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .preflightRejected)
            return []

        case (.preflight, .requestCancel):
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .newRunPreBilling)
            return [.abortPreBillingLaunch(runID: cancelRunID)]

        // MARK: Allocating
        case (.allocating(let activeID, let attempt), .allocationInsufficientVRAM(let runID, let rejectedEndpoint)):
            guard runID == activeID else { return [] }
            let normalizedEndpoint = Self.trimmedEndpoint(rejectedEndpoint)
            if attempt < Self.maxAllocationAttempts {
                let nextAttempt = attempt + 1
                state = .allocating(runID: activeID, attempt: nextAttempt)
                return [
                    .releaseRejectedEndpointAndRetryAllocate(
                        runID: activeID,
                        rejectedEndpoint: normalizedEndpoint,
                        nextAttempt: nextAttempt
                    )
                ]
            } else {
                // Anti-orphan-billing (Invariant 6): the 3rd rejected 40GB VM is already billed on Colab,
                // so route through verified teardown in `.canceling(.newRunBilled)` before surfacing `.allocationExhausted`.
                guard !normalizedEndpoint.isEmpty else {
                    state = .failed(reason: .allocationExhausted)
                    return []
                }
                let cancelRunID = allocateRunID()
                state = .canceling(
                    runID: cancelRunID,
                    kind: .newRunBilled(endpoint: normalizedEndpoint, failureAfterCleanup: .allocationExhausted)
                )
                return [
                    .lockTunnelClosed(endpoint: normalizedEndpoint),
                    .stopAndVerifySession(
                        runID: cancelRunID,
                        endpoint: normalizedEndpoint,
                        saveToDrive: false,
                        reason: .errorCleanup
                    )
                ]
            }

        case (.allocating(let activeID, _), .allocationSucceeded(let runID, let endpoint, let requiresDriveMount, let deferDriveMountAfterBootstrap)):
            guard runID == activeID else { return [] }
            let normalizedEndpoint = Self.trimmedEndpoint(endpoint)
            guard !normalizedEndpoint.isEmpty else {
                // Fail-closed rather than remaining stuck in `.allocating` on an empty endpoint payload.
                state = .failed(reason: .allocationCapacity503)
                return []
            }
            if requiresDriveMount && !deferDriveMountAfterBootstrap {
                // `.comfyui`: mount Drive before starting workload so `--output-directory` exists before launch.
                state = .mountingDrive(runID: activeID, endpoint: normalizedEndpoint, afterBootstrap: false)
                return [.startDriveMount(runID: activeID, endpoint: normalizedEndpoint)]
            } else {
                // `.llm` / `.notebook` with Drive: start bootstrapping immediately (0s GPU idle wait),
                // then mount Drive once bootstrap finishes and the single Jupyter kernel is completely idle.
                state = .bootstrapping(
                    runID: activeID,
                    endpoint: normalizedEndpoint,
                    pendingDriveMount: requiresDriveMount && deferDriveMountAfterBootstrap
                )
                return [.startBootstrapWorkload(runID: activeID, endpoint: normalizedEndpoint)]
            }

        case (.allocating(let activeID, _), .allocationFailed(let runID, let reason)):
            guard runID == activeID else { return [] }
            state = .failed(reason: reason)
            return []

        case (.allocating, .requestCancel):
            // An allocation request may already be in flight on Colab; kill `colab new` and reconcile assignments.
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .inFlightAllocation)
            return [.abortAllocationAndReconcile(runID: cancelRunID)]

        // MARK: Mounting Drive
        case (.mountingDrive(let activeID, let endpoint, let afterBootstrap), .driveMountVerified(let runID)),
             (.mountingDrive(let activeID, let endpoint, let afterBootstrap), .driveMountSkipped(let runID)):
            guard runID == activeID else { return [] }
            if afterBootstrap {
                state = .exposing(runID: activeID, endpoint: endpoint)
                return [.openTunnel(runID: activeID, endpoint: endpoint)]
            } else {
                state = .bootstrapping(runID: activeID, endpoint: endpoint, pendingDriveMount: false)
                return [.startBootstrapWorkload(runID: activeID, endpoint: endpoint)]
            }

        case (.mountingDrive(let activeID, let endpoint, _), .driveMountTimedOut(let runID)):
            guard runID == activeID else { return [] }
            let cancelRunID = allocateRunID()
            state = .canceling(
                runID: cancelRunID,
                kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: .driveMountTimedOut)
            )
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .errorCleanup
                )
            ]

        case (.mountingDrive(_, let endpoint, _), .requestCancel):
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: nil))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .manualStop
                )
            ]

        case (.mountingDrive(let activeID, let endpoint, _), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            ]

        case (.mountingDrive(let activeID, let endpoint, _), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        // MARK: Bootstrapping
        case (.bootstrapping(let activeID, let endpoint, let pendingDriveMount), .bootstrapSucceeded(let runID)):
            guard runID == activeID else { return [] }
            if pendingDriveMount {
                state = .mountingDrive(runID: activeID, endpoint: endpoint, afterBootstrap: true)
                return [.startDriveMount(runID: activeID, endpoint: endpoint)]
            } else {
                state = .exposing(runID: activeID, endpoint: endpoint)
                return [.openTunnel(runID: activeID, endpoint: endpoint)]
            }

        case (.bootstrapping(let activeID, let endpoint, _), .bootstrapFailed(let runID)):
            guard runID == activeID else { return [] }
            // Anti-orphan-billing: a billed VM MUST be unassigned and verified before entering `.failed`.
            let cancelRunID = allocateRunID()
            state = .canceling(
                runID: cancelRunID,
                kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: .bootstrapFailed)
            )
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .errorCleanup
                )
            ]

        case (.bootstrapping(_, let endpoint, _), .requestCancel):
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: nil))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .manualStop
                )
            ]

        case (.bootstrapping(let activeID, let endpoint, _), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            ]

        case (.bootstrapping(let activeID, let endpoint, _), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        // MARK: Exposing
        case (.exposing(let activeID, let endpoint), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: true)
            return [.scheduleReadyConfirmationHitstop(runID: activeID)]

        case (.exposing(let activeID, let endpoint), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            // Preserve-GPU-First: NEVER kill a snagged, model-loaded GPU when tunnels fail to expose.
            // Keep activeEndpoint & live billing/heartbeat intact until a channel recovers or the user explicitly stops.
            state = .channelUnavailable(runID: activeID, endpoint: endpoint)
            return []

        case (.exposing(_, let endpoint), .requestWindDown(let reason, let saveToDrive)):
            let stopRunID = allocateRunID()
            state = .windingDown(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: stopRunID,
                    endpoint: endpoint,
                    saveToDrive: saveToDrive,
                    reason: reason
                )
            ]

        case (.exposing(_, let endpoint), .requestCancel):
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: nil))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .manualStop
                )
            ]

        case (.exposing(let activeID, let endpoint), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            ]

        case (.exposing(let activeID, let endpoint), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        case (.exposing(let activeID, let endpoint), .tunnelReconnectFailed(let runID, let isNotFound404, let costCU)):
            guard runID == activeID else { return [] }
            if isNotFound404 {
                let cost = Self.sanitizedCost(costCU)
                _ = allocateRunID()
                state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
                ]
            }
            // Preserve-GPU-First: non-404 tunnel failure keeps the GPU alive in `.channelUnavailable`.
            state = .channelUnavailable(runID: activeID, endpoint: endpoint)
            return []

        // MARK: Channel Unavailable (GPU Alive & Billed; Recoverable via SSH or Cloudflare; Explicit Stop Only)
        case (.channelUnavailable(let activeID, let endpoint), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: true)
            return [.scheduleReadyConfirmationHitstop(runID: activeID)]

        case (.channelUnavailable(let activeID, let endpoint), .tunnelRecovered(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: false)
            return []

        case (.channelUnavailable(let activeID, let endpoint), .retryExpose(let runID)):
            guard runID == activeID else { return [] }
            state = .exposing(runID: activeID, endpoint: endpoint)
            return [.openTunnel(runID: activeID, endpoint: endpoint)]

        case (.channelUnavailable(_, let endpoint), .requestWindDown(let reason, let saveToDrive)):
            let stopRunID = allocateRunID()
            state = .windingDown(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: stopRunID,
                    endpoint: endpoint,
                    saveToDrive: saveToDrive,
                    reason: reason
                )
            ]

        case (.channelUnavailable(_, let endpoint), .requestCancel):
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: nil))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: cancelRunID,
                    endpoint: endpoint,
                    saveToDrive: false,
                    reason: .manualStop
                )
            ]

        case (.channelUnavailable(let activeID, let endpoint), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            ]

        case (.channelUnavailable(let activeID, let endpoint), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        // MARK: Reattaching (NEVER allocates, NEVER unassigns on cancel)
        case (.reattaching(let activeID, let endpoint, let origin), .reattachSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: true)
            if origin == .externalTakeover {
                return [
                    .markExternalSessionTakenOver(endpoint: endpoint),
                    .scheduleReadyConfirmationHitstop(runID: activeID)
                ]
            } else {
                return [.scheduleReadyConfirmationHitstop(runID: activeID)]
            }

        case (.reattaching(let activeID, let endpoint, let origin), .reattachFailed(let runID, let isNotFound404)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            if isNotFound404 {
                state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
                var effects: [Effect] = [.lockTunnelClosed(endpoint: endpoint)]
                if origin == .externalTakeover {
                    // Remove dead 404 row from the external billing banner so `.attaching` lock is immediately released.
                    effects.append(.markExternalSessionTakenOver(endpoint: endpoint))
                }
                effects.append(.recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0))
                return effects
            } else {
                state = .idle
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0)
                ]
            }

        case (.reattaching(let activeID, let endpoint, let origin), .remoteSessionLost404(let runID, _)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
            var effects: [Effect] = [.lockTunnelClosed(endpoint: endpoint)]
            if origin == .externalTakeover {
                // Remove dead 404 row from the external billing banner so `.attaching` lock is immediately released.
                effects.append(.markExternalSessionTakenOver(endpoint: endpoint))
            }
            effects.append(.recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0))
            return effects

        case (.reattaching(let activeID, let endpoint, let origin), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            // Remote VM is still alive on Colab; release `.attaching` (externalTakeover) or surface (appRestartRecovery).
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        case (.reattaching(_, let endpoint, let origin), .requestCancel):
            // Red Line 5: Canceling reattach/takeover MUST NEVER unassign the remote VM.
            let cancelRunID = allocateRunID()
            state = .canceling(
                runID: cancelRunID,
                kind: .reattachDetachment(endpoint: endpoint, origin: origin)
            )
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .detachReattachWithoutUnassign(runID: cancelRunID, endpoint: endpoint, origin: origin)
            ]

        // MARK: Ready
        case (.ready(let activeID, let endpoint, _), .readyConfirmationElapsed(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: false)
            return []

        case (.ready(let activeID, let endpoint, let hadConfirmation), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            // Last usable channel dropped/closed with no in-flight recovery: preserve GPU in `.channelUnavailable`.
            state = .channelUnavailable(runID: activeID, endpoint: endpoint)
            return hadConfirmation ? [.clearReadyConfirmation] : []

        case (.ready(let activeID, let endpoint, let hadConfirmation), .tunnelDropped(let runID, let manual)):
            guard runID == activeID else { return [] }
            // Red Line 5: tunnelDrop immediately clears readyConfirmationActive so Ready/Reconnecting never coexist.
            state = .recoveringTunnel(runID: activeID, endpoint: endpoint, attempt: 1)
            if hadConfirmation {
                return [
                    .clearReadyConfirmation,
                    .reconnectTunnel(runID: activeID, endpoint: endpoint, attempt: 1, manual: manual)
                ]
            } else {
                return [.reconnectTunnel(runID: activeID, endpoint: endpoint, attempt: 1, manual: manual)]
            }

        case (.ready(let activeID, let endpoint, let hadConfirmation), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.lockTunnelClosed(endpoint: endpoint))
            effects.append(.recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost))
            return effects

        case (.ready(let activeID, let endpoint, let hadConfirmation), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.lockTunnelClosed(endpoint: endpoint))
            effects.append(.restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0))
            effects.append(.recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost))
            return effects

        case (.ready(_, let endpoint, let hadConfirmation), .requestWindDown(let reason, let saveToDrive)):
            let stopRunID = allocateRunID()
            state = .windingDown(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive)
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.lockTunnelClosed(endpoint: endpoint))
            effects.append(
                .stopAndVerifySession(
                    runID: stopRunID,
                    endpoint: endpoint,
                    saveToDrive: saveToDrive,
                    reason: reason
                )
            )
            return effects

        // MARK: Recovering Tunnel (bounded 5 attempts; NEVER allocates; preserves GPU on exhaustion)
        case (.recoveringTunnel(let activeID, let endpoint, _), .tunnelRecovered(let runID)),
             (.recoveringTunnel(let activeID, let endpoint, _), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: false)
            return []

        case (.recoveringTunnel(let activeID, let endpoint, _), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .channelUnavailable(runID: activeID, endpoint: endpoint)
            return []

        case (.recoveringTunnel(let activeID, let endpoint, let attempt), .tunnelReconnectFailed(let runID, let isNotFound404, let costCU)):
            guard runID == activeID else { return [] }
            if isNotFound404 {
                let cost = Self.sanitizedCost(costCU)
                _ = allocateRunID()
                state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
                ]
            }
            if attempt >= Self.maxTunnelReconnectAttempts {
                // Preserve-GPU-First: exhausting local SSH retries NEVER drops a live billed GPU into `.sessionLost`;
                // move to `.channelUnavailable` so user keeps billing/heartbeat and can retry SSH or start Cloudflare.
                state = .channelUnavailable(runID: activeID, endpoint: endpoint)
                return []
            }
            let nextAttempt = attempt + 1
            state = .recoveringTunnel(runID: activeID, endpoint: endpoint, attempt: nextAttempt)
            return [.reconnectTunnel(runID: activeID, endpoint: endpoint, attempt: nextAttempt, manual: false)]

        case (.recoveringTunnel(let activeID, let endpoint, _), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
            ]

        case (.recoveringTunnel(let activeID, let endpoint, _), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            let cost = Self.sanitizedCost(costCU)
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
            ]

        case (.recoveringTunnel(_, let endpoint, _), .requestWindDown(let reason, let saveToDrive)):
            let stopRunID = allocateRunID()
            state = .windingDown(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .stopAndVerifySession(
                    runID: stopRunID,
                    endpoint: endpoint,
                    saveToDrive: saveToDrive,
                    reason: reason
                )
            ]

        // MARK: Winding Down
        case (.windingDown(let activeID, let endpoint, let saveToDrive), .windDownVerified(let runID, let durationSeconds, let costCU)):
            guard runID == activeID else { return [] }
            state = .receipt(
                endpoint: endpoint,
                durationSeconds: max(0, durationSeconds),
                costCU: Self.sanitizedCost(costCU),
                savedToDrive: saveToDrive
            )
            return [.scheduleReceiptHitstop(durationMs: Self.receiptHitstopMs)]

        case (.windingDown(let activeID, let endpoint, _), .windDownUnverified(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .stopUnverified(endpoint: endpoint))
            return []

        // MARK: Canceling
        case (.canceling(let activeID, let kind), .cancelVerified(let runID, let explicitFailure)):
            guard runID == activeID else { return [] }
            switch kind {
            case .newRunPreBilling, .inFlightAllocation:
                if let explicitFailure {
                    state = .failed(reason: explicitFailure)
                } else {
                    state = .idle
                }
                return []

            case .newRunBilled(_, let pendingFailure):
                if let failure = explicitFailure ?? pendingFailure {
                    state = .failed(reason: failure)
                } else {
                    state = .idle
                }
                return []

            case .reattachDetachment(let endpoint, let origin):
                // Detaching a takeover/restart reattach always returns cleanly to idle with cost = 0
                // and restores the remote instance to the external billing list.
                state = .idle
                return [
                    .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0)
                ]
            }

        case (.canceling(let activeID, let kind), .cancelUnverified(let runID)):
            guard runID == activeID else { return [] }
            switch kind {
            case .newRunBilled(let endpoint, _):
                state = .failed(reason: .stopUnverified(endpoint: endpoint))
                return []

            case .inFlightAllocation:
                state = .failed(reason: .stopUnverified(endpoint: ""))
                return []

            case .newRunPreBilling:
                state = .idle
                return []

            case .reattachDetachment(let endpoint, let origin):
                // Never unassign remote VM on reattach cancel; restore external visibility and clear `.attaching`.
                state = .idle
                return [
                    .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0)
                ]
            }

        // MARK: Receipt, SessionLost, Failed -> Idle
        case (.receipt, .receiptDismissed),
             (.receipt, .resetToIdle):
            state = .idle
            return []

        case (.sessionLost, .resetToIdle),
             (.failed, .resetToIdle):
            state = .idle
            return []

        default:
            return []
        }
    }
}
