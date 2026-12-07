import Foundation
import HimalayaCore
import Testing

@Suite("Leak Security Open Sanctuary Formal BFS Model Checks")
struct LeakSecurityFormalTests {

    // MARK: - 1. LeakClearHistoryGate Exhaustive BFS (Deadlock Freedom, Liveness, Monotonic Gen, Empty-Events)

    private struct ClearHistoryBFSState: Hashable {
        let phase: LeakClearHistoryGate.Phase
        let hasEvents: Bool
    }

    @Test("BFS 1: LeakClearHistoryGate proves deadlock freedom, liveness to idle, monotonic generation isolation, and pessimistic empty-events invariants")
    func verifyLeakClearHistoryGateExhaustiveBFS() {
        let initialStates = [
            ClearHistoryBFSState(phase: .idle, hasEvents: false),
            ClearHistoryBFSState(phase: .idle, hasEvents: true)
        ]

        var visited: Set<ClearHistoryBFSState> = []
        var adjacency: [ClearHistoryBFSState: Set<ClearHistoryBFSState>] = [:]
        var queue: [ClearHistoryBFSState] = []

        for s in initialStates {
            if visited.insert(s).inserted {
                queue.append(s)
            }
        }

        var violations = 0
        var deadlocks = 0
        var edges = 0
        var staleDisarmsTested = 0
        var staleClearsTested = 0
        var emptyArmChecks = 0
        var commitClearTransitions = 0

        let gens: [UInt64] = [0, 1, 2, 3]
        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            let activeGen = state.phase.activeGeneration
            let nextGen: UInt64 = activeGen >= 3 ? 1 : (activeGen + 1)

            // Build finite event universe covering matching, stale, and future generations + event count toggles
            var events: [LeakClearHistoryGate.Event] = [
                .arm(hasEvents: state.hasEvents),
                .cancelArm,
                .confirm(hasEvents: state.hasEvents),
                .eventsCountChanged(count: 0),
                .eventsCountChanged(count: 3),
                .reset
            ]
            for g in gens {
                events.append(.disarmTimerFired(generation: g))
                events.append(.clearCompleted(generation: g))
                events.append(.clearFailed(generation: g, reason: "disk_err"))
            }

            var outgoing: Set<ClearHistoryBFSState> = []

            for event in events {
                var gate = LeakClearHistoryGate(phase: state.phase, nextGeneration: nextGen)
                let effects = gate.transition(event)
                edges += 1

                // Invariant A: .arm NEVER emits .commitClear (pessimistic 2-step destructive gate)
                if case .arm(let hasEv) = event {
                    if effects.contains(where: { if case .commitClear = $0 { return true }; return false }) {
                        violations += 1
                    }
                    if !hasEv {
                        emptyArmChecks += 1
                        if gate.isArmed {
                            violations += 1
                        }
                    }
                }

                // Invariant B: .confirm(hasEvents: false) NEVER commits clear and always disarms to .idle
                if case .confirm(let hasEv) = event {
                    if !hasEv {
                        if effects.contains(where: { if case .commitClear = $0 { return true }; return false }) {
                            violations += 1
                        }
                        if case .armed = state.phase, gate.phase != .idle {
                            violations += 1
                        }
                    } else if case .armed(let armedGen) = state.phase {
                        if gate.phase != .clearing(generation: armedGen)
                            || !effects.contains(.commitClear(generation: armedGen))
                            || !effects.contains(.cancelDisarmTimer)
                        {
                            violations += 1
                        }
                        commitClearTransitions += 1
                    }
                }

                // Invariant C: Monotonic generation isolation for stale disarm timer
                if case .disarmTimerFired(let firedGen) = event,
                   case .armed(let armedGen) = state.phase
                {
                    if firedGen != armedGen {
                        staleDisarmsTested += 1
                        if gate.phase != .armed(generation: armedGen) {
                            violations += 1
                        }
                    } else if gate.phase != .idle {
                        violations += 1
                    }
                }

                // Invariant D: Monotonic generation isolation for stale clearCompleted / clearFailed
                if case .clearing(let clearGen) = state.phase {
                    switch event {
                    case .clearCompleted(let completedGen):
                        if completedGen != clearGen {
                            staleClearsTested += 1
                            if gate.phase != .clearing(generation: clearGen) {
                                violations += 1
                            }
                        } else if gate.phase != .idle {
                            violations += 1
                        }
                    case .clearFailed(let failedGen, let reason):
                        if failedGen != clearGen {
                            staleClearsTested += 1
                            if gate.phase != .clearing(generation: clearGen) {
                                violations += 1
                            }
                        } else if gate.phase != .idle || gate.lastFailureMessage != reason {
                            violations += 1
                        }
                    default:
                        break
                    }
                }

                // Invariant E: Empty events count auto-disarms .armed -> .idle
                if case .eventsCountChanged(let count) = event, count == 0, case .armed = state.phase {
                    if gate.phase != .idle || !effects.contains(.cancelDisarmTimer) {
                        violations += 1
                    }
                }

                let nextHasEvents: Bool = switch event {
                case .eventsCountChanged(let count): count > 0
                case .clearCompleted(let g) where state.phase == .clearing(generation: g): false
                default: state.hasEvents
                }

                let normalizedPhase: LeakClearHistoryGate.Phase = switch gate.phase {
                case .idle: .idle
                case .armed(let g): .armed(generation: ((g - 1) % 3) + 1)
                case .clearing(let g): .clearing(generation: ((g - 1) % 3) + 1)
                }

                let nextState = ClearHistoryBFSState(phase: normalizedPhase, hasEvents: nextHasEvents)
                outgoing.insert(nextState)
                if visited.insert(nextState).inserted {
                    queue.append(nextState)
                }
            }

            if outgoing.isEmpty {
                deadlocks += 1
            }
            adjacency[state] = outgoing
        }

        // Liveness check via reverse BFS from all .idle states: EVERY reachable state must reach .idle.
        var reverseAdj: [ClearHistoryBFSState: [ClearHistoryBFSState]] = [:]
        for (src, dsts) in adjacency {
            for dst in dsts {
                reverseAdj[dst, default: []].append(src)
            }
        }
        var canReachIdle: Set<ClearHistoryBFSState> = []
        var revQueue: [ClearHistoryBFSState] = []
        for s in visited where s.phase == .idle {
            if canReachIdle.insert(s).inserted {
                revQueue.append(s)
            }
        }
        var rIdx = 0
        while rIdx < revQueue.count {
            let cur = revQueue[rIdx]
            rIdx += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachIdle.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(violations == 0, "LeakClearHistoryGate invariant violations detected: \(violations)")
        #expect(deadlocks == 0, "LeakClearHistoryGate deadlock states detected: \(deadlocks)")
        #expect(canReachIdle.count == visited.count, "Liveness violated: \(visited.count - canReachIdle.count) states cannot reach .idle")
        #expect(visited.count >= 10, "Anti-false-green: expected >= 10 reachable ClearHistory states, got \(visited.count)")
        #expect(edges >= 150, "Anti-false-green: expected >= 150 transitions explored, got \(edges)")
        #expect(staleDisarmsTested >= 6, "Anti-false-green: stale disarm generation isolation must be exercised")
        #expect(staleClearsTested >= 6, "Anti-false-green: stale clear completion/failure isolation must be exercised")
        #expect(emptyArmChecks >= 1, "Anti-false-green: empty-events arm check must be exercised")
        #expect(commitClearTransitions >= 3, "Anti-false-green: real confirm -> commitClear transitions must be exercised")
    }

    // MARK: - 2. LeakTimezoneAlertOptimisticMachine Exhaustive BFS (Rapid Double-Taps & Out-of-Order Failure Linearizability)

    private struct InFlightToggleWrite: Hashable {
        let revision: UInt64
        let targetEnabled: Bool
    }

    private struct TimezoneOptimisticBFSState: Hashable {
        let machine: LeakTimezoneAlertOptimisticMachine
        let inFlight: Set<InFlightToggleWrite>
    }

    @Test("BFS 2: LeakTimezoneAlertOptimisticMachine proves linearizability under rapid double-taps and out-of-order async write failures")
    func verifyLeakTimezoneAlertOptimisticMachineExhaustiveBFS() {
        let maxRevision: UInt64 = 4
        let startStates = [
            TimezoneOptimisticBFSState(machine: LeakTimezoneAlertOptimisticMachine(initialEnabled: false), inFlight: []),
            TimezoneOptimisticBFSState(machine: LeakTimezoneAlertOptimisticMachine(initialEnabled: true), inFlight: [])
        ]

        var visited: Set<TimezoneOptimisticBFSState> = []
        var queue: [TimezoneOptimisticBFSState] = []
        for s in startStates {
            if visited.insert(s).inserted {
                queue.append(s)
            }
        }

        var violations = 0
        var edges = 0
        var staleFailureIgnoredCount = 0
        var latestFailureRollbackCount = 0
        var staleSuccessIgnoredCount = 0
        var settledEqualityChecks = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1
            let m = state.machine

            // Invariant 1: Whenever no writes are in-flight, displayedEnabled MUST equal lastCommittedEnabled
            if state.inFlight.isEmpty {
                settledEqualityChecks += 1
                if m.displayedEnabled != m.lastCommittedEnabled {
                    violations += 1
                }
            }

            // Action A: User toggles (if within bounded revision budget so BFS terminates cleanly)
            if m.currentRevision < maxRevision {
                for nextVal in [false, true] {
                    var nextM = m
                    let effects = nextM.transition(.setEnabled(nextVal))
                    edges += 1

                    if nextVal == m.displayedEnabled {
                        if effects != [.none] || nextM != m {
                            violations += 1
                        }
                    } else {
                        // Must immediately flip displayedEnabled optimistically and emit .persist(rev, nextVal)
                        if nextM.displayedEnabled != nextVal || nextM.currentRevision != m.currentRevision + 1 {
                            violations += 1
                        }
                        if effects != [.persist(revision: nextM.currentRevision, enabled: nextVal)] {
                            violations += 1
                        }
                        var nextInFlight = state.inFlight
                        nextInFlight.insert(InFlightToggleWrite(revision: nextM.currentRevision, targetEnabled: nextVal))
                        let nextState = TimezoneOptimisticBFSState(machine: nextM, inFlight: nextInFlight)
                        if visited.insert(nextState).inserted {
                            queue.append(nextState)
                        }
                    }
                }
            }

            // Action B: ANY in-flight write may complete (success OR failure) in ANY order!
            for write in state.inFlight {
                var remaining = state.inFlight
                remaining.remove(write)

                // B1. Async write SUCCEEDS
                do {
                    var nextM = m
                    _ = nextM.transition(.persistSucceeded(revision: write.revision, persistedEnabled: write.targetEnabled))
                    edges += 1

                    if write.revision < m.lastCommittedRevision {
                        staleSuccessIgnoredCount += 1
                        if nextM.lastCommittedEnabled != m.lastCommittedEnabled {
                            violations += 1
                        }
                    } else if nextM.lastCommittedEnabled != write.targetEnabled
                        || nextM.lastCommittedRevision != write.revision
                    {
                        violations += 1
                    }
                    if write.revision == m.currentRevision {
                        if nextM.displayedEnabled != write.targetEnabled
                            || nextM.syncStatus != .saved(revision: write.revision)
                        {
                            violations += 1
                        }
                    } else if case .rolledBack = m.syncStatus {
                        // Newer revision already failed & rolled back; older commit converging disk truth must also converge displayedEnabled
                        if nextM.displayedEnabled != nextM.lastCommittedEnabled {
                            violations += 1
                        }
                    } else if nextM.displayedEnabled != m.displayedEnabled {
                        // Older success must never overwrite an active newer optimistic/saved toggle!
                        violations += 1
                    }

                    let nextState = TimezoneOptimisticBFSState(machine: nextM, inFlight: remaining)
                    if visited.insert(nextState).inserted {
                        queue.append(nextState)
                    }
                }

                // B2. Async write FAILS
                do {
                    var nextM = m
                    _ = nextM.transition(.persistFailed(revision: write.revision, reason: "EIO"))
                    edges += 1

                    if write.revision != m.currentRevision {
                        // CRITICAL LINEARIZABILITY INVARIANT:
                        // Failed older revision NEVER rolls back a newer toggle!
                        staleFailureIgnoredCount += 1
                        if nextM.displayedEnabled != m.displayedEnabled || nextM.syncStatus != m.syncStatus {
                            violations += 1
                        }
                    } else if case .saving(let savingRev) = m.syncStatus, savingRev == write.revision {
                        // Failed latest revision ALWAYS rolls back to lastCommittedEnabled!
                        latestFailureRollbackCount += 1
                        if nextM.displayedEnabled != m.lastCommittedEnabled
                            || nextM.syncStatus != .rolledBack(reason: "EIO")
                        {
                            violations += 1
                        }
                    }

                    let nextState = TimezoneOptimisticBFSState(machine: nextM, inFlight: remaining)
                    if visited.insert(nextState).inserted {
                        queue.append(nextState)
                    }
                }
            }

            // Action C: External sync while idle/settled vs while saving
            for extVal in [false, true] {
                var nextM = m
                _ = nextM.transition(.externalSync(enabled: extVal))
                edges += 1
                if case .saving = m.syncStatus {
                    // Must ignore externalSync while saving so optimistic toggle isn't torn
                    if nextM != m {
                        violations += 1
                    }
                } else if nextM.displayedEnabled != extVal || nextM.lastCommittedEnabled != extVal {
                    violations += 1
                }
            }
        }

        #expect(violations == 0, "LeakTimezoneAlertOptimisticMachine linearizability violations: \(violations)")
        #expect(visited.count >= 80, "Anti-false-green: expected >= 80 reachable optimistic states, got \(visited.count)")
        #expect(edges >= 400, "Anti-false-green: expected >= 400 transitions explored, got \(edges)")
        #expect(staleFailureIgnoredCount >= 20, "Anti-false-green: stale out-of-order write failures must be explored")
        #expect(latestFailureRollbackCount >= 20, "Anti-false-green: latest write failure rollbacks must be explored")
        #expect(staleSuccessIgnoredCount >= 5, "Anti-false-green: out-of-order stale write successes must be explored")
        #expect(settledEqualityChecks >= 20, "Anti-false-green: settled equality checks must be non-empty")
    }

    // MARK: - 3. LeakHitstopSlotMachine Exhaustive BFS (Monotonic Token Isolation & Bounded Expiry)

    @Test("BFS 3: LeakHitstopSlotMachine proves monotonic token isolation and bounded expiry across overlapping hitstops")
    func verifyLeakHitstopSlotMachineExhaustiveBFS() {
        let idA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let idB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let kinds: [LeakHitstopSlotMachine.SlotKind] = [.copyIP, .auditCompleted, .copyEvent(idA), .copyEvent(idB)]
        let tokens: [UInt64] = [0, 1, 2, 3]

        var visited: Set<LeakHitstopSlotMachine.State> = [.idle]
        var queue: [LeakHitstopSlotMachine.State] = [.idle]

        var violations = 0
        var edges = 0
        var staleExpiryIgnoredCount = 0
        var overlappingReplacesCount = 0
        var matchingExpiryClearedCount = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            let activeToken: UInt64 = switch state {
            case .idle: 0
            case .confirmed(_, let t): t
            }
            let nextToken: UInt64 = activeToken >= 3 ? 1 : (activeToken + 1)

            // 1. Trigger each slot kind (including overlapping confirmations)
            for kind in kinds {
                var machine = LeakHitstopSlotMachine(state: state, nextToken: nextToken)
                let effects = machine.transition(.trigger(kind))
                edges += 1

                guard case .confirmed(let newKind, let newToken) = machine.state else {
                    violations += 1
                    continue
                }
                if newKind != kind || newToken != nextToken {
                    violations += 1
                }
                if state != .idle {
                    overlappingReplacesCount += 1
                    if newToken == activeToken || effects != [.cancelExpiry, .scheduleExpiry(token: newToken)] {
                        violations += 1
                    }
                } else if effects != [.scheduleExpiry(token: newToken)] {
                    violations += 1
                }

                if visited.insert(machine.state).inserted {
                    queue.append(machine.state)
                }
            }

            // 2. Expire with every token in [0...3]
            for token in tokens {
                var machine = LeakHitstopSlotMachine(state: state, nextToken: nextToken)
                _ = machine.transition(.expire(token: token))
                edges += 1

                switch state {
                case .idle:
                    if machine.state != .idle {
                        violations += 1
                    }
                case .confirmed(let activeKind, let curToken):
                    if token != curToken {
                        staleExpiryIgnoredCount += 1
                        if machine.state != .confirmed(kind: activeKind, token: curToken) {
                            violations += 1
                        }
                    } else {
                        matchingExpiryClearedCount += 1
                        if machine.state != .idle {
                            violations += 1
                        }
                    }
                }
            }

            // 3. Explicit clear always reaches .idle
            var clearMachine = LeakHitstopSlotMachine(state: state, nextToken: nextToken)
            let clearEffects = clearMachine.transition(.clear)
            edges += 1
            if clearMachine.state != .idle {
                violations += 1
            }
            if state != .idle && clearEffects != [.cancelExpiry] {
                violations += 1
            }
            if state == .idle && clearEffects != [.none] {
                violations += 1
            }
        }

        #expect(violations == 0, "LeakHitstopSlotMachine invariant violations: \(violations)")
        #expect(visited.count == 1 + kinds.count * 3, "Expected all 13 reachable hitstop states (1 idle + 4 kinds x 3 tokens), got \(visited.count)")
        #expect(edges >= 100, "Anti-false-green: expected >= 100 hitstop transitions, got \(edges)")
        #expect(staleExpiryIgnoredCount >= 36, "Anti-false-green: stale expiry token isolation must be verified")
        #expect(overlappingReplacesCount >= 48, "Anti-false-green: overlapping hitstop transitions must be verified")
        #expect(matchingExpiryClearedCount >= 12, "Anti-false-green: bounded expiry to .idle must be verified")
    }

    // MARK: - 4. LeakSecurityLayoutTier Exhaustive Width & ±7pt Hysteresis Proof

    @Test("BFS 4: LeakSecurityLayoutTier proves ±7pt hysteresis invariance around 640pt and 480pt with zero 1px boundary oscillation across 300...1000")
    func verifyLeakSecurityLayoutTierHysteresisInvariance() {
        #expect(LeakSecurityLayoutTier.wideBreakpoint == 640)
        #expect(LeakSecurityLayoutTier.narrowBreakpoint == 480)
        #expect(LeakSecurityLayoutTier.hysteresisHalfBand == 7)

        // Stateless boundary truth
        #expect(LeakSecurityLayoutTier.classify(width: 640) == .wide)
        #expect(LeakSecurityLayoutTier.classify(width: 639.9) == .compact)
        #expect(LeakSecurityLayoutTier.classify(width: 480) == .compact)
        #expect(LeakSecurityLayoutTier.classify(width: 479.9) == .narrow)
        #expect(LeakSecurityLayoutTier.classify(width: .nan) == .wide)
        #expect(LeakSecurityLayoutTier.classify(width: .infinity) == .wide)

        // Exact deadbands: [633, 647) around 640pt, [473, 487) around 480pt
        #expect(LeakSecurityLayoutTier.classify(width: 633, current: .wide) == .wide)
        #expect(LeakSecurityLayoutTier.classify(width: 632.9, current: .wide) == .compact)
        #expect(LeakSecurityLayoutTier.classify(width: 646.9, current: .compact) == .compact)
        #expect(LeakSecurityLayoutTier.classify(width: 647, current: .compact) == .wide)

        #expect(LeakSecurityLayoutTier.classify(width: 473, current: .compact) == .compact)
        #expect(LeakSecurityLayoutTier.classify(width: 472.9, current: .compact) == .narrow)
        #expect(LeakSecurityLayoutTier.classify(width: 486.9, current: .narrow) == .narrow)
        #expect(LeakSecurityLayoutTier.classify(width: 487, current: .narrow) == .compact)

        // Direct multi-tier jumps
        #expect(LeakSecurityLayoutTier.classify(width: 400, current: .wide) == .narrow)
        #expect(LeakSecurityLayoutTier.classify(width: 700, current: .narrow) == .wide)

        // Exhaustive 1px jitter proof across ALL widths 300...1000 and ALL initial tiers
        var jitterChecks = 0
        var oscillations = 0
        var monotonicityViolations = 0

        let rank: (LeakSecurityLayoutTier) -> Int = { tier in
            switch tier {
            case .narrow: 0
            case .compact: 1
            case .wide: 2
            }
        }

        for w in 300...1000 {
            let width = Double(w)
            for startTier in LeakSecurityLayoutTier.allCases {
                // Settle at width w, then apply ±1px, ±3px, ±6px jitter bursts (all strictly < 14px full deadband)
                let settled = LeakSecurityLayoutTier.classify(width: width, current: startTier)

                // Monotonicity check: single-step widening never lowers rank, narrowing never raises rank
                let wider = LeakSecurityLayoutTier.classify(width: width + 1, current: settled)
                let narrower = LeakSecurityLayoutTier.classify(width: width - 1, current: settled)
                if rank(wider) < rank(settled) || rank(narrower) > rank(settled) {
                    monotonicityViolations += 1
                }

                // 1px oscillation probe: if a transition occurs at w -> w+1, moving back to w MUST NOT flip back!
                if wider != settled {
                    let backToW = LeakSecurityLayoutTier.classify(width: width, current: wider)
                    if backToW != wider {
                        oscillations += 1
                    }
                    // Even a 6px pullback after crossing must not immediately snap back
                    let pullback6 = LeakSecurityLayoutTier.classify(width: width - 5, current: wider)
                    if pullback6 != wider {
                        oscillations += 1
                    }
                }
                if narrower != settled {
                    let backToW = LeakSecurityLayoutTier.classify(width: width, current: narrower)
                    if backToW != narrower {
                        oscillations += 1
                    }
                    let push6 = LeakSecurityLayoutTier.classify(width: width + 5, current: narrower)
                    if push6 != narrower {
                        oscillations += 1
                    }
                }

                jitterChecks += 1
            }
        }

        #expect(jitterChecks == 701 * 3, "Anti-false-green: expected 2103 width x tier jitter checks")
        #expect(oscillations == 0, "Detected \(oscillations) boundary oscillations within ±7pt hysteresis band")
        #expect(monotonicityViolations == 0, "Detected \(monotonicityViolations) tier monotonicity violations")

        // Explicit total measurement state machine (LeakSecurityLayoutState): .unmeasured -> .measured(tier)
        var layoutState: LeakSecurityLayoutState = .unmeasured
        #expect(layoutState.resolvedTier == .wide)
        layoutState.update(width: 0)
        layoutState.update(width: -10)
        layoutState.update(width: .nan)
        layoutState.update(width: .infinity)
        #expect(layoutState == .unmeasured, "Invalid/non-positive widths must leave .unmeasured untouched")

        // First real measurement enters exact stateless breakpoint tier without prior hysteresis bias
        layoutState.update(width: 639.0)
        #expect(layoutState == .measured(.compact))
        #expect(layoutState.resolvedTier == .compact)
        // Subsequent measurements enforce ±7pt hysteresis deadband
        layoutState.update(width: 646.0)
        #expect(layoutState == .measured(.compact))
        layoutState.update(width: 647.0)
        #expect(layoutState == .measured(.wide))
        layoutState.update(width: 634.0)
        #expect(layoutState == .measured(.wide))
        layoutState.update(width: 472.0)
        #expect(layoutState == .measured(.narrow))
    }

    // MARK: - 5. LeakPostureVerdict Exhaustive Cartesian Product (Anti-Vacuously-True Proof)

    @Test("BFS 5: LeakPostureVerdict exhaustive product proves strict Anti-Vacuously-True biconditional, hard-leak precedence, and fail-closed auto-expand")
    func verifyLeakPostureVerdictExhaustiveProduct() {
        let dualPaths: [DualPathLeakStatus] = [
            .untested,
            .gatewayManaged(country: "US"),
            .isolated(proxyCountry: "US", directCountry: "CN"),
            .leaked(sharedMaskedIP: "198.51.•••.•••"),
            .inconclusive("Direct baseline timed out")
        ]
        let ipv6States: [IPv6LeakStatus] = [
            .untested,
            .passiveNoLocalIPv6,
            .localInterfaceExposed,
            .verifiedClean,
            .leaked(maskedIPv6: "2001:db8:••••:••••"),
            .inconclusive("IPv6 probe timed out"),
            .unavailable
        ]
        let policyStates: [ProxyPolicyCheckSnapshot?] = [
            nil,
            ProxyPolicyCheckSnapshot(passedCount: 0, totalCount: 0, issues: []),
            ProxyPolicyCheckSnapshot(passedCount: 0, totalCount: 4, issues: ["SOCKS5h", "QUIC", "WebRTC", "NO_PROXY"]),
            ProxyPolicyCheckSnapshot(passedCount: 3, totalCount: 4, issues: ["QUIC UDP enabled"]),
            ProxyPolicyCheckSnapshot(passedCount: 3, totalCount: 4, issues: []), // unlabeled failure must still fail-closed!
            ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4, issues: []),
            ProxyPolicyCheckSnapshot(passedCount: 1, totalCount: 2, issues: ["QUIC UDP"]),
            ProxyPolicyCheckSnapshot(passedCount: 2, totalCount: 2, issues: [])
        ]

        var evaluated = 0
        var greenCases = 0
        var redCases = 0
        var gatewayNeutralCases = 0
        var violations = 0

        for dual in dualPaths {
            for v6 in ipv6States {
                for policy in policyStates {
                    for offline in [false, true] {
                        let snapshot = LeakAuditSnapshot(
                            dualPath: dual,
                            ipv6: v6,
                            policy: policy,
                            directMaskedIP: dual.isVerifiedIsolated ? "198.51.•••.•••" : nil
                        )
                        let verdict = LeakPostureVerdict.evaluate(snapshot: snapshot, proxyOffline: offline)
                        evaluated += 1

                        let expectedAllGreen = dual.isVerifiedIsolated
                            && v6.isVerifiedClean
                            && (policy != nil)
                            && (policy!.totalCount > 0)
                            && (policy!.passedCount == policy!.totalCount)
                            && !offline

                        // Biconditional Anti-Vacuously-True invariant
                        if verdict.isAllGreen != expectedAllGreen {
                            violations += 1
                        }
                        if (verdict.tone == .green) != expectedAllGreen {
                            violations += 1
                        }
                        if (verdict.kind == .allGreen) != expectedAllGreen {
                            violations += 1
                        }
                        if expectedAllGreen {
                            greenCases += 1
                        }

                        // Hard leak precedence (even when proxyOffline == true)
                        if dual.isLeaked || v6.isLeaked {
                            redCases += 1
                            if verdict.tone != .red {
                                violations += 1
                            }
                            if dual.isLeaked {
                                if case .dualPathLeaked = verdict.kind {} else { violations += 1 }
                            } else if case .ipv6Leaked = verdict.kind {} else {
                                violations += 1
                            }
                        } else if offline {
                            if verdict.kind != .proxyOffline || verdict.tone != .amber {
                                violations += 1
                            }
                        }

                        // Passive / untested / inconclusive / localExposed / gatewayManaged NEVER green
                        if v6 == .passiveNoLocalIPv6 || v6 == .untested || v6 == .localInterfaceExposed || v6 == .unavailable || dual.isGatewayManaged {
                            if verdict.isAllGreen || verdict.tone == .green {
                                violations += 1
                            }
                        }

                        // Exact auto-expand invariant (only fault rows, never timezone)
                        let dualInc: Bool = if case .inconclusive = dual { true } else { false }
                        let v6Inc: Bool = if case .inconclusive = v6 { true } else { false }

                        // Transparent gateway/TUN verdict stays neutral (never false red leak, never awaitingFirstAudit)
                        if case .gatewayManaged(let country) = dual,
                           !v6.isLeaked,
                           !offline,
                           v6 != .localInterfaceExposed,
                           !v6Inc,
                           (policy == nil || policy!.isAllPassed)
                        {
                            gatewayNeutralCases += 1
                            if verdict.kind != .transparentGatewayManaged(country: country) || verdict.tone != .neutral {
                                violations += 1
                            }
                        }
                        let expectedDualExpand = dual.isLeaked || dualInc
                        let expectedV6Expand = v6.isLeaked || v6 == .localInterfaceExposed || v6Inc
                        let expectedPolicyExpand = (policy != nil) && !(policy!.isAllPassed)

                        if verdict.autoExpandRows.contains(.dualPath) != expectedDualExpand
                            || verdict.autoExpandRows.contains(.ipv6) != expectedV6Expand
                            || verdict.autoExpandRows.contains(.policy) != expectedPolicyExpand
                            || verdict.autoExpandRows.contains(.timezone)
                        {
                            violations += 1
                        }

                        // Policy gates fail-closed consistency
                        let gates = LeakPolicyGateItem.build(from: policy)
                        if let policy, policy.totalCount > 0 {
                            if gates.isEmpty {
                                violations += 1
                            }
                            if !policy.isAllPassed && gates.allSatisfy(\.passed) {
                                violations += 1
                            }
                        } else if !gates.isEmpty {
                            violations += 1
                        }
                    }
                }
            }
        }

        #expect(evaluated == 5 * 7 * 8 * 2, "Anti-false-green: expected all 560 Cartesian states evaluated, got \(evaluated)")
        #expect(greenCases == 2, "Anti-false-green: strictly 2 all-green combinations (4/4 and 2/2 when online + isolated + verifiedClean), got \(greenCases)")
        #expect(redCases > 100, "Anti-false-green: hard-leak combinations must be non-empty")
        #expect(gatewayNeutralCases > 0, "Anti-false-green: transparent gateway/TUN neutral combinations must be non-empty")
        #expect(violations == 0, "LeakPostureVerdict exhaustive product detected \(violations) violations")
    }

    // MARK: - 6. Combined LeakAuditTruthMachine + C6 Atomic Clear + IP Auto-Mask Product BFS

    private struct CombinedTruthAndMaskState: Hashable {
        let phase: LeakAuditTruthMachine.Phase
        let snapshot: LeakAuditSnapshot
        let isIPRevealed: Bool
        let hasRawIP: Bool
    }

    @Test("BFS 6: Combined LeakAuditTruthMachine + C6 config-change atomic clear + IP auto-mask product BFS proves zero stale leak, zero leaked plaintext IP, and bounded liveness")
    func verifyCombinedTruthMachineConfigChangeAndIPAutoMaskBFS() {
        let start = CombinedTruthAndMaskState(
            phase: .idle,
            snapshot: .initial,
            isIPRevealed: false,
            hasRawIP: false
        )

        let cleanInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "US",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: false,
            directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
            directIPv6: .confirmedBlocked
        )
        let c1FailClosedInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "US",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: false,
            directBaseline: .unavailable(reason: "Direct timeout"),
            directIPv6: .confirmedBlocked
        )
        let c2FailClosedInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "US",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: true,
            directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
            directIPv6: .failedOrTimedOut(reason: "IPv6 timeout")
        )
        let leakedInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "CN",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: true,
            directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: true),
            directIPv6: .escaped(maskedIPv6: "2001:db8:••••:••••")
        )

        let policyPass = ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)

        var visited: Set<CombinedTruthAndMaskState> = [start]
        var adjacency: [CombinedTruthAndMaskState: Set<CombinedTruthAndMaskState>] = [:]
        var queue: [CombinedTruthAndMaskState] = [start]

        var violations = 0
        var edges = 0
        var c6AtomicClearsChecked = 0
        var staleGenDropsChecked = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            // Global invariant: IP can NEVER be revealed without an in-memory raw IP
            if state.isIPRevealed && !state.hasRawIP {
                violations += 1
            }

            let activeGen = state.phase.activeGeneration
            let nextGen: UInt64 = activeGen >= 2 ? 1 : (activeGen + 1)
            let staleGen: UInt64 = activeGen == 1 ? 2 : 1

            enum CombinedAction {
                case acquireEgress
                case toggleMask
                case passiveNoV6
                case passiveExposedV6
                case startAudit
                case complete(gen: UInt64, input: ActiveLeakAuditTruthInput)
                case fail(gen: UInt64)
                case requestCancel
                case cancelSettled(gen: UInt64)
                case configChanged
            }

            let actions: [CombinedAction] = [
                .acquireEgress,
                .toggleMask,
                .passiveNoV6,
                .passiveExposedV6,
                .startAudit,
                .complete(gen: activeGen, input: cleanInput),
                .complete(gen: activeGen, input: c1FailClosedInput),
                .complete(gen: activeGen, input: c2FailClosedInput),
                .complete(gen: activeGen, input: leakedInput),
                .complete(gen: staleGen, input: cleanInput),
                .fail(gen: activeGen),
                .fail(gen: staleGen),
                .requestCancel,
                .cancelSettled(gen: activeGen),
                .cancelSettled(gen: staleGen),
                .configChanged
            ]

            var outgoing: Set<CombinedTruthAndMaskState> = []

            for action in actions {
                var machine = LeakAuditTruthMachine(phase: state.phase, snapshot: state.snapshot, nextGeneration: nextGen)
                var nextRevealed = state.isIPRevealed
                var nextHasRaw = state.hasRawIP
                edges += 1

                switch action {
                case .acquireEgress:
                    nextHasRaw = true

                case .toggleMask:
                    if nextHasRaw {
                        nextRevealed.toggle()
                    } else {
                        nextRevealed = false
                    }

                case .passiveNoV6:
                    let wasGreenV6 = state.snapshot.ipv6 == .verifiedClean
                    _ = machine.transition(
                        .passiveObserved(
                            routingMode: .externalProxy,
                            localProxyReachable: true,
                            hasGlobalIPv6: false,
                            egressCountryCode: "US",
                            policy: policyPass
                        )
                    )
                    // Passive sweep must never fabricate verifiedClean from non-clean state
                    if !wasGreenV6 && machine.snapshot.ipv6 == .verifiedClean {
                        violations += 1
                    }

                case .passiveExposedV6:
                    _ = machine.transition(
                        .passiveObserved(
                            routingMode: .externalProxy,
                            localProxyReachable: true,
                            hasGlobalIPv6: true,
                            egressCountryCode: "US",
                            policy: policyPass
                        )
                    )
                    if !state.snapshot.ipv6.isLeaked && machine.snapshot.ipv6 != .localInterfaceExposed {
                        violations += 1
                    }

                case .startAudit:
                    _ = machine.transition(.startAudit(routingMode: .externalProxy))

                case .complete(let gen, let input):
                    _ = machine.transition(.auditCompleted(generation: gen, input: input))
                    if case .auditing(let aGen, _) = state.phase, gen != aGen {
                        staleGenDropsChecked += 1
                        if machine.snapshot != state.snapshot || machine.phase != state.phase {
                            violations += 1
                        }
                    }
                    if case .auditing(let aGen, _) = state.phase, gen == aGen {
                        if case .unavailable = input.directBaseline, machine.snapshot.dualPath.isVerifiedIsolated {
                            violations += 1
                        }
                        if case .failedOrTimedOut = input.directIPv6, machine.snapshot.ipv6.isVerifiedClean {
                            violations += 1
                        }
                    }

                case .fail(let gen):
                    _ = machine.transition(.auditFailed(generation: gen, reason: "net_err", hasLocalGlobalIPv6: false))
                    if case .auditing(let aGen, _) = state.phase, gen != aGen {
                        staleGenDropsChecked += 1
                        if machine.snapshot != state.snapshot || machine.phase != state.phase {
                            violations += 1
                        }
                    }

                case .requestCancel:
                    _ = machine.transition(.requestCancel)

                case .cancelSettled(let gen):
                    _ = machine.transition(.cancelSettled(generation: gen))
                    if case .canceling(let cGen, _) = state.phase, gen != cGen {
                        staleGenDropsChecked += 1
                        if machine.phase != state.phase {
                            violations += 1
                        }
                    }

                case .configChanged:
                    // C6 atomic clear + IP auto-mask contract (mirrors ProxySentinelViewModel.handleProxyConfigChanged)
                    _ = machine.transition(.proxyConfigChanged)
                    nextRevealed = false
                    nextHasRaw = false
                    c6AtomicClearsChecked += 1

                    let verdictAfterC6 = LeakPostureVerdict.evaluate(snapshot: machine.snapshot, proxyOffline: false)
                    if machine.snapshot != .initial
                        || nextRevealed
                        || nextHasRaw
                        || verdictAfterC6.isAllGreen
                        || verdictAfterC6.tone == .green
                    {
                        violations += 1
                    }
                }

                let normPhase: LeakAuditTruthMachine.Phase = switch machine.phase {
                case .idle: .idle
                case .auditing(let g, let mode): .auditing(generation: ((g - 1) % 2) + 1, routingMode: mode)
                case .canceling(let g, let inv): .canceling(generation: ((g - 1) % 2) + 1, invalidatedByConfigChange: inv)
                }

                let nextState = CombinedTruthAndMaskState(
                    phase: normPhase,
                    snapshot: machine.snapshot,
                    isIPRevealed: nextRevealed,
                    hasRawIP: nextHasRaw
                )
                outgoing.insert(nextState)
                if visited.insert(nextState).inserted {
                    queue.append(nextState)
                }
            }

            adjacency[state] = outgoing
        }

        // Liveness check: EVERY reachable state can reach a .phase == .idle state
        var reverseAdj: [CombinedTruthAndMaskState: [CombinedTruthAndMaskState]] = [:]
        for (src, dsts) in adjacency {
            for dst in dsts {
                reverseAdj[dst, default: []].append(src)
            }
        }
        var canReachIdle: Set<CombinedTruthAndMaskState> = []
        var revQueue: [CombinedTruthAndMaskState] = []
        for s in visited where s.phase == .idle {
            if canReachIdle.insert(s).inserted {
                revQueue.append(s)
            }
        }
        var rIdx = 0
        while rIdx < revQueue.count {
            let cur = revQueue[rIdx]
            rIdx += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachIdle.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(violations == 0, "Combined Truth+Mask+C6 BFS violations: \(violations)")
        #expect(canReachIdle.count == visited.count, "Liveness violated: \(visited.count - canReachIdle.count) states cannot reach .idle")
        #expect(visited.count >= 120, "Anti-false-green: expected >= 120 combined product states, got \(visited.count)")
        #expect(edges >= 1_800, "Anti-false-green: expected >= 1800 edges explored, got \(edges)")
        #expect(c6AtomicClearsChecked >= 120, "Anti-false-green: C6 atomic clear must be verified from every reachable state")
        #expect(staleGenDropsChecked >= 80, "Anti-false-green: stale generation drops must be exercised")
    }
}
