public enum ColabTunnelChannel: String, Sendable, Equatable, Hashable, Codable, CaseIterable { case ssh, cloudflare }

public enum ColabSSHChannelPhase: Sendable, Equatable, Hashable {
    case disabled, connecting, connected, reconnecting(attempt: Int), failed

    public var isConnected: Bool { self == .connected }
    public var isInFlight: Bool { switch self { case .connecting, .reconnecting: true; default: false } }
    public var isReconnecting: Bool { if case .reconnecting = self { true } else { false } }
    public var reconnectAttempt: Int? { if case .reconnecting(let a) = self { a } else { nil } }
}

public enum ColabCloudflareExposurePhase: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case disabled, starting, active, failed, expired
    public var isActive: Bool { self == .active }
    public var isInFlight: Bool { self == .starting }
}

public enum ColabTunnelLostReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case http404NotFound, reconnectAttemptsExhausted, proxyGuardBlockedAssign
}

/// Explicit `Sendable` dual-channel FSM governing independent Local SSH forwarding and Cloudflare Tunnel exposure.
public struct ColabTunnelMachine: Sendable, Equatable, Hashable {
    public static let maxReconnectAttempts: Int = 5
    /// Fast exponential backoff delays (seconds) for attempts 1...5: 1s, 2s, 4s, 8s, 15s.
    public static let fastReconnectBackoffSeconds: [Double] = [1.0, 2.0, 4.0, 8.0, 15.0]
    /// Low-frequency background self-healing backoff delays (seconds) after fast attempts exhaust: 30s -> 60s cap.
    public static let backgroundReconnectBackoffSeconds: [Double] = [30.0, 60.0]

    public static func fastReconnectDelaySeconds(forAttempt attempt: Int) -> Double {
        guard attempt >= 1 else { return 0.0 }
        let index = min(attempt - 1, fastReconnectBackoffSeconds.count - 1)
        return fastReconnectBackoffSeconds[index]
    }

    public static func backgroundReconnectDelaySeconds(forAttempt attempt: Int) -> Double {
        let index = min(max(attempt - 1, 0), backgroundReconnectBackoffSeconds.count - 1)
        return backgroundReconnectBackoffSeconds[index]
    }

    public enum State: Sendable, Equatable, Hashable {
        case disconnected
        case active(endpoint: String, ssh: ColabSSHChannelPhase, cloudflare: ColabCloudflareExposurePhase)
        case lockedClosed
        case sessionLost(endpoint: String, reason: ColabTunnelLostReason)

        public var endpoint: String? { switch self { case .active(let ep, _, _), .sessionLost(let ep, _): ep; case .disconnected, .lockedClosed: nil } }
        public var sshPhase: ColabSSHChannelPhase { if case .active(_, let ssh, _) = self { ssh } else { .disabled } }
        public var cloudflarePhase: ColabCloudflareExposurePhase { if case .active(_, _, let cf) = self { cf } else { .disabled } }
        public var isSSHConnected: Bool { sshPhase == .connected }
        public var isConnected: Bool { isSSHConnected }
        public var isCloudflareActive: Bool { cloudflarePhase == .active }
        public var isAnyChannelUsable: Bool { isSSHConnected || isCloudflareActive }
        public var isAnyChannelInFlight: Bool { sshPhase.isInFlight || cloudflarePhase.isInFlight }
        public var areAllChannelsUnavailable: Bool { if case .active = self { !isAnyChannelUsable && !isAnyChannelInFlight } else { false } }
        public var isReconnecting: Bool { sshPhase.isReconnecting }
        public var isLockedClosed: Bool { self == .lockedClosed }
        public var isSessionLost: Bool { if case .sessionLost = self { true } else { false } }
        public var allowsAutoReconnect: Bool { if case .active(_, let ssh, _) = self { ssh != .disabled } else { false } }
        public var reconnectAttempt: Int? { sshPhase.reconnectAttempt }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case open(endpoint: String, enableSSH: Bool = true, enableCloudflare: Bool)
        case connectionEstablished(generation: UInt64), connectionDropped(generation: UInt64)
        case requestManualReconnect, forceReconnectNow, networkBecameAvailable, backgroundReconnectTick
        case reconnectAttemptFailed(generation: UInt64, isHTTP404: Bool)
        case sshFailed(generation: UInt64), closeSSH
        case proxyGuardBlockedAssign(generation: UInt64, channel: ColabTunnelChannel = .ssh)
        case remoteNotFound404(generation: UInt64, channel: ColabTunnelChannel = .ssh)
        case requestCloudflareEnable, cloudflareReady(generation: UInt64), cloudflareFailed(generation: UInt64)
        case cloudflareExpired(generation: UInt64? = nil), closeCloudflare
        case detachLocalOnly, suspendForShuttle, lockForShutdown, resetForNewSession
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case spawnLocalSSHForward(generation: UInt64, endpoint: String, attempt: Int), terminateLocalSSHForward
        case startCloudflareTunnel(generation: UInt64, endpoint: String), closeCloudflareTunnel
        case scheduleBackgroundReconnect(endpoint: String, attempt: Int, delaySeconds: Double), cancelBackgroundReconnect
        case notifyTunnelReady(endpoint: String), notifyAllChannelsRecovering(endpoint: String)
        case notifyAllChannelsUnavailable(endpoint: String)
        case notifySessionLost(endpoint: String, reason: ColabTunnelLostReason)
    }

    public private(set) var state: State
    public private(set) var activeGeneration: UInt64
    public private(set) var nextGeneration: UInt64
    public private(set) var activeCloudflareGeneration: UInt64
    public private(set) var nextCloudflareGeneration: UInt64
    /// Tracks background self-healing tier (0 = inactive, 1 = 30s, 2 = 60s cap).
    public private(set) var backgroundReconnectAttempt: Int

    public init(
        state: State = .disconnected,
        activeGeneration: UInt64 = 0,
        nextGeneration: UInt64 = 1,
        activeCloudflareGeneration: UInt64 = 0,
        nextCloudflareGeneration: UInt64 = 1,
        backgroundReconnectAttempt: Int = 0
    ) {
        let sanitized: State
        if case .active(let ep, .reconnecting(let attempt), let cf) = state {
            sanitized = .active(endpoint: ep, ssh: .reconnecting(attempt: min(max(attempt, 1), Self.maxReconnectAttempts)), cloudflare: cf)
        } else {
            sanitized = state
        }
        self.state = sanitized
        let sshActive = sanitized.sshPhase == .connected || sanitized.sshPhase.isInFlight
        self.activeGeneration = sshActive ? (activeGeneration == 0 ? 1 : activeGeneration) : 0
        self.nextGeneration = nextNonZeroAfter(self.activeGeneration, minimum: nextGeneration)
        let cfActive = sanitized.cloudflarePhase == .starting || sanitized.cloudflarePhase == .active
        self.activeCloudflareGeneration = cfActive ? (activeCloudflareGeneration == 0 ? 1 : activeCloudflareGeneration) : 0
        self.nextCloudflareGeneration = nextNonZeroAfter(self.activeCloudflareGeneration, minimum: nextCloudflareGeneration)
        self.backgroundReconnectAttempt = sanitized.sshPhase == .failed || sanitized.sshPhase.isReconnecting
            ? min(max(backgroundReconnectAttempt, 0), Self.backgroundReconnectBackoffSeconds.count)
            : 0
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
    public var allowsAutoReconnect: Bool { state.allowsAutoReconnect }

    private func matchesGeneration(_ gen: UInt64, channel: ColabTunnelChannel) -> Bool {
        channel == .ssh ? (activeGeneration != 0 && gen == activeGeneration) : (activeCloudflareGeneration != 0 && gen == activeCloudflareGeneration)
    }

    private mutating func updateActive(endpoint: String, ssh: ColabSSHChannelPhase, cloudflare: ColabCloudflareExposurePhase, leadingEffects: [Effect] = [], trailingEffects: [Effect] = []) -> [Effect] {
        let prev = state
        let updated = State.active(endpoint: endpoint, ssh: ssh, cloudflare: cloudflare)
        state = updated
        var effects = leadingEffects
        if !prev.isAnyChannelUsable && updated.isAnyChannelUsable {
            effects.append(.notifyTunnelReady(endpoint: endpoint))
        } else if (prev.isAnyChannelUsable || prev.areAllChannelsUnavailable) && !updated.isAnyChannelUsable && updated.isAnyChannelInFlight {
            effects.append(.notifyAllChannelsRecovering(endpoint: endpoint))
        } else if (prev.isAnyChannelUsable || prev.isAnyChannelInFlight) && !updated.isAnyChannelUsable && !updated.isAnyChannelInFlight {
            effects.append(.notifyAllChannelsUnavailable(endpoint: endpoint))
        }
        effects.append(contentsOf: trailingEffects)
        return effects
    }

    private mutating func teardownAllChannels(to nextState: State, sshFirst: Bool) -> [Effect] {
        let hadSSH = activeGeneration != 0, hadCF = activeCloudflareGeneration != 0
        let hadBackground = backgroundReconnectAttempt > 0
        state = nextState; activeGeneration = 0; activeCloudflareGeneration = 0; backgroundReconnectAttempt = 0
        var effects: [Effect] = []
        if hadBackground { effects.append(.cancelBackgroundReconnect) }
        if sshFirst {
            if hadSSH { effects.append(.terminateLocalSSHForward) }
            if hadCF { effects.append(.closeCloudflareTunnel) }
        } else {
            if hadCF { effects.append(.closeCloudflareTunnel) }
            if hadSSH { effects.append(.terminateLocalSSHForward) }
        }
        return effects
    }

    private mutating func enterSessionLost(endpoint: String, reason: ColabTunnelLostReason) -> [Effect] {
        teardownAllChannels(to: .sessionLost(endpoint: endpoint, reason: reason), sshFirst: true) + [.notifySessionLost(endpoint: endpoint, reason: reason)]
    }

    private mutating func triggerImmediateSSHReconnect(endpoint ep: String, ssh: ColabSSHChannelPhase, cf: ColabCloudflareExposurePhase, useReconnectingAttemptOneOnFailed: Bool) -> [Effect] {
        let hadBackground = backgroundReconnectAttempt > 0
        backgroundReconnectAttempt = 0
        let g = allocateNonZeroGeneration(&nextGeneration); activeGeneration = g
        var leading: [Effect] = hadBackground ? [.cancelBackgroundReconnect] : []
        switch ssh {
        case .disabled:
            leading.append(.spawnLocalSSHForward(generation: g, endpoint: ep, attempt: 0))
            return updateActive(endpoint: ep, ssh: .connecting, cloudflare: cf, leadingEffects: leading)
        case .failed:
            if useReconnectingAttemptOneOnFailed {
                leading.append(.spawnLocalSSHForward(generation: g, endpoint: ep, attempt: 1))
                return updateActive(endpoint: ep, ssh: .reconnecting(attempt: 1), cloudflare: cf, leadingEffects: leading)
            }
            leading.append(.spawnLocalSSHForward(generation: g, endpoint: ep, attempt: 0))
            return updateActive(endpoint: ep, ssh: .connecting, cloudflare: cf, leadingEffects: leading)
        case .connecting, .connected, .reconnecting:
            leading.append(.terminateLocalSSHForward)
            leading.append(.spawnLocalSSHForward(generation: g, endpoint: ep, attempt: 1))
            return updateActive(endpoint: ep, ssh: .reconnecting(attempt: 1), cloudflare: cf, leadingEffects: leading)
        }
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        if case .lockForShutdown = event { return teardownAllChannels(to: .lockedClosed, sshFirst: false) }
        if case .suspendForShuttle = event {
            // Non-destructive shuttle park/handoff: terminates local SSH & cancels background reconnect ONLY,
            // NEVER closes remote Cloudflare tunnel, and locks closed until explicit `.resetForNewSession`.
            let hadSSH = activeGeneration != 0
            let hadBackground = backgroundReconnectAttempt > 0
            state = .lockedClosed; activeGeneration = 0; activeCloudflareGeneration = 0; backgroundReconnectAttempt = 0
            var effects: [Effect] = []
            if hadBackground { effects.append(.cancelBackgroundReconnect) }
            if hadSSH { effects.append(.terminateLocalSSHForward) }
            return effects
        }
        if case .detachLocalOnly = event {
            // Safe app-termination detach: closes local SSH forward only, NEVER tears down remote Cloudflare tunnel.
            let hadSSH = activeGeneration != 0
            let hadBackground = backgroundReconnectAttempt > 0
            state = .disconnected; activeGeneration = 0; activeCloudflareGeneration = 0; backgroundReconnectAttempt = 0
            var effects: [Effect] = []
            if hadBackground { effects.append(.cancelBackgroundReconnect) }
            if hadSSH { effects.append(.terminateLocalSSHForward) }
            return effects
        }
        if state == .lockedClosed {
            if case .resetForNewSession = event {
                state = .disconnected; activeGeneration = 0; activeCloudflareGeneration = 0; backgroundReconnectAttempt = 0
            }
            return []
        }

        switch (state, event) {
        case (_, .resetForNewSession):
            return teardownAllChannels(to: .disconnected, sshFirst: false)

        case (.disconnected, .open(let ep, let enSSH, let enCF)), (.active, .open(let ep, let enSSH, let enCF)):
            let trimmed = trimWhitespace(ep)
            guard !trimmed.isEmpty, (enSSH || enCF) else { return [] }
            var effects: [Effect] = []
            if backgroundReconnectAttempt > 0 {
                backgroundReconnectAttempt = 0
                effects.append(.cancelBackgroundReconnect)
            }
            if activeCloudflareGeneration != 0 { effects.append(.closeCloudflareTunnel) }
            if activeGeneration != 0 { effects.append(.terminateLocalSSHForward) }
            let sshPhase: ColabSSHChannelPhase
            if enSSH {
                let g = allocateNonZeroGeneration(&nextGeneration); activeGeneration = g; sshPhase = .connecting
                effects.append(.spawnLocalSSHForward(generation: g, endpoint: trimmed, attempt: 0))
            } else { activeGeneration = 0; sshPhase = .disabled }
            let cfPhase: ColabCloudflareExposurePhase
            if enCF {
                let g = allocateNonZeroGeneration(&nextCloudflareGeneration); activeCloudflareGeneration = g; cfPhase = .starting
                effects.append(.startCloudflareTunnel(generation: g, endpoint: trimmed))
            } else { activeCloudflareGeneration = 0; cfPhase = .disabled }
            state = .active(endpoint: trimmed, ssh: sshPhase, cloudflare: cfPhase)
            return effects

        case (.active(let ep, let ssh, let cf), .connectionEstablished(let gen)):
            guard ssh.isInFlight, matchesGeneration(gen, channel: .ssh) else { return [] }
            let hadBackground = backgroundReconnectAttempt > 0
            backgroundReconnectAttempt = 0
            return updateActive(endpoint: ep, ssh: .connected, cloudflare: cf, leadingEffects: hadBackground ? [.cancelBackgroundReconnect] : [])

        case (.active(let ep, .connected, let cf), .connectionDropped(let gen)):
            guard matchesGeneration(gen, channel: .ssh) else { return [] }
            backgroundReconnectAttempt = 0
            let g = allocateNonZeroGeneration(&nextGeneration); activeGeneration = g
            return updateActive(endpoint: ep, ssh: .reconnecting(attempt: 1), cloudflare: cf, leadingEffects: [.terminateLocalSSHForward, .spawnLocalSSHForward(generation: g, endpoint: ep, attempt: 1)])

        case (.active(let ep, let ssh, let cf), .requestManualReconnect):
            return triggerImmediateSSHReconnect(endpoint: ep, ssh: ssh, cf: cf, useReconnectingAttemptOneOnFailed: false)

        case (.active(let ep, let ssh, let cf), .forceReconnectNow):
            return triggerImmediateSSHReconnect(endpoint: ep, ssh: ssh, cf: cf, useReconnectingAttemptOneOnFailed: true)

        case (.active(let ep, let ssh, let cf), .networkBecameAvailable):
            guard ssh != .disabled else { return [] }
            return triggerImmediateSSHReconnect(endpoint: ep, ssh: ssh, cf: cf, useReconnectingAttemptOneOnFailed: true)

        case (.active(let ep, .failed, let cf), .backgroundReconnectTick):
            let g = allocateNonZeroGeneration(&nextGeneration); activeGeneration = g
            return updateActive(
                endpoint: ep,
                ssh: .reconnecting(attempt: Self.maxReconnectAttempts),
                cloudflare: cf,
                leadingEffects: [.spawnLocalSSHForward(generation: g, endpoint: ep, attempt: Self.maxReconnectAttempts)]
            )

        case (.active(let ep, let ssh, let cf), .reconnectAttemptFailed(let gen, let isHTTP404)):
            guard ssh.isInFlight, matchesGeneration(gen, channel: .ssh) else { return [] }
            if isHTTP404 { return enterSessionLost(endpoint: ep, reason: .http404NotFound) }
            let nextAttempt: Int
            if case .reconnecting(let attempt) = ssh {
                if attempt >= Self.maxReconnectAttempts {
                    activeGeneration = 0
                    backgroundReconnectAttempt = min(backgroundReconnectAttempt + 1, Self.backgroundReconnectBackoffSeconds.count)
                    let delay = Self.backgroundReconnectDelaySeconds(forAttempt: backgroundReconnectAttempt)
                    return updateActive(
                        endpoint: ep,
                        ssh: .failed,
                        cloudflare: cf,
                        leadingEffects: [.terminateLocalSSHForward],
                        trailingEffects: [.scheduleBackgroundReconnect(endpoint: ep, attempt: backgroundReconnectAttempt, delaySeconds: delay)]
                    )
                }
                nextAttempt = attempt + 1
            } else { nextAttempt = 1 }
            let g = allocateNonZeroGeneration(&nextGeneration); activeGeneration = g
            return updateActive(endpoint: ep, ssh: .reconnecting(attempt: nextAttempt), cloudflare: cf, leadingEffects: [.terminateLocalSSHForward, .spawnLocalSSHForward(generation: g, endpoint: ep, attempt: nextAttempt)])

        case (.active(let ep, let ssh, let cf), .sshFailed(let gen)):
            guard (ssh == .connected || ssh.isInFlight), matchesGeneration(gen, channel: .ssh) else { return [] }
            activeGeneration = 0
            backgroundReconnectAttempt = min(max(backgroundReconnectAttempt + 1, 1), Self.backgroundReconnectBackoffSeconds.count)
            let delay = Self.backgroundReconnectDelaySeconds(forAttempt: backgroundReconnectAttempt)
            return updateActive(
                endpoint: ep,
                ssh: .failed,
                cloudflare: cf,
                leadingEffects: [.terminateLocalSSHForward],
                trailingEffects: [.scheduleBackgroundReconnect(endpoint: ep, attempt: backgroundReconnectAttempt, delaySeconds: delay)]
            )

        case (.active(let ep, let ssh, let cf), .closeSSH):
            guard ssh == .connected || ssh.isInFlight else { return [] }
            let hadBackground = backgroundReconnectAttempt > 0
            activeGeneration = 0
            backgroundReconnectAttempt = 0
            var leading: [Effect] = hadBackground ? [.cancelBackgroundReconnect] : []
            leading.append(.terminateLocalSSHForward)
            return updateActive(endpoint: ep, ssh: .disabled, cloudflare: cf, leadingEffects: leading)

        case (.active(let ep, let ssh, let cf), .requestCloudflareEnable):
            guard cf == .disabled || cf == .failed || cf == .expired else { return [] }
            let g = allocateNonZeroGeneration(&nextCloudflareGeneration); activeCloudflareGeneration = g
            return updateActive(endpoint: ep, ssh: ssh, cloudflare: .starting, leadingEffects: [.startCloudflareTunnel(generation: g, endpoint: ep)])

        case (.active(let ep, let ssh, .starting), .cloudflareReady(let g)):
            guard matchesGeneration(g, channel: .cloudflare) else { return [] }
            return updateActive(endpoint: ep, ssh: ssh, cloudflare: .active)

        case (.active(let ep, let ssh, let cf), .cloudflareFailed(let g)):
            guard (cf == .starting || cf == .active), matchesGeneration(g, channel: .cloudflare) else { return [] }
            activeCloudflareGeneration = 0
            return updateActive(endpoint: ep, ssh: ssh, cloudflare: .failed, leadingEffects: [.closeCloudflareTunnel])

        case (.active(let ep, let ssh, .active), .cloudflareExpired(let g)):
            if let g, !matchesGeneration(g, channel: .cloudflare) { return [] }
            activeCloudflareGeneration = 0
            return updateActive(endpoint: ep, ssh: ssh, cloudflare: .expired, leadingEffects: [.closeCloudflareTunnel])

        case (.active(let ep, let ssh, let cf), .closeCloudflare):
            guard cf == .starting || cf == .active else { return [] }
            activeCloudflareGeneration = 0
            return updateActive(endpoint: ep, ssh: ssh, cloudflare: .disabled, leadingEffects: [.closeCloudflareTunnel])

        case (.active(let ep, _, _), .remoteNotFound404(let gen, let ch)):
            guard matchesGeneration(gen, channel: ch) else { return [] }
            return enterSessionLost(endpoint: ep, reason: .http404NotFound)

        case (.active(let ep, _, _), .proxyGuardBlockedAssign(let gen, let ch)):
            guard matchesGeneration(gen, channel: ch) else { return [] }
            return enterSessionLost(endpoint: ep, reason: .proxyGuardBlockedAssign)

        default: return []
        }
    }
}
