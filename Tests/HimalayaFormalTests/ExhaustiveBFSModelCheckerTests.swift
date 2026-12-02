import Testing
import HimalayaCore

@Suite("Exhaustive BFS Model Checker (10 Formal State Machines)")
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

    @Test("RuntimeBuildMachine exhaustive BFS invariants (standard & clean modes)")
    func verifyRuntimeBuildMachine() {
        let events: [RuntimeBuildMachine.Event] = [
            .checkRuntime,
            .runtimeUpToDate,
            .runtimeNeedsRebuild,
            .forceRebuild,
            .cleanRebuild,
            .stageSucceeded,
            .stageFailed,
            .invalidate
        ]

        let result = runBFS(
            initialStates: [RuntimeBuildMachine.State.notBuilt, .ready],
            events: events
        ) { state, event in
            var m = RuntimeBuildMachine(initialState: state)
            let effects = m.transition(event: event)

            // Safety Invariant 1: stages progress strictly in monotonic order (+1)
            let inv1: Bool = {
                if case .rebuilding(let fromMode, let fromStage, _) = state,
                   event == .stageSucceeded,
                   case .rebuilding(let toMode, let toStage, _) = m.state {
                    return fromMode == toMode && toStage.rawValue == fromStage.rawValue + 1
                }
                return true
            }()

            // Safety Invariant 2: Standard rebuild failure preserves previous valid copy;
            // Clean rebuild failure NEVER falsely claims a preserved previous copy.
            let inv2: Bool = {
                if case .rebuilding(let mode, _, let hadValid) = state, event == .stageFailed {
                    let expectedPreserved = (mode == .standard) ? hadValid : false
                    return m.state == .failed(preservedValid: expectedPreserved)
                        && m.hasUsableRuntime == expectedPreserved
                        && effects == [.cleanupStagingAndPreservePrevious(expectedPreserved)]
                }
                return true
            }()

            // Safety Invariant 3: Clean rebuild clears hadPreviousValid immediately after purgingExisting
            let inv3: Bool = {
                if case .rebuilding(.clean, .purgingExisting, _) = state,
                   event == .stageSucceeded {
                    if case .rebuilding(.clean, .stagingCopy, let nextHadValid) = m.state {
                        return !nextHadValid
                    }
                    return false
                }
                return true
            }()

            // Safety Invariant 4: Mode start-stage soundness & single-flight exclusion while rebuilding
            let inv4: Bool = {
                if case .rebuilding = state,
                   (event == .forceRebuild || event == .cleanRebuild || event == .checkRuntime) {
                    return m.state == state && effects == [.none]
                }
                if case .rebuilding(let mode, let stage, _) = m.state,
                   mode == .standard {
                    return stage != .purgingExisting
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 26)
        #expect(result.edgesExplored >= 200)
    }

    @Test("RuntimeUninstallMachine exhaustive BFS invariants (confirmation gate, force escalation, single-flight)")
    func verifyRuntimeUninstallMachine() {
        let events: [RuntimeUninstallMachine.Event] = [
            .requestUninstall(mode: .standard),
            .requestUninstall(mode: .force),
            .inventoryReady(hasRunningProcesses: false, hasRemovableArtifacts: false),
            .inventoryReady(hasRunningProcesses: false, hasRemovableArtifacts: true),
            .inventoryReady(hasRunningProcesses: true, hasRemovableArtifacts: true),
            .escalateToForceConfirmation,
            .cancel,
            .confirm,
            .stageSucceeded,
            .stageFailed,
            .reset
        ]

        let result = runBFS(
            initialStates: [RuntimeUninstallMachine.State.idle],
            events: events
        ) { state, event in
            var m = RuntimeUninstallMachine(initialState: state)
            let effects = m.transition(event: event)
            let next = m.state

            // Invariant 1 (Mandatory Confirmation Gate): NEVER enter .executing unless previously .awaitingConfirmation on .confirm
            if case .executing = next {
                if case .executing = state {
                    // Stage advance or no-op inside executing is valid
                } else {
                    guard case .awaitingConfirmation = state, event == .confirm else {
                        return (next, false)
                    }
                }
            }

            // Invariant 2 (Force-Only Escalation): force kill / force delete effects ONLY in .force mode
            let hasForceEffect = effects.contains(.forceKillProcesses)
                || effects.contains(.removeRuntimeBundle(force: true))
                || effects.contains(.removeRuntimeState(force: true))
            if hasForceEffect {
                guard case .executing(.force, _) = next else {
                    return (next, false)
                }
            }

            // Invariant 3 (Standard Gracefulness): standard execution NEVER emits force effects
            if case .executing(.standard, _) = next {
                guard !hasForceEffect else {
                    return (next, false)
                }
            }

            // Invariant 4 (Single-Flight Execution): while executing, concurrent requests/cancels/confirms/escalations are strict no-ops
            if case .executing = state {
                switch event {
                case .requestUninstall, .cancel, .confirm, .escalateToForceConfirmation, .reset:
                    guard next == state && effects == [.none] else {
                        return (next, false)
                    }
                default:
                    break
                }
            }

            // Invariant 5 (Monotonic Stage Progression & Completion Notification Soundness)
            if case .executing(let fromMode, let fromStage) = state,
               event == .stageSucceeded,
               case .executing(let toMode, let toStage) = next {
                guard fromMode == toMode && toStage.rawValue == fromStage.rawValue + 1 else {
                    return (next, false)
                }
            }
            if effects.contains(.notifyRuntimeInvalidated) {
                guard case .completed = next else {
                    return (next, false)
                }
            }

            return (next, true)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 18)
        #expect(result.edgesExplored >= 190)
    }

    @Test("OriginalAppGuardMachine exhaustive BFS invariants (safeMode true & false)")
    func verifyOriginalAppGuardMachine() {
        let events: [OriginalAppGuardMachine.Event] = [
            .enable,
            .disable,
            .appLaunched(pid: 1001, kind: .originalTarget),
            .appLaunched(pid: 1002, kind: .originalTarget),
            .appLaunched(pid: 1003, kind: .himalayaRuntimeCopy),
            .appLaunched(pid: 1004, kind: .himalayaSelf),
            .appLaunched(pid: 1005, kind: .unrelated),
            .appLaunched(pid: 0, kind: .originalTarget),
            .appLaunched(pid: -7, kind: .originalTarget),
            .interceptionCompleted
        ]

        // 1. safeMode == true: unconditional target isolation + strict single-flight interception
        let safeResult = runBFS(
            initialStates: [OriginalAppGuardMachine.State.disabled],
            events: events
        ) { state, event in
            var m = OriginalAppGuardMachine(safeMode: true, initialState: state)
            let effects = m.transition(event: event)

            let killed = effects.contains { effect in
                if case .terminateOriginalAndRelaunchIsolated = effect { return true }
                return false
            }

            // Invariant 1: NEVER terminates runtime copy, self, unrelated apps, or pid <= 0
            let inv1: Bool = {
                if case .appLaunched(let pid, let kind) = event {
                    if kind != .originalTarget || pid <= 0 {
                        return !killed
                    }
                }
                return true
            }()

            // Invariant 2: Single-flight protection — while already intercepting, NEVER preempts or re-terminates
            let inv2: Bool = {
                if case .intercepting(let activePid) = state, case .appLaunched = event {
                    return !killed && m.state == .intercepting(pid: activePid)
                }
                return true
            }()

            // Invariant 3: Disabled state NEVER terminates anything
            let inv3: Bool = {
                if state == .disabled { return !killed }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3)
        }

        #expect(safeResult.violations == 0)
        #expect(safeResult.statesVisited == 4)
        #expect(safeResult.edgesExplored == 40)

        // 2. safeMode == false: unconditional target isolation still holds; distinct originalTarget PID may preempt
        let permissiveResult = runBFS(
            initialStates: [OriginalAppGuardMachine.State.disabled],
            events: events
        ) { state, event in
            var m = OriginalAppGuardMachine(safeMode: false, initialState: state)
            let effects = m.transition(event: event)

            let killed = effects.contains { effect in
                if case .terminateOriginalAndRelaunchIsolated = effect { return true }
                return false
            }

            // Invariant 1: Unconditional red line — NEVER terminates runtime copy, self, unrelated, or pid <= 0
            let inv1: Bool = {
                if case .appLaunched(let pid, let kind) = event {
                    if kind != .originalTarget || pid <= 0 {
                        return !killed
                    }
                }
                return true
            }()

            // Invariant 2: Never double-terminates the SAME active PID while already intercepting it
            let inv2: Bool = {
                if case .intercepting(let activePid) = state,
                   case .appLaunched(let pid, .originalTarget) = event {
                    if pid == activePid {
                        return !killed && m.state == .intercepting(pid: activePid)
                    } else if pid > 0 {
                        return effects == [.terminateOriginalAndRelaunchIsolated(pid: pid)]
                            && m.state == .intercepting(pid: pid)
                    }
                }
                return true
            }()

            return (m.state, inv1 && inv2)
        }

        #expect(permissiveResult.violations == 0)
        #expect(permissiveResult.statesVisited == 4)
        #expect(permissiveResult.edgesExplored == 40)

        // Prove safeMode carries real non-dead semantics on overlapping originalTarget launch
        var safeGuard = OriginalAppGuardMachine(safeMode: true, initialState: .intercepting(pid: 1001))
        let safeEffects = safeGuard.transition(event: .appLaunched(pid: 1002, kind: .originalTarget))
        #expect(safeEffects == [.none])
        #expect(safeGuard.state == .intercepting(pid: 1001))

        var permissiveGuard = OriginalAppGuardMachine(safeMode: false, initialState: .intercepting(pid: 1001))
        let permissiveEffects = permissiveGuard.transition(event: .appLaunched(pid: 1002, kind: .originalTarget))
        #expect(permissiveEffects == [.terminateOriginalAndRelaunchIsolated(pid: 1002)])
        #expect(permissiveGuard.state == .intercepting(pid: 1002))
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

    @Test("SidebarMachine exhaustive BFS invariants & hysteresis recovery")
    func verifySidebarMachine() {
        // Verify exact width classification boundaries
        #expect(SidebarWidthZone.classify(0) == .below728)
        #expect(SidebarWidthZone.classify(727.99) == .below728)
        #expect(SidebarWidthZone.classify(728.0) == .midBelow740)
        #expect(SidebarWidthZone.classify(739.99) == .midBelow740)
        #expect(SidebarWidthZone.classify(740.0) == .midAbove740)
        #expect(SidebarWidthZone.classify(751.99) == .midAbove740)
        #expect(SidebarWidthZone.classify(752.0) == .above752)
        #expect(SidebarWidthZone.classify(1440.0) == .above752)

        var events: [SidebarMachine.Event] = [.toggleCommand]
        for zone in SidebarWidthZone.allCases {
            for enabled in [false, true] {
                events.append(.widthZoneChanged(zone, autoCollapseEnabled: enabled))
                events.append(.autoCollapseSettingChanged(enabled, currentZone: zone))
            }
        }

        let result = runBFS(
            initialStates: [SidebarMachine.State.expanded(origin: .auto)],
            events: events
        ) { state, event in
            var m = SidebarMachine(initialState: state)
            let effects = m.transition(event: event)

            // Invariant 1: Effect is emitted iff visibility (`isCollapsed`) changed
            let inv1: Bool = {
                if m.isCollapsed != state.isCollapsed {
                    return effects == [.setCollapsed(m.isCollapsed)]
                } else {
                    return effects.isEmpty
                }
            }()

            // Invariant 2: `.toggleCommand` always flips visibility and marks `.userOverride`
            let inv2: Bool = {
                if case .toggleCommand = event {
                    return m.isCollapsed == !state.isCollapsed && m.state.origin == .userOverride
                }
                return true
            }()

            // Invariant 3: Explicit user collapse NEVER expands via width or autoCollapse setting changes
            let inv3: Bool = {
                if state == .collapsed(origin: .userOverride) {
                    switch event {
                    case .toggleCommand:
                        return m.state == .expanded(origin: .userOverride)
                    case .widthZoneChanged, .autoCollapseSettingChanged:
                        return m.state == .collapsed(origin: .userOverride) && effects.isEmpty
                    }
                }
                return true
            }()

            // Invariant 4: Hysteresis deadband `[728, 752)` NEVER mutates state on width changes
            let inv4: Bool = {
                if case .widthZoneChanged(let zone, _) = event,
                   zone == .midBelow740 || zone == .midAbove740 {
                    return m.state == state && effects.isEmpty
                }
                return true
            }()

            // Invariant 5: When auto-collapse is disabled, width changes are no-ops and setting off releases `.collapsed(.auto)`
            let inv5: Bool = {
                switch event {
                case .widthZoneChanged(_, autoCollapseEnabled: false):
                    return m.state == state && effects.isEmpty
                case .autoCollapseSettingChanged(false, _):
                    return m.state != .collapsed(origin: .auto)
                default:
                    return true
                }
            }()

            // Invariant 6: Shrinking below 728 from ANY expanded state enters `.collapsed(.auto)`,
            // and widening above 752 from `.collapsed(.auto)` restores `.expanded(.auto)`
            let inv6: Bool = {
                if case .expanded = state,
                   event == .widthZoneChanged(.below728, autoCollapseEnabled: true) {
                    return m.state == .collapsed(origin: .auto)
                }
                if state == .collapsed(origin: .auto),
                   event == .widthZoneChanged(.above752, autoCollapseEnabled: true) {
                    return m.state == .expanded(origin: .auto)
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4 && inv5 && inv6)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited == 4)
        #expect(result.edgesExplored == 68)

        // Key regression proof: manual expand -> shrink <728 -> widen >752 MUST recover expanded (fixes permanent lockout)
        for origin in SidebarStateOrigin.allCases {
            var m = SidebarMachine(initialState: .expanded(origin: origin))
            let shrinkEffects = m.transition(event: .widthZoneChanged(.below728, autoCollapseEnabled: true))
            #expect(m.state == .collapsed(origin: .auto))
            #expect(shrinkEffects == [.setCollapsed(true)])

            let widenEffects = m.transition(event: .widthZoneChanged(.above752, autoCollapseEnabled: true))
            #expect(m.state == .expanded(origin: .auto))
            #expect(!m.isCollapsed)
            #expect(widenEffects == [.setCollapsed(false)])
        }

        // User collapses on wide viewport -> stays collapsed across shrink/widen cycles
        var pinned = SidebarMachine(initialState: .expanded(origin: .auto))
        _ = pinned.transition(event: .toggleCommand)
        #expect(pinned.state == .collapsed(origin: .userOverride))
        _ = pinned.transition(event: .widthZoneChanged(.below728, autoCollapseEnabled: true))
        _ = pinned.transition(event: .widthZoneChanged(.above752, autoCollapseEnabled: true))
        #expect(pinned.state == .collapsed(origin: .userOverride))
        #expect(pinned.isCollapsed)
    }

    @Test("AppPresentationPolicyMachine exhaustive BFS invariants (anti-ghost process)")
    func verifyAppPresentationPolicyMachine() {
        // Type-level check across every representable state
        for state in AppPresentationPolicyMachine.State.allCases {
            #expect(state.hasVisibleEntryPoint)
            #expect(state.isDockVisible || state.isMenuBarVisible)
        }

        // Convenience initializer semantics
        #expect(AppPresentationPolicyMachine(menuBarEnabled: true, mainWindowVisible: true).state == .dockAndMenuBar)
        #expect(AppPresentationPolicyMachine(menuBarEnabled: true, mainWindowVisible: false).state == .menuBarAccessoryOnly)
        #expect(AppPresentationPolicyMachine(menuBarEnabled: false, mainWindowVisible: true).state == .dockOnly)
        #expect(AppPresentationPolicyMachine(menuBarEnabled: false, mainWindowVisible: false).state == .dockOnly)

        let events: [AppPresentationPolicyMachine.Event] = [
            .mainWindowVisibilityChanged(isVisible: true),
            .mainWindowVisibilityChanged(isVisible: false),
            .menuBarPreferenceChanged(enabled: true),
            .menuBarPreferenceChanged(enabled: false),
            .reopenRequested
        ]

        let result = runBFS(
            initialStates: AppPresentationPolicyMachine.State.allCases,
            events: events
        ) { state, event in
            var m = AppPresentationPolicyMachine(initialState: state)
            let effects = m.transition(event: event)

            // Invariant 1: Anti-ghost-process invariant — NEVER both Dock & Menu Bar hidden
            let inv1 = m.state.hasVisibleEntryPoint && (m.isDockVisible || m.isMenuBarVisible)

            // Invariant 2: Disabling menu bar ALWAYS yields `.dockOnly` + `.setActivationPolicyRegular`
            // (and also wakes/opens main window if coming from `.menuBarAccessoryOnly`)
            let inv2: Bool = {
                if event == .menuBarPreferenceChanged(enabled: false) {
                    let base = m.state == .dockOnly
                        && effects.contains(.setActivationPolicyRegular)
                        && !effects.contains(.setActivationPolicyAccessory)
                    if state == .menuBarAccessoryOnly {
                        return base && effects.contains(.activateAndOpenMainWindow)
                    }
                    return base
                }
                return true
            }()

            // Invariant 3: Closing main window in `.dockOnly` NEVER switches to accessory
            let inv3: Bool = {
                if state == .dockOnly, event == .mainWindowVisibilityChanged(isVisible: false) {
                    return m.state == .dockOnly
                        && effects.contains(.setActivationPolicyRegular)
                        && !effects.contains(.setActivationPolicyAccessory)
                }
                return true
            }()

            // Invariant 4: `.setActivationPolicyAccessory` is ONLY valid when transitioning to `.menuBarAccessoryOnly`
            // and NEVER paired with `.setActivationPolicyRegular`
            let inv4: Bool = {
                let setsAccessory = effects.contains(.setActivationPolicyAccessory)
                let setsRegular = effects.contains(.setActivationPolicyRegular)
                if setsAccessory && setsRegular { return false }
                if setsAccessory { return m.state == .menuBarAccessoryOnly && m.isMenuBarVisible }
                if setsRegular { return m.isDockVisible }
                return true
            }()

            // Invariant 5: `.reopenRequested` ALWAYS restores Dock visibility, preserves menuBar visibility,
            // and emits both `.setActivationPolicyRegular` and `.activateAndOpenMainWindow`
            let inv5: Bool = {
                if event == .reopenRequested {
                    return m.isDockVisible
                        && m.isMenuBarVisible == state.isMenuBarVisible
                        && effects.contains(.setActivationPolicyRegular)
                        && effects.contains(.activateAndOpenMainWindow)
                }
                return true
            }()

            // Invariant 6: Showing main window ALWAYS ensures Dock is visible
            let inv6: Bool = {
                if event == .mainWindowVisibilityChanged(isVisible: true) {
                    return m.isDockVisible
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4 && inv5 && inv6)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited == 3)
        #expect(result.edgesExplored == 15)
    }

    @Test("UsageTelemetryMachine exhaustive BFS invariants")
    func verifyUsageTelemetryMachine() {
        // Guardrail check: invalid `.ready(.none)` collapses safely to `.idle`
        #expect(UsageTelemetryMachine(initialState: .ready(presence: .none)).state == .idle)

        var events: [UsageTelemetryMachine.Event] = [
            .scanRequested,
            .scanSucceeded(isEmpty: true),
            .scanSucceeded(isEmpty: false),
            .reset
        ]
        for kind in UsageScanErrorKind.allCases {
            events.append(.scanFailed(kind: kind))
        }

        let result = runBFS(
            initialStates: [UsageTelemetryMachine.State.idle],
            events: events
        ) { state, event in
            var m = UsageTelemetryMachine(initialState: state)
            let effect = m.transition(event: event)

            // Invariant 1: `.ready` NEVER holds `.none`
            let inv1: Bool = {
                if case .ready(let presence) = m.state {
                    return presence == .empty || presence == .populated
                }
                return true
            }()

            // Invariant 2: Single-flight exclusion — `.scanRequested` while scanning NEVER emits `.startScan`
            // and coalesces `pendingRescan = true` while preserving `previous`
            let inv2: Bool = {
                if case .scanning(let prev, _) = state, event == .scanRequested {
                    return effect == .none && m.state == .scanning(previous: prev, pendingRescan: true)
                }
                return true
            }()

            // Invariant 3: Snapshot preservation on failure — `.scanFailed` NEVER wipes a prior snapshot
            let inv3: Bool = {
                if case .scanning(let prev, let pending) = state, case .scanFailed(let kind) = event {
                    if pending {
                        return effect == .startScan && m.state == .scanning(previous: prev, pendingRescan: false)
                    } else {
                        return effect == .none && m.state == .failed(previous: prev, kind: kind) && m.snapshotPresence == prev
                    }
                }
                return true
            }()

            // Invariant 4: Coalesced rescan consumption on `.scanSucceeded`
            let inv4: Bool = {
                if case .scanning(_, let pending) = state, case .scanSucceeded(let isEmpty) = event {
                    let expectedPresence: SnapshotPresence = isEmpty ? .empty : .populated
                    if pending {
                        return effect == .startScan && m.state == .scanning(previous: expectedPresence, pendingRescan: false)
                    } else {
                        return effect == .none && m.state == .ready(presence: expectedPresence)
                    }
                }
                return true
            }()

            // Invariant 5: Effect soundness — `.startScan` is ONLY emitted when entering `.scanning(_, pendingRescan: false)`
            let inv5: Bool = {
                if effect == .startScan {
                    if case .scanning(_, let pending) = m.state {
                        return !pending
                    }
                    return false
                }
                return true
            }()

            // Invariant 6: Late completion immunity — `.scanSucceeded` / `.scanFailed` outside `.scanning` are pure no-ops
            let inv6: Bool = {
                if !state.isScanning {
                    switch event {
                    case .scanSucceeded, .scanFailed:
                        return m.state == state && effect == .none
                    case .scanRequested, .reset:
                        return true
                    }
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4 && inv5 && inv6)
        }

        #expect(result.violations == 0)
        // 1 idle + 6 scanning(3x2) + 2 ready(empty/populated) + 12 failed(3x4) = 21 exact reachable states
        #expect(result.statesVisited == 21)
        // 21 states x 8 events = 168 transitions
        #expect(result.edgesExplored == 168)
    }

    @Test("PricingCatalogMachine exhaustive BFS invariants")
    func verifyPricingCatalogMachine() {
        var events: [PricingCatalogMachine.Event] = [
            .hydratedFromDisk(source: .modelsDev, isStale: false),
            .hydratedFromDisk(source: .modelsDev, isStale: true),
            .hydratedFromDisk(source: .liteLLM, isStale: false),
            .hydratedFromDisk(source: .liteLLM, isStale: true),
            .cacheExpired,
            .autoRefreshRequested,
            .forceRefreshRequested,
            .refreshSucceeded(source: .modelsDev),
            .refreshSucceeded(source: .liteLLM),
            .refreshNotModified(source: .modelsDev),
            .refreshNotModified(source: .liteLLM),
            .backoffElapsed
        ]
        for reason in PricingRefreshFailureKind.allCases {
            events.append(.refreshFailed(reason: reason))
        }

        let result = runBFS(
            initialStates: [PricingCatalogMachine.State.idle(.bundledOnly)],
            events: events
        ) { state, event in
            var m = PricingCatalogMachine(initialState: state)
            let effect = m.transition(event: event)

            // Invariant 1: Remote baseline non-degradation — once `.remoteCached`, NEVER reverts to `.bundledOnly`
            let inv1: Bool = {
                if state.baseline.isRemoteCached {
                    return m.baseline.isRemoteCached
                }
                return true
            }()

            // Invariant 2: Single-flight exclusion while `.refreshing`
            let inv2: Bool = {
                if case .refreshing(let base, let pending) = state {
                    switch event {
                    case .autoRefreshRequested:
                        return effect == .none && m.state == .refreshing(baseline: base, pendingForce: pending)
                    case .forceRefreshRequested:
                        return effect == .none && m.state == .refreshing(baseline: base, pendingForce: true)
                    default:
                        return true
                    }
                }
                return true
            }()

            // Invariant 3: Backoff compliance for `.autoRefreshRequested`
            let inv3: Bool = {
                if case .backoff = state, event == .autoRefreshRequested {
                    return m.state == state && effect == .none
                }
                return true
            }()

            // Invariant 4: Force refresh escapes `.idle` and `.backoff`
            let inv4: Bool = {
                if event == .forceRefreshRequested {
                    switch state {
                    case .idle(let base), .backoff(let base, _):
                        return m.state == .refreshing(baseline: base, pendingForce: false)
                            && effect == .fetchRemote(force: true)
                    case .refreshing:
                        return true
                    }
                }
                return true
            }()

            // Invariant 5: Fresh remote cache short-circuit for `.autoRefreshRequested`
            let inv5: Bool = {
                if case .idle(.remoteCached(_, false)) = state, event == .autoRefreshRequested {
                    return m.state == state && effect == .none
                }
                return true
            }()

            // Invariant 6: 304 Not Modified NEVER fabricates `.remoteCached` from `.bundledOnly`
            let inv6: Bool = {
                if case .refreshing(.bundledOnly, _) = state, case .refreshNotModified = event {
                    return m.baseline == .bundledOnly
                }
                return true
            }()

            // Invariant 7: Effect soundness — `.fetchRemote` is ONLY emitted when entering `.refreshing(_, pendingForce: false)`
            let inv7: Bool = {
                if case .fetchRemote = effect {
                    if case .refreshing(_, let pending) = m.state {
                        return !pending
                    }
                    return false
                }
                return true
            }()

            // Invariant 8: Late refresh completion events outside `.refreshing` are pure no-ops
            let inv8: Bool = {
                if !state.isRefreshing {
                    switch event {
                    case .refreshSucceeded, .refreshNotModified, .refreshFailed:
                        return m.state == state && effect == .none
                    default:
                        return true
                    }
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4 && inv5 && inv6 && inv7 && inv8)
        }

        #expect(result.violations == 0)
        // 5 baselines x (1 idle + 2 refreshing + 6 backoff) = 45 exact reachable states
        #expect(result.statesVisited == 45)
        // 45 states x 18 events = 810 transitions
        #expect(result.edgesExplored == 810)
    }

    @Test("AppUpdateMachine exhaustive BFS invariants (staged non-degradation, silence, two-phase relaunch & zero double-swap)")
    func verifyAppUpdateMachine() {
        var events: [AppUpdateMachine.Event] = [
            .hydrateStagedReady,
            .invalidateStaged,
            .autoCheckRequested,
            .manualCheckRequested,
            .checkUpToDate,
            .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: false),
            .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: false),
            .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: true),
            .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: true),
            .manualInstallRequested,
            .downloadStagedReady(relaunchImmediately: false),
            .downloadStagedReady(relaunchImmediately: true),
            .downloadOpenedInstaller,
            .downloadSkippedNonWritableTarget,
            .cancelRequested(automaticOnly: true),
            .cancelRequested(automaticOnly: false),
            .relaunchStagedRequested,
            .relaunchSwapScriptLaunched,
            .appWillTerminate(isPoweringOff: false),
            .appWillTerminate(isPoweringOff: true),
            .proxyRouteRecovered,
            .backoffElapsed,
            .reset
        ]
        for stage in AppUpdateInstallStage.allCases {
            events.append(.stageAdvanced(stage))
        }
        for kind in AppUpdateFailureKind.allCases {
            events.append(.checkFailed(reason: kind))
            events.append(.downloadFailed(reason: kind))
            events.append(.relaunchSwapFailed(reason: kind))
        }

        let result = runBFS(
            initialStates: [AppUpdateMachine.State.idle(baseline: .none)],
            events: events
        ) { state, event in
            var m = AppUpdateMachine(initialState: state)
            let effect = m.transition(event: event)

            // Invariant 1: Single-flight exclusion & unreachable manual+pendingManualCheck
            let inv1: Bool = {
                if case .checking(.manual, _, true) = m.state {
                    return false
                }
                if case .checking(let origin, let base, _) = state {
                    switch event {
                    case .autoCheckRequested:
                        return effect == .none && m.state == state
                    case .manualCheckRequested:
                        if origin == .automatic {
                            return effect == .none && m.state == .checking(origin: .automatic, baseline: base, pendingManualCheck: true)
                        } else {
                            return effect == .none && m.state == state
                        }
                    default:
                        return true
                    }
                }
                if case .downloading = state, (event == .autoCheckRequested || event == .manualCheckRequested) {
                    return effect == .none && m.state == state
                }
                if case .launchingRelaunchSwap = state, (event == .autoCheckRequested || event == .manualCheckRequested) {
                    return effect == .none && m.state == state
                }
                return true
            }()

            // Invariant 2: Staged non-degradation — once `baseline.isStagedReady`, non-destructive
            // events NEVER lose staged readiness (both `.stagedReady` and `.stagedReadyWithNewerAvailable`)
            let inv2: Bool = {
                if state.baseline.isStagedReady {
                    switch event {
                    case .reset, .invalidateStaged, .relaunchSwapScriptLaunched, .appWillTerminate(isPoweringOff: false):
                        return true
                    default:
                        return m.baseline.isStagedReady || m.state.isTerminalSwapLocked
                    }
                }
                return true
            }()

            // Invariant 3: Coalesced `pendingManualCheck` MUST promote to manual check across
            // `.checkUpToDate`, `.checkFoundUpdate`, `.checkFailed`, and `.cancelRequested(automaticOnly: true)`
            let inv3: Bool = {
                if case .checking(.automatic, let base, true) = state {
                    switch event {
                    case .checkUpToDate, .checkFailed, .cancelRequested(automaticOnly: true):
                        return m.state == .checking(origin: .manual, baseline: base, pendingManualCheck: false)
                            && effect == .performCheck(origin: .manual)
                    case .checkFoundUpdate(_, let supersedesStaged):
                        let expectedBaseline: AppUpdatePreparedBaseline =
                            base.isStagedReady
                                ? (supersedesStaged ? .stagedReadyWithNewerAvailable : base)
                                : .available
                        return m.state == .checking(origin: .manual, baseline: expectedBaseline, pendingManualCheck: false)
                            && effect == .performCheck(origin: .manual)
                    case .cancelRequested(automaticOnly: false):
                        return m.state == .idle(baseline: base) && effect == .none
                    default:
                        return true
                    }
                }
                return true
            }()

            // Invariant 4: Automatic silence & backoff compliance + manual failures NEVER enter `.backoff`
            let inv4: Bool = {
                if case .backoff = state, event == .autoCheckRequested {
                    return m.state == state && effect == .none
                }
                if case .checking(.automatic, let base, false) = state, case .checkFailed(let reason) = event {
                    return m.state == .backoff(baseline: base, reason: reason) && effect == .none
                }
                if case .downloading(.automatic, let base, _) = state, case .downloadFailed(let reason) = event {
                    return m.state == .backoff(baseline: base, reason: reason) && effect == .none
                }
                if case .checking(.manual, let base, _) = state, case .checkFailed(let reason) = event {
                    return m.state == .failed(baseline: base, reason: reason) && effect == .none
                }
                if case .downloading(.manual, let base, _) = state, case .downloadFailed(let reason) = event {
                    return m.state == .failed(baseline: base, reason: reason) && effect == .none
                }
                if case .launchingRelaunchSwap(let base) = state, case .relaunchSwapFailed(let reason) = event {
                    return m.state == .failed(baseline: base, reason: reason) && effect == .none
                }
                return true
            }()

            // Invariant 5: Two-phase `launchingRelaunchSwap` safety & zero double-swap terminal lock
            let inv5: Bool = {
                if state.isTerminalSwapLocked && event != .reset {
                    return m.state == state && effect == .none
                }
                if case .launchingRelaunchSwap(let base) = m.state {
                    guard base.isStagedReady, m.isBusy, !m.state.isTerminalSwapLocked else { return false }
                }
                if event == .relaunchSwapScriptLaunched {
                    if case .launchingRelaunchSwap = state {
                        return m.state == .relaunchScheduled && effect == .none
                    } else if !state.isTerminalSwapLocked {
                        return m.state == state && effect == .none
                    }
                }
                if case .launchingRelaunchSwap(let base) = state, event == .appWillTerminate(isPoweringOff: false) {
                    return base.isStagedReady
                        && m.state == .installOnQuitCompleted
                        && effect == .performSyncSwapOnQuit
                }
                return true
            }()

            // Invariant 6: Power-off safety — system power-off NEVER triggers synchronous swap on quit
            let inv6: Bool = {
                if event == .appWillTerminate(isPoweringOff: true) {
                    return effect != .performSyncSwapOnQuit
                        && (state == .installOnQuitCompleted || m.state != .installOnQuitCompleted)
                }
                return true
            }()

            // Invariant 7: Effect soundness & monotonic stage progression
            let inv7: Bool = {
                switch effect {
                case .none:
                    break
                case .performCheck(let origin):
                    guard case .checking(let nextOrigin, _, let pending) = m.state,
                          nextOrigin == origin, !pending else { return false }
                case .performStageDownload(let origin):
                    guard case .downloading(let nextOrigin, _, .downloading) = m.state,
                          nextOrigin == origin else { return false }
                case .launchRelaunchSwap:
                    guard case .launchingRelaunchSwap(let base) = m.state,
                          base.isStagedReady else { return false }
                case .performSyncSwapOnQuit:
                    guard m.state == .installOnQuitCompleted else { return false }
                }
                if case .downloading(_, _, let fromStage) = state,
                   case .stageAdvanced(let targetStage) = event,
                   case .downloading(_, _, let toStage) = m.state {
                    if targetStage.stepIndex < fromStage.stepIndex {
                        return toStage == fromStage
                    }
                    return toStage == targetStage
                }
                return true
            }()

            // Invariant 8: Hydration during `.checking`, skipped non-writable target, proxy recovery, and superseding install
            let inv8: Bool = {
                if case .checking(let origin, .none, let pending) = state, event == .hydrateStagedReady {
                    return m.state == .checking(origin: origin, baseline: .stagedReady, pendingManualCheck: pending)
                        && effect == .none
                }
                if case .downloading(_, let base, _) = state, event == .downloadSkippedNonWritableTarget {
                    return m.state == .idle(baseline: base) && effect == .none
                }
                if event == .proxyRouteRecovered {
                    switch state {
                    case .backoff(let base, .proxyBlockedFailClosed),
                         .failed(let base, .proxyBlockedFailClosed):
                        return m.state == .idle(baseline: base) && effect == .none
                    default:
                        return m.state == state && effect == .none
                    }
                }
                if event == .manualInstallRequested {
                    switch state {
                    case .idle(.stagedReadyWithNewerAvailable),
                         .backoff(.stagedReadyWithNewerAvailable, _),
                         .failed(.stagedReadyWithNewerAvailable, _):
                        return m.state == .downloading(origin: .manual, baseline: .stagedReadyWithNewerAvailable, stage: .downloading)
                            && effect == .performStageDownload(origin: .manual)
                    default:
                        return true
                    }
                }
                return true
            }()

            return (m.state, inv1 && inv2 && inv3 && inv4 && inv5 && inv6 && inv7 && inv8)
        }

        #expect(result.violations == 0)
        #expect(result.statesVisited >= 90)
        #expect(result.edgesExplored >= 4000)
    }

    @Test("AppUpdateProgressSnapshot monotonicity and AppUpdateRouteResolver exhaustive policy matrix")
    func verifyAppUpdatePureModels() {
        // 1. Progress snapshot indeterminate & monotonic invariants
        let indeterminate = AppUpdateProgressSnapshot(stage: .downloading, stageFraction: nil, receivedBytes: 524_288, expectedBytes: nil)
        #expect(indeterminate.isIndeterminate)
        #expect(indeterminate.overallFraction == 0.02)
        #expect(indeterminate.displayPercent == 2)

        let nanFraction = AppUpdateProgressSnapshot(stage: .downloading, stageFraction: .nan, receivedBytes: -10, expectedBytes: 0)
        #expect(nanFraction.isIndeterminate)
        #expect(nanFraction.receivedBytes == 0)
        #expect(nanFraction.expectedBytes == nil)

        let sequence: [AppUpdateProgressSnapshot] = [
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: nil),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.0),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 0.5),
            AppUpdateProgressSnapshot(stage: .downloading, stageFraction: 1.0),
            AppUpdateProgressSnapshot(stage: .verifyingChecksum),
            AppUpdateProgressSnapshot(stage: .mountingDMG),
            AppUpdateProgressSnapshot(stage: .verifyingSignature),
            AppUpdateProgressSnapshot(stage: .stagingApp),
            AppUpdateProgressSnapshot(stage: .schedulingSwap)
        ]
        for idx in 0..<sequence.count {
            let snap = sequence[idx]
            #expect(snap.displayPercent >= 0 && snap.displayPercent <= 99)
            if idx > 0 {
                #expect(snap.overallFraction >= sequence[idx - 1].overallFraction)
                #expect(snap.displayPercent >= sequence[idx - 1].displayPercent)
            }
        }
        #expect(AppUpdateProgressSnapshot(stage: .verifyingChecksum).displayPercent == 70)
        #expect(AppUpdateProgressSnapshot(stage: .mountingDMG).displayPercent == 78)
        #expect(AppUpdateProgressSnapshot(stage: .verifyingSignature).displayPercent == 85)
        #expect(AppUpdateProgressSnapshot(stage: .stagingApp).displayPercent == 92)
        #expect(AppUpdateProgressSnapshot(stage: .schedulingSwap).displayPercent == 97)

        // 2. Route resolver exhaustive policy matrix
        let managedConfig = ProxyConfig(sourceMode: .managedSingBox, host: "127.0.0.1", mixedPort: 2081)
        let externalValid = ProxyConfig(sourceMode: .external, portMode: .split, host: "127.0.0.1", socksPort: 1080, httpPort: 8080, httpsPort: 8080)
        let externalInvalid = ProxyConfig(sourceMode: .external, host: "", mixedPort: 0)

        let socksOnlyReport = AppUpdateProxyProbeReport(socksReachable: true, httpOnlyDetected: false, httpsReachable: false)
        let httpOnlyReport = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: true, httpsReachable: true)
        let httpOnlyDeadHttpsReport = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: true, httpsReachable: false)
        let unreachableReport = AppUpdateProxyProbeReport(socksReachable: false, httpOnlyDetected: false, httpsReachable: false)

        // `.systemDirect` always routes via system proxy regardless of sing-box or probe state
        #expect(AppUpdateRouteResolver.resolve(
            policy: .systemDirect, config: managedConfig, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .systemDirect, config: nil, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .systemProxy)

        // `.appProxyOnly`
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: nil, singBoxRunning: true, singBoxRoutingMode: .smartRouting2081, probeCompletedReport: nil
        ) == .blockedFailClosed)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: managedConfig, singBoxRunning: true, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .appProxy(managedConfig, transport: .httpConnect))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: managedConfig, singBoxRunning: false, singBoxRoutingMode: .smartRouting2081, probeCompletedReport: nil
        ) == .blockedFailClosed)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalInvalid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .blockedFailClosed)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .needsExternalProbe(externalValid))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: socksOnlyReport
        ) == .appProxy(externalValid, transport: .socks5))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: httpOnlyReport
        ) == .appProxy(externalValid, transport: .httpConnect))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: httpOnlyDeadHttpsReport
        ) == .blockedFailClosed)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .appProxyOnly, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: unreachableReport
        ) == .blockedFailClosed)

        // `.automatic`
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: nil, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: managedConfig, singBoxRunning: true, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .appProxy(managedConfig, transport: .httpConnect))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: managedConfig, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .blockedFailClosed)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: managedConfig, singBoxRunning: false, singBoxRoutingMode: .smartRouting2081, probeCompletedReport: nil
        ) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: externalInvalid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .systemProxy)
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: nil
        ) == .needsExternalProbe(externalValid))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: socksOnlyReport
        ) == .appProxy(externalValid, transport: .socks5))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: httpOnlyReport
        ) == .appProxy(externalValid, transport: .httpConnect))
        #expect(AppUpdateRouteResolver.resolve(
            policy: .automatic, config: externalValid, singBoxRunning: false, singBoxRoutingMode: .failClosed2081, probeCompletedReport: unreachableReport
        ) == .systemProxy)
    }

    @Test("Combined 9-machine state space meets formal coverage floor (220+ states / 6000+ edges)")
    func verifyCombinedStateSpaceFloor() {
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
            .forceRebuild, .cleanRebuild, .stageSucceeded, .stageFailed, .invalidate
        ]
        let b = runBFS(initialStates: [RuntimeBuildMachine.State.notBuilt, .ready], events: buildEvents) { s, e in
            var m = RuntimeBuildMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += b.statesVisited
        totalEdges += b.edgesExplored

        // 3. OriginalAppGuardMachine (with 2 distinct target PIDs, safeMode true & false)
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

        // 4. ManagedSingBoxMachine (with 3 ports & distinct PIDs)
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

        // Extended LaunchGateMachine (maxAttempts = 5) for full retry depth
        let g5 = runBFS(initialStates: [LaunchGateMachine.State.idle], events: gateEvents) { s, e in
            var m = LaunchGateMachine(maxAttempts: 5, initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += g5.statesVisited
        totalEdges += g5.edgesExplored

        // 5. SidebarMachine (4 states x 17 events = 68 edges)
        var sidebarEvents: [SidebarMachine.Event] = [.toggleCommand]
        for zone in SidebarWidthZone.allCases {
            for enabled in [false, true] {
                sidebarEvents.append(.widthZoneChanged(zone, autoCollapseEnabled: enabled))
                sidebarEvents.append(.autoCollapseSettingChanged(enabled, currentZone: zone))
            }
        }
        let side = runBFS(initialStates: [SidebarMachine.State.expanded(origin: .auto)], events: sidebarEvents) { s, e in
            var m = SidebarMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += side.statesVisited
        totalEdges += side.edgesExplored

        // 6. AppPresentationPolicyMachine (3 states x 5 events = 15 edges)
        let presentationEvents: [AppPresentationPolicyMachine.Event] = [
            .mainWindowVisibilityChanged(isVisible: true),
            .mainWindowVisibilityChanged(isVisible: false),
            .menuBarPreferenceChanged(enabled: true),
            .menuBarPreferenceChanged(enabled: false),
            .reopenRequested
        ]
        let pres = runBFS(initialStates: AppPresentationPolicyMachine.State.allCases, events: presentationEvents) { s, e in
            var m = AppPresentationPolicyMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += pres.statesVisited
        totalEdges += pres.edgesExplored

        // 7. UsageTelemetryMachine (21 states x 8 events = 168 edges)
        var usageEvents: [UsageTelemetryMachine.Event] = [
            .scanRequested,
            .scanSucceeded(isEmpty: true),
            .scanSucceeded(isEmpty: false),
            .reset
        ]
        for kind in UsageScanErrorKind.allCases {
            usageEvents.append(.scanFailed(kind: kind))
        }
        let usage = runBFS(initialStates: [UsageTelemetryMachine.State.idle], events: usageEvents) { s, e in
            var m = UsageTelemetryMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += usage.statesVisited
        totalEdges += usage.edgesExplored

        // 8. PricingCatalogMachine (45 states x 18 events = 810 edges)
        var pricingEvents: [PricingCatalogMachine.Event] = [
            .hydratedFromDisk(source: .modelsDev, isStale: false),
            .hydratedFromDisk(source: .modelsDev, isStale: true),
            .hydratedFromDisk(source: .liteLLM, isStale: false),
            .hydratedFromDisk(source: .liteLLM, isStale: true),
            .cacheExpired,
            .autoRefreshRequested,
            .forceRefreshRequested,
            .refreshSucceeded(source: .modelsDev),
            .refreshSucceeded(source: .liteLLM),
            .refreshNotModified(source: .modelsDev),
            .refreshNotModified(source: .liteLLM),
            .backoffElapsed
        ]
        for reason in PricingRefreshFailureKind.allCases {
            pricingEvents.append(.refreshFailed(reason: reason))
        }
        let pricing = runBFS(initialStates: [PricingCatalogMachine.State.idle(.bundledOnly)], events: pricingEvents) { s, e in
            var m = PricingCatalogMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += pricing.statesVisited
        totalEdges += pricing.edgesExplored

        // 9. AppUpdateMachine
        var updateEvents: [AppUpdateMachine.Event] = [
            .hydrateStagedReady,
            .invalidateStaged,
            .autoCheckRequested,
            .manualCheckRequested,
            .checkUpToDate,
            .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: false),
            .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: false),
            .checkFoundUpdate(autoDownloadEnabled: false, supersedesStaged: true),
            .checkFoundUpdate(autoDownloadEnabled: true, supersedesStaged: true),
            .manualInstallRequested,
            .downloadStagedReady(relaunchImmediately: false),
            .downloadStagedReady(relaunchImmediately: true),
            .downloadOpenedInstaller,
            .downloadSkippedNonWritableTarget,
            .cancelRequested(automaticOnly: true),
            .cancelRequested(automaticOnly: false),
            .relaunchStagedRequested,
            .relaunchSwapScriptLaunched,
            .appWillTerminate(isPoweringOff: false),
            .appWillTerminate(isPoweringOff: true),
            .proxyRouteRecovered,
            .backoffElapsed,
            .reset
        ]
        for stage in AppUpdateInstallStage.allCases {
            updateEvents.append(.stageAdvanced(stage))
        }
        for kind in AppUpdateFailureKind.allCases {
            updateEvents.append(.checkFailed(reason: kind))
            updateEvents.append(.downloadFailed(reason: kind))
            updateEvents.append(.relaunchSwapFailed(reason: kind))
        }
        let upd = runBFS(initialStates: [AppUpdateMachine.State.idle(baseline: .none)], events: updateEvents) { s, e in
            var m = AppUpdateMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += upd.statesVisited
        totalEdges += upd.edgesExplored

        // 10. InjectionTelemetryMachine
        var telemEvents: [InjectionTelemetryMachine.Event] = [
            .start,
            .bindSucceeded,
            .pause,
            .resume,
            .stop,
            .retry
        ]
        for reason in TelemetryReceiverFailure.allCases {
            telemEvents.append(.bindFailed(reason))
        }
        let telem = runBFS(initialStates: [InjectionTelemetryMachine.State.stopped], events: telemEvents) { s, e in
            var m = InjectionTelemetryMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += telem.statesVisited
        totalEdges += telem.edgesExplored

        // 11. RuntimeUninstallMachine
        let uninstallEvents: [RuntimeUninstallMachine.Event] = [
            .requestUninstall(mode: .standard),
            .requestUninstall(mode: .force),
            .inventoryReady(hasRunningProcesses: false, hasRemovableArtifacts: false),
            .inventoryReady(hasRunningProcesses: false, hasRemovableArtifacts: true),
            .inventoryReady(hasRunningProcesses: true, hasRemovableArtifacts: true),
            .escalateToForceConfirmation,
            .cancel,
            .confirm,
            .stageSucceeded,
            .stageFailed,
            .reset
        ]
        let uninst = runBFS(initialStates: [RuntimeUninstallMachine.State.idle], events: uninstallEvents) { s, e in
            var m = RuntimeUninstallMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += uninst.statesVisited
        totalEdges += uninst.edgesExplored

        #expect(totalStates >= 245, "Expected >= 245 states, got \(totalStates)")
        #expect(totalEdges >= 6250, "Expected >= 6250 edges, got \(totalEdges)")
    }

    @Test("InjectionTelemetryMachine exhaustive BFS: fail-open, idempotent bind, pause continuity & clean unbind")
    func verifyInjectionTelemetryMachine() {
        var events: [InjectionTelemetryMachine.Event] = [
            .start,
            .bindSucceeded,
            .pause,
            .resume,
            .stop,
            .retry
        ]
        for reason in TelemetryReceiverFailure.allCases {
            events.append(.bindFailed(reason))
        }

        let stats = runBFS(
            initialStates: [InjectionTelemetryMachine.State.stopped],
            events: events
        ) { state, event in
            var machine = InjectionTelemetryMachine(initialState: state)
            let effects = machine.transition(event: event)
            let next = machine.state

            // Invariant 1 (Fail-Open): telemetry state NEVER blocks LaunchGateMachine
            guard !next.blocksLaunchGate else { return (next, false) }

            // Invariant 2 (Idempotent Bind): active states NEVER re-emit .bindSocket on duplicate .start/.retry
            if state.isSocketActive && (event == .start || event == .retry) {
                guard next == state && effects == [.none] else { return (next, false) }
            }

            // Invariant 3 (Effect soundness): .bindSocket only lands in .binding; .unbindSocket only lands in .stopped/.failed
            if effects.contains(.bindSocket) {
                guard next == .binding else { return (next, false) }
            }
            if effects.contains(.unbindSocket) {
                guard !next.isSocketActive else { return (next, false) }
            }

            // Invariant 4 (Pause continuity): pausing from .listening keeps socket active without unbind
            if state == .listening && event == .pause {
                guard next == .paused && next.isSocketActive && effects == [.none] else { return (next, false) }
            }

            // Invariant 5 (Clean stop): stopping always lands in .stopped and unbinds iff socket was active
            if event == .stop {
                let expectedEffect: [InjectionTelemetryMachine.Effect] = state.isSocketActive ? [.unbindSocket] : [.none]
                guard next == .stopped && effects == expectedEffect else { return (next, false) }
            }

            // Invariant 6 (Distinct .retry vs .start in .stopped & recovery from .failed)
            if state == .stopped && event == .retry {
                guard next == .stopped && effects == [.none] else { return (next, false) }
            }
            if state == .stopped && event == .start {
                guard next == .binding && effects == [.bindSocket] else { return (next, false) }
            }
            if case .failed = state, (event == .retry || event == .start) {
                guard next == .binding && effects == [.bindSocket] else { return (next, false) }
            }

            // Invariant 7 (Resume symmetry): resuming from .paused returns to .listening with [.none]
            if state == .paused && event == .resume {
                guard next == .listening && effects == [.none] else { return (next, false) }
            }

            // Invariant 8 (Failure unbind): .bindFailed while active transitions to .failed(r) + [.unbindSocket]; inactive is no-op
            if case .bindFailed(let reason) = event {
                if state.isSocketActive {
                    guard next == .failed(reason) && effects == [.unbindSocket] else { return (next, false) }
                } else {
                    guard next == state && effects == [.none] else { return (next, false) }
                }
            }

            return (next, true)
        }

        #expect(stats.violations == 0)
        // 1 stopped + 1 binding + 1 listening + 1 paused + 4 failed = 8 reachable states
        #expect(stats.statesVisited == 8, "Expected 8 reachable states, got \(stats.statesVisited)")

        // Exhaustive InjectionDrawerState check
        for initial in InjectionDrawerState.allCases {
            for ev in [InjectionDrawerState.Event.open, .close, .toggle] {
                var d = initial
                d.transition(event: ev)
                switch ev {
                case .open: #expect(d == .open)
                case .close: #expect(d == .closed)
                case .toggle: #expect(d != initial)
                }
            }
        }
    }
}
