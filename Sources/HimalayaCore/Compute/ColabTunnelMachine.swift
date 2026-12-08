/// Lifecycle state of an optional Cloudflare public exposure attached to a local SSH tunnel.
public enum ColabCloudflareExposurePhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case disabled
    case starting
    case active
    case expired
}

/// Terminal reason a tunnel entered `.sessionLost`.
public enum ColabTunnelLostReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case http404NotFound
    case reconnectAttemptsExhausted
    case proxyGuardBlockedAssign
}

/// Explicit `Sendable` finite state machine governing local SSH forwarding and optional Cloudflare exposure.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `CombinedColabSpec` and verified by BFS):
/// 1. **Bounded reconnects**: Automatic reconnect attempts are strictly bounded to `1...5`
///    (`maxReconnectAttempts == 5`); the 5th failure transitions directly to `.sessionLost(.reconnectAttemptsExhausted)`.
/// 2. **Fail-fast on 404 / proxy-guard**: HTTP 404 or `proxy_guard.py` assign interception transitions
///    immediately to `.sessionLost` with ZERO further reconnect attempts.
/// 3. **Pre-shutdown lock (`lockedClosed`)**: Calling `.lockForShutdown` from ANY state enters `.lockedClosed`
///    and terminates local tunnel + Cloudflare processes; while `.lockedClosed`, all open/drop/reconnect
///    events are strict no-ops (`[]`) until explicit `.resetForNewSession`.
/// 4. **Cloudflare isolation & independent generation**: Expiring or manually closing Cloudflare exposure shuts down
///    only `cloudflared` and NEVER disconnects the local SSH forwarding tunnel. Cloudflare uses an independent
///    `cfGeneration` (`activeCloudflareGeneration`/`nextCloudflareGeneration`) so SSH reconnect bumps never freeze
///    Cloudflare in `.starting`; initial `.connecting(..., enableCloudflare: true)` preserves `pendingCloudflareEnable`
///    across retries, and `.cloudflareReady`/`.cloudflareFailed` are handled in both `.connected` and `.reconnecting`.
/// 5. **Monotonic generation**: Stale async completions carrying a non-matching SSH or Cloudflare generation are dropped.
public struct ColabTunnelMachine: Sendable, Equatable, Hashable {
    public static let maxReconnectAttempts: Int = 5

    public enum State: Sendable, Equatable, Hashable {
        case disconnected
        case connecting(generation: UInt64, endpoint: String, enableCloudflare: Bool)
        case connected(generation: UInt64, endpoint: String, cloudflare: ColabCloudflareExposurePhase)
        case reconnecting(
            generation: UInt64,
            endpoint: String,
            attempt: Int,
            cloudflare: ColabCloudflareExposurePhase
        )
        case lockedClosed
        case sessionLost(endpoint: String, reason: ColabTunnelLostReason)

        public var activeGeneration: UInt64 {
            switch self {
            case .connecting(let generation, _, _),
                 .connected(let generation, _, _),
                 .reconnecting(let generation, _, _, _):
                return generation
            case .disconnected, .lockedClosed, .sessionLost:
                return 0
            }
        }

        public var endpoint: String? {
            switch self {
            case .connecting(_, let endpoint, _),
                 .connected(_, let endpoint, _),
                 .reconnecting(_, let endpoint, _, _),
                 .sessionLost(let endpoint, _):
                return endpoint
            case .disconnected, .lockedClosed:
                return nil
            }
        }

        public var isConnected: Bool {
            if case .connected = self { return true }
            return false
        }

        public var isReconnecting: Bool {
            if case .reconnecting = self { return true }
            return false
        }

        public var isLockedClosed: Bool {
            self == .lockedClosed
        }

        public var isSessionLost: Bool {
            if case .sessionLost = self { return true }
            return false
        }

        public var reconnectAttempt: Int? {
            if case .reconnecting(_, _, let attempt, _) = self {
                return attempt
            }
            return nil
        }

        public var cloudflarePhase: ColabCloudflareExposurePhase {
            switch self {
            case .connected(_, _, let phase), .reconnecting(_, _, _, let phase):
                return phase
            case .disconnected, .connecting, .lockedClosed, .sessionLost:
                return .disabled
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case open(endpoint: String, enableCloudflare: Bool)
        case connectionEstablished(generation: UInt64)
        case connectionDropped(generation: UInt64)
        case requestManualReconnect
        case reconnectAttemptFailed(generation: UInt64, isHTTP404: Bool)
        case proxyGuardBlockedAssign(generation: UInt64)
        case remoteNotFound404(generation: UInt64)

        case requestCloudflareEnable
        case cloudflareReady(generation: UInt64)
        case cloudflareFailed(generation: UInt64)
        case cloudflareExpired
        case closeCloudflare

        /// Must be called BEFORE issuing remote `colab stop` / `unassign` to prevent reconnect races.
        case lockForShutdown
        /// Releases `.lockedClosed` or `.sessionLost` back to `.disconnected` only when starting a fresh lifecycle.
        case resetForNewSession
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case spawnLocalSSHForward(generation: UInt64, endpoint: String, attempt: Int)
        case terminateLocalSSHForward
        case startCloudflareTunnel(generation: UInt64, endpoint: String)
        case closeCloudflareTunnel
        case notifyTunnelReady(endpoint: String)
        case notifySessionLost(endpoint: String, reason: ColabTunnelLostReason)
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64
    public private(set) var activeCloudflareGeneration: UInt64
    public private(set) var nextCloudflareGeneration: UInt64
    public private(set) var pendingCloudflareEnable: Bool

    public init(
        state: State = .disconnected,
        nextGeneration: UInt64 = 1,
        activeCloudflareGeneration: UInt64 = 0,
        nextCloudflareGeneration: UInt64 = 1,
        pendingCloudflareEnable: Bool = false
    ) {
        self.state = state
        let active = state.activeGeneration
        if active > 0 {
            let minNext = active &+ 1 == 0 ? 1 : active &+ 1
            self.nextGeneration = max(nextGeneration, minNext)
        } else {
            self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        }

        let cfActive = state.cloudflarePhase == .starting || state.cloudflarePhase == .active
        let normalizedNextCF = nextCloudflareGeneration == 0 ? 1 : nextCloudflareGeneration
        if cfActive {
            let resolvedActiveCF = activeCloudflareGeneration == 0 ? 1 : activeCloudflareGeneration
            self.activeCloudflareGeneration = resolvedActiveCF
            let minNextCF = resolvedActiveCF &+ 1 == 0 ? 1 : resolvedActiveCF &+ 1
            self.nextCloudflareGeneration = max(normalizedNextCF, minNextCF)
        } else {
            self.activeCloudflareGeneration = 0
            self.nextCloudflareGeneration = normalizedNextCF
        }

        if case .reconnecting(_, _, _, .disabled) = state {
            self.pendingCloudflareEnable = pendingCloudflareEnable
        } else {
            self.pendingCloudflareEnable = false
        }
    }

    public var activeGeneration: UInt64 { state.activeGeneration }
    public var isLockedClosed: Bool { state.isLockedClosed }
    public var isConnected: Bool { state.isConnected }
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

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        // Explicit shutdown lock supersedes every state and cannot be bypassed.
        if case .lockForShutdown = event {
            return enterLockedClosed()
        }

        // While lockedClosed, ONLY explicit resetForNewSession may leave the lock.
        if state == .lockedClosed {
            if case .resetForNewSession = event {
                state = .disconnected
                activeCloudflareGeneration = 0
                pendingCloudflareEnable = false
            }
            return []
        }

        switch (state, event) {
        case (_, .resetForNewSession):
            let hadProcess = state.activeGeneration != 0
            let hadCF = state.cloudflarePhase == .starting || state.cloudflarePhase == .active
            state = .disconnected
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            var effects: [Effect] = []
            if hadCF { effects.append(.closeCloudflareTunnel) }
            if hadProcess { effects.append(.terminateLocalSSHForward) }
            return effects

        // MARK: Disconnected
        case (.disconnected, .open(let endpoint, let enableCloudflare)):
            let trimmed = Self.trimmedEndpoint(endpoint)
            guard !trimmed.isEmpty else { return [] }
            let gen = allocateGeneration()
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .connecting(generation: gen, endpoint: trimmed, enableCloudflare: enableCloudflare)
            return [.spawnLocalSSHForward(generation: gen, endpoint: trimmed, attempt: 0)]

        // MARK: Connecting
        case (.connecting(let activeGen, let endpoint, let wantsCF), .connectionEstablished(let gen)):
            guard gen == activeGen else { return [] }
            pendingCloudflareEnable = false
            if wantsCF {
                let cfGen = allocateCloudflareGeneration()
                activeCloudflareGeneration = cfGen
                state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .starting)
                return [
                    .notifyTunnelReady(endpoint: endpoint),
                    .startCloudflareTunnel(generation: cfGen, endpoint: endpoint)
                ]
            } else {
                activeCloudflareGeneration = 0
                state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .disabled)
                return [.notifyTunnelReady(endpoint: endpoint)]
            }

        case (.connecting(let activeGen, let endpoint, let wantsCF), .reconnectAttemptFailed(let gen, let isHTTP404)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            if isHTTP404 {
                pendingCloudflareEnable = false
                state = .sessionLost(endpoint: endpoint, reason: .http404NotFound)
                return [
                    .terminateLocalSSHForward,
                    .notifySessionLost(endpoint: endpoint, reason: .http404NotFound)
                ]
            }
            let nextGen = allocateGeneration()
            pendingCloudflareEnable = wantsCF
            state = .reconnecting(generation: nextGen, endpoint: endpoint, attempt: 1, cloudflare: .disabled)
            return [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1)
            ]

        case (.connecting(let activeGen, let endpoint, _), .remoteNotFound404(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .http404NotFound)
            return [
                .terminateLocalSSHForward,
                .notifySessionLost(endpoint: endpoint, reason: .http404NotFound)
            ]

        case (.connecting(let activeGen, let endpoint, _), .proxyGuardBlockedAssign(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign)
            return [
                .terminateLocalSSHForward,
                .notifySessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign)
            ]

        // MARK: Connected
        case (.connected(let activeGen, let endpoint, let cfPhase), .connectionDropped(let gen)):
            guard gen == activeGen else { return [] }
            let nextGen = allocateGeneration()
            // Preserve `activeCloudflareGeneration` so in-flight Cloudflare startup/runtime callbacks remain valid.
            state = .reconnecting(generation: nextGen, endpoint: endpoint, attempt: 1, cloudflare: cfPhase)
            return [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1)
            ]

        case (.connected(_, let endpoint, let cfPhase), .requestManualReconnect):
            let nextGen = allocateGeneration()
            state = .reconnecting(generation: nextGen, endpoint: endpoint, attempt: 1, cloudflare: cfPhase)
            return [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: 1)
            ]

        case (.connected(let activeGen, let endpoint, let cfPhase), .remoteNotFound404(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .http404NotFound)
            var effects: [Effect] = [.terminateLocalSSHForward]
            if cfPhase == .starting || cfPhase == .active {
                effects.append(.closeCloudflareTunnel)
            }
            effects.append(.notifySessionLost(endpoint: endpoint, reason: .http404NotFound))
            return effects

        case (.connected(let activeGen, let endpoint, let cfPhase), .proxyGuardBlockedAssign(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign)
            var effects: [Effect] = [.terminateLocalSSHForward]
            if cfPhase == .starting || cfPhase == .active {
                effects.append(.closeCloudflareTunnel)
            }
            effects.append(.notifySessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign))
            return effects

        case (.connected(let activeGen, let endpoint, let cfPhase), .requestCloudflareEnable):
            guard cfPhase == .disabled || cfPhase == .expired else { return [] }
            let cfGen = allocateCloudflareGeneration()
            activeCloudflareGeneration = cfGen
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .starting)
            return [.startCloudflareTunnel(generation: cfGen, endpoint: endpoint)]

        case (.connected(let activeGen, let endpoint, .starting), .cloudflareReady(let cfGen)):
            guard cfGen == activeCloudflareGeneration, activeCloudflareGeneration != 0 else { return [] }
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .active)
            return []

        case (.connected(let activeGen, let endpoint, let cfPhase), .cloudflareFailed(let cfGen)):
            guard (cfPhase == .starting || cfPhase == .active),
                  cfGen == activeCloudflareGeneration,
                  activeCloudflareGeneration != 0 else { return [] }
            activeCloudflareGeneration = 0
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .disabled)
            return [.closeCloudflareTunnel]

        case (.connected(let activeGen, let endpoint, let cfPhase), .cloudflareExpired):
            guard cfPhase == .starting || cfPhase == .active else { return [] }
            activeCloudflareGeneration = 0
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .expired)
            return [.closeCloudflareTunnel]

        case (.connected(let activeGen, let endpoint, let cfPhase), .closeCloudflare):
            guard cfPhase == .starting || cfPhase == .active else { return [] }
            activeCloudflareGeneration = 0
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .disabled)
            return [.closeCloudflareTunnel]

        // MARK: Reconnecting (bounded 1...5)
        case (.reconnecting(let activeGen, let endpoint, _, let cfPhase), .connectionEstablished(let gen)):
            guard gen == activeGen else { return [] }
            if pendingCloudflareEnable && cfPhase == .disabled {
                pendingCloudflareEnable = false
                let cfGen = allocateCloudflareGeneration()
                activeCloudflareGeneration = cfGen
                state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: .starting)
                return [
                    .notifyTunnelReady(endpoint: endpoint),
                    .startCloudflareTunnel(generation: cfGen, endpoint: endpoint)
                ]
            }
            pendingCloudflareEnable = false
            state = .connected(generation: activeGen, endpoint: endpoint, cloudflare: cfPhase)
            return [.notifyTunnelReady(endpoint: endpoint)]

        case (.reconnecting(let activeGen, let endpoint, let attempt, let cfPhase), .reconnectAttemptFailed(let gen, let isHTTP404)):
            guard gen == activeGen else { return [] }
            if isHTTP404 {
                activeCloudflareGeneration = 0
                pendingCloudflareEnable = false
                state = .sessionLost(endpoint: endpoint, reason: .http404NotFound)
                var effects: [Effect] = [.terminateLocalSSHForward]
                if cfPhase == .starting || cfPhase == .active {
                    effects.append(.closeCloudflareTunnel)
                }
                effects.append(.notifySessionLost(endpoint: endpoint, reason: .http404NotFound))
                return effects
            }
            if attempt >= Self.maxReconnectAttempts {
                activeCloudflareGeneration = 0
                pendingCloudflareEnable = false
                state = .sessionLost(endpoint: endpoint, reason: .reconnectAttemptsExhausted)
                var effects: [Effect] = [.terminateLocalSSHForward]
                if cfPhase == .starting || cfPhase == .active {
                    effects.append(.closeCloudflareTunnel)
                }
                effects.append(.notifySessionLost(endpoint: endpoint, reason: .reconnectAttemptsExhausted))
                return effects
            }
            let nextGen = allocateGeneration()
            let nextAttempt = attempt + 1
            // Preserve both `activeCloudflareGeneration` and `pendingCloudflareEnable` across SSH retries.
            state = .reconnecting(generation: nextGen, endpoint: endpoint, attempt: nextAttempt, cloudflare: cfPhase)
            return [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: nextGen, endpoint: endpoint, attempt: nextAttempt)
            ]

        case (.reconnecting(let activeGen, let endpoint, _, let cfPhase), .remoteNotFound404(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .http404NotFound)
            var effects: [Effect] = [.terminateLocalSSHForward]
            if cfPhase == .starting || cfPhase == .active {
                effects.append(.closeCloudflareTunnel)
            }
            effects.append(.notifySessionLost(endpoint: endpoint, reason: .http404NotFound))
            return effects

        case (.reconnecting(let activeGen, let endpoint, _, let cfPhase), .proxyGuardBlockedAssign(let gen)):
            guard gen == activeGen else { return [] }
            activeCloudflareGeneration = 0
            pendingCloudflareEnable = false
            state = .sessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign)
            var effects: [Effect] = [.terminateLocalSSHForward]
            if cfPhase == .starting || cfPhase == .active {
                effects.append(.closeCloudflareTunnel)
            }
            effects.append(.notifySessionLost(endpoint: endpoint, reason: .proxyGuardBlockedAssign))
            return effects

        case (.reconnecting(let activeGen, let endpoint, let attempt, .starting), .cloudflareReady(let cfGen)):
            guard cfGen == activeCloudflareGeneration, activeCloudflareGeneration != 0 else { return [] }
            state = .reconnecting(generation: activeGen, endpoint: endpoint, attempt: attempt, cloudflare: .active)
            return []

        case (.reconnecting(let activeGen, let endpoint, let attempt, let cfPhase), .cloudflareFailed(let cfGen)):
            guard (cfPhase == .starting || cfPhase == .active),
                  cfGen == activeCloudflareGeneration,
                  activeCloudflareGeneration != 0 else { return [] }
            activeCloudflareGeneration = 0
            state = .reconnecting(generation: activeGen, endpoint: endpoint, attempt: attempt, cloudflare: .disabled)
            return [.closeCloudflareTunnel]

        case (.reconnecting(let activeGen, let endpoint, let attempt, let cfPhase), .cloudflareExpired):
            guard cfPhase == .starting || cfPhase == .active else { return [] }
            activeCloudflareGeneration = 0
            state = .reconnecting(generation: activeGen, endpoint: endpoint, attempt: attempt, cloudflare: .expired)
            return [.closeCloudflareTunnel]

        case (.reconnecting(let activeGen, let endpoint, let attempt, let cfPhase), .closeCloudflare):
            pendingCloudflareEnable = false
            guard cfPhase == .starting || cfPhase == .active else { return [] }
            activeCloudflareGeneration = 0
            state = .reconnecting(generation: activeGen, endpoint: endpoint, attempt: attempt, cloudflare: .disabled)
            return [.closeCloudflareTunnel]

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

    private mutating func enterLockedClosed() -> [Effect] {
        let hadProcess = state.activeGeneration != 0
        let hadCF = state.cloudflarePhase == .starting || state.cloudflarePhase == .active
        state = .lockedClosed
        activeCloudflareGeneration = 0
        pendingCloudflareEnable = false
        var effects: [Effect] = []
        if hadCF { effects.append(.closeCloudflareTunnel) }
        if hadProcess { effects.append(.terminateLocalSSHForward) }
        return effects
    }
}
