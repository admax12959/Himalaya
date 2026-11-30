import Testing
import HimalayaCore

@Suite("Exhaustive BFS Model Checker (4 Formal State Machines)")
struct ExhaustiveBFSModelCheckerTests {

    private func runBFS<State: Hashable, Event>(
        initialStates: [State],
        events: [Event],
        step: (State, Event) -> (State, Bool) // returns (nextState, invariantHeld)
    ) -> (statesVisited: Int, edgesExplored: Int, violations: Int) {
        var visited = Set<State>(initialStates)
        var queue = initialStates
        var head = 0
        var edges = 0
        var violations = 0

        while head < queue.count {
            let current = queue[head]
            head += 1

            for event in events {
                edges += 1
                let (next, ok) = step(current, event)
                if !ok {
                    violations += 1
                }
                if !visited.contains(next) {
                    visited.insert(next)
                    queue.append(next)
                }
            }
        }
        return (visited.count, edges, violations)
    }

    @Test("LaunchGateMachine exhaustive BFS invariants")
    func verifyLaunchGateMachine() {
        let events: [LaunchGateMachine.Event] = [
            .startGate(requireInternetProbe: false),
            .startGate(requireInternetProbe: true),
            .socks5Succeeded(requireInternetProbe: false),
            .socks5Succeeded(requireInternetProbe: true),
            .socks5TransientFailure,
            .socks5HttpOnlyDetected,
            .socks5AuthRequired,
            .internetSucceeded,
            .internetFailed,
            .cancel,
            .reset
        ]

        let result = runBFS(
            initialStates: [LaunchGateMachine.State.idle],
            events: events
        ) { state, event in
            var m = LaunchGateMachine(maxAttempts: 3, initialState: state)
            let effects = m.transition(event: event)
            let emittedExec = effects.contains(.execTarget)

            // Safety Invariant 1: execTarget may ONLY be emitted when transitioning into readyToExec
            let inv1 = !emittedExec || (m.state == .readyToExec)
            // Safety Invariant 2: blocked state never emits execTarget
            let inv2: Bool = {
                if case .blocked = m.state { return !emittedExec }
                return true
            }()
            // Safety Invariant 3: httpOnly / authRequired / cancel during probing MUST fail-closed into blocked
            let inv3: Bool = {
                if case .probingSocks5 = state {
                    if event == .socks5HttpOnlyDetected { return m.state == .blocked(reason: .httpOnlyPort) }
                    if event == .socks5AuthRequired { return m.state == .blocked(reason: .authRequired) }
                    if event == .cancel { return m.state == .blocked(reason: .cancelled) }
                }
                return true
            }()
            // Safety Invariant 4: attempt 3 transient failure MUST block as unreachable
            let inv4: Bool = {
                if state == .probingSocks5(attempt: 3), event == .socks5TransientFailure {
                    return m.state == .blocked(reason: .unreachable)
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 10)
        #expect(result.edgesExplored >= 110)
    }

    @Test("RuntimeBuildMachine exhaustive BFS invariants")
    func verifyRuntimeBuildMachine() {
        let events: [RuntimeBuildMachine.Event] = [
            .checkRuntime,
            .runtimeUpToDate,
            .runtimeNeedsRebuild,
            .forceRebuild,
            .stageSucceeded,
            .stageFailed,
            .invalidate
        ]

        let result = runBFS(
            initialStates: [RuntimeBuildMachine.State.notBuilt, .ready],
            events: events
        ) { state, event in
            var m = RuntimeBuildMachine(initialState: state)
            _ = m.transition(event: event)

            // Safety Invariant 1: 6 stages progress strictly in monotonic order
            let inv1: Bool = {
                if case .rebuilding(let fromStage, _) = state,
                   event == .stageSucceeded,
                   case .rebuilding(let toStage, _) = m.state {
                    return toStage.rawValue == fromStage.rawValue + 1
                }
                return true
            }()

            // Safety Invariant 2: Failure at any stage preserves previous valid copy
            let inv2: Bool = {
                if case .rebuilding(_, let hadValid) = state, event == .stageFailed {
                    return m.state == .failed(preservedValid: hadValid) && m.hasUsableRuntime == hadValid
                }
                return true
            }()

            return (m.state, inv1 && inv2)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 18)
        #expect(result.edgesExplored >= 126)
    }

    @Test("OriginalAppGuardMachine exhaustive BFS invariants")
    func verifyOriginalAppGuardMachine() {
        let events: [OriginalAppGuardMachine.Event] = [
            .enable,
            .disable,
            .appLaunched(pid: 1001, kind: .originalTarget),
            .appLaunched(pid: 1002, kind: .himalayaRuntimeCopy),
            .appLaunched(pid: 1003, kind: .himalayaSelf),
            .appLaunched(pid: 1004, kind: .unrelated),
            .appLaunched(pid: 0, kind: .originalTarget),
            .interceptionCompleted
        ]

        let result = runBFS(
            initialStates: [OriginalAppGuardMachine.State.disabled],
            events: events
        ) { state, event in
            var m = OriginalAppGuardMachine(safeMode: true, initialState: state)
            let effects = m.transition(event: event)

            let killed = effects.contains { effect in
                if case .terminateOriginalAndRelaunchIsolated = effect { return true }
                return false
            }

            // Safety Invariant: safeMode NEVER terminates runtime copy, self, or unrelated apps
            let inv: Bool = {
                if case .appLaunched(let pid, let kind) = event {
                    if kind != .originalTarget || pid <= 0 {
                        return !killed
                    }
                }
                return true
            }()

            return (m.state, inv)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 3)
        #expect(result.edgesExplored >= 24)
    }

    @Test("ManagedSingBoxMachine exhaustive BFS invariants")
    func verifyManagedSingBoxMachine() {
        let events: [ManagedSingBoxMachine.Event] = [
            .beginInstall,
            .installSucceeded(hasExistingConfig: false),
            .installSucceeded(hasExistingConfig: true),
            .installFailed,
            .beginValidate,
            .validationSucceeded,
            .validationFailed,
            .startRequested(pid: 500, port: 2081),
            .startFailed,
            .stopRequested,
            .processExited(unexpected: false),
            .processExited(unexpected: true),
            .watchdogTick(pid: 501, port: 2081),
            .binaryRemoved
        ]

        let result = runBFS(
            initialStates: [ManagedSingBoxMachine.State.notInstalled],
            events: events
        ) { state, event in
            var m = ManagedSingBoxMachine(initialState: state)
            let effects = m.transition(event: event)
            let spawned = effects.contains { eff in
                if case .spawnProcess = eff { return true }
                return false
            }

            // Invariant 1: validationFailed NEVER loses hadPreviousGood
            let inv1: Bool = {
                if case .validating(let hadGood) = state, event == .validationFailed {
                    return m.state == .failed(hadPreviousGood: hadGood, reason: .validationFailed)
                }
                return true
            }()

            // Invariant 2: watchdogTick NEVER starts when manuallyPaused, notInstalled, installing, or validating
            let inv2: Bool = {
                if case .watchdogTick = event {
                    switch state {
                    case .notInstalled, .installing, .validating:
                        return !spawned
                    case .stopped(_, true):
                        return !spawned
                    default:
                        return true
                    }
                }
                return true
            }()

            // Invariant 3: running is ONLY reachable with valid config
            let inv3: Bool = {
                if case .running = m.state {
                    return m.hasValidConfig
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 14)
        #expect(result.edgesExplored >= 196)
    }

    @Test("Combined 4-machine state space meets formal coverage floor (59+ states / 784+ edges)")
    func verifyCombinedStateSpaceFloor() {
        // Explore combined state spaces including richer retry/port/pid configurations
        var totalStates = 0
        var totalEdges = 0

        // 1. LaunchGateMachine (maxAttempts = 3)
        let gateEvents: [LaunchGateMachine.Event] = [
            .startGate(requireInternetProbe: false), .startGate(requireInternetProbe: true),
            .socks5Succeeded(requireInternetProbe: false), .socks5Succeeded(requireInternetProbe: true),
            .socks5TransientFailure, .socks5HttpOnlyDetected, .socks5AuthRequired,
            .internetSucceeded, .internetFailed, .cancel, .reset
        ]
        let g = runBFS(initialStates: [LaunchGateMachine.State.idle], events: gateEvents) { s, e in
            var m = LaunchGateMachine(maxAttempts: 3, initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += g.statesVisited
        totalEdges += g.edgesExplored

        // 2. RuntimeBuildMachine
        let buildEvents: [RuntimeBuildMachine.Event] = [
            .checkRuntime, .runtimeUpToDate, .runtimeNeedsRebuild,
            .forceRebuild, .stageSucceeded, .stageFailed, .invalidate
        ]
        let b = runBFS(initialStates: [RuntimeBuildMachine.State.notBuilt, .ready], events: buildEvents) { s, e in
            var m = RuntimeBuildMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += b.statesVisited
        totalEdges += b.edgesExplored

        // 3. OriginalAppGuardMachine (with 2 distinct target PIDs)
        let guardEvents: [OriginalAppGuardMachine.Event] = [
            .enable, .disable,
            .appLaunched(pid: 1001, kind: .originalTarget),
            .appLaunched(pid: 1002, kind: .originalTarget),
            .appLaunched(pid: 1003, kind: .himalayaRuntimeCopy),
            .appLaunched(pid: 1004, kind: .himalayaSelf),
            .appLaunched(pid: 1005, kind: .unrelated),
            .interceptionCompleted
        ]
        let ag = runBFS(initialStates: [OriginalAppGuardMachine.State.disabled], events: guardEvents) { s, e in
            var m = OriginalAppGuardMachine(safeMode: true, initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += ag.statesVisited
        totalEdges += ag.edgesExplored

        let agUnsafe = runBFS(initialStates: [OriginalAppGuardMachine.State.disabled], events: guardEvents) { s, e in
            var m = OriginalAppGuardMachine(safeMode: false, initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += agUnsafe.statesVisited
        totalEdges += agUnsafe.edgesExplored

        // 4. ManagedSingBoxMachine (with 2 ports & 2 PIDs)
        let sbEvents: [ManagedSingBoxMachine.Event] = [
            .beginInstall,
            .installSucceeded(hasExistingConfig: false),
            .installSucceeded(hasExistingConfig: true),
            .installFailed,
            .beginValidate,
            .validationSucceeded,
            .validationFailed,
            .startRequested(pid: 500, port: 2081),
            .startRequested(pid: 501, port: 7890),
            .startRequested(pid: 504, port: 7897),
            .startFailed,
            .stopRequested,
            .processExited(unexpected: false),
            .processExited(unexpected: true),
            .watchdogTick(pid: 502, port: 2081),
            .watchdogTick(pid: 503, port: 7890),
            .watchdogTick(pid: 505, port: 7897),
            .binaryRemoved
        ]
        let sb = runBFS(initialStates: [ManagedSingBoxMachine.State.notInstalled], events: sbEvents) { s, e in
            var m = ManagedSingBoxMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += sb.statesVisited
        totalEdges += sb.edgesExplored

        // Also explore extended LaunchGateMachine (maxAttempts = 5) for full retry depth
        let g5 = runBFS(initialStates: [LaunchGateMachine.State.idle], events: gateEvents) { s, e in
            var m = LaunchGateMachine(maxAttempts: 5, initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += g5.statesVisited
        totalEdges += g5.edgesExplored

        #expect(totalStates >= 59, "Expected >= 59 states, got \(totalStates)")
        #expect(totalEdges >= 784, "Expected >= 784 edges, got \(totalEdges)")
    }
}
