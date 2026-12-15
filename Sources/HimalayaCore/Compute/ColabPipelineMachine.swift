/// Origin of a `.reattaching` lifecycle flow.
public enum ColabReattachOrigin: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case externalTakeover, appRestartRecovery
}

/// Discriminates pure local preflight cancel, in-flight allocation cancel, billed-session cancel, and non-destructive reattach detachment.
public enum ColabCancelKind: Sendable, Equatable, Hashable, Codable {
    case newRunPreBilling
    case inFlightAllocation
    case newRunBilled(endpoint: String, failureAfterCleanup: ColabPipelineFailureReason? = nil)
    case reattachDetachment(endpoint: String, origin: ColabReattachOrigin)
}

/// Reason a live or recovering runtime was declared lost.
public enum ColabSessionLostReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case remoteNotFound404, tunnelReconnectExhausted, proxyGuardBlockedAssign
}

/// Reason a live runtime began winding down.
public enum ColabWindDownReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case manualStop, idleTimeout, balanceFloorReached, maxRunLimitReached, errorCleanup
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

    public var supportsAutoRetry: Bool {
        switch self {
        case .allocationCapacity503, .allocationRateLimit429, .allocationPrecondition412,
             .allocationAcceleratorRejected400, .allocationProxyTransient, .allocationExhausted: true
        case .preflightRejected, .allocationAuthRequired, .allocationQuotaOrDenylisted403,
             .driveMountTimedOut, .bootstrapFailed, .exposeFailed, .stopUnverified: false
        }
    }

    public static func fromAllocationError(_ error: ComputeBackendError) -> ColabPipelineFailureReason {
        switch error {
        case .allocationCapacity503, .gatewayTimeout502_504: .allocationCapacity503
        case .assignRateLimit429(let retryAfter): .allocationRateLimit429(retryAfterSeconds: retryAfter)
        case .sshConcurrencyLimit429: .allocationRateLimit429(retryAfterSeconds: nil)
        case .precondition412(let count): .allocationPrecondition412(activeAssignments: count)
        case .allocationRefused412: .allocationPrecondition412(activeAssignments: nil)
        case .acceleratorRejected400: .allocationAcceleratorRejected400
        case .oauthAuthorizationRequired, .oauthTimedOut, .oauthRejected,
             .keyringUnavailable, .activeAccountNotAdopted, .legacyTokenFileConflict: .allocationAuthRequired
        case .denylisted403: .allocationQuotaOrDenylisted403(isDenylisted: true)
        case .quotaExceeded403: .allocationQuotaOrDenylisted403(isDenylisted: false)
        case .proxyOffline: .allocationProxyTransient
        case .socks5MissingPySocks, .toolchainMissing: .preflightRejected
        case .backendFailure(let code):
            Self.classifyBackendFailureCode(code)
        case .stopUnverified(let endpoint): .stopUnverified(endpoint: endpoint)
        case .tunnelStartupTimedOut, .sshTunnelFailed, .cloudflareTunnelFailed, .cloudflareRateLimited429: .exposeFailed
        case .sessionLost404, .localPortInUse, .proxyGuardBlockedAssign, .driveMountUnverified, .cancelled: .preflightRejected
        }
    }

    private static func classifyBackendFailureCode(_ code: String) -> ColabPipelineFailureReason {
        let lower = code.lowercased()
        if lower.contains("denylist") { return .allocationQuotaOrDenylisted403(isDenylisted: true) }
        if lower.contains("403") || lower.contains("quota") || lower.contains("forbidden") {
            return .allocationQuotaOrDenylisted403(isDenylisted: false)
        }
        if ["500", "502", "503", "504", "service_unavailable", "gateway_timeout", "read_timeout"].contains(where: { lower.contains($0) }) {
            return .allocationCapacity503
        }
        return .preflightRejected
    }
}

/// Explicit 18-state `Sendable` FSM governing the entire Colab Pipeline stage lifecycle (including Mode A cross-machine shuttle).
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
        /// GPU is allocated & preserved (still billing), but Drive mount or workload bootstrap failed.
        /// Exits ONLY via `.retryBootstrap`, `.retryDriveMount`, `.driveMountSkipped`, explicit stop with `UserReleaseToken`, authoritative 404, or local-only app termination.
        case workloadFailed(runID: UInt64, endpoint: String, reason: ColabPipelineFailureReason, afterBootstrap: Bool = false)
        case exposing(runID: UInt64, endpoint: String)
        case channelUnavailable(runID: UInt64, endpoint: String)
        case ready(runID: UInt64, endpoint: String, readyConfirmationActive: Bool)
        case recoveringTunnel(runID: UInt64, endpoint: String, attempt: Int)
        case reattaching(runID: UInt64, endpoint: String, origin: ColabReattachOrigin)
        /// Non-destructive Mode A shuttle park: local SSH & auto-reconnect are suspended and local cost/duration guards are fenced off.
        case parkedForShuttle(endpoint: String, keepaliveActive: Bool, leaseEpoch: Int)
        /// Non-destructive Mode A remote-owner handoff: another Mac owns the VM; local SSH, guards, AND accidental manual stops are strictly forbidden.
        case handedOff(endpoint: String, toDeviceName: String, leaseEpoch: Int)
        case windingDown(runID: UInt64, endpoint: String, saveToDrive: Bool)
        case canceling(runID: UInt64, kind: ColabCancelKind)
        case receipt(endpoint: String, durationSeconds: Int, costCU: Double, savedToDrive: Bool)
        case sessionLost(endpoint: String, reason: ColabSessionLostReason, costCU: Double)
        case failed(reason: ColabPipelineFailureReason)

        public var activeRunID: UInt64 {
            switch self {
            case .preflight(let id), .allocating(let id, _), .mountingDrive(let id, _, _),
                 .bootstrapping(let id, _, _), .workloadFailed(let id, _, _, _), .exposing(let id, _),
                 .channelUnavailable(let id, _), .ready(let id, _, _), .recoveringTunnel(let id, _, _),
                 .reattaching(let id, _, _), .windingDown(let id, _, _), .canceling(let id, _): id
            case .idle, .parkedForShuttle, .handedOff, .receipt, .sessionLost, .failed: 0
            }
        }

        public var activeEndpoint: String? {
            switch self {
            case .mountingDrive(_, let ep, _), .bootstrapping(_, let ep, _), .workloadFailed(_, let ep, _, _),
                 .exposing(_, let ep), .channelUnavailable(_, let ep), .ready(_, let ep, _),
                 .recoveringTunnel(_, let ep, _), .reattaching(_, let ep, _),
                 .parkedForShuttle(let ep, _, _), .handedOff(let ep, _, _),
                 .windingDown(_, let ep, _),
                 .canceling(_, .newRunBilled(let ep, _)), .canceling(_, .reattachDetachment(let ep, _)): ep
            case .idle, .preflight, .allocating, .canceling(_, .newRunPreBilling),
                 .canceling(_, .inFlightAllocation), .receipt, .sessionLost, .failed: nil
            }
        }

        public var isBilling: Bool {
            switch self {
            case .mountingDrive, .bootstrapping, .workloadFailed, .exposing, .channelUnavailable, .ready,
                 .recoveringTunnel, .reattaching, .windingDown, .canceling(_, .newRunBilled): true
            case .idle, .preflight, .allocating, .parkedForShuttle, .handedOff,
                 .canceling(_, .newRunPreBilling), .canceling(_, .inFlightAllocation),
                 .canceling(_, .reattachDetachment), .receipt, .sessionLost, .failed: false
            }
        }

        public var isRemoteBilled: Bool { isBilling }

        public var isStarting: Bool {
            switch self {
            case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching: true
            case .idle, .workloadFailed, .channelUnavailable, .ready, .recoveringTunnel,
                 .parkedForShuttle, .handedOff, .windingDown, .canceling,
                 .receipt, .sessionLost, .failed: false
            }
        }

        public var isCanceling: Bool { if case .canceling = self { true } else { false } }
        public var isChannelUnavailable: Bool { if case .channelUnavailable = self { true } else { false } }
        public var isWorkloadFailed: Bool { if case .workloadFailed = self { true } else { false } }
        public var isParkedForShuttle: Bool { if case .parkedForShuttle = self { true } else { false } }
        public var isHandedOff: Bool { if case .handedOff = self { true } else { false } }

        public var shuttleLeaseEpoch: Int? {
            switch self {
            case .parkedForShuttle(_, _, let epoch), .handedOff(_, _, let epoch): epoch
            default: nil
            }
        }

        /// True only when this machine actively owns the tunnel channel and may auto-reconnect SSH on drop/wake/network recovery.
        /// Strictly `false` in `.parkedForShuttle`, `.handedOff`, `.reattaching`, and all non-channel states.
        public var allowsAutoTunnelReconnect: Bool {
            switch self {
            case .exposing, .channelUnavailable, .ready, .recoveringTunnel: true
            case .idle, .preflight, .allocating, .mountingDrive, .bootstrapping, .workloadFailed,
                 .reattaching, .parkedForShuttle, .handedOff, .windingDown, .canceling,
                 .receipt, .sessionLost, .failed: false
            }
        }

        /// True only when this machine is the active local owner eligible to trigger automated cost/duration guard shutdowns.
        /// Strictly `false` in `.parkedForShuttle`, `.handedOff`, `.reattaching`, and all pre-ready/terminal states.
        public var allowsGuardShutdown: Bool {
            switch self {
            case .workloadFailed, .exposing, .channelUnavailable, .ready, .recoveringTunnel: true
            case .idle, .preflight, .allocating, .mountingDrive, .bootstrapping,
                 .reattaching, .parkedForShuttle, .handedOff, .windingDown, .canceling,
                 .receipt, .sessionLost, .failed: false
            }
        }

        public var isRunning: Bool {
            switch self {
            case .ready, .recoveringTunnel, .channelUnavailable: true
            default: false
            }
        }

        public var isBusy: Bool {
            switch self {
            case .idle, .sessionLost, .failed: false
            default: true
            }
        }

        public var isReadyConfirmationActive: Bool {
            if case .ready(_, _, let active) = self { return active }
            return false
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startNewRun
        case startReattach(endpoint: String, origin: ColabReattachOrigin)
        case preflightPassed(runID: UInt64)
        case preflightFailed(runID: UInt64)
        case allocationInsufficientVRAM(runID: UInt64, rejectedEndpoint: String)
        case allocationSucceeded(runID: UInt64, endpoint: String, requiresDriveMount: Bool, deferDriveMountAfterBootstrap: Bool = false)
        case allocationFailed(runID: UInt64, reason: ColabPipelineFailureReason = .allocationCapacity503)
        case driveMountVerified(runID: UInt64)
        case driveMountSkipped(runID: UInt64)
        case driveMountTimedOut(runID: UInt64)
        case bootstrapSucceeded(runID: UInt64)
        case bootstrapFailed(runID: UInt64)
        case retryBootstrap(runID: UInt64)
        case retryDriveMount(runID: UInt64)
        case exposeSucceeded(runID: UInt64)
        case exposeFailed(runID: UInt64)
        case retryExpose(runID: UInt64)
        case forceReconnectNow(runID: UInt64)
        case backgroundReconnectTick(runID: UInt64)
        case reattachSucceeded(runID: UInt64)
        case reattachFailed(runID: UInt64, isNotFound404: Bool)
        case readyConfirmationElapsed(runID: UInt64)
        case tunnelDropped(runID: UInt64, manual: Bool)
        case tunnelRecovered(runID: UInt64)
        case tunnelReconnectFailed(runID: UInt64, isNotFound404: Bool, costCU: Double = 0.0)
        case proxyGuardBlockedAssign(runID: UInt64, costCU: Double)
        case remoteSessionLost404(runID: UInt64, costCU: Double)
        case parkForShuttle(keepaliveActive: Bool, leaseEpoch: Int)
        case yieldToRemoteOwner(toDeviceName: String, leaseEpoch: Int)
        case resumeFromShuttle(endpoint: String)
        case takeoverFromShuttle(endpoint: String)
        case requestExplicitStop(token: UserReleaseToken, reason: ColabWindDownReason = .manualStop, saveToDrive: Bool = false)
        case requestWindDown(reason: ColabWindDownReason, saveToDrive: Bool)
        case windDownVerified(runID: UInt64, durationSeconds: Int, costCU: Double)
        case windDownUnverified(runID: UInt64)
        case requestCancel
        case cancelVerified(runID: UInt64, failureAfterCleanup: ColabPipelineFailureReason?)
        case cancelUnverified(runID: UInt64)
        case prepareForAppTermination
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
        /// Closes ONLY the local SSH tunnel & background reconnect without tearing down remote Cloudflare or `colab-state.json`.
        case detachLocalTunnelForShuttle(endpoint: String)
        case detachLocalOnlyForTermination(endpoint: String?)
        case scheduleReadyConfirmationHitstop(runID: UInt64)
        case clearReadyConfirmation
        case markExternalSessionTakenOver(endpoint: String)
        case abortPreBillingLaunch(runID: UInt64)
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
        self.nextRunID = nextNonZeroAfter(state.activeRunID, minimum: nextRunID)
    }

    public var activeRunID: UInt64 { state.activeRunID }
    public var activeEndpoint: String? { state.activeEndpoint }
    public var isBilling: Bool { state.isBilling }
    public var isRemoteBilled: Bool { state.isRemoteBilled }
    public var isStarting: Bool { state.isStarting }
    public var isCanceling: Bool { state.isCanceling }
    public var isChannelUnavailable: Bool { state.isChannelUnavailable }
    public var isWorkloadFailed: Bool { state.isWorkloadFailed }
    public var isParkedForShuttle: Bool { state.isParkedForShuttle }
    public var isHandedOff: Bool { state.isHandedOff }
    public var shuttleLeaseEpoch: Int? { state.shuttleLeaseEpoch }
    public var allowsAutoTunnelReconnect: Bool { state.allowsAutoTunnelReconnect }
    public var allowsGuardShutdown: Bool { state.allowsGuardShutdown }
    public var isRunning: Bool { state.isRunning }
    public var isBusy: Bool { state.isBusy }
    public var isReadyConfirmationActive: Bool { state.isReadyConfirmationActive }

    private static func sanitizedCost(_ value: Double) -> Double {
        value.isFinite ? max(0.0, value) : 0.0
    }

    // MARK: - Shared Private Transition Helpers

    private mutating func enterLost404(
        endpoint: String,
        costCU: Double,
        hadConfirmation: Bool = false,
        takeoverOrigin: ColabReattachOrigin? = nil
    ) -> [Effect] {
        let cost = Self.sanitizedCost(costCU)
        _ = allocateNonZeroGeneration(&nextRunID)
        state = .sessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost)
        var effects: [Effect] = []
        if hadConfirmation { effects.append(.clearReadyConfirmation) }
        effects.append(.lockTunnelClosed(endpoint: endpoint))
        if takeoverOrigin == .externalTakeover {
            effects.append(.markExternalSessionTakenOver(endpoint: endpoint))
        }
        effects.append(.recordSessionLost(endpoint: endpoint, reason: .remoteNotFound404, costCU: cost))
        return effects
    }

    private mutating func enterProxyGuardBlocked(
        endpoint: String,
        costCU: Double,
        origin: ColabReattachOrigin = .appRestartRecovery,
        hadConfirmation: Bool = false
    ) -> [Effect] {
        let cost = Self.sanitizedCost(costCU)
        _ = allocateNonZeroGeneration(&nextRunID)
        state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost)
        var effects: [Effect] = []
        if hadConfirmation { effects.append(.clearReadyConfirmation) }
        effects.append(.lockTunnelClosed(endpoint: endpoint))
        effects.append(.restoreExternalSessionAfterDetach(endpoint: endpoint, origin: origin, costCU: 0.0))
        effects.append(.recordSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign, costCU: cost))
        return effects
    }

    private mutating func enterBilledCancel(
        endpoint: String,
        failureAfterCleanup: ColabPipelineFailureReason?,
        reason: ColabWindDownReason
    ) -> [Effect] {
        let cancelRunID = allocateNonZeroGeneration(&nextRunID)
        state = .canceling(
            runID: cancelRunID,
            kind: .newRunBilled(endpoint: endpoint, failureAfterCleanup: failureAfterCleanup)
        )
        return [
            .lockTunnelClosed(endpoint: endpoint),
            .stopAndVerifySession(runID: cancelRunID, endpoint: endpoint, saveToDrive: false, reason: reason)
        ]
    }

    private mutating func enterWindDown(
        endpoint: String,
        reason: ColabWindDownReason,
        saveToDrive: Bool,
        hadConfirmation: Bool = false
    ) -> [Effect] {
        let stopRunID = allocateNonZeroGeneration(&nextRunID)
        state = .windingDown(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive)
        var effects: [Effect] = []
        if hadConfirmation { effects.append(.clearReadyConfirmation) }
        effects.append(.lockTunnelClosed(endpoint: endpoint))
        effects.append(.stopAndVerifySession(runID: stopRunID, endpoint: endpoint, saveToDrive: saveToDrive, reason: reason))
        return effects
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        // Anti-orphan-billing guard for late/duplicate `.allocationSucceeded`.
        if case .allocationSucceeded(let runID, let endpoint, _, _) = event {
            let matchesAllocating: Bool
            if case .allocating(let activeID, _) = state, runID == activeID {
                matchesAllocating = true
            } else {
                matchesAllocating = false
            }
            if !matchesAllocating {
                let normalized = trimWhitespace(endpoint)
                if !normalized.isEmpty, normalized != state.activeEndpoint {
                    return [.releaseRejectedEndpoint(endpoint: normalized)]
                }
                return []
            }
        }

        // Cross-state shared handlers for termination, authoritative 404, proxy-guard, cancel, explicit stop, and wind-down.
        switch event {
        case .prepareForAppTermination:
            guard state != .idle else { return [] }
            let ep = state.activeEndpoint
            let hadConfirmation = state.isReadyConfirmationActive
            _ = allocateNonZeroGeneration(&nextRunID)
            state = .idle
            var effects: [Effect] = []
            if hadConfirmation { effects.append(.clearReadyConfirmation) }
            effects.append(.detachLocalOnlyForTermination(endpoint: ep))
            return effects

        case .remoteSessionLost404(let runID, let costCU):
            switch state {
            case .mountingDrive(let id, let ep, _) where runID == id,
                 .bootstrapping(let id, let ep, _) where runID == id,
                 .workloadFailed(let id, let ep, _, _) where runID == id,
                 .exposing(let id, let ep) where runID == id,
                 .channelUnavailable(let id, let ep) where runID == id,
                 .recoveringTunnel(let id, let ep, _) where runID == id:
                return enterLost404(endpoint: ep, costCU: costCU)
            case .ready(let id, let ep, let confirm) where runID == id:
                return enterLost404(endpoint: ep, costCU: costCU, hadConfirmation: confirm)
            case .reattaching(let id, let ep, let origin) where runID == id:
                return enterLost404(endpoint: ep, costCU: 0.0, takeoverOrigin: origin)
            case .parkedForShuttle(let ep, _, _) where runID == 0,
                 .handedOff(let ep, _, _) where runID == 0:
                return enterLost404(endpoint: ep, costCU: costCU)
            default:
                return []
            }

        case .proxyGuardBlockedAssign(let runID, let costCU):
            switch state {
            case .mountingDrive(let id, let ep, _) where runID == id,
                 .bootstrapping(let id, let ep, _) where runID == id,
                 .workloadFailed(let id, let ep, _, _) where runID == id,
                 .exposing(let id, let ep) where runID == id,
                 .channelUnavailable(let id, let ep) where runID == id,
                 .recoveringTunnel(let id, let ep, _) where runID == id:
                return enterProxyGuardBlocked(endpoint: ep, costCU: costCU)
            case .ready(let id, let ep, let confirm) where runID == id:
                return enterProxyGuardBlocked(endpoint: ep, costCU: costCU, hadConfirmation: confirm)
            case .reattaching(let id, let ep, let origin) where runID == id:
                return enterProxyGuardBlocked(endpoint: ep, costCU: costCU, origin: origin)
            default:
                return []
            }

        case .requestCancel:
            // Preserve-GPU-First: plain `.requestCancel` (without a `UserReleaseToken`) ONLY cancels pre-billing,
            // in-flight allocation, or non-destructive reattach detachment. Billed GPUs require `.requestExplicitStop(token:...)`.
            switch state {
            case .preflight:
                let cancelRunID = allocateNonZeroGeneration(&nextRunID)
                state = .canceling(runID: cancelRunID, kind: .newRunPreBilling)
                return [.abortPreBillingLaunch(runID: cancelRunID)]
            case .allocating:
                let cancelRunID = allocateNonZeroGeneration(&nextRunID)
                state = .canceling(runID: cancelRunID, kind: .inFlightAllocation)
                return [.abortAllocationAndReconcile(runID: cancelRunID)]
            case .reattaching(_, let ep, let origin):
                let cancelRunID = allocateNonZeroGeneration(&nextRunID)
                state = .canceling(runID: cancelRunID, kind: .reattachDetachment(endpoint: ep, origin: origin))
                return [.lockTunnelClosed(endpoint: ep), .detachReattachWithoutUnassign(runID: cancelRunID, endpoint: ep, origin: origin)]
            default:
                return []
            }

        case .parkForShuttle(let keepaliveActive, let leaseEpoch):
            let sanitizedEpoch = max(0, leaseEpoch)
            switch state {
            case .ready(_, let ep, let confirm):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .parkedForShuttle(endpoint: ep, keepaliveActive: keepaliveActive, leaseEpoch: sanitizedEpoch)
                return confirm
                    ? [.clearReadyConfirmation, .detachLocalTunnelForShuttle(endpoint: ep)]
                    : [.detachLocalTunnelForShuttle(endpoint: ep)]
            case .reattaching(_, let ep, let origin):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .parkedForShuttle(endpoint: ep, keepaliveActive: keepaliveActive, leaseEpoch: sanitizedEpoch)
                var effects: [Effect] = [.detachLocalTunnelForShuttle(endpoint: ep)]
                if origin == .externalTakeover {
                    effects.append(.markExternalSessionTakenOver(endpoint: ep))
                }
                return effects
            case .channelUnavailable(_, let ep), .recoveringTunnel(_, let ep, _):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .parkedForShuttle(endpoint: ep, keepaliveActive: keepaliveActive, leaseEpoch: sanitizedEpoch)
                return [.detachLocalTunnelForShuttle(endpoint: ep)]
            case .parkedForShuttle(let ep, let prevKeepalive, let currentEpoch):
                guard sanitizedEpoch >= currentEpoch else { return [] }
                guard prevKeepalive != keepaliveActive || sanitizedEpoch != currentEpoch else { return [] }
                state = .parkedForShuttle(endpoint: ep, keepaliveActive: keepaliveActive, leaseEpoch: sanitizedEpoch)
                return []
            default:
                return []
            }

        case .yieldToRemoteOwner(let toDeviceName, let leaseEpoch):
            let normalizedName = trimWhitespace(toDeviceName)
            let sanitizedEpoch = max(0, leaseEpoch)
            switch state {
            case .ready(_, let ep, let confirm):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .handedOff(endpoint: ep, toDeviceName: normalizedName, leaseEpoch: sanitizedEpoch)
                return confirm
                    ? [.clearReadyConfirmation, .detachLocalTunnelForShuttle(endpoint: ep)]
                    : [.detachLocalTunnelForShuttle(endpoint: ep)]
            case .reattaching(_, let ep, let origin):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .handedOff(endpoint: ep, toDeviceName: normalizedName, leaseEpoch: sanitizedEpoch)
                var effects: [Effect] = [.detachLocalTunnelForShuttle(endpoint: ep)]
                if origin == .externalTakeover {
                    effects.append(.markExternalSessionTakenOver(endpoint: ep))
                }
                return effects
            case .channelUnavailable(_, let ep), .recoveringTunnel(_, let ep, _), .exposing(_, let ep):
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .handedOff(endpoint: ep, toDeviceName: normalizedName, leaseEpoch: sanitizedEpoch)
                return [.detachLocalTunnelForShuttle(endpoint: ep)]
            case .parkedForShuttle(let ep, _, let currentEpoch):
                guard sanitizedEpoch >= currentEpoch else { return [] }
                _ = allocateNonZeroGeneration(&nextRunID)
                state = .handedOff(endpoint: ep, toDeviceName: normalizedName, leaseEpoch: sanitizedEpoch)
                return [.detachLocalTunnelForShuttle(endpoint: ep)]
            case .handedOff(let ep, _, let currentEpoch):
                guard sanitizedEpoch > currentEpoch else { return [] }
                state = .handedOff(endpoint: ep, toDeviceName: normalizedName, leaseEpoch: sanitizedEpoch)
                return []
            default:
                return []
            }

        case .requestExplicitStop(let token, let reason, let saveToDrive):
            guard reason != .errorCleanup else { return [] }
            let isGuardShutdown = (token.source == .explicitGuardShutdown)
                || reason == .idleTimeout || reason == .balanceFloorReached || reason == .maxRunLimitReached
            if isGuardShutdown && !state.allowsGuardShutdown {
                return []
            }
            switch state {
            case .mountingDrive(_, let ep, _),
                 .bootstrapping(_, let ep, _),
                 .workloadFailed(_, let ep, _, _),
                 .exposing(_, let ep),
                 .channelUnavailable(_, let ep),
                 .recoveringTunnel(_, let ep, _):
                guard token.authorizes(endpoint: ep) else { return [] }
                return enterWindDown(endpoint: ep, reason: reason, saveToDrive: saveToDrive)
            case .ready(_, let ep, let confirm):
                guard token.authorizes(endpoint: ep) else { return [] }
                return enterWindDown(endpoint: ep, reason: reason, saveToDrive: saveToDrive, hadConfirmation: confirm)
            case .parkedForShuttle(let ep, _, _):
                // Guard shutdowns are strictly forbidden in `.parkedForShuttle`; only explicit user manual stop is accepted.
                guard !isGuardShutdown, reason == .manualStop, token.authorizes(endpoint: ep) else { return [] }
                return enterWindDown(endpoint: ep, reason: reason, saveToDrive: saveToDrive)
            case .handedOff:
                // Iron rule: NEVER unassign a VM owned by another device, even if user accidentally clicks stop.
                return []
            default:
                return []
            }

        case .requestWindDown(let reason, let saveToDrive):
            guard reason != .errorCleanup, state.allowsGuardShutdown else { return [] }
            switch state {
            case .workloadFailed(_, let ep, _, _), .exposing(_, let ep), .channelUnavailable(_, let ep), .recoveringTunnel(_, let ep, _):
                return enterWindDown(endpoint: ep, reason: reason, saveToDrive: saveToDrive)
            case .ready(_, let ep, let confirm):
                return enterWindDown(endpoint: ep, reason: reason, saveToDrive: saveToDrive, hadConfirmation: confirm)
            default:
                return []
            }

        default:
            break
        }

        switch (state, event) {
        case (.idle, .startNewRun), (.sessionLost, .startNewRun), (.failed, .startNewRun):
            let runID = allocateNonZeroGeneration(&nextRunID)
            state = .preflight(runID: runID)
            return [.runPreflight(runID: runID)]

        case (.idle, .startReattach(let ep, let origin)),
             (.sessionLost, .startReattach(let ep, let origin)),
             (.failed, .startReattach(let ep, let origin)):
            let normalized = trimWhitespace(ep)
            guard !normalized.isEmpty else { return [] }
            let runID = allocateNonZeroGeneration(&nextRunID)
            state = .reattaching(runID: runID, endpoint: normalized, origin: origin)
            return [.reattachTunnel(runID: runID, endpoint: normalized, origin: origin)]

        case (.preflight(let activeID), .preflightPassed(let runID)):
            guard runID == activeID else { return [] }
            state = .allocating(runID: activeID, attempt: 1)
            return [.allocateSession(runID: activeID, attempt: 1)]

        case (.preflight(let activeID), .preflightFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .preflightRejected)
            return []

        case (.allocating(let activeID, let attempt), .allocationInsufficientVRAM(let runID, let rejectedEndpoint)):
            guard runID == activeID else { return [] }
            let normalized = trimWhitespace(rejectedEndpoint)
            if attempt < Self.maxAllocationAttempts {
                let nextAttempt = attempt + 1
                state = .allocating(runID: activeID, attempt: nextAttempt)
                return [.releaseRejectedEndpointAndRetryAllocate(runID: activeID, rejectedEndpoint: normalized, nextAttempt: nextAttempt)]
            }
            guard !normalized.isEmpty else {
                state = .failed(reason: .allocationExhausted)
                return []
            }
            return enterBilledCancel(endpoint: normalized, failureAfterCleanup: .allocationExhausted, reason: .errorCleanup)

        case (.allocating(let activeID, _), .allocationSucceeded(let runID, let endpoint, let requiresDriveMount, let deferDriveMountAfterBootstrap)):
            guard runID == activeID else { return [] }
            let normalized = trimWhitespace(endpoint)
            guard !normalized.isEmpty else {
                state = .failed(reason: .allocationCapacity503)
                return []
            }
            if requiresDriveMount && !deferDriveMountAfterBootstrap {
                state = .mountingDrive(runID: activeID, endpoint: normalized, afterBootstrap: false)
                return [.startDriveMount(runID: activeID, endpoint: normalized)]
            }
            state = .bootstrapping(runID: activeID, endpoint: normalized, pendingDriveMount: requiresDriveMount && deferDriveMountAfterBootstrap)
            return [.startBootstrapWorkload(runID: activeID, endpoint: normalized)]

        case (.allocating(let activeID, _), .allocationFailed(let runID, let reason)):
            guard runID == activeID else { return [] }
            state = .failed(reason: reason)
            return []

        case (.mountingDrive(let activeID, let ep, let afterBootstrap), .driveMountVerified(let runID)),
             (.mountingDrive(let activeID, let ep, let afterBootstrap), .driveMountSkipped(let runID)):
            guard runID == activeID else { return [] }
            if afterBootstrap {
                state = .exposing(runID: activeID, endpoint: ep)
                return [.openTunnel(runID: activeID, endpoint: ep)]
            }
            state = .bootstrapping(runID: activeID, endpoint: ep, pendingDriveMount: false)
            return [.startBootstrapWorkload(runID: activeID, endpoint: ep)]

        case (.mountingDrive(let activeID, let ep, let afterBootstrap), .driveMountTimedOut(let runID)):
            guard runID == activeID else { return [] }
            // Preserve-GPU-First: Drive mount timeout NEVER auto-unassigns the live GPU and preserves `afterBootstrap`.
            state = .workloadFailed(runID: activeID, endpoint: ep, reason: .driveMountTimedOut, afterBootstrap: afterBootstrap)
            return []

        case (.bootstrapping(let activeID, let ep, let pendingDriveMount), .bootstrapSucceeded(let runID)):
            guard runID == activeID else { return [] }
            if pendingDriveMount {
                state = .mountingDrive(runID: activeID, endpoint: ep, afterBootstrap: true)
                return [.startDriveMount(runID: activeID, endpoint: ep)]
            }
            state = .exposing(runID: activeID, endpoint: ep)
            return [.openTunnel(runID: activeID, endpoint: ep)]

        case (.bootstrapping(let activeID, let ep, _), .bootstrapFailed(let runID)):
            guard runID == activeID else { return [] }
            // Preserve-GPU-First: bootstrap failure NEVER auto-unassigns the live GPU.
            state = .workloadFailed(runID: activeID, endpoint: ep, reason: .bootstrapFailed, afterBootstrap: false)
            return []

        case (.workloadFailed(let activeID, let ep, _, _), .retryBootstrap(let runID)):
            guard runID == activeID else { return [] }
            state = .bootstrapping(runID: activeID, endpoint: ep, pendingDriveMount: false)
            return [.startBootstrapWorkload(runID: activeID, endpoint: ep)]

        case (.workloadFailed(let activeID, let ep, let reason, let afterBootstrap), .retryDriveMount(let runID)):
            guard runID == activeID, reason == .driveMountTimedOut else { return [] }
            state = .mountingDrive(runID: activeID, endpoint: ep, afterBootstrap: afterBootstrap)
            return [.startDriveMount(runID: activeID, endpoint: ep)]

        case (.workloadFailed(let activeID, let ep, let reason, let afterBootstrap), .driveMountSkipped(let runID)):
            guard runID == activeID, reason == .driveMountTimedOut else { return [] }
            if afterBootstrap {
                state = .exposing(runID: activeID, endpoint: ep)
                return [.openTunnel(runID: activeID, endpoint: ep)]
            }
            state = .bootstrapping(runID: activeID, endpoint: ep, pendingDriveMount: false)
            return [.startBootstrapWorkload(runID: activeID, endpoint: ep)]

        case (.exposing(let activeID, let ep), .exposeSucceeded(let runID)),
             (.channelUnavailable(let activeID, let ep), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: ep, readyConfirmationActive: true)
            return [.scheduleReadyConfirmationHitstop(runID: activeID)]

        case (.exposing(let activeID, let ep), .exposeFailed(let runID)),
             (.recoveringTunnel(let activeID, let ep, _), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .channelUnavailable(runID: activeID, endpoint: ep)
            return []

        case (.exposing(let activeID, let ep), .tunnelReconnectFailed(let runID, let isNotFound404, let costCU)):
            guard runID == activeID else { return [] }
            if isNotFound404 { return enterLost404(endpoint: ep, costCU: costCU) }
            state = .channelUnavailable(runID: activeID, endpoint: ep)
            return []

        case (.channelUnavailable(let activeID, let ep), .tunnelRecovered(let runID)),
             (.recoveringTunnel(let activeID, let ep, _), .tunnelRecovered(let runID)),
             (.recoveringTunnel(let activeID, let ep, _), .exposeSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: ep, readyConfirmationActive: false)
            return []

        case (.channelUnavailable(let activeID, let ep), .retryExpose(let runID)):
            guard runID == activeID else { return [] }
            state = .exposing(runID: activeID, endpoint: ep)
            return [.openTunnel(runID: activeID, endpoint: ep)]

        case (.channelUnavailable(let activeID, let ep), .tunnelDropped(let runID, let manual)):
            guard runID == activeID else { return [] }
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: 1)
            return [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: manual)]

        case (.channelUnavailable(let activeID, let ep), .forceReconnectNow(let runID)),
             (.recoveringTunnel(let activeID, let ep, _), .forceReconnectNow(let runID)):
            guard runID == activeID else { return [] }
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: 1)
            return [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: true)]

        case (.ready(let activeID, let ep, let hadConfirmation), .forceReconnectNow(let runID)):
            guard runID == activeID else { return [] }
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: 1)
            return hadConfirmation
                ? [.clearReadyConfirmation, .reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: true)]
                : [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: true)]

        case (.exposing(let activeID, let ep), .forceReconnectNow(let runID)):
            guard runID == activeID else { return [] }
            return [.openTunnel(runID: activeID, endpoint: ep)]

        case (.reattaching(let activeID, let ep, let origin), .forceReconnectNow(let runID)):
            guard runID == activeID else { return [] }
            return [.reattachTunnel(runID: activeID, endpoint: ep, origin: origin)]

        case (.channelUnavailable(let activeID, let ep), .backgroundReconnectTick(let runID)):
            guard runID == activeID else { return [] }
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: Self.maxTunnelReconnectAttempts)
            return [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: Self.maxTunnelReconnectAttempts, manual: false)]

        case (.reattaching(let activeID, let ep, let origin), .reattachSucceeded(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: ep, readyConfirmationActive: true)
            return origin == .externalTakeover
                ? [.markExternalSessionTakenOver(endpoint: ep), .scheduleReadyConfirmationHitstop(runID: activeID)]
                : [.scheduleReadyConfirmationHitstop(runID: activeID)]

        case (.reattaching(let activeID, let ep, let origin), .reattachFailed(let runID, let isNotFound404)):
            guard runID == activeID else { return [] }
            if isNotFound404 { return enterLost404(endpoint: ep, costCU: 0.0, takeoverOrigin: origin) }
            // Preserve-GPU-First: transient/channel reattach error keeps the endpoint in `.channelUnavailable` self-healing
            // instead of dropping back to `.idle` or blacklisting the managed endpoint.
            state = .channelUnavailable(runID: activeID, endpoint: ep)
            return origin == .externalTakeover ? [.markExternalSessionTakenOver(endpoint: ep)] : []

        case (.ready(let activeID, let ep, _), .readyConfirmationElapsed(let runID)):
            guard runID == activeID else { return [] }
            state = .ready(runID: activeID, endpoint: ep, readyConfirmationActive: false)
            return []

        case (.ready(let activeID, let ep, let hadConfirmation), .exposeFailed(let runID)):
            guard runID == activeID else { return [] }
            state = .channelUnavailable(runID: activeID, endpoint: ep)
            return hadConfirmation ? [.clearReadyConfirmation] : []

        case (.ready(let activeID, let ep, let hadConfirmation), .tunnelDropped(let runID, let manual)):
            guard runID == activeID else { return [] }
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: 1)
            return hadConfirmation
                ? [.clearReadyConfirmation, .reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: manual)]
                : [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: 1, manual: manual)]

        case (.recoveringTunnel(let activeID, let ep, let attempt), .tunnelReconnectFailed(let runID, let isNotFound404, let costCU)):
            guard runID == activeID else { return [] }
            if isNotFound404 { return enterLost404(endpoint: ep, costCU: costCU) }
            if attempt >= Self.maxTunnelReconnectAttempts {
                state = .channelUnavailable(runID: activeID, endpoint: ep)
                return []
            }
            let nextAttempt = attempt + 1
            state = .recoveringTunnel(runID: activeID, endpoint: ep, attempt: nextAttempt)
            return [.reconnectTunnel(runID: activeID, endpoint: ep, attempt: nextAttempt, manual: false)]

        case (.windingDown(let activeID, let ep, let saveToDrive), .windDownVerified(let runID, let durationSeconds, let costCU)):
            guard runID == activeID else { return [] }
            state = .receipt(endpoint: ep, durationSeconds: max(0, durationSeconds), costCU: Self.sanitizedCost(costCU), savedToDrive: saveToDrive)
            return [.scheduleReceiptHitstop(durationMs: Self.receiptHitstopMs)]

        case (.windingDown(let activeID, let ep, _), .windDownUnverified(let runID)):
            guard runID == activeID else { return [] }
            state = .failed(reason: .stopUnverified(endpoint: ep))
            return []

        case (.canceling(let activeID, let kind), .cancelVerified(let runID, let explicitFailure)):
            guard runID == activeID else { return [] }
            switch kind {
            case .newRunPreBilling, .inFlightAllocation:
                state = explicitFailure.map { .failed(reason: $0) } ?? .idle
                return []
            case .newRunBilled(_, let pendingFailure):
                state = (explicitFailure ?? pendingFailure).map { .failed(reason: $0) } ?? .idle
                return []
            case .reattachDetachment(let ep, let origin):
                state = .idle
                return [.restoreExternalSessionAfterDetach(endpoint: ep, origin: origin, costCU: 0.0)]
            }

        case (.canceling(let activeID, let kind), .cancelUnverified(let runID)):
            guard runID == activeID else { return [] }
            switch kind {
            case .newRunBilled(let ep, _):
                state = .failed(reason: .stopUnverified(endpoint: ep))
                return []
            case .inFlightAllocation:
                state = .failed(reason: .stopUnverified(endpoint: ""))
                return []
            case .newRunPreBilling:
                state = .idle
                return []
            case .reattachDetachment(let ep, let origin):
                state = .idle
                return [.restoreExternalSessionAfterDetach(endpoint: ep, origin: origin, costCU: 0.0)]
            }

        case (.parkedForShuttle(let activeEP, _, _), .resumeFromShuttle(let ep)):
            let normalized = trimWhitespace(ep)
            guard !normalized.isEmpty, normalized == activeEP else { return [] }
            let runID = allocateNonZeroGeneration(&nextRunID)
            state = .reattaching(runID: runID, endpoint: activeEP, origin: .appRestartRecovery)
            return [.reattachTunnel(runID: runID, endpoint: activeEP, origin: .appRestartRecovery)]

        case (.handedOff(let activeEP, _, _), .takeoverFromShuttle(let ep)):
            let normalized = trimWhitespace(ep)
            guard !normalized.isEmpty, normalized == activeEP else { return [] }
            let runID = allocateNonZeroGeneration(&nextRunID)
            state = .reattaching(runID: runID, endpoint: activeEP, origin: .appRestartRecovery)
            return [.reattachTunnel(runID: runID, endpoint: activeEP, origin: .appRestartRecovery)]

        case (.receipt, .receiptDismissed), (.receipt, .resetToIdle), (.sessionLost, .resetToIdle), (.failed, .resetToIdle), (.handedOff, .resetToIdle):
            state = .idle
            return []

        default:
            return []
        }
    }
}
