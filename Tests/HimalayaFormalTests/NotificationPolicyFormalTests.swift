import Foundation
import HimalayaCore
import Testing

@Suite("Proactive Notification Policy & Daily Usage Budget Formal Verification")
struct NotificationPolicyFormalTests {

    private static var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - 1. SentinelNotificationPolicyMachine Exhaustive BFS Model Check

    private enum CooldownBucket: Int, CaseIterable, Hashable {
        case none = 0
        case active = 1
        case expired = 2
    }

    private struct PolicyBFSState: Hashable {
        let isPrimed: Bool
        let activeCriticalCause: SentinelNotificationCause?
        let notifiedCriticalCause: SentinelNotificationCause?
        let outageCooldown: CooldownBucket
        let leakCooldown: CooldownBucket
        let regionCooldown: CooldownBucket

        func toMachine(cooldown: TimeInterval = 900, now: TimeInterval = 2_000) -> SentinelNotificationPolicyMachine {
            var timestamps: [SentinelNotificationCause: TimeInterval] = [:]
            func stamp(for bucket: CooldownBucket) -> TimeInterval? {
                switch bucket {
                case .none: return nil
                case .active: return now - (cooldown / 2)
                case .expired: return now - cooldown - 10
                }
            }
            if let t = stamp(for: outageCooldown) { timestamps[.proxyOutage] = t }
            if let t = stamp(for: leakCooldown) { timestamps[.proxyLeak] = t }
            if let t = stamp(for: regionCooldown) { timestamps[.egressRegionBlocked] = t }
            return SentinelNotificationPolicyMachine(
                cooldownSeconds: cooldown,
                notifyOnRecovery: true,
                isPrimed: isPrimed,
                activeCriticalCause: activeCriticalCause,
                notifiedCriticalCause: notifiedCriticalCause,
                lastNotifiedAtByCause: timestamps
            )
        }

        static func from(_ machine: SentinelNotificationPolicyMachine, now: TimeInterval) -> PolicyBFSState {
            func bucket(for cause: SentinelNotificationCause) -> CooldownBucket {
                guard let ts = machine.lastNotifiedAtByCause[cause] else { return .none }
                return (now - ts) < machine.cooldownSeconds ? .active : .expired
            }
            return PolicyBFSState(
                isPrimed: machine.isPrimed,
                activeCriticalCause: machine.activeCriticalCause,
                notifiedCriticalCause: machine.notifiedCriticalCause,
                outageCooldown: bucket(for: .proxyOutage),
                leakCooldown: bucket(for: .proxyLeak),
                regionCooldown: bucket(for: .egressRegionBlocked)
            )
        }
    }

    private static func makeSnapshot(
        severity: ProxySentinelSeverity,
        cause: ProxyAlertCause? = nil,
        wakeGrace: Bool = false
    ) -> ProxySentinelAlertSnapshot {
        ProxySentinelAlertSnapshot(
            severity: severity,
            primaryCause: cause,
            activeCauses: cause.map { [$0] } ?? [],
            menuBarShortTag: nil,
            consecutiveFailureCount: severity == .critical ? 2 : 0,
            isWakeGraceActive: wakeGrace
        )
    }

    @Test("BFS: SentinelNotificationPolicyMachine proves zero storms, suppression guards, per-cause cooldown, distinct-cause escalation & recovery-once")
    func verifySentinelNotificationPolicyBFS() {
        let cooldown: TimeInterval = 900
        let baseNow: TimeInterval = 2_000

        let initial = PolicyBFSState(
            isPrimed: false,
            activeCriticalCause: nil,
            notifiedCriticalCause: nil,
            outageCooldown: .none,
            leakCooldown: .none,
            regionCooldown: .none
        )

        let snapshots: [(label: String, snap: ProxySentinelAlertSnapshot)] = [
            ("neutral", Self.makeSnapshot(severity: .neutral)),
            ("healthy", Self.makeSnapshot(severity: .healthy)),
            ("warning", Self.makeSnapshot(severity: .warning, cause: .highLatency)),
            ("critical-outage", Self.makeSnapshot(severity: .critical, cause: .proxyOutageToAlertCause)),
            ("critical-leak", Self.makeSnapshot(severity: .critical, cause: .dualPathLeak)),
            ("critical-region", Self.makeSnapshot(severity: .critical, cause: .egressBlockedRegion)),
            ("wake-critical-outage", Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable, wakeGrace: true))
        ]

        let guardConfigs: [(enabled: Bool, proxyAlerts: Bool, frontmost: Bool)] = [
            (true, true, false),
            (false, true, false),
            (true, false, false),
            (true, true, true)
        ]

        var visited: Set<PolicyBFSState> = [initial]
        var queue: [PolicyBFSState] = [initial]
        var head = 0

        var criticalEmitted = 0
        var recoveryEmitted = 0
        var steadyStateSuppressed = 0
        var cooldownSuppressed = 0
        var distinctCauseEscalations = 0
        var wakeGraceSuppressed = 0
        var coldStartSuppressed = 0
        var foregroundSuppressed = 0

        while head < queue.count {
            let state = queue[head]
            head += 1

            for (_, snap) in snapshots {
                for cfg in guardConfigs {
                    for advancePastCooldown in [false, true] {
                        var machine = state.toMachine(cooldown: cooldown, now: baseNow)
                        let evalNow = advancePastCooldown ? (baseNow + cooldown + 1) : baseNow
                        let decision = machine.evaluate(
                            snapshot: snap,
                            notificationsEnabled: cfg.enabled,
                            notifyOnProxyAlerts: cfg.proxyAlerts,
                            isAppFrontmostOnProxy: cfg.frontmost,
                            nowUptime: evalNow
                        )

                        let expectedCause = SentinelNotificationCause.from(alertSnapshot: snap)

                        // Invariant 1: Wake grace ALWAYS suppresses
                        if snap.isWakeGraceActive {
                            #expect(decision == .none, "Wake grace must always suppress notifications")
                            wakeGraceSuppressed += 1
                        }

                        // Invariant 2: Cold start (!isPrimed) ALWAYS suppresses
                        if !state.isPrimed {
                            #expect(decision == .none, "Cold start before priming must always suppress notifications")
                            coldStartSuppressed += 1
                        }

                        // Invariant 3: Disabled or frontmost Proxy workspace ALWAYS suppresses
                        if !cfg.enabled || !cfg.proxyAlerts || cfg.frontmost {
                            #expect(decision == .none, "Disabled or frontmost-on-Proxy must always suppress notifications")
                            if cfg.frontmost && state.isPrimed && !snap.isWakeGraceActive {
                                foregroundSuppressed += 1
                            }
                        }

                        // Invariant 4: Steady-state repeated critical with same cause ALWAYS suppresses (zero storms)
                        if state.isPrimed, !snap.isWakeGraceActive, let c = expectedCause, state.activeCriticalCause == c {
                            #expect(decision == .none, "Steady-state repeated critical with same cause must never re-notify")
                            steadyStateSuppressed += 1
                        }

                        // Invariant 5: Per-cause cooldown enforcement
                        let causeInCooldown: Bool = {
                            guard !advancePastCooldown, let c = expectedCause else { return false }
                            switch c {
                            case .proxyOutage: return state.outageCooldown == .active
                            case .proxyLeak: return state.leakCooldown == .active
                            case .egressRegionBlocked: return state.regionCooldown == .active
                            }
                        }()
                        if state.isPrimed, !snap.isWakeGraceActive, cfg.enabled, cfg.proxyAlerts, !cfg.frontmost,
                           let c = expectedCause, state.activeCriticalCause != c
                        {
                            if causeInCooldown {
                                #expect(decision == .none, "Same cause within cooldown must be suppressed")
                                cooldownSuppressed += 1
                            } else {
                                #expect(decision == .notifyCritical(cause: c), "Unblocked critical edge must notify")
                                criticalEmitted += 1
                                if state.activeCriticalCause != nil {
                                    distinctCauseEscalations += 1
                                }
                            }
                        }

                        // Invariant 6: Recovery-once
                        if case .notifyRecovered(let prev) = decision {
                            #expect(snap.severity == .healthy)
                            #expect(state.notifiedCriticalCause == prev)
                            #expect(machine.notifiedCriticalCause == nil, "Recovery must clear notifiedCriticalCause so it fires at most once")
                            recoveryEmitted += 1

                            // Immediately re-evaluating .healthy MUST emit .none
                            var check = machine
                            let second = check.evaluate(
                                snapshot: snap,
                                notificationsEnabled: true,
                                notifyOnProxyAlerts: true,
                                isAppFrontmostOnProxy: false,
                                nowUptime: evalNow + 1
                            )
                            #expect(second == .none, "Repeated healthy after recovery must never re-notify")
                        }

                        let nextState = PolicyBFSState.from(machine, now: evalNow)
                        if visited.insert(nextState).inserted {
                            queue.append(nextState)
                        }
                    }
                }
            }

            // Explicit reset() must always return to initial unprimed state
            var resetMachine = state.toMachine(cooldown: cooldown, now: baseNow)
            resetMachine.reset()
            #expect(PolicyBFSState.from(resetMachine, now: baseNow) == initial)
        }

        // Anti-vacuous-truth guards
        #expect(visited.count >= 40, "Expected rich reachable state graph, got \(visited.count)")
        #expect(criticalEmitted > 0)
        #expect(recoveryEmitted > 0)
        #expect(steadyStateSuppressed > 0)
        #expect(cooldownSuppressed > 0)
        #expect(distinctCauseEscalations > 0)
        #expect(wakeGraceSuppressed > 0)
        #expect(coldStartSuppressed > 0)
        #expect(foregroundSuppressed > 0)
    }

    @Test("SentinelNotificationPolicyMachine distinct-cause escalation bypasses unrelated cause cooldown")
    func verifyDistinctCauseEscalationScenario() {
        var machine = SentinelNotificationPolicyMachine(cooldownSeconds: 900, notifyOnRecovery: true)

        // Cold start healthy primes baseline
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .healthy),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 100
            ) == .none
        )

        // Outage fires immediately
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 200
            ) == .notifyCritical(cause: .proxyOutage)
        )

        // Repeated outage emits .none
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 260
            ) == .none
        )

        // Escalation to distinct cause (.proxyLeak) within outage cooldown fires immediately
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .critical, cause: .ipv6Leak),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 300
            ) == .notifyCritical(cause: .proxyLeak)
        )

        // Recovery fires once for the latest notified cause (.proxyLeak)
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .healthy),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 360
            ) == .notifyRecovered(previousCause: .proxyLeak)
        )
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .healthy),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 420
            ) == .none
        )

        // Re-triggering outage within 900s cooldown is suppressed
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 500
            ) == .none
        )

        // After recovery + cooldown expiry (>= 200 + 900 = 1100), outage notifies again
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .healthy),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 1_050
            ) == .none
        )
        #expect(
            machine.evaluate(
                snapshot: Self.makeSnapshot(severity: .critical, cause: .proxyUnreachable),
                notificationsEnabled: true,
                notifyOnProxyAlerts: true,
                isAppFrontmostOnProxy: false,
                nowUptime: 1_105
            ) == .notifyCritical(cause: .proxyOutage)
        )
    }

    // MARK: - 2. UsageBudgetAlertMachine Exhaustive BFS & Edge Cases

    @Test("BFS: UsageBudgetAlertMachine proves once-per-day cap, new-day reset, raised-threshold re-arm & invalid budget safety")
    func verifyUsageBudgetAlertMachineBFS() {
        let days = ["2026-12-07", "2026-12-08"]
        let budgets: [Double?] = [nil, 0, -5, 5.0, 10.0]
        let spends: [Double] = [0.0, 4.99, 5.0, 9.99, 10.5]

        let initial = UsageBudgetAlertMachine()
        var visited: Set<UsageBudgetAlertMachine> = [initial]
        var queue: [UsageBudgetAlertMachine] = [initial]
        var head = 0

        var exceededCount = 0
        var sameDaySuppressedCount = 0
        var newDayResets = 0
        var raisedThresholdResets = 0

        while head < queue.count {
            let state = queue[head]
            head += 1

            for enabled in [false, true] {
                for day in days {
                    for budget in budgets {
                        for spend in spends {
                            var machine = state
                            let decision = machine.evaluate(
                                enabled: enabled,
                                dailyBudgetUSD: budget,
                                todayCostUSD: spend,
                                dayKey: day
                            )

                            let validBudget = UsageBudgetAlertMachine.sanitizedBudget(budget)
                            if !enabled || validBudget == nil || spend < (validBudget ?? 0) {
                                #expect(decision == .none)
                            } else if let b = validBudget {
                                let isNewDay = (state.lastAlertedDayKey != nil && state.lastAlertedDayKey != day)
                                let isRaised = (state.lastAlertedThresholdUSD != nil && b > (state.lastAlertedThresholdUSD ?? 0))
                                let alreadyAlertedToday = (state.lastAlertedDayKey == day) && !isRaised

                                if alreadyAlertedToday {
                                    #expect(decision == .none, "Must not re-alert on same day when threshold is unchanged or lowered")
                                    sameDaySuppressedCount += 1
                                } else {
                                    #expect(decision == .notifyExceeded(spentUSD: spend, budgetUSD: b))
                                    #expect(machine.lastAlertedDayKey == day)
                                    #expect(machine.lastAlertedThresholdUSD == b)
                                    exceededCount += 1
                                    if isNewDay { newDayResets += 1 }
                                    if isRaised && state.lastAlertedDayKey == day { raisedThresholdResets += 1 }
                                }
                            }

                            if visited.insert(machine).inserted {
                                queue.append(machine)
                            }
                        }
                    }
                }
            }
        }

        // Verify non-finite values always return .none
        var nonFinite = UsageBudgetAlertMachine()
        #expect(nonFinite.evaluate(enabled: true, dailyBudgetUSD: .nan, todayCostUSD: 100, dayKey: "2026-12-07") == .none)
        #expect(nonFinite.evaluate(enabled: true, dailyBudgetUSD: .infinity, todayCostUSD: 100, dayKey: "2026-12-07") == .none)
        #expect(nonFinite.evaluate(enabled: true, dailyBudgetUSD: 5.0, todayCostUSD: .nan, dayKey: "2026-12-07") == .none)

        // Anti-vacuous-truth guards
        #expect(visited.count >= 5)
        #expect(exceededCount > 0)
        #expect(sameDaySuppressedCount > 0)
        #expect(newDayResets > 0)
        #expect(raisedThresholdResets > 0)
    }

    // MARK: - 3. AppPreferences Backward Compatibility & Sanitization

    @Test("AppPreferences decodes legacy JSON without notification/budget keys and sanitizes invalid budgets")
    func verifyAppPreferencesNotificationDefaultsAndSanitization() throws {
        let legacyJSON = """
        {
          "appearance": "dark",
          "palette": "glacier",
          "language": "en",
          "autoCollapseSidebar": false,
          "menuBarEnabled": true,
          "launchAtLogin": false,
          "logLevel": \(AppLogLevel.info.rawValue)
        }
        """
        let decoded = try JSONDecoder().decode(AppPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decoded.notificationsEnabled == false)
        #expect(decoded.notifyOnProxyAlerts == true)
        #expect(decoded.dailyUsageBudgetUSD == nil)

        let invalidBudgetJSON = """
        {
          "notificationsEnabled": true,
          "notifyOnProxyAlerts": false,
          "dailyUsageBudgetUSD": -12.5
        }
        """
        let sanitized = try JSONDecoder().decode(AppPreferences.self, from: Data(invalidBudgetJSON.utf8))
        #expect(sanitized.notificationsEnabled == true)
        #expect(sanitized.notifyOnProxyAlerts == false)
        #expect(sanitized.dailyUsageBudgetUSD == nil)

        let validBudget = AppPreferences(
            notificationsEnabled: true,
            notifyOnProxyAlerts: true,
            dailyUsageBudgetUSD: 7.5
        )
        let encoded = try JSONEncoder().encode(validBudget)
        let roundTripped = try JSONDecoder().decode(AppPreferences.self, from: encoded)
        #expect(roundTripped.notificationsEnabled == true)
        #expect(roundTripped.notifyOnProxyAlerts == true)
        #expect(roundTripped.dailyUsageBudgetUSD == 7.5)
    }

    // MARK: - 4. NativeNotificationService Anti-Crash Bundle-Guard Contract

    @Test("NativeNotificationService strictly guards UNUserNotificationCenter.current() behind .app bundle & bundleIdentifier check")
    func verifyNativeNotificationServiceBundleGuardContract() throws {
        let serviceURL = Self.repoRoot.appendingPathComponent(
            "Sources/HimalayaInfra/Notifications/NativeNotificationService.swift"
        )
        let source = try String(contentsOf: serviceURL, encoding: .utf8)

        #expect(source.contains("bundle.bundleURL.pathExtension.lowercased() == \"app\""))
        #expect(source.contains("bundle.bundleIdentifier != nil"))
        #expect(source.contains("guard hasValidAppBundle else { return nil }"))
        #expect(!source.contains("try!"))
        #expect(!source.contains(".write(to:"))

        // Ensure UNUserNotificationCenter.current() appears ONLY once in executable code inside resolvedCenter()
        let codeLines = source
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let currentOccurrences = codeLines.components(separatedBy: "UNUserNotificationCenter.current()").count - 1
        #expect(currentOccurrences == 1, "UNUserNotificationCenter.current() must only be called inside the bundle-guarded helper")

        // Ensure init never calls requestAuthorization or UNUserNotificationCenter.current()
        if let initRange = source.range(of: "public init(bundle: Bundle = .main)"),
           let authRange = source.range(
               of: "public func authorizationStatus()",
               range: initRange.upperBound..<source.endIndex
           )
        {
            let initSlice = String(source[initRange.lowerBound..<authRange.lowerBound])
            #expect(!initSlice.contains("requestAuthorization"))
            #expect(!initSlice.contains("UNUserNotificationCenter.current()"))
        } else {
            Issue.record("Expected LiveNativeNotificationService.init(bundle:) and authorizationStatus() declarations")
        }
    }
}

private extension ProxyAlertCause {
    static var proxyOutageToAlertCause: ProxyAlertCause { .proxyUnreachable }
}
