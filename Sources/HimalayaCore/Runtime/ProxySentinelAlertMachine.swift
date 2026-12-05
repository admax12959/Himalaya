// MARK: - Explicit Menu Bar & Sentinel Alert Finite State Machine

public enum ProxyAlertTriggerKind: String, Codable, Sendable, Equatable, Hashable {
    case manual
    case scheduled
    case networkChange
}

public enum ProxyAlertCause: String, Codable, Sendable, Equatable, Hashable, Identifiable {
    case proxyUnreachable
    case proxyHTTPOnly
    case ipv6Leak
    case dualPathLeak
    case egressBlockedRegion
    case egressRestrictedRegion
    case serviceOutage
    case serviceRestricted
    case highLatency
    case timezoneMismatch

    public var id: String { rawValue }

    public var isLeakCause: Bool {
        switch self {
        case .ipv6Leak, .dualPathLeak, .egressBlockedRegion:
            return true
        case .proxyUnreachable, .proxyHTTPOnly, .egressRestrictedRegion,
             .serviceOutage, .serviceRestricted, .highLatency, .timezoneMismatch:
            return false
        }
    }

    public var isOutageCause: Bool {
        switch self {
        case .proxyUnreachable, .proxyHTTPOnly, .serviceOutage:
            return true
        case .ipv6Leak, .dualPathLeak, .egressBlockedRegion, .egressRestrictedRegion,
             .serviceRestricted, .highLatency, .timezoneMismatch:
            return false
        }
    }
}

public enum MenuBarAlertShortTag: String, Codable, Sendable, Equatable, Hashable {
    case offline
    case leak
}

/// Pure observation input fed into `ProxySentinelAlertMachine` after a sweep or leak check.
public struct ProxySentinelObservation: Codable, Sendable, Equatable, Hashable {
    public let trigger: ProxyAlertTriggerKind
    /// `false` during cold start before any local proxy handshake has been probed (`localReport == nil`).
    public let proxyHealthKnown: Bool
    public let proxyReachable: Bool
    public let proxyHTTPOnly: Bool
    public let ipv6Leaked: Bool
    public let dualPathLeaked: Bool
    public let egressBlockedRegion: Bool
    public let egressRestrictedRegion: Bool
    public let unreachableServiceCount: Int
    public let evaluatedServiceCount: Int
    public let totalServiceCount: Int
    public let restrictedServiceCount: Int
    public let highLatencyServiceCount: Int
    public let timezoneMismatch: Bool
    /// Defaults to `false` so timezone differences stay informational unless explicitly enabled by user.
    public let alertOnTimezoneMismatch: Bool

    public init(
        trigger: ProxyAlertTriggerKind = .scheduled,
        proxyHealthKnown: Bool = false,
        proxyReachable: Bool = true,
        proxyHTTPOnly: Bool = false,
        ipv6Leaked: Bool = false,
        dualPathLeaked: Bool = false,
        egressBlockedRegion: Bool = false,
        egressRestrictedRegion: Bool = false,
        unreachableServiceCount: Int = 0,
        evaluatedServiceCount: Int = 0,
        totalServiceCount: Int = 0,
        restrictedServiceCount: Int = 0,
        highLatencyServiceCount: Int = 0,
        timezoneMismatch: Bool = false,
        alertOnTimezoneMismatch: Bool = false
    ) {
        self.trigger = trigger
        self.proxyHealthKnown = proxyHealthKnown
        self.proxyReachable = proxyReachable
        self.proxyHTTPOnly = proxyHTTPOnly
        self.ipv6Leaked = ipv6Leaked
        self.dualPathLeaked = dualPathLeaked
        self.egressBlockedRegion = egressBlockedRegion
        self.egressRestrictedRegion = egressRestrictedRegion
        self.unreachableServiceCount = max(0, unreachableServiceCount)
        self.evaluatedServiceCount = max(0, evaluatedServiceCount)
        self.totalServiceCount = max(0, totalServiceCount)
        self.restrictedServiceCount = max(0, restrictedServiceCount)
        self.highLatencyServiceCount = max(0, highLatencyServiceCount)
        self.timezoneMismatch = timezoneMismatch
        self.alertOnTimezoneMismatch = alertOnTimezoneMismatch
    }
}

public struct ProxySentinelAlertSnapshot: Codable, Sendable, Equatable, Hashable {
    public let severity: ProxySentinelSeverity
    public let primaryCause: ProxyAlertCause?
    public let activeCauses: [ProxyAlertCause]
    public let menuBarShortTag: MenuBarAlertShortTag?
    public let consecutiveFailureCount: Int
    public let isWakeGraceActive: Bool

    public init(
        severity: ProxySentinelSeverity,
        primaryCause: ProxyAlertCause?,
        activeCauses: [ProxyAlertCause],
        menuBarShortTag: MenuBarAlertShortTag?,
        consecutiveFailureCount: Int,
        isWakeGraceActive: Bool
    ) {
        self.severity = severity
        self.primaryCause = primaryCause
        self.activeCauses = activeCauses
        self.menuBarShortTag = menuBarShortTag
        self.consecutiveFailureCount = consecutiveFailureCount
        self.isWakeGraceActive = isWakeGraceActive
    }

    public static let initial = ProxySentinelAlertSnapshot(
        severity: .neutral,
        primaryCause: nil,
        activeCauses: [],
        menuBarShortTag: nil,
        consecutiveFailureCount: 0,
        isWakeGraceActive: false
    )
}

/// Deterministic explicit FSM governing Menu Bar & Sentinel alert escalation with 2-strike anti-flap
/// debouncing, macOS wake-from-sleep grace suppression with expiry re-evaluation,
/// anti-vacuous-truth cold-start & coverage guards, and monotonic leak/outage tag consistency.
///
/// Invariants:
/// 1. `AntiVacuousColdStartAndCoverage`: `.healthy` is NEVER emitted when `proxyHealthKnown == false`
///    or `evaluatedServiceCount != totalServiceCount` or `totalServiceCount == 0`.
/// 2. `AntiFlapTwoStrikes`: Background scheduled/networkChange outage escalates to `.critical` only after
///    `consecutiveFailureCount >= 2`; manual probes or confirmed leak/blocked-region alerts escalate immediately.
/// 3. `WakeGraceSuppressionAndExpiryReeval`: While `isWakeGraceActive == true`, background transient failures
///    do not trigger `.critical`; on `.wakeGraceExpired`, `lastObservation` is immediately re-evaluated.
/// 4. `LeakOfflineConsistency`: Confirmed hard leaks always take top priority over outage causes so
///    `primaryCause?.isLeakCause == true` and `menuBarShortTag == .leak` stay strictly consistent.
/// 5. `TimezoneInformationalByDefault`: `.timezoneMismatch` never elevates severity unless `alertOnTimezoneMismatch == true`.
/// 6. `FastRecovery`: Any verified full-coverage healthy observation resets `consecutiveFailureCount = 0` and clears `.critical`.
public struct ProxySentinelAlertMachine: Codable, Sendable, Equatable, Hashable {
    public static let scheduledCriticalFailureThreshold: Int = 2

    public enum Event: Sendable, Equatable, Hashable {
        case observed(ProxySentinelObservation)
        case systemWillSleep
        case systemDidWake
        case wakeGraceExpired
        case timezoneAlertSettingChanged(enabled: Bool)
        case reset
    }

    public private(set) var snapshot: ProxySentinelAlertSnapshot
    public private(set) var lastObservation: ProxySentinelObservation?

    public init(
        initialSnapshot: ProxySentinelAlertSnapshot = .initial,
        lastObservation: ProxySentinelObservation? = nil
    ) {
        self.snapshot = initialSnapshot
        self.lastObservation = lastObservation
    }

    /// Returns a bisimulation-equivalent copy with `consecutiveFailureCount` capped for finite BFS verification.
    public func withCappedFailureStreak(_ maxStreak: Int = ProxySentinelAlertMachine.scheduledCriticalFailureThreshold) -> ProxySentinelAlertMachine {
        let capped = min(maxStreak, snapshot.consecutiveFailureCount)
        guard capped != snapshot.consecutiveFailureCount else { return self }
        let cappedSnapshot = ProxySentinelAlertSnapshot(
            severity: snapshot.severity,
            primaryCause: snapshot.primaryCause,
            activeCauses: snapshot.activeCauses,
            menuBarShortTag: snapshot.menuBarShortTag,
            consecutiveFailureCount: capped,
            isWakeGraceActive: snapshot.isWakeGraceActive
        )
        return ProxySentinelAlertMachine(initialSnapshot: cappedSnapshot, lastObservation: lastObservation)
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> ProxySentinelAlertSnapshot {
        switch event {
        case .reset:
            lastObservation = nil
            snapshot = .initial
            return snapshot

        case .systemWillSleep:
            snapshot = ProxySentinelAlertSnapshot(
                severity: snapshot.severity,
                primaryCause: snapshot.primaryCause,
                activeCauses: snapshot.activeCauses,
                menuBarShortTag: snapshot.menuBarShortTag,
                consecutiveFailureCount: 0,
                isWakeGraceActive: true
            )
            return snapshot

        case .systemDidWake:
            snapshot = ProxySentinelAlertSnapshot(
                severity: snapshot.severity,
                primaryCause: snapshot.primaryCause,
                activeCauses: snapshot.activeCauses,
                menuBarShortTag: snapshot.menuBarShortTag,
                consecutiveFailureCount: 0,
                isWakeGraceActive: true
            )
            return snapshot

        case .wakeGraceExpired:
            snapshot = ProxySentinelAlertSnapshot(
                severity: snapshot.severity,
                primaryCause: snapshot.primaryCause,
                activeCauses: snapshot.activeCauses,
                menuBarShortTag: snapshot.menuBarShortTag,
                consecutiveFailureCount: snapshot.consecutiveFailureCount,
                isWakeGraceActive: false
            )
            guard let prev = lastObservation else {
                return snapshot
            }
            return evaluate(prev, preserveFailureStreak: false)

        case .timezoneAlertSettingChanged(let enabled):
            guard let prev = lastObservation else { return snapshot }
            let updated = ProxySentinelObservation(
                trigger: prev.trigger,
                proxyHealthKnown: prev.proxyHealthKnown,
                proxyReachable: prev.proxyReachable,
                proxyHTTPOnly: prev.proxyHTTPOnly,
                ipv6Leaked: prev.ipv6Leaked,
                dualPathLeaked: prev.dualPathLeaked,
                egressBlockedRegion: prev.egressBlockedRegion,
                egressRestrictedRegion: prev.egressRestrictedRegion,
                unreachableServiceCount: prev.unreachableServiceCount,
                evaluatedServiceCount: prev.evaluatedServiceCount,
                totalServiceCount: prev.totalServiceCount,
                restrictedServiceCount: prev.restrictedServiceCount,
                highLatencyServiceCount: prev.highLatencyServiceCount,
                timezoneMismatch: prev.timezoneMismatch,
                alertOnTimezoneMismatch: enabled
            )
            return evaluate(updated, preserveFailureStreak: true)

        case .observed(let observation):
            return evaluate(observation, preserveFailureStreak: false)
        }
    }

    private mutating func evaluate(
        _ obs: ProxySentinelObservation,
        preserveFailureStreak: Bool
    ) -> ProxySentinelAlertSnapshot {
        lastObservation = obs

        let isHardLeak = obs.ipv6Leaked || obs.dualPathLeaked || obs.egressBlockedRegion
        let isLocalProxyOutage = obs.proxyHealthKnown && !obs.proxyReachable
        let isAllServicesOutage = obs.evaluatedServiceCount > 0
            && obs.unreachableServiceCount >= obs.evaluatedServiceCount
        let isOutage = isLocalProxyOutage || isAllServicesOutage
        let isPartialOutage = !isOutage && obs.unreachableServiceCount > 0

        let hasFullCoverage = obs.totalServiceCount > 0 && obs.evaluatedServiceCount == obs.totalServiceCount
        let canEmitHealthy = obs.proxyHealthKnown && hasFullCoverage

        var nextStreak = snapshot.consecutiveFailureCount
        if !preserveFailureStreak {
            if isOutage {
                if obs.trigger == .manual {
                    nextStreak = Self.scheduledCriticalFailureThreshold
                } else if !snapshot.isWakeGraceActive {
                    nextStreak = min(100, nextStreak + 1)
                }
            } else {
                nextStreak = 0
            }
        }

        // Collect active causes in strict monotonic priority order:
        // Hard leaks always precede local/service outages so primaryCause and menuBarShortTag never contradict.
        var causes: [ProxyAlertCause] = []
        if obs.dualPathLeaked { causes.append(.dualPathLeak) }
        if obs.ipv6Leaked { causes.append(.ipv6Leak) }
        if obs.egressBlockedRegion { causes.append(.egressBlockedRegion) }
        if isLocalProxyOutage {
            causes.append(obs.proxyHTTPOnly ? .proxyHTTPOnly : .proxyUnreachable)
        }
        if isAllServicesOutage && !isLocalProxyOutage {
            causes.append(.serviceOutage)
        }
        if isPartialOutage { causes.append(.serviceOutage) }
        if obs.egressRestrictedRegion { causes.append(.egressRestrictedRegion) }
        if obs.restrictedServiceCount > 0 { causes.append(.serviceRestricted) }
        if obs.highLatencyServiceCount > 0 { causes.append(.highLatency) }
        if obs.timezoneMismatch && obs.alertOnTimezoneMismatch { causes.append(.timezoneMismatch) }

        // Suppress background outage escalation during wake grace without emitting a vacuously-true `.healthy`.
        if snapshot.isWakeGraceActive && obs.trigger != .manual && !isHardLeak {
            let nonOutageCauses = causes.filter { !$0.isOutageCause }
            let severity: ProxySentinelSeverity
            if !nonOutageCauses.isEmpty {
                severity = .warning
            } else if !canEmitHealthy || isOutage || isPartialOutage {
                severity = .neutral
            } else {
                severity = .healthy
            }
            snapshot = ProxySentinelAlertSnapshot(
                severity: severity,
                primaryCause: nonOutageCauses.first,
                activeCauses: nonOutageCauses,
                menuBarShortTag: nil,
                consecutiveFailureCount: nextStreak,
                isWakeGraceActive: true
            )
            return snapshot
        }

        // Critical hard leaks always escalate immediately with leak priority.
        if isHardLeak {
            snapshot = ProxySentinelAlertSnapshot(
                severity: .critical,
                primaryCause: causes.first,
                activeCauses: causes,
                menuBarShortTag: .leak,
                consecutiveFailureCount: nextStreak,
                isWakeGraceActive: snapshot.isWakeGraceActive
            )
            return snapshot
        }

        // Outage (immediate on manual, 2-strike debounced on scheduled/networkChange)
        if isOutage {
            let escalate = (obs.trigger == .manual) || (nextStreak >= Self.scheduledCriticalFailureThreshold)
            snapshot = ProxySentinelAlertSnapshot(
                severity: escalate ? .critical : .warning,
                primaryCause: causes.first,
                activeCauses: causes,
                menuBarShortTag: escalate ? .offline : nil,
                consecutiveFailureCount: nextStreak,
                isWakeGraceActive: snapshot.isWakeGraceActive
            )
            return snapshot
        }

        // Warning-level degradations (partial outage, 403 restriction, high latency, explicit timezone alert)
        if !causes.isEmpty {
            snapshot = ProxySentinelAlertSnapshot(
                severity: .warning,
                primaryCause: causes.first,
                activeCauses: causes,
                menuBarShortTag: nil,
                consecutiveFailureCount: 0,
                isWakeGraceActive: snapshot.isWakeGraceActive
            )
            return snapshot
        }

        // Anti-vacuously-true guard: cold start or incomplete probe coverage NEVER produces `.healthy`.
        guard canEmitHealthy else {
            snapshot = ProxySentinelAlertSnapshot(
                severity: .neutral,
                primaryCause: nil,
                activeCauses: [],
                menuBarShortTag: nil,
                consecutiveFailureCount: 0,
                isWakeGraceActive: snapshot.isWakeGraceActive
            )
            return snapshot
        }

        snapshot = ProxySentinelAlertSnapshot(
            severity: .healthy,
            primaryCause: nil,
            activeCauses: [],
            menuBarShortTag: nil,
            consecutiveFailureCount: 0,
            isWakeGraceActive: snapshot.isWakeGraceActive
        )
        return snapshot
    }
}
