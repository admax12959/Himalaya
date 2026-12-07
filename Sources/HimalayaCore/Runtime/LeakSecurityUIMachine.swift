public import Foundation

// MARK: - 1. Width Hysteresis Layout Tier (640pt / 480pt, +/-7pt Hysteresis)

/// Deterministic container-width tier with +/-7pt hysteresis around 640pt and 480pt
/// to prevent 1px resize boundary oscillation in the Leak Security workbench.
public enum LeakSecurityLayoutTier: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case wide
    case compact
    case narrow

    public static let wideBreakpoint: Double = 640
    public static let narrowBreakpoint: Double = 480
    public static let hysteresisHalfBand: Double = 7

    public static func classify(width: Double) -> LeakSecurityLayoutTier {
        guard width.isFinite else { return .wide }
        if width >= wideBreakpoint { return .wide }
        if width >= narrowBreakpoint { return .compact }
        return .narrow
    }

    public static func classify(width: Double, current: LeakSecurityLayoutTier) -> LeakSecurityLayoutTier {
        guard width.isFinite else { return current }
        switch current {
        case .wide:
            if width < narrowBreakpoint - hysteresisHalfBand { return .narrow }
            if width < wideBreakpoint - hysteresisHalfBand { return .compact }
            return .wide
        case .compact:
            if width >= wideBreakpoint + hysteresisHalfBand { return .wide }
            if width < narrowBreakpoint - hysteresisHalfBand { return .narrow }
            return .compact
        case .narrow:
            if width >= wideBreakpoint + hysteresisHalfBand { return .wide }
            if width >= narrowBreakpoint + hysteresisHalfBand { return .compact }
            return .narrow
        }
    }
}

/// Explicit total measurement state for the Leak Security workbench.
/// Eliminates implicit `(hasMeasuredWidth: Bool, layoutTier: LeakSecurityLayoutTier)` pairs
/// while delegating post-measurement updates to `LeakSecurityLayoutTier`'s ±7pt hysteresis band.
public enum LeakSecurityLayoutState: Sendable, Equatable, Hashable {
    case unmeasured
    case measured(LeakSecurityLayoutTier)

    public var resolvedTier: LeakSecurityLayoutTier {
        switch self {
        case .unmeasured:
            return .wide
        case .measured(let tier):
            return tier
        }
    }

    public mutating func update(width: Double) {
        guard width.isFinite, width > 0 else { return }
        switch self {
        case .unmeasured:
            self = .measured(LeakSecurityLayoutTier.classify(width: width))
        case .measured(let current):
            let next = LeakSecurityLayoutTier.classify(width: width, current: current)
            if next != current {
                self = .measured(next)
            }
        }
    }
}

// MARK: - 2. Fail-Closed Posture Verdict & Policy Gate Projection (Anti-Vacuously-True)

public enum LeakLedgerRowID: String, CaseIterable, Codable, Sendable, Equatable, Hashable, Identifiable {
    case dualPath
    case ipv6
    case policy
    case timezone

    public var id: String { rawValue }
}

public enum LeakPostureTone: String, Codable, Sendable, Equatable, Hashable {
    case neutral
    case green
    case amber
    case red
}

public enum LeakPostureKind: Sendable, Equatable, Hashable {
    case dualPathLeaked(sharedMaskedIP: String)
    case ipv6Leaked(maskedIPv6: String)
    case proxyOffline
    case allGreen
    case inconclusive
    case policyIssues(failedCount: Int)
    case ipv6LocalExposed
    case transparentGatewayManaged(country: String?)
    case awaitingFirstAudit
    case basicIsolationReady
}

public struct LeakPolicyGateItem: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let label: String
    public let passed: Bool

    public init(id: String, label: String, passed: Bool) {
        self.id = id
        self.label = label
        self.passed = passed
    }

    public static func build(from policy: ProxyPolicyCheckSnapshot?) -> [LeakPolicyGateItem] {
        guard let policy, policy.totalCount > 0 else { return [] }
        let joined = policy.issues.joined(separator: " ").lowercased()
        var gates: [LeakPolicyGateItem]
        if policy.totalCount == 2 {
            let udpOK = !joined.contains("quic") && !joined.contains("udp") && !joined.contains("webrtc")
            let gatewayOK = !joined.contains("gateway") && !joined.contains("tun")
                && policy.passedCount >= (udpOK ? 2 : 1)
            gates = [
                LeakPolicyGateItem(id: "udp", label: "QUIC / WebRTC UDP", passed: udpOK),
                LeakPolicyGateItem(id: "gateway", label: "TUN / Gateway", passed: gatewayOK)
            ]
        } else {
            let socksOK = !joined.contains("socks")
            let quicOK = !joined.contains("quic")
            let webrtcOK = !joined.contains("webrtc")
            let noProxyOK = !joined.contains("no_proxy")
            gates = [
                LeakPolicyGateItem(id: "socks5h", label: "SOCKS5h", passed: socksOK),
                LeakPolicyGateItem(id: "quic", label: "QUIC UDP", passed: quicOK),
                LeakPolicyGateItem(id: "webrtc", label: "WebRTC", passed: webrtcOK),
                LeakPolicyGateItem(id: "noproxy", label: "NO_PROXY", passed: noProxyOK)
            ]
        }

        // Fail-closed consistency: never display every gate as passed if policy snapshot reports failures.
        if !policy.isAllPassed {
            let targetFailedCount = max(1, policy.totalCount - policy.passedCount)
            var currentFailedCount = gates.filter { !$0.passed }.count
            var idx = gates.count - 1
            while currentFailedCount < targetFailedCount && idx >= 0 {
                if gates[idx].passed {
                    gates[idx] = LeakPolicyGateItem(id: gates[idx].id, label: gates[idx].label, passed: false)
                    currentFailedCount += 1
                }
                idx -= 1
            }
        }
        return gates
    }
}

/// Pure fail-closed posture projection for the Open Sanctuary header and auto-expand set.
///
/// Formal invariant (Anti-Vacuously-True):
/// `tone == .green` <=> `kind == .allGreen` <=> `isAllGreen == true`
/// <=> `!proxyOffline && snapshot.dualPath.isVerifiedIsolated && snapshot.ipv6.isVerifiedClean && (snapshot.policy?.isAllPassed == true)`.
public struct LeakPostureVerdict: Sendable, Equatable, Hashable {
    public let kind: LeakPostureKind
    public let tone: LeakPostureTone
    public let isAllGreen: Bool
    public let autoExpandRows: Set<LeakLedgerRowID>
    public let proxyOffline: Bool

    public init(
        kind: LeakPostureKind,
        tone: LeakPostureTone,
        isAllGreen: Bool,
        autoExpandRows: Set<LeakLedgerRowID>,
        proxyOffline: Bool
    ) {
        self.kind = kind
        self.tone = tone
        self.isAllGreen = isAllGreen
        self.autoExpandRows = autoExpandRows
        self.proxyOffline = proxyOffline
    }

    public static func evaluate(
        snapshot: LeakAuditSnapshot,
        proxyOffline: Bool
    ) -> LeakPostureVerdict {
        let dualInconclusive: Bool = {
            if case .inconclusive = snapshot.dualPath { return true }
            return false
        }()
        let ipv6Inconclusive: Bool = {
            if case .inconclusive = snapshot.ipv6 { return true }
            return false
        }()

        var expand: Set<LeakLedgerRowID> = []
        if snapshot.dualPath.isLeaked || dualInconclusive {
            expand.insert(.dualPath)
        }
        if snapshot.ipv6.isLeaked || snapshot.ipv6 == .localInterfaceExposed || ipv6Inconclusive {
            expand.insert(.ipv6)
        }
        if let policy = snapshot.policy, !policy.isAllPassed {
            expand.insert(.policy)
        }

        let strictAllGreen = !proxyOffline && snapshot.isAllGreen

        let kind: LeakPostureKind
        let tone: LeakPostureTone

        if case .leaked(let shared) = snapshot.dualPath {
            kind = .dualPathLeaked(sharedMaskedIP: shared)
            tone = .red
        } else if case .leaked(let maskedV6) = snapshot.ipv6 {
            kind = .ipv6Leaked(maskedIPv6: maskedV6)
            tone = .red
        } else if proxyOffline {
            kind = .proxyOffline
            tone = .amber
        } else if strictAllGreen {
            kind = .allGreen
            tone = .green
        } else if dualInconclusive || ipv6Inconclusive {
            kind = .inconclusive
            tone = .amber
        } else if let policy = snapshot.policy, !policy.isAllPassed {
            let failed = max(1, max(policy.totalCount - policy.passedCount, policy.issues.count))
            kind = .policyIssues(failedCount: failed)
            tone = .amber
        } else if snapshot.ipv6 == .localInterfaceExposed {
            kind = .ipv6LocalExposed
            tone = .amber
        } else if case .gatewayManaged(let country) = snapshot.dualPath {
            kind = .transparentGatewayManaged(country: country)
            tone = .neutral
        } else if !snapshot.dualPath.isVerifiedIsolated {
            kind = .awaitingFirstAudit
            tone = .neutral
        } else {
            kind = .basicIsolationReady
            tone = .neutral
        }

        return LeakPostureVerdict(
            kind: kind,
            tone: tone,
            isAllGreen: strictAllGreen,
            autoExpandRows: expand,
            proxyOffline: proxyOffline
        )
    }
}

// MARK: - 3. Pessimistic 2-Step Clear History Arming FSM

/// Pessimistic 2-step destructive clear gate: `idle -> armed(gen) -> clearing(gen) -> idle`.
/// Stale disarm timers never disarm a newer arming generation; empty events auto-disarm.
public struct LeakClearHistoryGate: Sendable, Equatable, Hashable {
    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        case armed(generation: UInt64)
        case clearing(generation: UInt64)

        public var activeGeneration: UInt64 {
            switch self {
            case .idle: return 0
            case .armed(let gen), .clearing(let gen): return gen
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case arm(hasEvents: Bool)
        case disarmTimerFired(generation: UInt64)
        case cancelArm
        case confirm(hasEvents: Bool)
        case clearCompleted(generation: UInt64)
        case clearFailed(generation: UInt64, reason: String)
        case eventsCountChanged(count: Int)
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case scheduleDisarmTimer(generation: UInt64)
        case cancelDisarmTimer
        case commitClear(generation: UInt64)
    }

    public private(set) var phase: Phase
    public private(set) var nextGeneration: UInt64
    public private(set) var lastFailureMessage: String?

    public init(
        phase: Phase = .idle,
        nextGeneration: UInt64 = 1,
        lastFailureMessage: String? = nil
    ) {
        self.phase = phase
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        self.lastFailureMessage = lastFailureMessage
    }

    public var isArmed: Bool {
        if case .armed = phase { return true }
        return false
    }

    public var isClearing: Bool {
        if case .clearing = phase { return true }
        return false
    }

    public var activeGeneration: UInt64 {
        phase.activeGeneration
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            phase = .idle
            lastFailureMessage = nil
            return [.cancelDisarmTimer]

        case .eventsCountChanged(let count):
            if count <= 0, case .armed = phase {
                phase = .idle
                return [.cancelDisarmTimer]
            }
            return [.none]

        case .arm(let hasEvents):
            guard hasEvents else {
                if case .armed = phase {
                    phase = .idle
                    return [.cancelDisarmTimer]
                }
                return [.none]
            }
            switch phase {
            case .clearing:
                return [.none]
            case .idle:
                let gen = allocateGeneration()
                phase = .armed(generation: gen)
                lastFailureMessage = nil
                return [.scheduleDisarmTimer(generation: gen)]
            case .armed:
                let gen = allocateGeneration()
                phase = .armed(generation: gen)
                lastFailureMessage = nil
                return [.cancelDisarmTimer, .scheduleDisarmTimer(generation: gen)]
            }

        case .disarmTimerFired(let gen):
            guard case .armed(let activeGen) = phase, activeGen == gen else {
                return [.none]
            }
            phase = .idle
            return [.none]

        case .cancelArm:
            guard case .armed = phase else {
                return [.none]
            }
            phase = .idle
            return [.cancelDisarmTimer]

        case .confirm(let hasEvents):
            guard case .armed(let activeGen) = phase else {
                return [.none]
            }
            guard hasEvents else {
                phase = .idle
                return [.cancelDisarmTimer]
            }
            phase = .clearing(generation: activeGen)
            lastFailureMessage = nil
            return [.cancelDisarmTimer, .commitClear(generation: activeGen)]

        case .clearCompleted(let gen):
            guard case .clearing(let activeGen) = phase, activeGen == gen else {
                return [.none]
            }
            phase = .idle
            lastFailureMessage = nil
            return [.none]

        case .clearFailed(let gen, let reason):
            guard case .clearing(let activeGen) = phase, activeGen == gen else {
                return [.none]
            }
            phase = .idle
            lastFailureMessage = reason
            return [.none]
        }
    }

    private mutating func allocateGeneration() -> UInt64 {
        let allocated = nextGeneration == 0 ? 1 : nextGeneration
        nextGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}

// MARK: - 4. Bounded Optimistic Timezone Alert FSM (Linearizable Revision Rollback)

/// Bounded optimistic UI state machine for the local timezone mismatch alert toggle.
///
/// Formal linearizability invariants:
/// - `setEnabled` flips `displayedEnabled` immediately with a monotonic revision.
/// - A stale `persistFailed(rev)` where `rev != currentRevision` NEVER rolls back a newer toggle.
/// - A `persistFailed(rev)` matching `currentRevision` ALWAYS rolls back `displayedEnabled` to
///   `lastCommittedEnabled` and surfaces `.rolledBack(reason:)`.
/// - Out-of-order `persistSucceeded(rev)` only updates `lastCommittedEnabled` when `rev >= lastCommittedRevision`.
public struct LeakTimezoneAlertOptimisticMachine: Sendable, Equatable, Hashable {
    public enum SyncStatus: Sendable, Equatable, Hashable {
        case idle
        case saving(revision: UInt64)
        case saved(revision: UInt64)
        case rolledBack(reason: String)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case setEnabled(Bool)
        case externalSync(enabled: Bool)
        case persistSucceeded(revision: UInt64, persistedEnabled: Bool)
        case persistFailed(revision: UInt64, reason: String)
        case reset(persistedEnabled: Bool)
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case persist(revision: UInt64, enabled: Bool)
    }

    public private(set) var displayedEnabled: Bool
    public private(set) var lastCommittedEnabled: Bool
    public private(set) var currentRevision: UInt64
    public private(set) var lastCommittedRevision: UInt64
    public private(set) var syncStatus: SyncStatus

    public init(initialEnabled: Bool = false) {
        self.displayedEnabled = initialEnabled
        self.lastCommittedEnabled = initialEnabled
        self.currentRevision = 0
        self.lastCommittedRevision = 0
        self.syncStatus = .idle
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .setEnabled(let next):
            guard next != displayedEnabled else {
                return [.none]
            }
            let rev = allocateRevision()
            displayedEnabled = next
            syncStatus = .saving(revision: rev)
            return [.persist(revision: rev, enabled: next)]

        case .persistSucceeded(let rev, let persistedEnabled):
            guard rev > 0, rev <= currentRevision else {
                return [.none]
            }
            if rev >= lastCommittedRevision {
                lastCommittedRevision = rev
                lastCommittedEnabled = persistedEnabled
            }
            if rev == currentRevision {
                displayedEnabled = persistedEnabled
                syncStatus = .saved(revision: rev)
            } else if case .rolledBack = syncStatus {
                displayedEnabled = lastCommittedEnabled
            }
            return [.none]

        case .persistFailed(let rev, let reason):
            guard rev > 0,
                  rev == currentRevision,
                  case .saving(let activeRev) = syncStatus,
                  activeRev == rev
            else {
                return [.none]
            }
            displayedEnabled = lastCommittedEnabled
            syncStatus = .rolledBack(reason: reason)
            return [.none]

        case .externalSync(let enabled):
            if case .saving = syncStatus {
                return [.none]
            }
            displayedEnabled = enabled
            lastCommittedEnabled = enabled
            lastCommittedRevision = currentRevision
            syncStatus = .idle
            return [.none]

        case .reset(let persistedEnabled):
            displayedEnabled = persistedEnabled
            lastCommittedEnabled = persistedEnabled
            lastCommittedRevision = currentRevision
            syncStatus = .idle
            return [.none]
        }
    }

    private mutating func allocateRevision() -> UInt64 {
        let next = currentRevision == UInt64.max ? 1 : (currentRevision + 1)
        currentRevision = next
        return next
    }
}

// MARK: - 5. Monotonic Hitstop Confirmation Slot FSM

/// Bounded non-blocking confirmation badge FSM with monotonic token isolation so overlapping
/// copy/audit confirmations never prematurely clear the newest checkmark.
public struct LeakHitstopSlotMachine: Sendable, Equatable, Hashable {
    public enum SlotKind: Sendable, Equatable, Hashable {
        case copyIP
        case auditCompleted
        case copyEvent(UUID)
    }

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case confirmed(kind: SlotKind, token: UInt64)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case trigger(SlotKind)
        case expire(token: UInt64)
        case clear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case scheduleExpiry(token: UInt64)
        case cancelExpiry
    }

    public private(set) var state: State
    public private(set) var nextToken: UInt64

    public init(state: State = .idle, nextToken: UInt64 = 1) {
        self.state = state
        self.nextToken = nextToken == 0 ? 1 : nextToken
    }

    public var activeKind: SlotKind? {
        if case .confirmed(let kind, _) = state { return kind }
        return nil
    }

    public func isConfirmed(_ kind: SlotKind) -> Bool {
        activeKind == kind
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .trigger(let kind):
            let wasConfirmed = (state != .idle)
            let token = allocateToken()
            state = .confirmed(kind: kind, token: token)
            return wasConfirmed ? [.cancelExpiry, .scheduleExpiry(token: token)] : [.scheduleExpiry(token: token)]

        case .expire(let token):
            guard case .confirmed(_, let activeToken) = state, activeToken == token else {
                return [.none]
            }
            state = .idle
            return [.none]

        case .clear:
            guard state != .idle else { return [.none] }
            state = .idle
            return [.cancelExpiry]
        }
    }

    private mutating func allocateToken() -> UInt64 {
        let allocated = nextToken == 0 ? 1 : nextToken
        nextToken = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}

// MARK: - 6. Immutable Equatable View Projection Snapshot (Zero Broad Re-Render Storms)

/// Fine-grained immutable value snapshot consumed by `ProxyLeakSentinelCardView` and its `Equatable` subviews.
/// Unrelated Connectivity or Route Path telemetry updates never mutate this projection.
public struct LeakSecurityViewSnapshot: Sendable, Equatable, Hashable {
    public let auditPhase: LeakAuditTruthMachine.Phase
    public let displayGeneration: UInt64
    public let auditSettledSequence: UInt64
    public let isAuditRevealed: Bool
    public let showAuditSpinner: Bool
    public let leakSnapshot: LeakAuditSnapshot
    public let verdict: LeakPostureVerdict
    public let policyGates: [LeakPolicyGateItem]
    public let lastEgress: ProxyEgressIdentity?
    public let displayEgressIPText: String
    public let isEgressIPRevealed: Bool
    public let canRevealEgressIP: Bool
    public let lastDriftSummary: String?
    public let lastCheckedAt: Date?
    public let timezoneReport: TimezoneAlignmentReport
    public let alertOnTimezoneMismatch: Bool
    public let timezoneSyncStatus: LeakTimezoneAlertOptimisticMachine.SyncStatus
    public let events: [ProxySentinelEvent]
    public let clearHistoryPhase: LeakClearHistoryGate.Phase
    public let clearHistoryFailure: String?
    public let activeHitstop: LeakHitstopSlotMachine.SlotKind?

    public init(
        auditPhase: LeakAuditTruthMachine.Phase,
        displayGeneration: UInt64,
        auditSettledSequence: UInt64,
        isAuditRevealed: Bool,
        showAuditSpinner: Bool,
        leakSnapshot: LeakAuditSnapshot,
        verdict: LeakPostureVerdict,
        policyGates: [LeakPolicyGateItem],
        lastEgress: ProxyEgressIdentity?,
        displayEgressIPText: String,
        isEgressIPRevealed: Bool,
        canRevealEgressIP: Bool,
        lastDriftSummary: String?,
        lastCheckedAt: Date?,
        timezoneReport: TimezoneAlignmentReport,
        alertOnTimezoneMismatch: Bool,
        timezoneSyncStatus: LeakTimezoneAlertOptimisticMachine.SyncStatus,
        events: [ProxySentinelEvent],
        clearHistoryPhase: LeakClearHistoryGate.Phase,
        clearHistoryFailure: String?,
        activeHitstop: LeakHitstopSlotMachine.SlotKind?
    ) {
        self.auditPhase = auditPhase
        self.displayGeneration = displayGeneration
        self.auditSettledSequence = auditSettledSequence
        self.isAuditRevealed = isAuditRevealed
        self.showAuditSpinner = showAuditSpinner
        self.leakSnapshot = leakSnapshot
        self.verdict = verdict
        self.policyGates = policyGates
        self.lastEgress = lastEgress
        self.displayEgressIPText = displayEgressIPText
        self.isEgressIPRevealed = isEgressIPRevealed
        self.canRevealEgressIP = canRevealEgressIP
        self.lastDriftSummary = lastDriftSummary
        self.lastCheckedAt = lastCheckedAt
        self.timezoneReport = timezoneReport
        self.alertOnTimezoneMismatch = alertOnTimezoneMismatch
        self.timezoneSyncStatus = timezoneSyncStatus
        self.events = events
        self.clearHistoryPhase = clearHistoryPhase
        self.clearHistoryFailure = clearHistoryFailure
        self.activeHitstop = activeHitstop
    }

    public var isAuditing: Bool {
        if case .auditing = auditPhase { return true }
        return false
    }

    public var isCanceling: Bool {
        if case .canceling = auditPhase { return true }
        return false
    }

    public var isAuditBusy: Bool {
        auditPhase.isBusy
    }

    public var activeAuditGeneration: UInt64 {
        auditPhase.activeGeneration
    }

    public var isCopyIPConfirmed: Bool {
        activeHitstop == .copyIP
    }

    public var isAuditConfirmed: Bool {
        activeHitstop == .auditCompleted
    }

    public func isCopyEventConfirmed(_ id: UUID) -> Bool {
        activeHitstop == .copyEvent(id)
    }
}
