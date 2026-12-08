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
    case allocationRefused
    case allocationExhausted
    case bootstrapFailed
    case exposeFailed
    case stopUnverified(endpoint: String)
}

/// Explicit 14-state `Sendable` finite state machine governing the entire Colab Pipeline stage lifecycle.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `CombinedColabSpec` and verified by BFS):
/// 1. **Anti-double-open**: `.startNewRun` is accepted ONLY from `.idle`, `.sessionLost`, or `.failed`;
///    `.startReattach` is accepted ONLY from `.idle`. Active/starting/running/receipt states NEVER emit `.allocateSession`.
/// 2. **Monotonic `runID` linearizability**: Every launch, reattach, wind-down, cancel, or loss allocates a
///    strictly increasing `runID`; any async completion carrying a mismatched `runID` is dropped as a strict no-op (`[]`).
/// 3. **Cancel-reattach vs cancel-new separation**: Canceling `.reattaching` enters
///    `.canceling(_, kind: .reattachDetachment)` and NEVER emits `.stopAndVerifySession` or `.unassignEndpoint`;
///    completion restores the remote session to the external list with `costCU == 0`.
/// 4. **Pre-stop tunnel lock**: Entering `.windingDown` or `.canceling(.newRunBilled)` ALWAYS emits
///    `.lockTunnelClosed(endpoint:)` BEFORE `.stopAndVerifySession`.
/// 5. **Ready hitstop preemption**: Triggering `.tunnelDropped` during `.ready(_, _, readyConfirmationActive: true)`
///    transitions to `.recoveringTunnel`, clears `isReadyConfirmationActive`, and emits `.clearReadyConfirmation`.
/// 6. **Zero-orphan billing**: Once a GPU is allocated (`isBilling == true`), the machine NEVER transitions to
///    `.idle`, `.receipt`, or `.failed` without verified teardown (or explicit `.stopUnverified` / `.sessionLost` /
///    non-destructive `.reattachDetachment` surfacing).
public struct ColabPipelineMachine: Sendable, Equatable, Hashable {
    public static let maxAllocationAttempts: Int = 3
    public static let maxTunnelReconnectAttempts: Int = 5
    public static let receiptHitstopMs: Int = 2_000

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case preflight(runID: UInt64)
        case allocating(runID: UInt64, attempt: Int)
        case mountingDrive(runID: UInt64, endpoint: String)
        case bootstrapping(runID: UInt64, endpoint: String)
        case exposing(runID: UInt64, endpoint: String)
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
                 .mountingDrive(let runID, _),
                 .bootstrapping(let runID, _),
                 .exposing(let runID, _),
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
            case .mountingDrive(_, let endpoint),
                 .bootstrapping(_, let endpoint),
                 .exposing(_, let endpoint),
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

        public var isStarting: Bool {
            switch self {
            case .preflight, .allocating, .mountingDrive, .bootstrapping,
                 .exposing, .reattaching, .canceling:
                return true
            case .idle, .ready, .recoveringTunnel, .windingDown,
                 .receipt, .sessionLost, .failed:
                return false
            }
        }

        public var isRunning: Bool {
            switch self {
            case .ready, .recoveringTunnel:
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
                 .exposing, .ready, .recoveringTunnel, .reattaching,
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
        case allocationSucceeded(runID: UInt64, endpoint: String, requiresDriveMount: Bool)
        case allocationFailed(runID: UInt64)

        case driveMountVerified(runID: UInt64)
        case driveMountSkipped(runID: UInt64)
        case driveMountTimedOut(runID: UInt64)

        case bootstrapSucceeded(runID: UInt64)
        case bootstrapFailed(runID: UInt64)

        case exposeSucceeded(runID: UInt64)
        case exposeFailed(runID: UInt64)

        case reattachSucceeded(runID: UInt64)
        case reattachFailed(runID: UInt64, isNotFound404: Bool)

        case readyConfirmationElapsed(runID: UInt64)
        case tunnelDropped(runID: UInt64, manual: Bool)
        case tunnelRecovered(runID: UInt64)
        case tunnelReconnectFailed(runID: UInt64, isNotFound404: Bool)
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
    public var isStarting: Bool { state.isStarting }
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

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        // Anti-orphan-billing guard: if a stale `.allocationSucceeded` lands after `.allocating`
        // was canceled/superseded, preserve state linearizability (state unchanged) while immediately
        // releasing the late-allocated remote endpoint so it never leaks undetected billing.
        if case .allocationSucceeded(let runID, let endpoint, _) = event,
           !endpoint.isEmpty,
           runID != state.activeRunID,
           endpoint != state.activeEndpoint {
            return [.releaseRejectedEndpoint(endpoint: endpoint)]
        }

        switch (state, event) {
        // MARK: Launch & Reattach Entry
        case (.idle, .startNewRun),
             (.sessionLost, .startNewRun),
             (.failed, .startNewRun):
            let runID = allocateRunID()
            state = .preflight(runID: runID)
            return [.runPreflight(runID: runID)]

        case (.idle, .startReattach(let endpoint, let origin)):
            guard !endpoint.isEmpty else { return [] }
            let runID = allocateRunID()
            state = .reattaching(runID: runID, endpoint: endpoint, origin: origin)
            return [.reattachTunnel(runID: runID, endpoint: endpoint, origin: origin)]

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
            if attempt < Self.maxAllocationAttempts {
                let nextAttempt = attempt + 1
                state = .allocating(runID: activeID, attempt: nextAttempt)
                return [
                    .releaseRejectedEndpointAndRetryAllocate(
                        runID: activeID,
                        rejectedEndpoint: rejectedEndpoint,
                        nextAttempt: nextAttempt
                    )
                ]
            } else {
                state = .failed(reason: .allocationExhausted)
                return [.releaseRejectedEndpoint(endpoint: rejectedEndpoint)]
            }

        case (.allocating(let activeID, _), .allocationSucceeded(let runID, let endpoint, let requiresDriveMount)):
            guard runID == activeID, !endpoint.isEmpty else { return [] }
            if requiresDriveMount {
                state = .mountingDrive(runID: activeID, endpoint: endpoint)
                return [.startDriveMount(runID: activeID, endpoint: endpoint)]
            } else {
                state = .bootstrapping(runID: activeID, endpoint: endpoint)
                return [.startBootstrapWorkload(runID: activeID, endpoint: endpoint)]
            }

        case (.allocating(let activeID, _), .allocationFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .allocationRefused)
            return []

        case (.allocating, .requestCancel):
            // An allocation request may already be in flight on Colab; kill `colab new` and reconcile assignments.
            let cancelRunID = allocateRunID()
            state = .canceling(runID: cancelRunID, kind: .inFlightAllocation)
            return [.abortAllocationAndReconcile(runID: cancelRunID)]

        // MARK: Mounting Drive
        case (.mountingDrive(let activeID, let endpoint), .driveMountVerified(let runID)),
             (.mountingDrive(let activeID, let endpoint), .driveMountSkipped(let runID)):
            guard runID == activeID else { return [] }
            state = .bootstrapping(runID: activeID, endpoint: endpoint)
            return [.startBootstrapWorkload(runID: activeID, endpoint: endpoint)]

        case (.mountingDrive(let activeID, let endpoint), .driveMountTimedOut(let runID)):
            guard runID == activeID else { return [] }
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

        case (.mountingDrive(_, let endpoint), .requestCancel):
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

        case (.mountingDrive(let activeID, let endpoint), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            ]

        // MARK: Bootstrapping
        case (.bootstrapping(let activeID, let endpoint), .bootstrapSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .exposing(runID: activeID, endpoint: endpoint)
            return [.openTunnel(runID: activeID, endpoint: endpoint)]

        case (.bootstrapping(let activeID, let endpoint), .bootstrapFailed(let runID)):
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

        case (.bootstrapping(_, let endpoint), .requestCancel):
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

        case (.bootstrapping(let activeID, let endpoint), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            ]

        // MARK: Exposing
        case (.exposing(let activeID, let endpoint), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: true)
            return [.scheduleReadyConfirmationHitstop(runID: activeID)]

        case (.exposing(let activeID, let endpoint), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            // Anti-orphan-billing: release and verify endpoint before surfacing failure.
            let cancelRunID = allocateRunID()
            state = .canceling(
                runID: cancelRunID,
                kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: .exposeFailed)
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
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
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
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
                ]
            } else {
                state = .idle
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0)
                ]
            }

        case (.reattaching(let activeID, let endpoint, _), .remoteSessionLost404(let runID, _)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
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
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.lockTunnelClosed(endpoint: endpoint))
            effects.append(.recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU)))
            return effects

        case (.ready(let activeID, let endpoint, let hadConfirmation), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: max(0.0, costCU))
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.lockTunnelClosed(endpoint: endpoint))
            effects.append(.recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: max(0.0, costCU)))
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

        // MARK: Recovering Tunnel (bounded 5 attempts; NEVER allocates)
        case (.recoveringTunnel(let activeID, let endpoint, _), .tunnelRecovered(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: endpoint, readyConfirmationActive: false)
            return []

        case (.recoveringTunnel(let activeID, let endpoint, let attempt), .tunnelReconnectFailed(let runID, let isNotFound404)):
            guard runID == activeID else { return [] }
            if isNotFound404 {
                _ = allocateRunID()
                state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: 0.0)
                ]
            }
            if attempt >= Self.maxTunnelReconnectAttempts {
                _ = allocateRunID()
                state = .sessionLost(endpoint: endpoint, reason: .tunnelReconnectExhausted, costCU: 0.0)
                return [
                    .lockTunnelClosed(endpoint: endpoint),
                    .recordSessionLost(endpoint: endpoint, reason: .tunnelReconnectExhausted, costCU: 0.0)
                ]
            }
            let nextAttempt = attempt + 1
            state = .recoveringTunnel(runID: activeID, endpoint: endpoint, attempt: nextAttempt)
            return [.reconnectTunnel(runID: activeID, endpoint: endpoint, attempt: nextAttempt, manual: false)]

        case (.recoveringTunnel(let activeID, let endpoint, _), .remoteSessionLost404(let runID, let costCU)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: max(0.0, costCU))
            ]

        case (.recoveringTunnel(let activeID, let endpoint, _), .proxyGuardBlockedAssign(let runID, let costCU)):
            guard runID == activeID else { return [] }
            _ = allocateRunID()
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: max(0.0, costCU))
            return [
                .lockTunnelClosed(endpoint: endpoint),
                .recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: max(0.0, costCU))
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
                costCU: max(0.0, costCU),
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

        case (.canceling(let activeID, .newRunBilled(let endpoint, _)), .cancelUnverified(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .stopUnverified(endpoint: endpoint))
            return []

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
