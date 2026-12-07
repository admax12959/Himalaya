public import Foundation

// MARK: - Proactive Notification Causes & Decisions

public enum SentinelNotificationCause: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case proxyOutage
    case proxyLeak
    case egressRegionBlocked

    public static func from(alertSnapshot: ProxySentinelAlertSnapshot) -> SentinelNotificationCause? {
        guard alertSnapshot.severity == .critical, let cause = alertSnapshot.primaryCause else {
            return nil
        }
        return from(alertCause: cause)
    }

    public static func from(alertCause: ProxyAlertCause) -> SentinelNotificationCause? {
        switch alertCause {
        case .ipv6Leak, .dualPathLeak:
            return .proxyLeak
        case .egressBlockedRegion:
            return .egressRegionBlocked
        case .proxyUnreachable, .proxyHTTPOnly, .serviceOutage:
            return .proxyOutage
        case .egressRestrictedRegion, .serviceRestricted, .highLatency, .timezoneMismatch:
            return nil
        }
    }
}

public enum SentinelNotificationDecision: Sendable, Equatable, Hashable {
    case none
    case notifyCritical(cause: SentinelNotificationCause)
    case notifyRecovered(previousCause: SentinelNotificationCause)
}

/// Deterministic edge-triggered policy FSM for proactive proxy outage/leak/recovery notifications.
///
/// Formal invariants:
/// 1. **Edge-Triggered Only (Anti-Storm)**: Repeated steady-state `.critical` sweeps with the same
///    `SentinelNotificationCause` always emit `.none`.
/// 2. **Cold-Start, Wake-Grace & Foreground Suppression**: Never emits notifications before the first
///    known non-neutral observation (`!isPrimed`), while `snapshot.isWakeGraceActive`, while disabled,
///    or while the user is already viewing the frontmost Proxy workspace.
/// 3. **Per-Cause Cooldown with Distinct-Cause Escalation**: Re-triggering the same critical cause
///    within `cooldownSeconds` is suppressed, while escalating to a distinct critical cause (e.g.,
///    `.proxyOutage` -> `.proxyLeak`) notifies immediately if that cause is not itself in cooldown.
/// 4. **Recovery-Once**: Transitioning from a previously notified critical state back to `.healthy`
///    emits `.notifyRecovered(previousCause:)` at most once and clears `notifiedCriticalCause`.
public struct SentinelNotificationPolicyMachine: Codable, Sendable, Equatable, Hashable {
    public static let defaultCooldownSeconds: TimeInterval = 900

    public let cooldownSeconds: TimeInterval
    public let notifyOnRecovery: Bool

    public private(set) var isPrimed: Bool
    public private(set) var activeCriticalCause: SentinelNotificationCause?
    public private(set) var notifiedCriticalCause: SentinelNotificationCause?
    public private(set) var lastNotifiedAtByCause: [SentinelNotificationCause: TimeInterval]

    public init(
        cooldownSeconds: TimeInterval = SentinelNotificationPolicyMachine.defaultCooldownSeconds,
        notifyOnRecovery: Bool = true,
        isPrimed: Bool = false,
        activeCriticalCause: SentinelNotificationCause? = nil,
        notifiedCriticalCause: SentinelNotificationCause? = nil,
        lastNotifiedAtByCause: [SentinelNotificationCause: TimeInterval] = [:]
    ) {
        self.cooldownSeconds = max(0, cooldownSeconds.isFinite ? cooldownSeconds : Self.defaultCooldownSeconds)
        self.notifyOnRecovery = notifyOnRecovery
        self.isPrimed = isPrimed
        self.activeCriticalCause = activeCriticalCause
        self.notifiedCriticalCause = notifiedCriticalCause
        self.lastNotifiedAtByCause = lastNotifiedAtByCause
    }

    public mutating func reset() {
        isPrimed = false
        activeCriticalCause = nil
        notifiedCriticalCause = nil
        lastNotifiedAtByCause.removeAll()
    }

    public mutating func evaluate(
        snapshot: ProxySentinelAlertSnapshot,
        notificationsEnabled: Bool,
        notifyOnProxyAlerts: Bool,
        isAppFrontmostOnProxy: Bool,
        nowUptime: TimeInterval
    ) -> SentinelNotificationDecision {
        guard !snapshot.isWakeGraceActive else {
            return .none
        }

        // Cold-start guard: stay silent until the first known (non-neutral) observation primes baseline state.
        if !isPrimed {
            guard snapshot.severity != .neutral else {
                return .none
            }
            isPrimed = true
            activeCriticalCause = SentinelNotificationCause.from(alertSnapshot: snapshot)
            return .none
        }

        let alertsAllowed = notificationsEnabled && notifyOnProxyAlerts && !isAppFrontmostOnProxy

        switch snapshot.severity {
        case .critical:
            guard let cause = SentinelNotificationCause.from(alertSnapshot: snapshot) else {
                return .none
            }
            // Edge-triggered only: steady-state repeated critical with same cause never re-notifies.
            guard activeCriticalCause != cause else {
                return .none
            }
            activeCriticalCause = cause

            guard alertsAllowed else {
                return .none
            }
            if let lastAt = lastNotifiedAtByCause[cause],
               nowUptime.isFinite,
               lastAt.isFinite,
               (nowUptime - lastAt) < cooldownSeconds
            {
                return .none
            }

            if nowUptime.isFinite {
                lastNotifiedAtByCause[cause] = nowUptime
            }
            notifiedCriticalCause = cause
            return .notifyCritical(cause: cause)

        case .healthy:
            activeCriticalCause = nil
            guard let previous = notifiedCriticalCause else {
                return .none
            }
            notifiedCriticalCause = nil
            guard notifyOnRecovery && alertsAllowed else {
                return .none
            }
            return .notifyRecovered(previousCause: previous)

        case .warning, .neutral:
            activeCriticalCause = nil
            return .none
        }
    }
}

// MARK: - Daily Usage Budget Soft-Threshold FSM

public enum UsageBudgetAlertDecision: Sendable, Equatable, Hashable {
    case none
    case notifyExceeded(spentUSD: Double, budgetUSD: Double)
}

/// Deterministic natural-day (`yyyy-MM-dd`) usage budget alert policy.
///
/// Formal invariants:
/// 1. Invalid, nil, zero, negative, or non-finite budgets always emit `.none`.
/// 2. Fires at most once per `dayKey` while `dailyBudgetUSD <= lastAlertedThresholdUSD`.
/// 3. Automatically resets on a new `dayKey` or when the user raises `dailyBudgetUSD` strictly above
///    `lastAlertedThresholdUSD`.
public struct UsageBudgetAlertMachine: Codable, Sendable, Equatable, Hashable {
    public private(set) var lastAlertedDayKey: String?
    public private(set) var lastAlertedThresholdUSD: Double?

    public init(
        lastAlertedDayKey: String? = nil,
        lastAlertedThresholdUSD: Double? = nil
    ) {
        self.lastAlertedDayKey = lastAlertedDayKey
        self.lastAlertedThresholdUSD = Self.sanitizedBudget(lastAlertedThresholdUSD)
    }

    public mutating func reset() {
        lastAlertedDayKey = nil
        lastAlertedThresholdUSD = nil
    }

    public mutating func evaluate(
        enabled: Bool,
        dailyBudgetUSD: Double?,
        todayCostUSD: Double,
        dayKey: String
    ) -> UsageBudgetAlertDecision {
        guard enabled,
              let budget = Self.sanitizedBudget(dailyBudgetUSD),
              todayCostUSD.isFinite,
              todayCostUSD >= 0,
              !dayKey.isEmpty
        else {
            return .none
        }

        if let prevDay = lastAlertedDayKey, prevDay != dayKey {
            lastAlertedDayKey = nil
            lastAlertedThresholdUSD = nil
        }

        if let prevThreshold = lastAlertedThresholdUSD, budget > prevThreshold {
            lastAlertedDayKey = nil
            lastAlertedThresholdUSD = nil
        }

        guard todayCostUSD >= budget else {
            return .none
        }

        if lastAlertedDayKey == dayKey {
            return .none
        }

        lastAlertedDayKey = dayKey
        lastAlertedThresholdUSD = budget
        return .notifyExceeded(spentUSD: todayCostUSD, budgetUSD: budget)
    }

    public static func sanitizedBudget(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }
}
