/// Raw un-reduced outcome of the direct IPv4 baseline check inside an active leak audit.
public enum DirectBaselineProbeOutcome: Codable, Sendable, Equatable, Hashable {
    case resolved(maskedIP: String, countryCode: String?, matchesProxyIP: Bool)
    case unavailable(reason: String)
}

/// Raw un-reduced outcome of the direct IPv6 bypass probe inside an active leak audit.
public enum DirectIPv6ProbeOutcome: Codable, Sendable, Equatable, Hashable {
    /// Transport confirmed direct IPv6 is unreachable / blocked (no timeout or HTTP server error).
    case confirmedBlocked
    /// Direct IPv6 request succeeded and returned a global IPv6 address.
    case escaped(maskedIPv6: String)
    /// Request timed out, returned HTTP 4xx/5xx, or hit an ambiguous network error (NEVER green).
    case failedOrTimedOut(reason: String)
}

/// Complete raw truth payload produced by an active leak audit run before fail-closed FSM reduction.
public struct ActiveLeakAuditTruthInput: Codable, Sendable, Equatable, Hashable {
    public let routingMode: ProxyRoutingMode
    public let localProxyReachable: Bool
    public let proxyEgressCountryCode: String?
    public let proxyEgressResolved: Bool
    public let hasLocalGlobalIPv6: Bool
    public let hasActiveTunnelInterface: Bool
    public let directBaseline: DirectBaselineProbeOutcome
    public let directIPv6: DirectIPv6ProbeOutcome

    private enum CodingKeys: String, CodingKey {
        case routingMode
        case localProxyReachable
        case proxyEgressCountryCode
        case proxyEgressResolved
        case hasLocalGlobalIPv6
        case hasActiveTunnelInterface
        case directBaseline
        case directIPv6
    }

    public init(
        routingMode: ProxyRoutingMode,
        localProxyReachable: Bool,
        proxyEgressCountryCode: String?,
        proxyEgressResolved: Bool,
        hasLocalGlobalIPv6: Bool,
        hasActiveTunnelInterface: Bool = false,
        directBaseline: DirectBaselineProbeOutcome,
        directIPv6: DirectIPv6ProbeOutcome
    ) {
        self.routingMode = routingMode
        self.localProxyReachable = localProxyReachable
        self.proxyEgressCountryCode = proxyEgressCountryCode
        self.proxyEgressResolved = proxyEgressResolved
        self.hasLocalGlobalIPv6 = hasLocalGlobalIPv6
        self.hasActiveTunnelInterface = hasActiveTunnelInterface
        self.directBaseline = directBaseline
        self.directIPv6 = directIPv6
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.routingMode = try c.decode(ProxyRoutingMode.self, forKey: .routingMode)
        self.localProxyReachable = try c.decode(Bool.self, forKey: .localProxyReachable)
        self.proxyEgressCountryCode = try c.decodeIfPresent(String.self, forKey: .proxyEgressCountryCode)
        self.proxyEgressResolved = try c.decode(Bool.self, forKey: .proxyEgressResolved)
        self.hasLocalGlobalIPv6 = try c.decode(Bool.self, forKey: .hasLocalGlobalIPv6)
        self.hasActiveTunnelInterface = try c.decodeIfPresent(Bool.self, forKey: .hasActiveTunnelInterface) ?? false
        self.directBaseline = try c.decode(DirectBaselineProbeOutcome.self, forKey: .directBaseline)
        self.directIPv6 = try c.decode(DirectIPv6ProbeOutcome.self, forKey: .directIPv6)
    }
}

/// Immutable leak posture snapshot emitted by `LeakAuditTruthMachine`.
public struct LeakAuditSnapshot: Codable, Sendable, Equatable, Hashable {
    public let dualPath: DualPathLeakStatus
    public let ipv6: IPv6LeakStatus
    public let policy: ProxyPolicyCheckSnapshot?
    public let directMaskedIP: String?

    public init(
        dualPath: DualPathLeakStatus = .untested,
        ipv6: IPv6LeakStatus = .untested,
        policy: ProxyPolicyCheckSnapshot? = nil,
        directMaskedIP: String? = nil
    ) {
        self.dualPath = dualPath
        self.ipv6 = ipv6
        self.policy = policy
        self.directMaskedIP = directMaskedIP
    }

    public static let initial = LeakAuditSnapshot()

    public var isDualPathGreen: Bool {
        dualPath.isVerifiedIsolated
    }

    public var isIPv6Green: Bool {
        ipv6.isVerifiedClean
    }

    public var isPolicyGreen: Bool {
        policy?.isAllPassed ?? false
    }

    /// True only when active dual-path isolation, active IPv6 protection, and local policy all pass.
    public var isAllGreen: Bool {
        isDualPathGreen && isIPv6Green && isPolicyGreen
    }
}

/// Explicit pure `Sendable` FSM enforcing anti-false-green invariants for Dual-Path & IPv6 leak audits (C1, C2, C6).
///
/// Formal invariants (enforced identically across `.externalProxy` and `.direct` bypass-router/TUN modes):
/// 1. `C1DualPathFailClosed`: When `directBaseline == .unavailable` or `proxyEgressResolved == false`,
///    `dualPath` NEVER becomes `.isolated` (always `.inconclusive`).
/// 2. `C2IPv6FailClosed`: When `directIPv6 == .failedOrTimedOut` or audit fails, `ipv6` NEVER becomes
///    `.verifiedClean` (preserves `.localInterfaceExposed` when local NIC has global IPv6, else `.inconclusive`).
/// 3. `PassiveNeverFabricatesGreen`: Passive NIC sweeps NEVER transition `ipv6` to `.verifiedClean`
///    (emit `.passiveNoLocalIPv6` or `.localInterfaceExposed`) and NEVER transition `dualPath` to
///    `.isolated` or `.gatewayManaged`, while preserving active verdicts and `policy` across both
///    `.externalProxy` and `.direct` modes.
/// 4. `TransparentTunnelTakeoverDistinction`: When `matchesProxyIP == true`, an active kernel TUN
///    interface (`hasActiveTunnelInterface`) or transparent gateway mode (`.direct`) with a verified
///    non-restricted overseas exit emits `.gatewayManaged(country:)` (never false-positive `.leaked`,
///    never false-green `.isolated`). Restricted/unknown regions or non-TUN `.externalProxy` still
///    fail closed as `.leaked`.
/// 4. `C6ConfigChangeAtomicClear`: `.proxyConfigChanged` atomically resets `dualPath == .untested`,
///    `ipv6 == .untested`, `policy == nil`, `directMaskedIP == nil`, and prevents in-flight runs from landing stale verdicts.
/// 5. `MonotonicGenerationIsolation`: Stale `auditCompleted` / `auditFailed` / `cancelSettled` callbacks are strictly ignored.
public struct LeakAuditTruthMachine: Codable, Sendable, Equatable, Hashable {
    public enum Phase: Codable, Sendable, Equatable, Hashable {
        case idle
        case auditing(generation: UInt64, routingMode: ProxyRoutingMode)
        case canceling(generation: UInt64, invalidatedByConfigChange: Bool)

        public var activeGeneration: UInt64 {
            switch self {
            case .idle:
                return 0
            case .auditing(let gen, _), .canceling(let gen, _):
                return gen
            }
        }

        public var isBusy: Bool {
            switch self {
            case .idle: return false
            case .auditing, .canceling: return true
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case passiveObserved(
            routingMode: ProxyRoutingMode,
            localProxyReachable: Bool,
            hasGlobalIPv6: Bool,
            egressCountryCode: String?,
            policy: ProxyPolicyCheckSnapshot?
        )
        case startAudit(routingMode: ProxyRoutingMode)
        case auditCompleted(generation: UInt64, input: ActiveLeakAuditTruthInput)
        case auditFailed(generation: UInt64, reason: String, hasLocalGlobalIPv6: Bool)
        case requestCancel
        case cancelSettled(generation: UInt64)
        case proxyConfigChanged
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case beginAudit(generation: UInt64, routingMode: ProxyRoutingMode)
        case cancelAudit(generation: UInt64)
        case publishSnapshot(LeakAuditSnapshot)
        case publishCancelled(generation: UInt64)
    }

    public private(set) var phase: Phase
    public private(set) var snapshot: LeakAuditSnapshot
    public private(set) var nextGeneration: UInt64

    public init(
        phase: Phase = .idle,
        snapshot: LeakAuditSnapshot = .initial,
        nextGeneration: UInt64 = 1
    ) {
        self.phase = phase
        self.snapshot = snapshot
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    public var activeGeneration: UInt64 { phase.activeGeneration }
    public var displayGeneration: UInt64 {
        let active = phase.activeGeneration
        if active > 0 { return active }
        return nextGeneration > 1 ? (nextGeneration - 1) : 0
    }
    public var isBusy: Bool { phase.isBusy }
    public var isAuditing: Bool {
        if case .auditing = phase { return true }
        return false
    }
    public var isCanceling: Bool {
        if case .canceling = phase { return true }
        return false
    }

    /// Pure fail-closed reduction from raw active leak audit probes to `DualPathLeakStatus` + `IPv6LeakStatus`.
    public static func reduceTruth(
        input: ActiveLeakAuditTruthInput,
        currentIPv6: IPv6LeakStatus
    ) -> (dualPath: DualPathLeakStatus, ipv6: IPv6LeakStatus, directMaskedIP: String?) {
        if input.routingMode == .externalProxy && !input.localProxyReachable {
            return (.inconclusive("Local proxy unreachable"), .unavailable, nil)
        }

        let directMasked: String? = {
            if case .resolved(let maskedIP, _, _) = input.directBaseline {
                return maskedIP
            }
            return nil
        }()

        let dualPath: DualPathLeakStatus
        if !input.proxyEgressResolved {
            dualPath = .inconclusive(
                input.routingMode == .direct
                    ? "Overseas egress lookup failed"
                    : "Proxy egress lookup failed"
            )
        } else {
            switch input.directBaseline {
            case .unavailable(let reason):
                dualPath = .inconclusive(reason)
            case .resolved(let maskedIP, let directCountry, let matchesProxyIP):
                if matchesProxyIP {
                    let normalizedProxyCountry = ProxyEgressRegionPolicy.normalizedCountryCode(input.proxyEgressCountryCode)
                    let normalizedDirectCountry = ProxyEgressRegionPolicy.normalizedCountryCode(directCountry)
                    let sharedCountry = normalizedProxyCountry ?? normalizedDirectCountry
                    let eitherRestricted = ProxyEgressRegionPolicy.isRestricted(normalizedProxyCountry)
                        || ProxyEgressRegionPolicy.isRestricted(normalizedDirectCountry)
                    let isTransparentTakeover = (input.hasActiveTunnelInterface || input.routingMode == .direct)
                        && sharedCountry != nil
                        && !eitherRestricted
                    if isTransparentTakeover {
                        dualPath = .gatewayManaged(country: sharedCountry)
                    } else {
                        dualPath = .leaked(sharedMaskedIP: maskedIP)
                    }
                } else {
                    dualPath = .isolated(
                        proxyCountry: input.proxyEgressCountryCode,
                        directCountry: directCountry
                    )
                }
            }
        }

        let ipv6: IPv6LeakStatus
        switch input.directIPv6 {
        case .escaped(let maskedIPv6):
            ipv6 = .leaked(maskedIPv6: maskedIPv6)
        case .confirmedBlocked:
            ipv6 = .verifiedClean
        case .failedOrTimedOut(let reason):
            if input.hasLocalGlobalIPv6 || currentIPv6 == .localInterfaceExposed {
                ipv6 = .localInterfaceExposed
            } else {
                ipv6 = .inconclusive(reason)
            }
        }

        return (dualPath, ipv6, directMasked)
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            phase = .idle
            snapshot = .initial
            return [.publishSnapshot(snapshot)]

        case .passiveObserved(let routingMode, let localProxyReachable, let hasGlobalIPv6, _, let policy):
            let nextPolicy: ProxyPolicyCheckSnapshot? = policy

            // Preserve active dual-path measurements across both `.externalProxy` and `.direct` modes;
            // passive sweeps never fabricate `.isolated` or `.gatewayManaged` from `.untested`.
            let nextDualPath: DualPathLeakStatus = snapshot.dualPath

            let nextIPv6: IPv6LeakStatus = {
                // Never allow a passive sweep to mask an active confirmed IPv6 leak.
                if snapshot.ipv6.isLeaked {
                    return snapshot.ipv6
                }
                if routingMode == .externalProxy && !localProxyReachable {
                    return .unavailable
                }
                if hasGlobalIPv6 {
                    return .localInterfaceExposed
                }
                if snapshot.ipv6 == .verifiedClean {
                    return .verifiedClean
                }
                return .passiveNoLocalIPv6
            }()

            snapshot = LeakAuditSnapshot(
                dualPath: nextDualPath,
                ipv6: nextIPv6,
                policy: nextPolicy,
                directMaskedIP: snapshot.directMaskedIP
            )
            return [.publishSnapshot(snapshot)]

        case .startAudit(let routingMode):
            guard !phase.isBusy else {
                return [.none]
            }
            let gen = allocateGeneration()
            phase = .auditing(generation: gen, routingMode: routingMode)
            return [.beginAudit(generation: gen, routingMode: routingMode)]

        case .auditCompleted(let gen, let input):
            guard case .auditing(let activeGen, _) = phase,
                  gen == activeGen
            else {
                return [.none]
            }
            let reduced = Self.reduceTruth(input: input, currentIPv6: snapshot.ipv6)
            snapshot = LeakAuditSnapshot(
                dualPath: reduced.dualPath,
                ipv6: reduced.ipv6,
                policy: snapshot.policy,
                directMaskedIP: reduced.directMaskedIP
            )
            phase = .idle
            return [.publishSnapshot(snapshot)]

        case .auditFailed(let gen, let reason, let hasLocalGlobalIPv6):
            guard case .auditing(let activeGen, _) = phase,
                  gen == activeGen
            else {
                return [.none]
            }
            let nextDual: DualPathLeakStatus = snapshot.dualPath.isLeaked ? snapshot.dualPath : .inconclusive(reason)
            let nextV6: IPv6LeakStatus = {
                if snapshot.ipv6.isLeaked {
                    return snapshot.ipv6
                }
                if hasLocalGlobalIPv6 || snapshot.ipv6 == .localInterfaceExposed {
                    return .localInterfaceExposed
                }
                return .inconclusive(reason)
            }()
            snapshot = LeakAuditSnapshot(
                dualPath: nextDual,
                ipv6: nextV6,
                policy: snapshot.policy,
                directMaskedIP: nil
            )
            phase = .idle
            return [.publishSnapshot(snapshot)]

        case .requestCancel:
            guard case .auditing(let activeGen, _) = phase else {
                return [.none]
            }
            phase = .canceling(generation: activeGen, invalidatedByConfigChange: false)
            return [.cancelAudit(generation: activeGen)]

        case .cancelSettled(let gen):
            guard case .canceling(let activeGen, _) = phase,
                  gen == activeGen
            else {
                return [.none]
            }
            phase = .idle
            return [.publishCancelled(generation: activeGen)]

        case .proxyConfigChanged:
            // C6: Atomically clear all prior leak/policy conclusions immediately on proxy config switch.
            snapshot = .initial
            switch phase {
            case .idle:
                return [.publishSnapshot(snapshot)]
            case .auditing(let activeGen, _):
                phase = .canceling(generation: activeGen, invalidatedByConfigChange: true)
                return [.cancelAudit(generation: activeGen), .publishSnapshot(snapshot)]
            case .canceling(let activeGen, _):
                phase = .canceling(generation: activeGen, invalidatedByConfigChange: true)
                return [.publishSnapshot(snapshot)]
            }
        }
    }

    private mutating func allocateGeneration() -> UInt64 {
        let allocated = nextGeneration == 0 ? 1 : nextGeneration
        nextGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}
