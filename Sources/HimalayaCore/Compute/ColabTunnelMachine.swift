/// Identifies one of the two independent transport channels attached to a Colab GPU session.
public enum ColabTunnelChannel: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case ssh
    case cloudflare
}

/// Lifecycle phase of the independent local SSH port-forwarding channel.
public enum ColabSSHChannelPhase: Sendable, Equatable, Hashable {
    case disabled
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case failed

    public var isConnected: Bool {
        self == .connected
    }

    public var isInFlight: Bool {
        switch self {
        case .connecting, .reconnecting:
            return true
        case .disabled, .connected, .failed:
            return false
        }
    }

    public var isReconnecting: Bool {
        if case .reconnecting = self { return true }
        return false
    }

    public var reconnectAttempt: Int? {
        if case .reconnecting(let attempt) = self { return attempt }
        return nil
    }
}

/// Lifecycle state of the independent Cloudflare public exposure channel.
public enum ColabCloudflareExposurePhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case disabled
    case starting
    case active
    case failed
    case expired

    public var isActive: Bool {
        self == .active
    }

    public var isInFlight: Bool {
        self == .starting
    }
}

/// Terminal reason a tunnel entered `.sessionLost` (verified remote VM loss or proxy-guard interception).
public enum ColabTunnelLostReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case http404NotFound
    case reconnectAttemptsExhausted
    case proxyGuardBlockedAssign
}

/// Explicit `Sendable` dual-channel finite state machine governing independent Local SSH forwarding
/// and Cloudflare Tunnel exposure for a live Colab GPU session.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `CombinedColabSpec` and verified by BFS):
/// 1. **Dual-channel independence**: Local SSH (`ssh: ColabSSHChannelPhase`) and Cloudflare Tunnel
///    (`cloudflare: ColabCloudflareExposurePhase`) start in parallel and operate independently under
///    `.active(endpoint:ssh:cloudflare:)`. Neither channel depends on the other.
/// 2. **First-usable-wins readiness**: Transitioning from `!isAnyChannelUsable` to `isAnyChannelUsable`
///    (whether SSH connects first OR Cloudflare becomes active first) immediately emits `.notifyTunnelReady`.
/// 3. **Fault isolation (no collateral teardown)**: Dropping, failing, expiring, or closing one channel
///    while the other remains usable NEVER tears down the surviving channel and NEVER emits
///    `.notifySessionLost` or `.notifyAllChannelsUnavailable`.
/// 4. **Preserve-GPU-First channel exhaustion**: Exhausting SSH reconnect attempts (`1...5`), failing SSH,
///    or failing Cloudflare NEVER enters `.sessionLost` (only verified HTTP 404 or `proxy_guard.py` assign
///    interception enters `.sessionLost`). When neither channel is usable nor in-flight, the machine stays
///    `.active` (`areAllChannelsUnavailable == true`) and emits `.notifyAllChannelsUnavailable` so the
///    pipeline preserves the live GPU and allows independent retry of either channel.
/// 5. **Pre-shutdown lock (`lockedClosed`)**: `.lockForShutdown` from ANY state terminates whichever
///    channels are active/in-flight and enters `.lockedClosed`; while `.lockedClosed`, all events except
///    `.resetForNewSession` are strict no-ops (`[]`).
/// 6. **Monotonic independent generations**: SSH (`activeGeneration`/`nextGeneration`) and Cloudflare
///    (`activeCloudflareGeneration`/`nextCloudflareGeneration`) maintain separate generation counters;
///    stale async callbacks are dropped as strict no-ops (`[]`).
public struct ColabTunnelMachine: Sendable, Equatable, Hashable {
    public static let maxReconnectAttempts: Int = 5

    public enum State: Sendable, Equatable, Hashable {
        case disconnected
        case active(
            endpoint: String,
            ssh: ColabSSHChannelPhase,
            cloudflare: ColabCloudflareExposurePhase
        )
        case lockedClosed
        case sessionLost(endpoint: String, reason: ColabTunnelLostReason)

        public var endpoint: String? {
            switch self {
            case .active(let endpoint, _, _),
                 .sessionLost(let endpoint, _):
                return endpoint
            case .disconnected, .lockedClosed:
                return nil
            }
        }

        public var sshPhase: ColabSSHChannelPhase {
            if case .active(_, let ssh, _) = self {
                return ssh
            }
            return .disabled
        }

        public var cloudflarePhase: ColabCloudflareExposurePhase {
            if case .active(_, _, let cloudflare) = self {
                return cloudflare
            }
            return .disabled
        }

        /// `true` iff the Local SSH channel is connected.
        public var isSSHConnected: Bool {
            sshPhase == .connected
        }

        /// Alias for `isSSHConnected` preserved for clarity at call sites checking SSH connectivity.
        public var isConnected: Bool {
            isSSHConnected
        }

        /// `true` iff the Cloudflare public tunnel channel is active.
        public var isCloudflareActive: Bool {
            cloudflarePhase == .active
        }

        /// `true` iff AT LEAST ONE channel (Local SSH OR Cloudflare) is currently usable.
        public var isAnyChannelUsable: Bool {
            isSSHConnected || isCloudflareActive
        }

        /// `true` iff AT LEAST ONE channel is currently connecting, reconnecting, or starting.
        public var isAnyChannelInFlight: Bool {
            sshPhase.isInFlight || cloudflarePhase.isInFlight
        }

        /// `true` when attached to an active GPU session but NEITHER channel is usable NOR in-flight.
        public var areAllChannelsUnavailable: Bool {
            if case .active = self {
                return !isAnyChannelUsable && !isAnyChannelInFlight
            }
            return false
        }

        public var isReconnecting: Bool {
            sshPhase.isReconnecting
        }

        public var isLockedClosed: Bool {
            self == .lockedClosed
        }

        public var isSessionLost: Bool {
            if case .sessionLost = self { return true }
            return false
        }

        public var reconnectAttempt: Int? {
            sshPhase.reconnectAttempt
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        /// Opens a dual-channel session for `endpoint`. Starts SSH and/or Cloudflare immediately in parallel.
        case open(endpoint: String, enableSSH: Bool = true, enableCloudflare: Bool)

        // Local SSH channel events
        case connectionEstablished(generation: UInt64)
        case connectionDropped(generation: UInt64)
        /// Starts (from `.disabled`/`.failed`) or restarts (from `.connecting`/`.connected`/`.reconnecting`) Local SSH.
        case requestManualReconnect
        /// Bounded automatic retry (`connecting -> reconnecting(1) -> ... -> reconnecting(5) -> failed`), or immediate 404 loss.
        case reconnectAttemptFailed(generation: UInt64, isHTTP404: Bool)
        /// Marks Local SSH `.failed` immediately without retrying (e.g., startup timeout or local port conflict).
        case sshFailed(generation: UInt64)
        /// Explicitly closes ONLY the Local SSH channel without touching Cloudflare.
        case closeSSH

        // Verified remote VM loss / proxy-guard interception (scoped by channel + generation)
        case proxyGuardBlockedAssign(generation: UInt64, channel: ColabTunnelChannel = .ssh)
        case remoteNotFound404(generation: UInt64, channel: ColabTunnelChannel = .ssh)

        // Cloudflare Tunnel channel events
        /// Starts or retries Cloudflare from `.disabled`, `.failed`, or `.expired`.
        case requestCloudflareEnable
        case cloudflareReady(generation: UInt64)
        case cloudflareFailed(generation: UInt64)
        /// Fires when a timed Cloudflare exposure reaches its deadline (guarded to `.active` and optional generation match).
        case cloudflareExpired(generation: UInt64? = nil)
        /// Explicitly closes ONLY the Cloudflare channel without touching Local SSH.
        case closeCloudflare

        /// Must be called BEFORE issuing remote `colab stop` / `unassign` to prevent reconnect races.
        case lockForShutdown
        /// Releases `.lockedClosed`, `.sessionLost`, or `.active` back to `.disconnected` only when starting a fresh lifecycle.
        case resetForNewSession
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case spawnLocalSSHForward(generation: UInt64, endpoint: String, attempt: Int)
        case terminateLocalSSHForward
        case startCloudflareTunnel(generation: UInt64, endpoint: String)
        case closeCloudflareTunnel
        /// Emitted when transitioning from NO usable channel to AT LEAST ONE usable channel (SSH OR Cloudflare).
        case notifyTunnelReady(endpoint: String)
        /// Emitted when the last usable channel drops while at least one channel is actively connecting/reconnecting/starting.
        case notifyAllChannelsRecovering(endpoint: String)
        /// Emitted when neither channel is usable nor in-flight (GPU stays alive; pipeline enters `.channelUnavailable`).
        case notifyAllChannelsUnavailable(endpoint: String)
        /// Emitted ONLY on verified remote HTTP 404 or `proxy_guard.py` assign interception.
        case notifySessionLost(endpoint: String, reason: ColabTunnelLostReason)
    }

    public private(set) var state: State
    public private(set) var activeGeneration: UInt64
    public private(set) var nextGeneration: UInt64
    public private(set) var activeCloudflareGeneration: UInt64
    public private(set) var nextCloudflareGeneration: UInt64

    public init(
        state: State = .disconnected,
        activeGeneration: UInt64 = 0,
        nextGeneration: UInt64 = 1,
        activeCloudflareGeneration: UInt64 = 0,
        nextCloudflareGeneration: UInt64 = 1
    ) {
        let sanitizedState: State
        switch state {
        case .active(let endpoint, let ssh, let cf):
            let sanitizedSSH: ColabSSHChannelPhase
            if case .reconnecting(let attempt) = ssh {
                sanitizedSSH = .reconnecting(attempt: min(max(attempt, 1), Self.maxReconnectAttempts))
            } else {
                sanitizedSSH = ssh
            }
            sanitizedState = .active(endpoint: endpoint, ssh: sanitizedSSH, cloudflare: cf)
        case .disconnected, .lockedClosed, .sessionLost:
            sanitizedState = state
        }
        self.state = sanitizedState

        let sshHasGen = sanitizedState.sshPhase == .connecting
            || sanitizedState.sshPhase == .connected
            || sanitizedState.sshPhase.isReconnecting
        let normalizedNextSSH = nextGeneration == 0 ? 1 : nextGeneration
        if sshHasGen {
            let resolvedSSH = activeGeneration == 0 ? 1 : activeGeneration
            self.activeGeneration = resolvedSSH
            let minNextSSH = resolvedSSH &+ 1 == 0 ? 1 : resolvedSSH &+ 1
            self.nextGeneration = max(normalizedNextSSH, minNextSSH)
        } else {
            self.activeGeneration = 0
            self.nextGeneration = normalizedNextSSH
        }

        let cfHasGen = sanitizedState.cloudflarePhase == .starting || sanitizedState.cloudflarePhase == .active
        let normalizedNextCF = nextCloudflareGeneration == 0 ? 1 : nextCloudflareGeneration
        if cfHasGen {
            let resolvedCF = activeCloudflareGeneration == 0 ? 1 : activeCloudflareGeneration
            self.activeCloudflareGeneration = resolvedCF
            let minNextCF = resolvedCF &+ 1 == 0 ? 1 : resolvedCF &+ 1
            self.nextCloudflareGeneration = max(normalizedNextCF, minNextCF)
        } else {
            self.activeCloudflareGeneration = 0
            self.nextCloudflareGeneration = normalizedNextCF
        }
    }

    public var isLockedClosed: Bool { state.isLockedClosed }
    public var isConnected: Bool { state.isConnected }
    public var isSSHConnected: Bool { state.isSSHConnected }
    public var isCloudflareActive: Bool { state.isCloudflareActive }
    public var isAnyChannelUsable: Bool { state.isAnyChannelUsable }
    public var isAnyChannelInFlight: Bool { state.isAnyChannelInFlight }
    public var areAllChannelsUnavailable: Bool { state.areAllChannelsUnavailable }
    public var isReconnecting: Bool { state.isReconnecting }
    public var isSessionLost: Bool { state.isSessionLost }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    private mutating func allocateCloudflareGeneration() -> UInt64 {
        let current = nextCloudflareGeneration == 0 ? 1 : nextCloudflareGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextCloudflareGeneration = next
        return current
    }

    private func matchesGeneration(_ gen: UInt64, channel: ColabTunnelChannel) -> Bool {
        switch channel {
        case .ssh:
            return activeGeneration != 0 && gen == activeGeneration
        case .cloudflare:
            return activeCloudflareGeneration != 0 && gen == activeCloudflareGeneration
        }
    }

    /// Computes edge-triggered dual-channel availability notifications when transitioning within `.active`.
    private func dualChannelNotificationEffects(
        endpoint: String,
        previousState: State,
        newState: State
    ) -> [Effect] {
        let wasUsable = previousState.isAnyChannelUsable
        let wasInFlight = previousState.isAnyChannelInFlight
        let nowUsable = newState.isAnyChannelUsable
        let nowInFlight = newState.isAnyChannelInFlight

        if !wasUsable && nowUsable {
            return [.notifyTunnelReady(endpoint: endpoint)]
        }
        if wasUsable && !nowUsable && nowInFlight {
            return [.notifyAllChannelsRecovering(endpoint: endpoint)]
        }
        if (wasUsable || wasInFlight) && !nowUsable && !nowInFlight {
            return [.notifyAllChannelsUnavailable(endpoint: endpoint)]
        }
        return []
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        // Explicit shutdown lock supersedes every state and cannot be bypassed.
        if case .lockForShutdown = event {
            return enterLockedClosed()
        }

        // While lockedClosed, ONLY explicit resetForNewSession may leave the lock.
        if state == .lockedClosed {
            if case .resetForNewSession = event {
                state = .disconnected
                activeGeneration = 0
                activeCloudflareGeneration = 0
            }
            return []
        }

        switch (state, event) {
        case (_, .resetForNewSession):
            let hadSSH = activeGeneration != 0
            let hadCF = activeCloudflareGeneration != 0
            state = .disconnected
            activeGeneration = 0
            activeCloudflareGeneration = 0
            var effects: [Effect] = []
            if hadCF { effects.append(.closeCloudflareTunnel) }
            if hadSSH { effects.append(.terminateLocalSSHForward) }
            return effects

        // MARK: Disconnected / Active -> Active (Dual-Channel Parallel Open / Re-Open)
        case (.disconnected, .open(let endpoint, let enableSSH, let enableCloudflare)),
             (.active, .open(let endpoint, let enableSSH, let enableCloudflare)):
            let trimmed = Self.trimmedEndpoint(endpoint)
            guard !trimmed.isEmpty, (enableSSH || enableCloudflare) else { return [] }
            var effects: [Effect] = []
            if activeCloudflareGeneration != 0 {
                effects.append(.closeCloudflareTunnel)
            }
            if activeGeneration != 0 {
                effects.append(.terminateLocalSSHForward)
            }
            let sshPhase: ColabSSHChannelPhase
            if enableSSH {
                let sshGen = allocateGeneration()
                activeGeneration = sshGen
                sshPhase = .connecting
                effects.append(.spawnLocalSSHForward(generation: sshGen, endpoint: trimmed, attempt: 0))
            } else {
                activeGeneration = 0
                sshPhase = .disabled
            }
            let cfPhase: ColabCloudflareExposurePhase
            if enableCloudflare {
                let cfGen = allocateCloudflareGeneration()
                activeCloudflareGeneration = cfGen
                cfPhase = .starting
                effects.append(.startCloudflareTunnel(generation: cfGen, endpoint: trimmed))
            } else {
                activeCloudflareGeneration = 0
                cfPhase = .disabled
            }
            state = .active(endpoint: trimmed, ssh: sshPhase, cloudflare: cfPhase)
            return effects

        // MARK: Active — Local SSH Channel Transitions
        case (.active(let endpoint, let ssh, let cf), .connectionEstablished(let gen)):
            guard (ssh == .connecting || ssh.isReconnecting),
                  matchesGeneration(gen, channel: .ssh) else { return [] }
            let previous = state
            let updated = State.active(endpoint: endpoint, ssh: .connected, cloudflare: cf)
            state = updated
            return dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated)

        case (.active(let endpoint, .connected, let cf), .connectionDropped(let gen)):
            guard matchesGeneration(gen, channel: .ssh) else { return [] }
            let previous = state
            let nextGen = allocateGeneration()
            activeGeneration = nextGen
            let updated = State.active(endpoint: endpoint, ssh: .reconnecting(attempt: 1), cloudflare: cf)
            state = updated
            var effects: [Effect] = [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1)
            ]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        case (.active(let endpoint, let ssh, let cf), .requestManualReconnect):
            let previous = state
            var effects: [Effect] = []
            let nextGen = allocateGeneration()
            activeGeneration = nextGen
            let updated: State
            switch ssh {
            case .disabled, .failed:
                updated = .active(endpoint: endpoint, ssh: .connecting, cloudflare: cf)
                effects.append(.spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 0))
            case .connecting, .connected, .reconnecting:
                updated = .active(endpoint: endpoint, ssh: .reconnecting(attempt: 1), cloudflare: cf)
                effects.append(.terminateLocalSSHForward)
                effects.append(.spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1))
            }
            state = updated
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        case (.active(let endpoint, let ssh, let cf), .reconnectAttemptFailed(let gen, let isHTTP404)):
            guard (ssh == .connecting || ssh.isReconnecting),
                  matchesGeneration(gen, channel: .ssh) else { return [] }
            if isHTTP404 {
                return enterSessionLost(endpoint: endpoint, reason: .http404NotFound)
            }
            let previous = state
            switch ssh {
            case .connecting:
                let nextGen = allocateGeneration()
                activeGeneration = nextGen
                let updated = State.active(endpoint: endpoint, ssh: .reconnecting(attempt: 1), cloudflare: cf)
                state = updated
                var effects: [Effect] = [
                    .terminateLocalSSHForward,
                    .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1)
                ]
                effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
                return effects
            case .reconnecting(let attempt):
                if attempt >= Self.maxReconnectAttempts {
                    // Preserve-GPU-First: SSH retries exhausted marks SSH `.failed` WITHOUT killing Cloudflare
                    // and WITHOUT entering `.sessionLost` (remote GPU is still alive unless HTTP 404).
                    activeGeneration = 0
                    let updated = State.active(endpoint: endpoint, ssh: .failed, cloudflare: cf)
                    state = updated
                    var effects: [Effect] = [.terminateLocalSSHForward]
                    effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
                    return effects
                }
                let nextGen = allocateGeneration()
                let nextAttempt = attempt + 1
                activeGeneration = nextGen
                let updated = State.active(endpoint: endpoint, ssh: .reconnecting(attempt: nextAttempt), cloudflare: cf)
                state = updated
                var effects: [Effect] = [
                    .terminateLocalSSHForward,
                    .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: nextAttempt)
                ]
                effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
                return effects
            case .disabled, .connected, .failed:
                return []
            }

        case (.active(let endpoint, let ssh, let cf), .sshFailed(let gen)):
            guard (ssh == .connecting || ssh == .connected || ssh.isReconnecting),
                  matchesGeneration(gen, channel: .ssh) else { return [] }
            let previous = state
            activeGeneration = 0
            let updated = State.active(endpoint: endpoint, ssh: .failed, cloudflare: cf)
            state = updated
            var effects: [Effect] = [.terminateLocalSSHForward]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        case (.active(let endpoint, let ssh, let cf), .closeSSH):
            guard ssh == .connecting || ssh == .connected || ssh.isReconnecting else { return [] }
            let previous = state
            activeGeneration = 0
            let updated = State.active(endpoint: endpoint, ssh: .disabled, cloudflare: cf)
            state = updated
            var effects: [Effect] = [.terminateLocalSSHForward]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        // MARK: Active — Cloudflare Tunnel Channel Transitions
        case (.active(let endpoint, let ssh, let cf), .requestCloudflareEnable):
            guard cf == .disabled || cf == .failed || cf == .expired else { return [] }
            let cfGen = allocateCloudflareGeneration()
            activeCloudflareGeneration = cfGen
            state = .active(endpoint: endpoint, ssh: ssh, cloudflare: .starting)
            return [.startCloudflareTunnel(generation: cfGen, endpoint: endpoint)]

        case (.active(let endpoint, let ssh, .starting), .cloudflareReady(let cfGen)):
            guard matchesGeneration(cfGen, channel: .cloudflare) else { return [] }
            let previous = state
            let updated = State.active(endpoint: endpoint, ssh: ssh, cloudflare: .active)
            state = updated
            return dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated)

        case (.active(let endpoint, let ssh, let cf), .cloudflareFailed(let cfGen)):
            guard (cf == .starting || cf == .active),
                  matchesGeneration(cfGen, channel: .cloudflare) else { return [] }
            let previous = state
            activeCloudflareGeneration = 0
            let updated = State.active(endpoint: endpoint, ssh: ssh, cloudflare: .failed)
            state = updated
            var effects: [Effect] = [.closeCloudflareTunnel]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        case (.active(let endpoint, let ssh, .active), .cloudflareExpired(let cfGen)):
            if let cfGen, !matchesGeneration(cfGen, channel: .cloudflare) {
                return []
            }
            let previous = state
            activeCloudflareGeneration = 0
            let updated = State.active(endpoint: endpoint, ssh: ssh, cloudflare: .expired)
            state = updated
            var effects: [Effect] = [.closeCloudflareTunnel]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        case (.active(let endpoint, let ssh, let cf), .closeCloudflare):
            guard cf == .starting || cf == .active else { return [] }
            let previous = state
            activeCloudflareGeneration = 0
            let updated = State.active(endpoint: endpoint, ssh: ssh, cloudflare: .disabled)
            state = updated
            var effects: [Effect] = [.closeCloudflareTunnel]
            effects.append(contentsOf: dualChannelNotificationEffects(endpoint: endpoint, previousState: previous, newState: updated))
            return effects

        // MARK: Active — Verified Remote 404 / Proxy-Guard Block (Tears Down Both Channels)
        case (.active(let endpoint, _, _), .remoteNotFound404(let gen, let channel)):
            guard matchesGeneration(gen, channel: channel) else { return [] }
            return enterSessionLost(endpoint: endpoint, reason: .http404NotFound)

        case (.active(let endpoint, _, _), .proxyGuardBlockedAssign(let gen, let channel)):
            guard matchesGeneration(gen, channel: channel) else { return [] }
            return enterSessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign)

        default:
            return []
        }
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

    private mutating func enterSessionLost(endpoint: String, reason: ColabTunnelLostReason) -> [Effect] {
        let hadSSH = activeGeneration != 0
        let hadCF = activeCloudflareGeneration != 0
        activeGeneration = 0
        activeCloudflareGeneration = 0
        state = .sessionLost(endpoint: endpoint, reason: reason)
        var effects: [Effect] = []
        if hadSSH { effects.append(.terminateLocalSSHForward) }
        if hadCF { effects.append(.closeCloudflareTunnel) }
        effects.append(.notifySessionLost(endpoint: endpoint, reason: reason))
        return effects
    }

    private mutating func enterLockedClosed() -> [Effect] {
        let hadSSH = activeGeneration != 0
        let hadCF = activeCloudflareGeneration != 0
        state = .lockedClosed
        activeGeneration = 0
        activeCloudflareGeneration = 0
        var effects: [Effect] = []
        if hadCF { effects.append(.closeCloudflareTunnel) }
        if hadSSH { effects.append(.terminateLocalSSHForward) }
        return effects
    }
}
