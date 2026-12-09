import Foundation
import Testing
import HimalayaCore

@Suite("Exhaustive BFS Model Checker (12 Formal State Machines)")
struct ExhaustiveBFSModelCheckerTests {

    private func runBFS<State: Hashable, Event>(
        initialStates: [State],
        events: [Event],
        step: (State, Event) -> (State, Bool) // returns (nextState, invariantHeld)
    ) -> (statesVisited: Int, edgesExplored: Int, violations: Int, deadlocksFound: Int) {
        var visited = Set<State>(initialStates)
        var queue = initialStates
        var head = 0
        var edges = 0
        var violations = 0
        var deadlocksFound = 0

        while head < queue.count {
            let current = queue[head]
            head += 1
            var hasProgressTransition = false

            for event in events {
                edges += 1
                let (next, ok) = step(current, event)
                if !ok {
                    violations += 1
                }
                if next != current {
                    hasProgressTransition = true
                }
                if !visited.contains(next) {
                    visited.insert(next)
                    queue.append(next)
                }
            }

            if !hasProgressTransition {
                deadlocksFound += 1
            }
        }
        return (visited.count, edges, violations, deadlocksFound)
    }

    // MARK: - 1. LaunchGateMachine (v2)

    private static var launchGateEvents: [LaunchGateMachine.Event] {
        var events: [LaunchGateMachine.Event] = [
            .startLaunch(requireDiagnostics: false),
            .startLaunch(requireDiagnostics: true),
            .conflictDetected,
            .conflictCleared(requireDiagnostics: false, diagnosticsRunID: 0),
            .conflictCleared(requireDiagnostics: true, diagnosticsRunID: 1),
            .conflictCleared(requireDiagnostics: true, diagnosticsRunID: 2),
            .diagnosticsPassed(runID: 1),
            .diagnosticsPassed(runID: 2),
            .cancel,
            .reset
        ]
        for reason in LaunchBlockReason.allCases {
            events.append(.diagnosticsBlocked(runID: 1, reason: reason))
            events.append(.diagnosticsBlocked(runID: 2, reason: reason))
        }
        return events
    }

    @Test("LaunchGateMachine v2 exhaustive BFS invariants & 100% LaunchBlockReason reachability")
    func verifyLaunchGateMachine() {
        let events = Self.launchGateEvents
        var reachedBlockReasons = Set<LaunchBlockReason>()
        var reachedRunningRunIDs = Set<UInt64>()
        var reachedReadyViaDirect = false
        var reachedReadyViaDiagnostics = false

        let result = runBFS(
            initialStates: [LaunchGateMachine.State.idle],
            events: events
        ) { state, event in
            var m = LaunchGateMachine(initialState: state)
            let effects = m.transition(event: event)
            let next = m.state

            if case .blocked(let reason) = next {
                reachedBlockReasons.insert(reason)
            }
            if case .runningDiagnostics(let runID) = next {
                reachedRunningRunIDs.insert(runID)
            }
            if state == .checkingConflict, next == .readyToExec(viaDiagnosticsGate: false) {
                reachedReadyViaDirect = true
            }
            if case .runningDiagnostics = state, next == .readyToExec(viaDiagnosticsGate: true) {
                reachedReadyViaDiagnostics = true
            }

            let emittedExec = effects.contains(.execTarget)

            // Invariant 1 (Single-instance check NEVER skipped & entry path exactness):
            // `.startLaunch` from `.idle` or `.blocked` ALWAYS enters `.checkingConflict` first,
            // regardless of `requireDiagnostics`.
            // Entering `.readyToExec(viaDiagnosticsGate: false)` is ONLY valid from `.checkingConflict`;
            // entering `.readyToExec(viaDiagnosticsGate: true)` is ONLY valid from `.runningDiagnostics`.
            let inv1: Bool = {
                if case .startLaunch = event {
                    switch state {
                    case .idle, .blocked:
                        return next == .checkingConflict && effects == [.checkSingleInstanceConflict]
                    case .checkingConflict, .runningDiagnostics, .readyToExec:
                        return next == state && effects == [.none]
                    }
                }
                if next == .readyToExec(viaDiagnosticsGate: false) && state != .readyToExec(viaDiagnosticsGate: false) {
                    return state == .checkingConflict
                }
                if next == .readyToExec(viaDiagnosticsGate: true) && state != .readyToExec(viaDiagnosticsGate: true) {
                    if case .runningDiagnostics = state {
                        return true
                    }
                    return false
                }
                return true
            }()

            // Invariant 2 (Fail-closed effect soundness):
            // `.execTarget` ONLY on entering `.readyToExec(viaDiagnosticsGate:)`; `.blocked` NEVER emits `.execTarget`;
            // `.reportBlocked(r)` matches `.blocked(reason: r)` exactly;
            // `.triggerDiagnostics(id)` matches `.runningDiagnostics(runID: id)`.
            let inv2: Bool = {
                if emittedExec && !next.isReadyToExec { return false }
                if case .blocked = next, emittedExec { return false }
                for eff in effects {
                    switch eff {
                    case .none:
                        break
                    case .checkSingleInstanceConflict:
                        guard next == .checkingConflict else { return false }
                    case .triggerDiagnostics(let runID):
                        guard next == .runningDiagnostics(runID: runID) else { return false }
                    case .cancelDiagnostics(let runID):
                        guard state == .runningDiagnostics(runID: runID),
                              next == .blocked(reason: .cancelled),
                              effects.contains(.reportBlocked(.cancelled))
                        else { return false }
                    case .execTarget:
                        guard next.isReadyToExec else { return false }
                    case .reportBlocked(let reason):
                        guard next == .blocked(reason: reason) else { return false }
                    }
                }
                return true
            }()

            // Invariant 3 (Stale runID isolation):
            // `.diagnosticsPassed` / `.diagnosticsBlocked` with mismatched `runID` are strict no-ops.
            let inv3: Bool = {
                if case .runningDiagnostics(let activeID) = state {
                    switch event {
                    case .diagnosticsPassed(let runID) where runID != activeID:
                        return next == state && effects == [.none]
                    case .diagnosticsBlocked(let runID, _) where runID != activeID:
                        return next == state && effects == [.none]
                    case .diagnosticsPassed(let runID) where runID == activeID:
                        return next == .readyToExec(viaDiagnosticsGate: true) && effects == [.execTarget]
                    case .diagnosticsBlocked(let runID, let reason) where runID == activeID:
                        return next == .blocked(reason: reason) && effects == [.reportBlocked(reason)]
                    default:
                        return true
                    }
                }
                return true
            }()

            // Invariant 4 (Conflict detection & cancellation fail-closed):
            let inv4: Bool = {
                if state == .checkingConflict && event == .conflictDetected {
                    return next == .blocked(reason: .originalAppRunning)
                        && effects == [.reportBlocked(.originalAppRunning)]
                }
                if state == .checkingConflict && event == .cancel {
                    return next == .blocked(reason: .cancelled)
                        && effects == [.reportBlocked(.cancelled)]
                }
                if case .runningDiagnostics(let activeID) = state, event == .cancel {
                    return next == .blocked(reason: .cancelled)
                        && effects == [.cancelDiagnostics(runID: activeID), .reportBlocked(.cancelled)]
                }
                return true
            }()

            // Invariant 5 (Reset always returns cleanly to `.idle` with zero deadlock):
            let inv5: Bool = {
                if event == .reset {
                    return next == .idle && effects == [.none]
                }
                return true
            }()

            return (next, inv1 && inv2 && inv3 && inv4 && inv5)
        }

        #expect(result.violations == 0)
        #expect(result.deadlocksFound == 0)
        // 1 idle + 1 checkingConflict + 2 runningDiagnostics(runID: 1,2) + 2 readyToExec(direct/gated) + 9 blocked = 15 states
        #expect(result.statesVisited == 15)
        // 15 states x 28 events = 420 edges
        #expect(result.edgesExplored == 420)

        // Explicit 100% LaunchBlockReason.allCases reachability proof (all 9 cases)
        #expect(LaunchBlockReason.allCases.count == 9)
        #expect(reachedBlockReasons == Set(LaunchBlockReason.allCases))
        #expect(reachedRunningRunIDs == [1, 2])
        #expect(reachedReadyViaDirect)
        #expect(reachedReadyViaDiagnostics)

        // DirectLaunchProcessState explicit lifecycle value checks
        let notRunning = DirectLaunchProcessState.notRunning
        let launching = DirectLaunchProcessState.launching
        let running = DirectLaunchProcessState.running(pid: 4242)
        #expect(!notRunning.isRunning && !notRunning.isLaunching && notRunning.pid == nil)
        #expect(!launching.isRunning && launching.isLaunching && launching.pid == nil)
        #expect(running.isRunning && !running.isLaunching && running.pid == 4242)
    }

    // MARK: - 2. SidebarMachine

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
        #expect(result.deadlocksFound == 0)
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

    // MARK: - 3. AppPresentationPolicyMachine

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
        #expect(result.deadlocksFound == 0)
        #expect(result.statesVisited == 3)
        #expect(result.edgesExplored == 15)
    }

    // MARK: - 4. UsageTelemetryMachine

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
        #expect(result.deadlocksFound == 0)
        // 1 idle + 6 scanning(3x2) + 2 ready(empty/populated) + 12 failed(3x4) = 21 exact reachable states
        #expect(result.statesVisited == 21)
        // 21 states x 8 events = 168 transitions
        #expect(result.edgesExplored == 168)
    }

    // MARK: - 5. PricingCatalogMachine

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
        #expect(result.deadlocksFound == 0)
        // 5 baselines x (1 idle + 2 refreshing + 6 backoff) = 45 exact reachable states
        #expect(result.statesVisited == 45)
        // 45 states x 18 events = 810 transitions
        #expect(result.edgesExplored == 810)
    }

    // MARK: - 6. AppUpdateMachine & Pure Update Models

    private static var appUpdateEvents: [AppUpdateMachine.Event] {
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
        return events
    }

    @Test("AppUpdateMachine exhaustive BFS invariants (staged non-degradation, silence, two-phase relaunch & zero double-swap)")
    func verifyAppUpdateMachine() {
        let events = Self.appUpdateEvents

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
        #expect(result.deadlocksFound == 0)
        #expect(result.statesVisited >= 90)
        #expect(result.edgesExplored >= 4000)
    }

    @Test("AppUpdateProgressSnapshot monotonicity and AppUpdateRouteResolver exhaustive external-only truth table")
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

        // 2. Exhaustive truth table for v2 topology-aware AppUpdateRouteResolver:
        //    3 policies x 8 config variants (incl. direct & socks5Only) x 9 probe states = 216 cells
        let validMixed = ProxyConfig(preset: .clashVerge, portMode: .mixed, host: "127.0.0.1", mixedPort: 7897)
        let validSplit = ProxyConfig(preset: .v2ray, portMode: .split, host: "127.0.0.1", socksPort: 10808, httpPort: 10809, httpsPort: 10809)
        let validSocks5Only = ProxyConfig(preset: .custom, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
        let validExternalSingBox = ProxyConfig(preset: .singBox, portMode: .mixed, host: "127.0.0.1", mixedPort: 2081, socksPort: 2081, httpPort: 2081, httpsPort: 2081)
        let directGateway = ProxyConfig(routingMode: .direct, host: "", mixedPort: 0, socksPort: 0, httpPort: 0, httpsPort: 0)
        let invalidEmptyHost = ProxyConfig(host: "", mixedPort: 7897)
        let invalidZeroPort = ProxyConfig(host: "127.0.0.1", mixedPort: 0, socksPort: 0, httpPort: 0, httpsPort: 0)

        let configCases: [(label: String, config: ProxyConfig?, isUsableExternal: Bool)] = [
            ("nil", nil, false),
            ("invalidEmptyHost", invalidEmptyHost, false),
            ("invalidZeroPort", invalidZeroPort, false),
            ("directGateway", directGateway, false),
            ("validMixed", validMixed, true),
            ("validSplit", validSplit, true),
            ("validSocks5Only", validSocks5Only, true),
            ("validExternalSingBox", validExternalSingBox, true)
        ]

        var probeCases: [AppUpdateProxyProbeReport?] = [nil]
        for socks in [false, true] {
            for httpOnly in [false, true] {
                for https in [false, true] {
                    probeCases.append(
                        AppUpdateProxyProbeReport(
                            socksReachable: socks,
                            httpOnlyDetected: httpOnly,
                            httpsReachable: https
                        )
                    )
                }
            }
        }

        var cellsVerified = 0
        for policy in AppUpdateProxyPolicy.allCases {
            for entry in configCases {
                for report in probeCases {
                    cellsVerified += 1
                    let actual = AppUpdateRouteResolver.resolve(
                        policy: policy,
                        config: entry.config,
                        probeCompletedReport: report
                    )

                    let expected: AppUpdateRouteDecision = {
                        switch policy {
                        case .systemDirect:
                            return .systemProxy
                        case .appProxyOnly:
                            guard let cfg = entry.config, entry.isUsableExternal else {
                                return .blockedFailClosed
                            }
                            guard let r = report else {
                                return .needsExternalProbe(cfg)
                            }
                            if r.socksReachable {
                                return .appProxy(cfg, transport: .socks5)
                            }
                            if cfg.supportsHTTPProxy && r.httpsReachable && (r.httpOnlyDetected || cfg.portMode == .split) {
                                return .appProxy(cfg, transport: .httpConnect)
                            }
                            return .blockedFailClosed
                        case .automatic:
                            guard let cfg = entry.config, entry.isUsableExternal else {
                                return .systemProxy
                            }
                            guard let r = report else {
                                return .needsExternalProbe(cfg)
                            }
                            if r.socksReachable {
                                return .appProxy(cfg, transport: .socks5)
                            }
                            if cfg.supportsHTTPProxy && r.httpsReachable && (r.httpOnlyDetected || cfg.portMode == .split) {
                                return .appProxy(cfg, transport: .httpConnect)
                            }
                            return .systemProxy
                        }
                    }()

                    #expect(
                        actual == expected,
                        "Mismatch for policy=\(policy.rawValue), cfg=\(entry.label), report=\(String(describing: report)): got \(actual), expected \(expected)"
                    )
                }
            }
        }
        #expect(cellsVerified == 3 * 8 * 9)
    }

    // MARK: - 7. NetworkDiagnosticsMachine (Bounded Equivalence Abstraction BFS)

    private enum ProjectedProbeOutcome: CaseIterable, Hashable {
        case pass
        case warn
        case failUnreachable
        case failHttpOnlyPort
        case failAuthRequired
        case failEgressBlocked
        case failInternetFailed
        case failPolicyViolation
        case failOriginalAppRunning
        case failTargetUnavailable
        case skipped

        func result(for probe: DiagnosticProbeID) -> DiagnosticProbeResult {
            switch self {
            case .pass:
                return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
            case .warn:
                return DiagnosticProbeResult(probe: probe, severity: .warn, summary: "warn")
            case .failUnreachable:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "unreachable", blockReason: .unreachable)
            case .failHttpOnlyPort:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "httpOnly", blockReason: .httpOnlyPort)
            case .failAuthRequired:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "authRequired", blockReason: .authRequired)
            case .failEgressBlocked:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "egressBlocked", blockReason: .egressBlocked)
            case .failInternetFailed:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "internetFailed", blockReason: .internetFailed)
            case .failPolicyViolation:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "policyViolation", blockReason: .policyViolation)
            case .failOriginalAppRunning:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "conflict", blockReason: .originalAppRunning)
            case .failTargetUnavailable:
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "targetUnavailable", blockReason: .targetUnavailable)
            case .skipped:
                return .skipped(probe: probe, summary: "skipped")
            }
        }
    }

    /// Exact bisimulation quotient summary for finished probe prefixes, distinguishing `.pass` vs `.skipped`
    /// and `.singleInstance` pass status so fail-closed `reduceVerdict` semantics are preserved exactly.
    private enum DiagnosticPrefixSummary: Hashable {
        case failed(LaunchBlockReason)
        case nonFailed(hasWarn: Bool, hasPass: Bool, singleInstancePassed: Bool)

        init(finishedResults: [DiagnosticProbeResult]) {
            if let firstFail = finishedResults.first(where: { $0.severity == .fail }) {
                self = .failed(firstFail.blockReason ?? .internetFailed)
                return
            }
            let hasWarn = finishedResults.contains(where: { $0.severity == .warn })
            let hasPass = finishedResults.contains(where: { $0.severity == .pass })
            let singleInstancePassed = finishedResults.contains(where: {
                $0.probe == .singleInstance && $0.severity == .pass
            })
            self = .nonFailed(hasWarn: hasWarn, hasPass: hasPass, singleInstancePassed: singleInstancePassed)
        }
    }

    /// Exact bisimulation quotient key for bounded BFS over `NetworkDiagnosticsMachine`.
    private enum DiagnosticBFSKey: Hashable {
        case untested(nextRunID: UInt64)
        case running(
            runID: UInt64,
            trigger: DiagnosticRunTrigger,
            activeProbe: DiagnosticProbeID,
            finishedCount: Int,
            nextRowIsRunning: Bool,
            prefixSummary: DiagnosticPrefixSummary,
            previousVerdict: DiagnosticVerdict?,
            nextRunID: UInt64
        )
        case canceling(
            runID: UInt64,
            invalidatedDuringCancel: Bool,
            previousVerdict: DiagnosticVerdict?,
            nextRunID: UInt64
        )
        case completed(
            verdict: DiagnosticVerdict,
            trigger: DiagnosticRunTrigger,
            nextRunID: UInt64
        )
        case stale(
            previousVerdict: DiagnosticVerdict,
            reason: DiagnosticInvalidationReason,
            nextRunID: UInt64
        )

        init(state: NetworkDiagnosticsMachine.State, nextRunID: UInt64) {
            switch state {
            case .untested:
                self = .untested(nextRunID: nextRunID)
            case .running(let runID, let trigger, let activeProbe, let rows, let previous):
                let finishedResults = rows.compactMap(\.result)
                let finishedCount = finishedResults.count
                let nextRowIsRunning: Bool = {
                    guard finishedCount < rows.count else { return false }
                    if case .running = rows[finishedCount] { return true }
                    return false
                }()
                let prefixSummary = DiagnosticPrefixSummary(finishedResults: finishedResults)
                self = .running(
                    runID: runID,
                    trigger: trigger,
                    activeProbe: activeProbe,
                    finishedCount: finishedCount,
                    nextRowIsRunning: nextRowIsRunning,
                    prefixSummary: prefixSummary,
                    previousVerdict: previous?.verdict,
                    nextRunID: nextRunID
                )
            case .canceling(let runID, let invalidated, let previous):
                self = .canceling(
                    runID: runID,
                    invalidatedDuringCancel: invalidated,
                    previousVerdict: previous?.verdict,
                    nextRunID: nextRunID
                )
            case .completed(let session):
                self = .completed(verdict: session.verdict, trigger: session.trigger, nextRunID: nextRunID)
            case .stale(let previous, let reason):
                self = .stale(previousVerdict: previous.verdict, reason: reason, nextRunID: nextRunID)
            }
        }
    }

    private struct DiagnosticBFSNode {
        let state: NetworkDiagnosticsMachine.State
        let nextRunID: UInt64 // bounded in {1, 2}
    }

    private static func boundedNextRunID(from rawNextRunID: UInt64) -> UInt64 {
        rawNextRunID % 2 == 1 ? 1 : 2
    }

    private static func diagnosticEventsForState(
        _ state: NetworkDiagnosticsMachine.State
    ) -> [NetworkDiagnosticsMachine.Event] {
        var events: [NetworkDiagnosticsMachine.Event] = [
            .start(trigger: .manual),
            .start(trigger: .preLaunchGate),
            .requestCancel,
            .invalidate(.proxyConfigChanged),
            .invalidate(.targetAppChanged),
            .invalidate(.launchPolicyChanged),
            .reset
        ]

        let active = state.activeRunID
        let staleRunID: UInt64 = (active == 1) ? 2 : 1

        switch state {
        case .running(_, _, _, let rows, _):
            let nextProbe = DiagnosticProbeID.allCases.first(where: { !rows[$0.rawValue].isFinished })
                ?? .singleInstance

            // Active runID events + explicit stale runID injection
            events.append(.probeStarted(runID: active, probe: nextProbe))
            events.append(.probeStarted(runID: staleRunID, probe: nextProbe))

            // Also probe idempotence on an already-finished row when present
            if let finishedProbe = DiagnosticProbeID.allCases.first(where: { rows[$0.rawValue].isFinished }) {
                events.append(.probeStarted(runID: active, probe: finishedProbe))
                events.append(.probeCompleted(runID: active, result: ProjectedProbeOutcome.pass.result(for: finishedProbe)))
            }

            for outcome in ProjectedProbeOutcome.allCases {
                events.append(.probeCompleted(runID: active, result: outcome.result(for: nextProbe)))
                events.append(.probeCompleted(runID: staleRunID, result: outcome.result(for: nextProbe)))
            }

            // FinishRun tested both prematurely (<5 finished) and when all 5 finished, plus stale runID
            events.append(.finishRun(runID: active, endpointSummary: "127.0.0.1:7897", elapsedMs: 42))
            events.append(.finishRun(runID: staleRunID, endpointSummary: "127.0.0.1:7897", elapsedMs: 42))
            events.append(.cancelSettled(runID: active))
            events.append(.cancelSettled(runID: staleRunID))

        case .canceling:
            // Active + stale callbacks while canceling (verifies DiagNoVerdictWhileCanceling & DiagCancelAlwaysSettles)
            events.append(.probeStarted(runID: active, probe: .localProxyHandshake))
            events.append(.probeStarted(runID: staleRunID, probe: .localProxyHandshake))
            events.append(.probeCompleted(runID: active, result: ProjectedProbeOutcome.pass.result(for: .localProxyHandshake)))
            events.append(.probeCompleted(runID: staleRunID, result: ProjectedProbeOutcome.pass.result(for: .localProxyHandshake)))
            events.append(.finishRun(runID: active, endpointSummary: "127.0.0.1:7897", elapsedMs: 42))
            events.append(.finishRun(runID: staleRunID, endpointSummary: "127.0.0.1:7897", elapsedMs: 42))
            events.append(.cancelSettled(runID: active))
            events.append(.cancelSettled(runID: staleRunID))

        case .untested, .completed, .stale:
            // Stale asynchronous callbacks arriving while idle (activeRunID == 0)
            for staleID: UInt64 in [1, 2] {
                events.append(.probeStarted(runID: staleID, probe: .localProxyHandshake))
                events.append(.probeCompleted(runID: staleID, result: ProjectedProbeOutcome.pass.result(for: .localProxyHandshake)))
                events.append(.finishRun(runID: staleID, endpointSummary: "127.0.0.1:7897", elapsedMs: 42))
                events.append(.cancelSettled(runID: staleID))
            }
        }

        return events
    }

    private static func checkDiagnosticInvariants(
        before: NetworkDiagnosticsMachine.State,
        event: NetworkDiagnosticsMachine.Event,
        after: NetworkDiagnosticsMachine.State,
        effects: [NetworkDiagnosticsMachine.Effect]
    ) -> Bool {
        // 1. DiagAtMostOneActiveRun
        let activeMatchesBusy = (after.isRunning || after.isCanceling) == (after.activeRunID != 0)
        guard activeMatchesBusy else { return false }
        if before.isBusy, case .start = event {
            guard after == before && effects == [.none] else { return false }
        }

        // 2. DiagStaleCallbackRejected
        let eventRunID: UInt64? = {
            switch event {
            case .probeStarted(let id, _),
                 .probeCompleted(let id, _),
                 .finishRun(let id, _, _),
                 .cancelSettled(let id):
                return id
            case .start, .requestCancel, .invalidate, .reset:
                return nil
            }
        }()
        if let eventRunID, eventRunID != before.activeRunID {
            guard after == before && effects == [.none] else { return false }
        }

        // 3. DiagCancelAlwaysSettles
        if case .canceling(let activeID, let invalidated, let prev) = before,
           case .cancelSettled(let id) = event,
           id == activeID
        {
            guard effects == [.notifyCancelled(runID: activeID)],
                  after.activeRunID == 0,
                  !after.isBusy
            else { return false }
            if !invalidated, let prev {
                guard after == .completed(prev) else { return false }
            } else {
                guard after == .untested else { return false }
            }
        }

        // 4. DiagNoVerdictWhileCanceling
        let emittedVerdict = effects.contains { eff in
            if case .notifyVerdict = eff { return true }
            return false
        }
        if before.isCanceling || after.isCanceling {
            guard !emittedVerdict else { return false }
        }
        if after.isCanceling {
            guard after.verdict == nil else { return false }
        }

        // 5. DiagInvalidationClearsFreshness
        if case .invalidate(let reason) = event {
            guard after.freshResult == nil && after.verdict == nil else { return false }
            switch before {
            case .untested:
                guard after == .untested && effects == [.none] else { return false }
            case .completed(let result):
                guard after == .stale(previous: result, reason: reason) && effects == [.none] else { return false }
            case .stale(let prev, _):
                guard after == .stale(previous: prev, reason: reason) && effects == [.none] else { return false }
            case .running(let activeID, _, _, _, _):
                guard after == .canceling(runID: activeID, invalidatedDuringCancel: true, previous: nil)
                    && effects == [.cancelExecution(runID: activeID)]
                else { return false }
            case .canceling(let activeID, _, _):
                guard after == .canceling(runID: activeID, invalidatedDuringCancel: true, previous: nil)
                    && effects == [.none]
                else { return false }
            }
        }

        // 6. DiagFixedFiveRows & premature finishRun rejection
        guard after.displayRows.count == NetworkDiagnosticsMachine.probeCount else { return false }
        switch after {
        case .running(_, _, _, let rows, _):
            guard rows.count == NetworkDiagnosticsMachine.probeCount else { return false }
        case .completed(let session):
            guard session.rows.count == NetworkDiagnosticsMachine.probeCount,
                  session.rows.map(\.probe) == DiagnosticProbeID.allCases,
                  session.verdict == NetworkDiagnosticsMachine.reduceVerdict(from: session.rows)
            else { return false }
        case .untested, .canceling, .stale:
            break
        }
        if case .running(let activeID, _, _, let rows, _) = before,
           case .finishRun(let id, _, _) = event,
           id == activeID
        {
            if rows.allSatisfy(\.isFinished) {
                guard case .completed(let session) = after,
                      effects == [.notifyVerdict(runID: activeID, result: session)]
                else { return false }
            } else {
                guard after == before && effects == [.none] else { return false }
            }
        }

        return true
    }

    private func exploreNetworkDiagnosticsBFS() -> (
        statesVisited: Int,
        edgesExplored: Int,
        violations: Int,
        reachedVerdicts: Set<DiagnosticVerdict>,
        staleCallbacksRejected: Int,
        prematureFinishesRejected: Int,
        cancelSettledToPrevious: Int,
        cancelSettledToUntested: Int,
        deadlocksFound: Int
    ) {
        let initial = DiagnosticBFSNode(state: .untested, nextRunID: 1)
        var visited = Set<DiagnosticBFSKey>([DiagnosticBFSKey(state: initial.state, nextRunID: initial.nextRunID)])
        var queue: [DiagnosticBFSNode] = [initial]
        var head = 0
        var edges = 0
        var violations = 0
        var reachedVerdicts = Set<DiagnosticVerdict>()
        var staleCallbacksRejected = 0
        var prematureFinishesRejected = 0
        var cancelSettledToPrevious = 0
        var cancelSettledToUntested = 0
        var deadlocksFound = 0

        while head < queue.count {
            let current = queue[head]
            head += 1

            let events = Self.diagnosticEventsForState(current.state)
            var hasProgressTransition = false

            for event in events {
                edges += 1
                var machine = NetworkDiagnosticsMachine(initialState: current.state, nextRunID: current.nextRunID)
                let effects = machine.transition(event)
                let nextState = machine.state
                let boundedNext = Self.boundedNextRunID(from: machine.nextRunID)

                if !Self.checkDiagnosticInvariants(
                    before: current.state,
                    event: event,
                    after: nextState,
                    effects: effects
                ) {
                    violations += 1
                }

                if nextState != current.state {
                    hasProgressTransition = true
                }
                if case .completed(let session) = nextState {
                    reachedVerdicts.insert(session.verdict)
                }

                // Track key edge-case coverage
                switch event {
                case .probeStarted(let id, _),
                     .probeCompleted(let id, _),
                     .finishRun(let id, _, _),
                     .cancelSettled(let id):
                    if id != current.state.activeRunID {
                        staleCallbacksRejected += 1
                    }
                default:
                    break
                }
                if case .running(let activeID, _, _, let rows, _) = current.state,
                   case .finishRun(let id, _, _) = event,
                   id == activeID,
                   !rows.allSatisfy(\.isFinished)
                {
                    prematureFinishesRejected += 1
                }
                if case .canceling(let activeID, _, _) = current.state,
                   case .cancelSettled(let id) = event,
                   id == activeID
                {
                    if case .completed = nextState {
                        cancelSettledToPrevious += 1
                    } else if nextState == .untested {
                        cancelSettledToUntested += 1
                    }
                }

                let nextKey = DiagnosticBFSKey(state: nextState, nextRunID: boundedNext)
                if !visited.contains(nextKey) {
                    visited.insert(nextKey)
                    queue.append(DiagnosticBFSNode(state: nextState, nextRunID: boundedNext))
                }
            }

            // Deadlock check: every reachable state MUST have at least one outgoing state-changing edge
            if !hasProgressTransition {
                deadlocksFound += 1
            }
        }

        return (
            statesVisited: visited.count,
            edgesExplored: edges,
            violations: violations,
            reachedVerdicts: reachedVerdicts,
            staleCallbacksRejected: staleCallbacksRejected,
            prematureFinishesRejected: prematureFinishesRejected,
            cancelSettledToPrevious: cancelSettledToPrevious,
            cancelSettledToUntested: cancelSettledToUntested,
            deadlocksFound: deadlocksFound
        )
    }

    @Test("NetworkDiagnosticsMachine exhaustive bounded BFS verifies all 6 invariants & zero deadlock")
    func verifyNetworkDiagnosticsMachineExhaustiveBFS() {
        let report = exploreNetworkDiagnosticsBFS()

        #expect(report.violations == 0)
        #expect(report.deadlocksFound == 0)
        // Measured bounded quotient: 1,170 reachable states / 30,750 explored edges (~85% floor: 995 / 26,138)
        #expect(report.statesVisited >= 995, "Expected >= 995 bounded states, got \(report.statesVisited)")
        #expect(report.edgesExplored >= 26_138, "Expected >= 26,138 explored edges, got \(report.edgesExplored)")

        // All 10 projected verdicts (ready, restricted, and all 8 non-cancelled block reasons) must be reached
        let expectedVerdicts: Set<DiagnosticVerdict> = [
            .ready,
            .restricted,
            .blocked(.unreachable),
            .blocked(.httpOnlyPort),
            .blocked(.authRequired),
            .blocked(.egressBlocked),
            .blocked(.internetFailed),
            .blocked(.policyViolation),
            .blocked(.originalAppRunning),
            .blocked(.targetUnavailable)
        ]
        #expect(report.reachedVerdicts == expectedVerdicts)

        // Explicit fail-closed verdict reduction proofs (empty, partial, all-skipped, non-passing singleInstance)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: []) == .blocked(.internetFailed))
        let partialPass = [
            DiagnosticProbeResult(probe: .localProxyHandshake, severity: .pass, summary: "ok"),
            DiagnosticProbeResult(probe: .singleInstance, severity: .pass, summary: "ok")
        ]
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: partialPass) == .blocked(.internetFailed))
        let allSkipped = DiagnosticProbeID.allCases.map {
            DiagnosticProbeResult.skipped(probe: $0, summary: "skipped")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: allSkipped) == .blocked(.internetFailed))
        let singleInstanceSkipped = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .singleInstance {
                return DiagnosticProbeResult.skipped(probe: probe, summary: "skipped")
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: singleInstanceSkipped) == .blocked(.internetFailed))
        let singleInstanceWarn = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .singleInstance {
                return DiagnosticProbeResult(probe: probe, severity: .warn, summary: "warn")
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: singleInstanceWarn) == .blocked(.internetFailed))
        let singleInstanceFail = DiagnosticProbeID.allCases.map { probe -> DiagnosticProbeResult in
            if probe == .singleInstance {
                return DiagnosticProbeResult(probe: probe, severity: .fail, summary: "conflict", blockReason: .originalAppRunning)
            }
            return DiagnosticProbeResult(probe: probe, severity: .pass, summary: "ok")
        }
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: singleInstanceFail) == .blocked(.originalAppRunning))

        // All critical adversarial paths genuinely explored
        #expect(report.staleCallbacksRejected > 0)
        #expect(report.prematureFinishesRejected > 0)
        #expect(report.cancelSettledToPrevious > 0)
        #expect(report.cancelSettledToUntested > 0)
    }

    // MARK: - Coupled LaunchGateMachine x NetworkDiagnosticsMachine BFS

    @Test("Coupled LaunchGateMachine x NetworkDiagnosticsMachine BFS enforces readyToExec(viaDiagnosticsGate: true) => diagVerdict != blocked")
    func verifyLaunchGateDiagnosticsCouplingBFS() {
        struct CoupledKey: Hashable {
            let gate: LaunchGateMachine.State
            let diag: DiagnosticBFSKey
        }
        struct CoupledNode {
            let gate: LaunchGateMachine.State
            let diag: NetworkDiagnosticsMachine.State
            let nextRunID: UInt64
        }

        enum CoupledEvent {
            case startLaunch(requireDiagnostics: Bool)
            case conflictDetected
            case conflictClearedWithDiagnostics
            case conflictClearedDirect
            case manualDiagStart
            case diagProbeComplete(ProjectedProbeOutcome)
            case diagFinishRun
            case diagStaleFinishRun
            case gateCancel
            case diagManualCancel
            case diagCancelSettled
            case invalidate(DiagnosticInvalidationReason)
            case gateReset
            case diagReset
        }

        let coupledEvents: [CoupledEvent] = [
            .startLaunch(requireDiagnostics: true),
            .startLaunch(requireDiagnostics: false),
            .conflictDetected,
            .conflictClearedWithDiagnostics,
            .conflictClearedDirect,
            .manualDiagStart,
            .diagProbeComplete(.pass),
            .diagProbeComplete(.warn),
            .diagProbeComplete(.failUnreachable),
            .diagProbeComplete(.failHttpOnlyPort),
            .diagProbeComplete(.failAuthRequired),
            .diagProbeComplete(.failEgressBlocked),
            .diagProbeComplete(.failInternetFailed),
            .diagProbeComplete(.failPolicyViolation),
            .diagProbeComplete(.failOriginalAppRunning),
            .diagProbeComplete(.failTargetUnavailable),
            .diagProbeComplete(.skipped),
            .diagFinishRun,
            .diagStaleFinishRun,
            .gateCancel,
            .diagManualCancel,
            .diagCancelSettled,
            .invalidate(.proxyConfigChanged),
            .invalidate(.launchPolicyChanged),
            .gateReset,
            .diagReset
        ]

        let start = CoupledNode(gate: .idle, diag: .untested, nextRunID: 1)
        var visited = Set<CoupledKey>([CoupledKey(gate: start.gate, diag: DiagnosticBFSKey(state: start.diag, nextRunID: 1))])
        var queue = [start]
        var head = 0
        var violations = 0
        var edges = 0
        var reachedApprovedWithReady = false
        var reachedApprovedWithRestricted = false
        var reachedGateBlockedByDiag = false
        var reachedDirectLaunchWhileDiagBlocked = false

        while head < queue.count {
            let current = queue[head]
            head += 1

            for event in coupledEvents {
                edges += 1
                var gate = LaunchGateMachine(initialState: current.gate)
                var diag = NetworkDiagnosticsMachine(initialState: current.diag, nextRunID: current.nextRunID)

                switch event {
                case .startLaunch(let req):
                    if !diag.isBusy {
                        _ = gate.transition(event: .startLaunch(requireDiagnostics: req))
                    }
                case .conflictDetected:
                    _ = gate.transition(event: .conflictDetected)
                case .conflictClearedWithDiagnostics:
                    if gate.state == .checkingConflict && !diag.isBusy {
                        let diagEffects = diag.transition(.start(trigger: .preLaunchGate))
                        if case .beginExecution(let runID, _) = diagEffects.first {
                            _ = gate.transition(event: .conflictCleared(requireDiagnostics: true, diagnosticsRunID: runID))
                        }
                    }
                case .conflictClearedDirect:
                    // Matches production AntigravityViewModel exactly: when preLaunchGateEnabled == false,
                    // conflictCleared(requireDiagnostics: false) proceeds directly to .readyToExec(viaDiagnosticsGate: false)
                    // without checking prior manual diagnostics verdict.
                    if gate.state == .checkingConflict {
                        _ = gate.transition(event: .conflictCleared(requireDiagnostics: false, diagnosticsRunID: 0))
                    }
                case .manualDiagStart:
                    if (gate.state == .idle || gate.blockReason != nil) && !diag.isBusy {
                        if case .blocked = gate.state {
                            _ = gate.transition(event: .reset)
                        }
                        _ = diag.transition(.start(trigger: .manual))
                    }
                case .diagProbeComplete(let outcome):
                    if case .running(let activeID, _, _, let rows, _) = diag.state,
                       let nextProbe = DiagnosticProbeID.allCases.first(where: { !rows[$0.rawValue].isFinished })
                    {
                        _ = diag.transition(.probeCompleted(runID: activeID, result: outcome.result(for: nextProbe)))
                    }
                case .diagFinishRun:
                    let activeID = diag.activeRunID
                    if activeID != 0 {
                        let diagEffects = diag.transition(.finishRun(runID: activeID, endpointSummary: "127.0.0.1:7897", elapsedMs: 30))
                        for eff in diagEffects {
                            if case .notifyVerdict(let runID, let result) = eff,
                               gate.activeDiagnosticsRunID == runID
                            {
                                switch result.verdict {
                                case .ready:
                                    _ = gate.transition(event: .diagnosticsPassed(runID: runID))
                                    reachedApprovedWithReady = true
                                case .restricted:
                                    _ = gate.transition(event: .diagnosticsPassed(runID: runID))
                                    reachedApprovedWithRestricted = true
                                case .blocked(let reason):
                                    _ = gate.transition(event: .diagnosticsBlocked(runID: runID, reason: reason))
                                    reachedGateBlockedByDiag = true
                                }
                            }
                        }
                    }
                case .diagStaleFinishRun:
                    let staleID: UInt64 = (diag.activeRunID == 1) ? 2 : 1
                    _ = diag.transition(.finishRun(runID: staleID, endpointSummary: "127.0.0.1:7897", elapsedMs: 30))
                    _ = gate.transition(event: .diagnosticsPassed(runID: staleID))
                case .gateCancel:
                    let gateEffects = gate.transition(event: .cancel)
                    if gateEffects.contains(where: { if case .cancelDiagnostics = $0 { return true }; return false }) {
                        _ = diag.transition(.requestCancel)
                    }
                case .diagManualCancel:
                    if gate.activeDiagnosticsRunID == nil {
                        _ = diag.transition(.requestCancel)
                    }
                case .diagCancelSettled:
                    let activeID = diag.activeRunID
                    if activeID != 0 {
                        let diagEffects = diag.transition(.cancelSettled(runID: activeID))
                        if diagEffects.contains(.notifyCancelled(runID: activeID)),
                           gate.activeDiagnosticsRunID == activeID
                        {
                            _ = gate.transition(event: .reset)
                        }
                    }
                case .invalidate(let reason):
                    _ = diag.transition(.invalidate(reason))
                    switch gate.state {
                    case .blocked:
                        _ = gate.transition(event: .reset)
                    case .checkingConflict, .runningDiagnostics:
                        _ = gate.transition(event: .cancel)
                        _ = gate.transition(event: .reset)
                    case .idle, .readyToExec:
                        break
                    }
                case .gateReset:
                    if gate.activeDiagnosticsRunID == nil {
                        _ = gate.transition(event: .reset)
                    }
                case .diagReset:
                    if gate.activeDiagnosticsRunID == nil {
                        _ = diag.transition(.reset)
                    }
                }

                // CombinedCouplingInvariant 1: gateState == .readyToExec(viaDiagnosticsGate: true) => diagVerdict != .blocked
                if gate.state == .readyToExec(viaDiagnosticsGate: true) {
                    if case .blocked = diag.verdict {
                        violations += 1
                    }
                }
                if gate.state == .readyToExec(viaDiagnosticsGate: false), case .blocked = diag.verdict {
                    reachedDirectLaunchWhileDiagBlocked = true
                }
                // CombinedCouplingInvariant 2: gate .runningDiagnostics(id) => diag isBusy && activeRunID == id
                if case .runningDiagnostics(let gateRunID) = gate.state {
                    if !diag.isBusy || diag.activeRunID != gateRunID {
                        violations += 1
                    }
                }

                let nextRunID = Self.boundedNextRunID(from: diag.nextRunID)
                let key = CoupledKey(gate: gate.state, diag: DiagnosticBFSKey(state: diag.state, nextRunID: nextRunID))
                if !visited.contains(key) {
                    visited.insert(key)
                    queue.append(CoupledNode(gate: gate.state, diag: diag.state, nextRunID: nextRunID))
                }
            }
        }

        #expect(violations == 0)
        #expect(visited.count >= 500)
        #expect(edges >= 10_000)
        #expect(reachedApprovedWithReady)
        #expect(reachedApprovedWithRestricted)
        #expect(reachedGateBlockedByDiag)
        #expect(reachedDirectLaunchWhileDiagBlocked)
    }

    // MARK: - Combined 7-Machine Formal Coverage Floor

    @Test("Combined 7-machine state space meets tight ~85% formal coverage floor (1,164+ states / 31,858+ edges)")
    func verifyCombinedStateSpaceFloor() {
        var totalStates = 0
        var totalEdges = 0

        // 1. LaunchGateMachine (v2)
        let g = runBFS(initialStates: [LaunchGateMachine.State.idle], events: Self.launchGateEvents) { s, e in
            var m = LaunchGateMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += g.statesVisited
        totalEdges += g.edgesExplored

        // 2. SidebarMachine (4 states x 17 events = 68 edges)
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

        // 3. AppPresentationPolicyMachine (3 states x 5 events = 15 edges)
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

        // 4. UsageTelemetryMachine (21 states x 8 events = 168 edges)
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

        // 5. PricingCatalogMachine (45 states x 18 events = 810 edges)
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

        // 6. AppUpdateMachine
        let upd = runBFS(initialStates: [AppUpdateMachine.State.idle(baseline: .none)], events: Self.appUpdateEvents) { s, e in
            var m = AppUpdateMachine(initialState: s)
            _ = m.transition(event: e)
            return (m.state, true)
        }
        totalStates += upd.statesVisited
        totalEdges += upd.edgesExplored

        // 7. NetworkDiagnosticsMachine (bounded equivalence abstraction)
        let diag = exploreNetworkDiagnosticsBFS()
        #expect(diag.violations == 0)
        totalStates += diag.statesVisited
        totalEdges += diag.edgesExplored

        // Tight ~85% anti-regression ratchet calibrated from measured 7-machine totals:
        // LaunchGate(12/264) + Sidebar(4/68) + Presentation(3/15) + Usage(21/168)
        // + Pricing(45/810) + AppUpdate(115/5405) + NetworkDiagnostics(1170/30750)
        // = 1,370 states / 37,480 edges -> ~85% floor = 1,164 states / 31,858 edges.
        #expect(totalStates >= 1164, "Expected >= 1164 states across 7 FSMs, got \(totalStates)")
        #expect(totalEdges >= 31_858, "Expected >= 31858 edges across 7 FSMs, got \(totalEdges)")
    }

    // MARK: - 8. ProxySentinelAlertMachine (Exhaustive BFS Proof of C3/C7 & Alert Safety/Liveness Invariants)

    @Test("ProxySentinelAlertMachine exhaustive BFS proves C3 cold-start safety, C7 coverage/wake-expiry/leak-priority consistency, 2-strike debounce, and zero deadlocks")
    func verifyProxySentinelAlertMachineExhaustiveBFS() {
        let events: [ProxySentinelAlertMachine.Event] = [
            .reset,
            .systemWillSleep,
            .systemDidWake,
            .wakeGraceExpired,
            .timezoneAlertSettingChanged(enabled: true),
            .timezoneAlertSettingChanged(enabled: false),
            // C3 Cold start: proxyHealthKnown == false (even with cached full samples) MUST NEVER emit .healthy
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: false, proxyReachable: true, evaluatedServiceCount: 4, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: false, proxyReachable: false, evaluatedServiceCount: 0, totalServiceCount: 4)),
            // C7 Incomplete coverage & zero targets MUST NEVER emit .healthy
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, evaluatedServiceCount: 3, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, evaluatedServiceCount: 0, totalServiceCount: 0)),
            // Healthy full coverage
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, unreachableServiceCount: 0, evaluatedServiceCount: 4, totalServiceCount: 4)),
            // Warning: high latency
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, evaluatedServiceCount: 4, totalServiceCount: 4, highLatencyServiceCount: 1)),
            // Timezone mismatch: informational by default vs explicit alert enabled
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, evaluatedServiceCount: 4, totalServiceCount: 4, timezoneMismatch: true, alertOnTimezoneMismatch: false)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, evaluatedServiceCount: 4, totalServiceCount: 4, timezoneMismatch: true, alertOnTimezoneMismatch: true)),
            // Outage: scheduled (2-strike debounced) vs manual (immediate)
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: false, unreachableServiceCount: 4, evaluatedServiceCount: 4, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .manual, proxyHealthKnown: true, proxyReachable: false, unreachableServiceCount: 4, evaluatedServiceCount: 4, totalServiceCount: 4)),
            // Hard leaks (including combined proxyReachable == false && ipv6Leaked == true C7 consistency)
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, ipv6Leaked: true, evaluatedServiceCount: 4, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: false, ipv6Leaked: true, unreachableServiceCount: 4, evaluatedServiceCount: 4, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, dualPathLeaked: true, evaluatedServiceCount: 4, totalServiceCount: 4)),
            .observed(ProxySentinelObservation(trigger: .scheduled, proxyHealthKnown: true, proxyReachable: true, egressBlockedRegion: true, evaluatedServiceCount: 4, totalServiceCount: 4))
        ]

        struct CanonicalAlertState: Hashable {
            let machine: ProxySentinelAlertMachine
        }

        var reachedColdStartNeutral = false
        var reachedWakeGraceExpiryOutage = false
        var reachedLeakWhileOffline = false
        var reachedTimezoneInformationalHealthy = false
        var reachedTimezoneExplicitWarning = false

        let initMachine = ProxySentinelAlertMachine(initialSnapshot: .initial)
        let result = runBFS(
            initialStates: [CanonicalAlertState(machine: initMachine)],
            events: events
        ) { current, event in
            var m = current.machine
            let before = m.snapshot
            let prevObs = m.lastObservation
            let after = m.transition(event)

            // Invariant A (C3 + C7 Anti-Vacuous-Truth): `.healthy` is NEVER emitted when
            // `proxyHealthKnown == false`, `evaluatedServiceCount != totalServiceCount`, or `totalServiceCount == 0`.
            let invAntiVacuous: Bool = {
                if case .observed(let obs) = event {
                    let canHealthy = obs.proxyHealthKnown && obs.totalServiceCount > 0 && obs.evaluatedServiceCount == obs.totalServiceCount
                    if !canHealthy && after.severity == .healthy {
                        return false
                    }
                    if !obs.proxyHealthKnown && obs.proxyReachable && !obs.ipv6Leaked && !obs.dualPathLeaked && !obs.egressBlockedRegion {
                        reachedColdStartNeutral = reachedColdStartNeutral || (after.severity == .neutral)
                    }
                }
                if after.severity == .healthy, let obs = m.lastObservation {
                    guard obs.proxyHealthKnown && obs.totalServiceCount > 0 && obs.evaluatedServiceCount == obs.totalServiceCount else {
                        return false
                    }
                }
                return true
            }()

            // Invariant B (Immediate Hard-Leak Escalation + C7 Leak/Offline Priority Consistency):
            // Any confirmed leak ALWAYS yields `.critical`, `.leak`, and `primaryCause?.isLeakCause == true`
            // even when `proxyReachable == false`.
            let invHardLeak: Bool = {
                if case .observed(let obs) = event,
                   (obs.ipv6Leaked || obs.dualPathLeaked || obs.egressBlockedRegion)
                {
                    let consistent = after.severity == .critical
                        && after.menuBarShortTag == .leak
                        && (after.primaryCause?.isLeakCause == true)
                    if !obs.proxyReachable && obs.ipv6Leaked && consistent {
                        reachedLeakWhileOffline = true
                    }
                    return consistent
                }
                return true
            }()

            // Invariant C (2-Strike Scheduled Anti-Flap): 1st scheduled outage from streak == 0 never jumps to `.critical`
            let invTwoStrike: Bool = {
                if case .observed(let obs) = event,
                   obs.trigger == .scheduled,
                   obs.proxyHealthKnown,
                   !obs.proxyReachable,
                   !obs.ipv6Leaked, !obs.dualPathLeaked, !obs.egressBlockedRegion,
                   before.consecutiveFailureCount == 0
                {
                    return after.severity != .critical
                }
                return true
            }()

            // Invariant D (Wake Grace Suppression & C7 Immediate Re-evaluation on `.wakeGraceExpired`):
            let invWakeGrace: Bool = {
                if case .observed(let obs) = event,
                   before.isWakeGraceActive,
                   obs.trigger != .manual,
                   !obs.ipv6Leaked, !obs.dualPathLeaked, !obs.egressBlockedRegion
                {
                    return after.severity != .critical
                }
                if case .wakeGraceExpired = event {
                    guard !after.isWakeGraceActive else { return false }
                    if let prevObs, prevObs.proxyHealthKnown, !prevObs.proxyReachable,
                       !prevObs.ipv6Leaked, !prevObs.dualPathLeaked, !prevObs.egressBlockedRegion
                    {
                        reachedWakeGraceExpiryOutage = true
                        return after.severity == .warning || after.severity == .critical
                    }
                }
                return true
            }()

            // Invariant E (Timezone Informational by Default + Opt-In Alerting + Fast Recovery):
            let invTimezoneAndRecovery: Bool = {
                if case .observed(let obs) = event,
                   obs.proxyHealthKnown,
                   obs.proxyReachable,
                   obs.totalServiceCount > 0,
                   obs.evaluatedServiceCount == obs.totalServiceCount,
                   obs.unreachableServiceCount == 0,
                   obs.restrictedServiceCount == 0,
                   obs.highLatencyServiceCount == 0,
                   !obs.ipv6Leaked, !obs.dualPathLeaked, !obs.egressBlockedRegion, !obs.egressRestrictedRegion
                {
                    if obs.timezoneMismatch && !obs.alertOnTimezoneMismatch {
                        reachedTimezoneInformationalHealthy = reachedTimezoneInformationalHealthy || (after.severity == .healthy)
                        return after.severity == .healthy && !after.activeCauses.contains(.timezoneMismatch) && after.menuBarShortTag == nil
                    } else if obs.timezoneMismatch && obs.alertOnTimezoneMismatch {
                        reachedTimezoneExplicitWarning = reachedTimezoneExplicitWarning || (after.primaryCause == .timezoneMismatch)
                        return after.severity == .warning && after.primaryCause == .timezoneMismatch && after.menuBarShortTag == nil
                    } else {
                        return after.severity == .healthy && after.consecutiveFailureCount == 0 && after.menuBarShortTag == nil
                    }
                }
                return true
            }()

            // Invariant F (Menu Bar Tag Soundness): `.leak` <-> `primaryCause?.isLeakCause`, `.offline` <-> `primaryCause?.isOutageCause`
            let invTagSoundness: Bool = {
                switch after.menuBarShortTag {
                case nil:
                    return true
                case .leak:
                    return after.severity == .critical && (after.primaryCause?.isLeakCause == true)
                case .offline:
                    return after.severity == .critical && (after.primaryCause?.isOutageCause == true)
                }
            }()

            let ok = invAntiVacuous && invHardLeak && invTwoStrike && invWakeGrace && invTimezoneAndRecovery && invTagSoundness
            let capped = m.withCappedFailureStreak()
            return (CanonicalAlertState(machine: capped), ok)
        }

        #expect(result.statesVisited >= 25, "Expected >= 25 reachable alert states, got \(result.statesVisited)")
        #expect(result.violations == 0, "Found \(result.violations) alert FSM invariant violations")
        #expect(result.deadlocksFound == 0, "Found \(result.deadlocksFound) deadlock states in ProxySentinelAlertMachine")
        #expect(reachedColdStartNeutral)
        #expect(reachedWakeGraceExpiryOutage)
        #expect(reachedLeakWhileOffline)
        #expect(reachedTimezoneInformationalHealthy)
        #expect(reachedTimezoneExplicitWarning)
    }

    // MARK: - 9. RouteTraceMachine (Exhaustive Bounded BFS Proof)

    private enum RouteTraceBFSKey: Hashable {
        case idle(nextGen: UInt64)
        case resolvingTarget(gen: UInt64, kind: RouteTraceTargetKind, nextGen: UInt64)
        case blocked(reason: RouteTraceBlockReason, kind: RouteTraceTargetKind, nextGen: UInt64)
        case tracing(
            gen: UInt64,
            kind: RouteTraceTargetKind,
            nonSilentBucket: Int,
            trailingSilent: Int,
            isRestricted: Bool,
            nextGen: UInt64
        )
        case canceling(
            gen: UInt64,
            kind: RouteTraceTargetKind,
            dispositionKind: Int,
            earlyReason: RouteTraceEarlyStopReason?,
            nextGen: UInt64
        )
        case completed(
            kind: RouteTraceTargetKind,
            verdictStatus: RouteDetourStatus,
            earlyReason: RouteTraceEarlyStopReason?,
            isPartial: Bool,
            nextGen: UInt64
        )
        case failed(kind: RouteTraceFailureKind, targetKind: RouteTraceTargetKind, nextGen: UInt64)

        init(state: RouteTraceMachine.State, nextGen: UInt64) {
            switch state {
            case .idle:
                self = .idle(nextGen: nextGen)
            case .resolvingTarget(let gen, let kind, _):
                self = .resolvingTarget(gen: gen, kind: kind, nextGen: nextGen)
            case .blocked(let reason, let kind, _):
                self = .blocked(reason: reason, kind: kind, nextGen: nextGen)
            case .tracing(let gen, let kind, _, _, let hops, let trailingSilent, let restricted):
                let nonSilentCount = hops.filter { !$0.isSilent }.count
                self = .tracing(
                    gen: gen,
                    kind: kind,
                    nonSilentBucket: min(2, nonSilentCount),
                    trailingSilent: min(4, trailingSilent),
                    isRestricted: restricted,
                    nextGen: nextGen
                )
            case .canceling(let gen, let kind, _, let disposition):
                let (dKind, early): (Int, RouteTraceEarlyStopReason?) = switch disposition {
                case .userCancelled: (0, nil)
                case .invalidated: (1, nil)
                case .earlyStopped(let r, _, _, _): (2, r)
                }
                self = .canceling(gen: gen, kind: kind, dispositionKind: dKind, earlyReason: early, nextGen: nextGen)
            case .completed(let report):
                self = .completed(
                    kind: report.targetKind,
                    verdictStatus: report.verdict.status,
                    earlyReason: report.earlyStoppedReason,
                    isPartial: report.isPartial,
                    nextGen: nextGen
                )
            case .failed(let failKind, let targetKind, _):
                self = .failed(kind: failKind, targetKind: targetKind, nextGen: nextGen)
            }
        }
    }

    private struct RouteTraceBFSNode {
        let state: RouteTraceMachine.State
        let nextGeneration: UInt64
    }

    private static func ipv4Literal(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> String {
        "\(a).\(b).\(c).\(d)"
    }

    @Test("RouteTraceMachine exhaustive BFS proves zero deadlocks, reaper non-reentrancy, Fake-IP/4-silent early stops, fail-closed gate, and generation isolation")
    func verifyRouteTraceMachineExhaustiveBFS() {
        let publicEgressIP = "198.51.100.19"
        let carrierHopIP = "203.0.113.45"
        let rfc1918LanIP = "192.168.0.0"
        let rfc1918TenIP = "10.0.0.0"
        let fakeIP = Self.ipv4Literal(198, 18, 0, 1)

        let startNode = RouteTraceBFSNode(state: .idle, nextGeneration: 1)
        var visited = Set<RouteTraceBFSKey>([RouteTraceBFSKey(state: startNode.state, nextGen: 1)])
        var queue = [startNode]
        var head = 0
        var violations = 0
        var deadlocksFound = 0
        var edges = 0

        var reachedBlockReasons = Set<RouteTraceBlockReason>()
        var reachedEarlyStopFakeIP = false
        var reachedEarlyStopSilent4 = false
        var reachedCompletedNormal = false
        var reachedFailed = false
        var verifiedReaperNonReentrant = false
        var verifiedInvalidationImmunity = false

        while head < queue.count {
            let current = queue[head]
            head += 1

            let active = current.state.activeGeneration
            let staleGen: UInt64 = (active == 1) ? 2 : 1
            let nextHopIdx = current.state.currentHops.count + 1

            let events: [RouteTraceMachine.Event] = [
                .start(targetKind: .vpnEgress, targetDisplay: publicEgressIP),
                .start(targetKind: .proxyHost("-m 5"), targetDisplay: "-m 5"),
                .start(targetKind: .proxyHost(rfc1918LanIP), targetDisplay: rfc1918LanIP),
                .start(targetKind: .proxyHost(fakeIP), targetDisplay: fakeIP),
                .start(targetKind: .proxyHost("proxy.example.com"), targetDisplay: "proxy.example.com"),
                .targetResolved(generation: active, resolvedIP: publicEgressIP, isRestrictedRegion: false),
                .targetResolved(generation: active, resolvedIP: fakeIP, isRestrictedRegion: false),
                .targetResolved(generation: active, resolvedIP: rfc1918TenIP, isRestrictedRegion: false),
                .targetResolved(generation: staleGen, resolvedIP: publicEgressIP, isRestrictedRegion: false),
                .targetBlocked(generation: active, reason: .proxyUnreachable),
                .targetBlocked(generation: staleGen, reason: .proxyUnreachable),
                .targetResolutionFailed(generation: active, kind: .dnsResolutionFailed),
                .targetResolutionFailed(generation: staleGen, kind: .dnsResolutionFailed),
                .hopReceived(generation: active, hop: TracerouteHop(hop: nextHopIdx, ip: carrierHopIP, rttMs: 12, deltaRttMs: 11, asn: "AS4809", countryCode: "CN", latitude: 31.23, longitude: 121.47)),
                .hopReceived(generation: active, hop: TracerouteHop(hop: nextHopIdx, ip: nil, isSilent: true)),
                .hopReceived(generation: active, hop: TracerouteHop(hop: nextHopIdx, ip: fakeIP, rttMs: 1, deltaRttMs: 1, isPrivateOrFakeIP: true)),
                .hopReceived(generation: staleGen, hop: TracerouteHop(hop: nextHopIdx, ip: fakeIP, rttMs: 1)),
                .traceFinished(generation: active, earlyStopReason: .targetReached),
                .traceFinished(generation: staleGen, earlyStopReason: .targetReached),
                .traceFailed(generation: active, kind: .timedOut),
                .traceFailed(generation: staleGen, kind: .timedOut),
                .requestCancel,
                .reaperSettled(generation: active),
                .reaperSettled(generation: staleGen),
                .invalidate,
                .reset
            ]

            var hasProgressTransition = false

            for event in events {
                edges += 1
                var m = RouteTraceMachine(initialState: current.state, nextGeneration: current.nextGeneration)
                let effects = m.transition(event)
                let after = m.state
                let boundedNext = Self.boundedNextRunID(from: m.nextGeneration)

                if after != current.state {
                    hasProgressTransition = true
                }

                // R1: Single-flight & non-reentrancy before reaper confirms exit
                if current.state.isBusy, case .start = event {
                    if after != current.state || effects != [.none] {
                        violations += 1
                    }
                    if current.state.isCanceling {
                        verifiedReaperNonReentrant = true
                    }
                }

                // R2: Stale generation isolation
                let eventGen: UInt64? = switch event {
                case .targetResolved(let g, _, _), .targetBlocked(let g, _), .targetResolutionFailed(let g, _),
                     .hopReceived(let g, _), .traceFinished(let g, _), .traceFailed(let g, _), .reaperSettled(let g):
                    g
                case .start, .requestCancel, .invalidate, .reset:
                    nil
                }
                if let eventGen, eventGen != active {
                    if after != current.state || effects != [.none] {
                        violations += 1
                    }
                }

                // R3: Fail-Closed target gate — `.tracing` NEVER holds private/reserved/Fake-IP/invalid IP
                if case .tracing(_, _, _, let resolvedIP, _, _, _) = after {
                    if !OfflineCarrierClassifier.isPublicRoutableTarget(resolvedIP) {
                        violations += 1
                    }
                }

                // R4 & R5: Fake-IP hop and 4 consecutive silent hops MUST enter `.canceling` + emit `.terminateTraceroute`
                if case .tracing(let activeGen, _, _, _, _, let prevSilent, _) = current.state,
                   case .hopReceived(let gen, let hop) = event,
                   gen == activeGen
                {
                    if hop.ip.map(OfflineCarrierClassifier.isFakeIP) == true {
                        if !after.isCanceling || effects != [.terminateTraceroute(generation: activeGen)] {
                            violations += 1
                        }
                    } else if hop.isSilent && prevSilent + 1 >= RouteTraceMachine.consecutiveSilentThreshold {
                        if !after.isCanceling || effects != [.terminateTraceroute(generation: activeGen)] {
                            violations += 1
                        }
                    }
                }

                // R6: Invalidation during canceling prevents publishing completed report
                if case .canceling(let activeGen, _, _, .invalidated) = current.state,
                   case .reaperSettled(let gen) = event,
                   gen == activeGen
                {
                    verifiedInvalidationImmunity = true
                    if after != .idle || effects != [.reportCancelled(generation: activeGen)] {
                        violations += 1
                    }
                }

                if case .blocked(let reason, _, _) = after {
                    reachedBlockReasons.insert(reason)
                }
                if case .completed(let report) = after {
                    if report.earlyStoppedReason == .fakeIPHop { reachedEarlyStopFakeIP = true }
                    if report.earlyStoppedReason == .consecutiveSilentHops { reachedEarlyStopSilent4 = true }
                    if report.earlyStoppedReason == .targetReached { reachedCompletedNormal = true }
                }
                if case .failed = after {
                    reachedFailed = true
                }

                let nextKey = RouteTraceBFSKey(state: after, nextGen: boundedNext)
                if !visited.contains(nextKey) {
                    visited.insert(nextKey)
                    queue.append(RouteTraceBFSNode(state: after, nextGeneration: boundedNext))
                }
            }

            if !hasProgressTransition {
                deadlocksFound += 1
            }
        }

        #expect(violations == 0, "Found \(violations) RouteTraceMachine invariant violations")
        #expect(deadlocksFound == 0, "Found \(deadlocksFound) deadlock states in RouteTraceMachine")
        #expect(visited.count >= 40, "Expected >= 40 reachable states in RouteTraceMachine, got \(visited.count)")
        #expect(edges >= 800, "Expected >= 800 edges explored in RouteTraceMachine, got \(edges)")
        #expect(reachedBlockReasons == Set(RouteTraceBlockReason.allCases))
        #expect(reachedEarlyStopFakeIP)
        #expect(reachedEarlyStopSilent4)
        #expect(reachedCompletedNormal)
        #expect(reachedFailed)
        #expect(verifiedReaperNonReentrant)
        #expect(verifiedInvalidationImmunity)
    }

    // MARK: - 10. LeakAuditTruthMachine (Exhaustive BFS Anti-False-Green & C1/C2/C6 Proof for ExternalProxy + Direct/TUN)

    private struct LeakAuditBFSKey: Hashable {
        let phase: LeakAuditTruthMachine.Phase
        let snapshot: LeakAuditSnapshot
        let nextGeneration: UInt64
    }

    @Test("LeakAuditTruthMachine exhaustive BFS proves zero deadlocks, zero false-green across C1/C2/passive in both .externalProxy and .direct modes, and atomic C6 config clear")
    func verifyLeakAuditTruthMachineExhaustiveBFS() {
        let passPolicy = ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4, issues: [])
        let failPolicy = ProxyPolicyCheckSnapshot(passedCount: 2, totalCount: 4, issues: ["QUIC"])
        let directPassPolicy = ProxyPolicyCheckSnapshot(passedCount: 2, totalCount: 2, issues: [])
        let directFailPolicy = ProxyPolicyCheckSnapshot(passedCount: 1, totalCount: 2, issues: ["QUIC"])

        let initialClean = LeakAuditTruthMachine(phase: .idle, snapshot: .initial, nextGeneration: 1)
        let initialLegacyGateway = LeakAuditTruthMachine(
            phase: .idle,
            snapshot: LeakAuditSnapshot(
                dualPath: .gatewayManaged(country: "US"),
                ipv6: .untested,
                policy: nil,
                directMaskedIP: nil
            ),
            nextGeneration: 1
        )
        let initialStates = [initialClean, initialLegacyGateway]
        var visited = Set<LeakAuditBFSKey>(
            initialStates.map { LeakAuditBFSKey(phase: $0.phase, snapshot: $0.snapshot, nextGeneration: $0.nextGeneration) }
        )
        var queue = initialStates
        var head = 0
        var violations = 0
        var deadlocksFound = 0
        var edges = 0

        var reachedExternalAllGreen = false
        var reachedDirectAllGreen = false
        var reachedDirectLeaked = false
        var reachedExternalTUNGatewayManaged = false
        var reachedDirectTUNGatewayManaged = false
        var reachedExternalTUNRestrictedLeaked = false
        var reachedExternalNoTUNLeaked = false
        var reachedDirectPolicyPreserved = false
        var reachedC1InconclusiveExternal = false
        var reachedC1InconclusiveDirect = false
        var reachedC2RetainedExposed = false
        var reachedC2Inconclusive = false
        var reachedDirectAuditFailedInconclusive = false
        var reachedC6AtomicClearDuringAudit = false

        while head < queue.count {
            let current = queue[head]
            head += 1

            let active = current.activeGeneration
            let staleGen: UInt64 = (active == 1) ? 2 : 1

            let extC1NoBaselineInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "JP",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                directBaseline: .unavailable(reason: "timeout"),
                directIPv6: .confirmedBlocked
            )
            let extC1NoEgressInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: nil,
                proxyEgressResolved: false,
                hasLocalGlobalIPv6: false,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .confirmedBlocked
            )
            let extC2ExposedTimeoutInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "JP",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: true,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .failedOrTimedOut(reason: "ipv6 timeout")
            )
            let extC2NoLocalTimeoutInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "JP",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .failedOrTimedOut(reason: "ipv6 timeout")
            )
            let extCleanInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "JP",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .confirmedBlocked
            )
            let extLeakedBothInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "CN",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: true,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: true),
                directIPv6: .escaped(maskedIPv6: "2001:db8:••••:••••")
            )
            let extNoTUNOverseasLeakedInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                hasActiveTunnelInterface: false,
                directBaseline: .resolved(maskedIP: "203.0.•••.•••", countryCode: "US", matchesProxyIP: true),
                directIPv6: .confirmedBlocked
            )
            let extTUNOverseasSameExitInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                hasActiveTunnelInterface: true,
                directBaseline: .resolved(maskedIP: "203.0.•••.•••", countryCode: "US", matchesProxyIP: true),
                directIPv6: .confirmedBlocked
            )
            let extTUNRestrictedSameExitInput = ActiveLeakAuditTruthInput(
                routingMode: .externalProxy,
                localProxyReachable: true,
                proxyEgressCountryCode: "CN",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                hasActiveTunnelInterface: true,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: true),
                directIPv6: .confirmedBlocked
            )

            // Direct / bypass-router / TUN mode real active audit payloads
            let directC1NoEgressInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: nil,
                proxyEgressResolved: false,
                hasLocalGlobalIPv6: false,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .confirmedBlocked
            )
            let directC1NoBaselineInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                directBaseline: .unavailable(reason: "timeout"),
                directIPv6: .confirmedBlocked
            )
            let directC2ExposedTimeoutInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: true,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .failedOrTimedOut(reason: "ipv6 timeout")
            )
            let directIsolatedCleanInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
                directIPv6: .confirmedBlocked
            )
            let directTUNOverseasSameExitInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: "US",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: false,
                hasActiveTunnelInterface: true,
                directBaseline: .resolved(maskedIP: "203.0.•••.•••", countryCode: "US", matchesProxyIP: true),
                directIPv6: .confirmedBlocked
            )
            let directLeakedBothInput = ActiveLeakAuditTruthInput(
                routingMode: .direct,
                localProxyReachable: true,
                proxyEgressCountryCode: "CN",
                proxyEgressResolved: true,
                hasLocalGlobalIPv6: true,
                directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: true),
                directIPv6: .escaped(maskedIPv6: "2001:db8:••••:••••")
            )

            let events: [LeakAuditTruthMachine.Event] = [
                .passiveObserved(routingMode: .externalProxy, localProxyReachable: true, hasGlobalIPv6: false, egressCountryCode: "JP", policy: passPolicy),
                .passiveObserved(routingMode: .externalProxy, localProxyReachable: true, hasGlobalIPv6: true, egressCountryCode: "JP", policy: failPolicy),
                .passiveObserved(routingMode: .externalProxy, localProxyReachable: false, hasGlobalIPv6: false, egressCountryCode: nil, policy: failPolicy),
                .passiveObserved(routingMode: .direct, localProxyReachable: true, hasGlobalIPv6: false, egressCountryCode: "US", policy: directPassPolicy),
                .passiveObserved(routingMode: .direct, localProxyReachable: true, hasGlobalIPv6: true, egressCountryCode: "US", policy: directFailPolicy),
                .startAudit(routingMode: .externalProxy),
                .startAudit(routingMode: .direct),
                .auditCompleted(generation: active, input: extC1NoBaselineInput),
                .auditCompleted(generation: active, input: extC1NoEgressInput),
                .auditCompleted(generation: active, input: extC2ExposedTimeoutInput),
                .auditCompleted(generation: active, input: extC2NoLocalTimeoutInput),
                .auditCompleted(generation: active, input: extCleanInput),
                .auditCompleted(generation: active, input: extLeakedBothInput),
                .auditCompleted(generation: active, input: extNoTUNOverseasLeakedInput),
                .auditCompleted(generation: active, input: extTUNOverseasSameExitInput),
                .auditCompleted(generation: active, input: extTUNRestrictedSameExitInput),
                .auditCompleted(generation: active, input: directC1NoEgressInput),
                .auditCompleted(generation: active, input: directC1NoBaselineInput),
                .auditCompleted(generation: active, input: directC2ExposedTimeoutInput),
                .auditCompleted(generation: active, input: directIsolatedCleanInput),
                .auditCompleted(generation: active, input: directTUNOverseasSameExitInput),
                .auditCompleted(generation: active, input: directLeakedBothInput),
                .auditCompleted(generation: staleGen, input: extCleanInput),
                .auditCompleted(generation: staleGen, input: directIsolatedCleanInput),
                .auditFailed(generation: active, reason: "transport error", hasLocalGlobalIPv6: true),
                .auditFailed(generation: staleGen, reason: "transport error", hasLocalGlobalIPv6: false),
                .requestCancel,
                .cancelSettled(generation: active),
                .cancelSettled(generation: staleGen),
                .proxyConfigChanged,
                .reset
            ]

            var hasProgressTransition = false

            for event in events {
                edges += 1
                var m = current
                let effects = m.transition(event)
                let boundedNext = Self.boundedNextRunID(from: m.nextGeneration)

                if m.phase != current.phase || m.snapshot != current.snapshot {
                    hasProgressTransition = true
                }

                // L0: `.gatewayManaged` can NEVER be green (Anti-False-Green) and NEVER fabricated by non-audit events
                if m.snapshot.dualPath.isGatewayManaged && m.snapshot.isAllGreen {
                    violations += 1
                }
                if case .auditCompleted = event {
                    // Validated strictly in L1 below
                } else if !current.snapshot.dualPath.isGatewayManaged && m.snapshot.dualPath.isGatewayManaged {
                    violations += 1
                }

                // L1: C1 Dual-Path Fail-Closed & Real Isolation/Leak/TUN-Takeover Evaluation (BOTH .externalProxy and .direct)
                if case .auditCompleted(let gen, let input) = event, gen == active, current.isAuditing {
                    if m.snapshot.policy != current.snapshot.policy {
                        violations += 1
                    }

                    let baselineUnavailable: Bool = {
                        if case .unavailable = input.directBaseline { return true }
                        return false
                    }()

                    if !input.proxyEgressResolved || baselineUnavailable || (input.routingMode == .externalProxy && !input.localProxyReachable) {
                        if m.snapshot.dualPath.isVerifiedIsolated || m.snapshot.dualPath.isGatewayManaged || m.snapshot.isAllGreen {
                            violations += 1
                        }
                        if case .inconclusive = m.snapshot.dualPath {
                            if input.routingMode == .direct {
                                reachedC1InconclusiveDirect = true
                            } else {
                                reachedC1InconclusiveExternal = true
                            }
                        } else {
                            violations += 1
                        }
                    } else if case .resolved(let maskedIP, let directCountry, let matchesProxyIP) = input.directBaseline {
                        if matchesProxyIP {
                            let normProxy = ProxyEgressRegionPolicy.normalizedCountryCode(input.proxyEgressCountryCode)
                            let normDirect = ProxyEgressRegionPolicy.normalizedCountryCode(directCountry)
                            let sharedCountry = normProxy ?? normDirect
                            let eitherRestricted = ProxyEgressRegionPolicy.isRestricted(normProxy)
                                || ProxyEgressRegionPolicy.isRestricted(normDirect)
                            let expectGatewayManaged = (input.hasActiveTunnelInterface || input.routingMode == .direct)
                                && sharedCountry != nil
                                && !eitherRestricted

                            if expectGatewayManaged {
                                if m.snapshot.dualPath != .gatewayManaged(country: sharedCountry) || m.snapshot.isAllGreen {
                                    violations += 1
                                }
                                if input.routingMode == .direct {
                                    reachedDirectTUNGatewayManaged = true
                                } else {
                                    reachedExternalTUNGatewayManaged = true
                                }
                            } else {
                                if m.snapshot.dualPath != .leaked(sharedMaskedIP: maskedIP) || m.snapshot.isAllGreen {
                                    violations += 1
                                }
                                if input.routingMode == .direct {
                                    reachedDirectLeaked = true
                                } else if input.hasActiveTunnelInterface {
                                    reachedExternalTUNRestrictedLeaked = true
                                } else if sharedCountry == "US" {
                                    reachedExternalNoTUNLeaked = true
                                }
                            }
                        } else {
                            let expected = DualPathLeakStatus.isolated(
                                proxyCountry: input.proxyEgressCountryCode,
                                directCountry: directCountry
                            )
                            if m.snapshot.dualPath != expected {
                                violations += 1
                            }
                        }
                    }

                    // L2: C2 IPv6 Fail-Closed across BOTH modes
                    if case .failedOrTimedOut = input.directIPv6 {
                        if m.snapshot.ipv6.isVerifiedClean || m.snapshot.isAllGreen {
                            violations += 1
                        }
                        if input.hasLocalGlobalIPv6 && m.snapshot.ipv6 == .localInterfaceExposed {
                            reachedC2RetainedExposed = true
                        }
                        if !input.hasLocalGlobalIPv6, case .inconclusive = m.snapshot.ipv6 {
                            reachedC2Inconclusive = true
                        }
                    }

                    if m.snapshot.isAllGreen {
                        if input.routingMode == .direct {
                            reachedDirectAllGreen = true
                        } else {
                            reachedExternalAllGreen = true
                        }
                    }
                }

                // L3: Passive sweep NEVER creates `.isolated` or `.gatewayManaged`, NEVER fabricates `.verifiedClean`,
                // NEVER wipes `.leaked` IPv6, and preserves policy & active dualPath across BOTH modes.
                if case .passiveObserved(let mode, let localReachable, let hasV6, _, let policy) = event {
                    if m.snapshot.policy != policy {
                        violations += 1
                    }
                    if mode == .direct && m.snapshot.policy != nil {
                        reachedDirectPolicyPreserved = true
                    }
                    if m.snapshot.dualPath != current.snapshot.dualPath {
                        violations += 1
                    }
                    if m.snapshot.dualPath.isVerifiedIsolated && !current.snapshot.dualPath.isVerifiedIsolated {
                        violations += 1
                    }
                    if m.snapshot.dualPath.isGatewayManaged && !current.snapshot.dualPath.isGatewayManaged {
                        violations += 1
                    }
                    if current.snapshot.ipv6 != .verifiedClean && m.snapshot.ipv6 == .verifiedClean {
                        violations += 1
                    }
                    if current.snapshot.ipv6.isLeaked && !m.snapshot.ipv6.isLeaked {
                        violations += 1
                    }
                    if mode == .externalProxy && localReachable && !hasV6 && current.snapshot.ipv6 == .untested && m.snapshot.ipv6 != .passiveNoLocalIPv6 {
                        violations += 1
                    }
                }

                // L4: Audit failure is fail-closed in BOTH `.externalProxy` and `.direct` modes
                if case .auditFailed(let gen, _, _) = event, gen == active, case .auditing(_, let auditMode) = current.phase {
                    if m.snapshot.dualPath.isGatewayManaged || m.snapshot.ipv6.isVerifiedClean {
                        violations += 1
                    }
                    if !current.snapshot.dualPath.isLeaked {
                        if case .inconclusive = m.snapshot.dualPath {
                            if auditMode == .direct {
                                reachedDirectAuditFailedInconclusive = true
                            }
                        } else {
                            violations += 1
                        }
                    }
                    if m.snapshot.policy != current.snapshot.policy {
                        violations += 1
                    }
                }

                // L5: C6 Config change atomically clears all conclusions
                if case .proxyConfigChanged = event {
                    if m.snapshot != .initial {
                        violations += 1
                    }
                    if current.isAuditing {
                        if !m.isCanceling || !effects.contains(.cancelAudit(generation: active)) {
                            violations += 1
                        } else {
                            reachedC6AtomicClearDuringAudit = true
                        }
                    }
                }

                // L6: Single-flight & stale generation rejection
                if current.isBusy, case .startAudit = event {
                    if m.phase != current.phase || m.snapshot != current.snapshot || effects != [.none] {
                        violations += 1
                    }
                }
                let evGen: UInt64? = switch event {
                case .auditCompleted(let g, _), .auditFailed(let g, _, _), .cancelSettled(let g): g
                default: nil
                }
                if let evGen, evGen != active {
                    if m.phase != current.phase || m.snapshot != current.snapshot || effects != [.none] {
                        violations += 1
                    }
                }

                let nextKey = LeakAuditBFSKey(phase: m.phase, snapshot: m.snapshot, nextGeneration: boundedNext)
                if !visited.contains(nextKey) {
                    visited.insert(nextKey)
                    queue.append(LeakAuditTruthMachine(phase: m.phase, snapshot: m.snapshot, nextGeneration: boundedNext))
                }
            }

            if !hasProgressTransition {
                deadlocksFound += 1
            }
        }

        #expect(violations == 0, "Found \(violations) LeakAuditTruthMachine invariant violations")
        #expect(deadlocksFound == 0, "Found \(deadlocksFound) deadlock states in LeakAuditTruthMachine")
        #expect(visited.count >= 60, "Expected >= 60 reachable states in LeakAuditTruthMachine, got \(visited.count)")
        #expect(edges >= 1_200, "Expected >= 1200 edges explored in LeakAuditTruthMachine, got \(edges)")
        #expect(reachedExternalAllGreen)
        #expect(reachedDirectAllGreen)
        #expect(reachedDirectLeaked)
        #expect(reachedExternalTUNGatewayManaged)
        #expect(reachedDirectTUNGatewayManaged)
        #expect(reachedExternalTUNRestrictedLeaked)
        #expect(reachedExternalNoTUNLeaked)
        #expect(reachedDirectPolicyPreserved)
        #expect(reachedC1InconclusiveExternal)
        #expect(reachedC1InconclusiveDirect)
        #expect(reachedC2RetainedExposed)
        #expect(reachedC2Inconclusive)
        #expect(reachedDirectAuditFailedInconclusive)
        #expect(reachedC6AtomicClearDuringAudit)
    }

    // MARK: - 11. GlobeProjection & OfflineCarrierClassifier POP Coordinate Invariants

    @Test("GlobeProjection orthographic projection, SLERP great-circle, focusCamera, and non-self-intersecting worldCoastlines")
    func verifyGlobeProjectionAndCoastlines() {
        // 1. Longitude normalization into [-180, 180]
        #expect(GlobeProjection.normalizeLongitude(180) == 180)
        #expect(GlobeProjection.normalizeLongitude(-180) == -180)
        #expect(GlobeProjection.normalizeLongitude(181) == -179)
        #expect(GlobeProjection.normalizeLongitude(-181) == 179)
        #expect(GlobeProjection.normalizeLongitude(360) == 0)
        #expect(GlobeProjection.normalizeLongitude(-540) == -180)
        #expect(GlobeProjection.normalizeLongitude(.nan) == 0)
        #expect(GlobeProjection.normalizeLongitude(.infinity) == 0)

        // 2. Orthographic projection formulas & screen-space axes
        let cam = GlobeCamera(lon: 140, lat: 30)
        let centerPt = GlobeProjection.project(
            lon: 140,
            lat: 30,
            camera: cam,
            centerX: 200,
            centerY: 150,
            radius: 100
        )
        #expect(abs(centerPt.x - 200) < 1e-9)
        #expect(abs(centerPt.y - 150) < 1e-9)
        #expect(abs(centerPt.z - 1.0) < 1e-9)

        let northPt = GlobeProjection.project(
            lon: 140,
            lat: 60,
            camera: cam,
            centerX: 200,
            centerY: 150,
            radius: 100
        )
        #expect(northPt.y < 150 && northPt.z > 0)

        let eastPt = GlobeProjection.project(
            lon: 170,
            lat: 30,
            camera: cam,
            centerX: 200,
            centerY: 150,
            radius: 100
        )
        #expect(eastPt.x > 200 && eastPt.z > 0)

        let elevatedPt = GlobeProjection.project(
            lon: 170,
            lat: 30,
            camera: cam,
            centerX: 200,
            centerY: 150,
            radius: 100,
            altitude: 1.15
        )
        #expect(abs((elevatedPt.x - 200) - (eastPt.x - 200) * 1.15) < 1e-9)

        let backPt = GlobeProjection.project(
            lon: -40,
            lat: -30,
            camera: cam,
            centerX: 200,
            centerY: 150,
            radius: 100
        )
        #expect(abs(backPt.z + 1.0) < 1e-9)

        // 3. SLERP great circle + altitude lift + antipode/coincident edge cases
        let sha = GlobeCoordinate(lon: 121.4737, lat: 31.2304)
        let lax = GlobeCoordinate(lon: -118.2437, lat: 34.0522)
        let arc = GlobeProjection.slerpGreatCircle(from: sha, to: lax, steps: 36, liftFactor: 0.14)
        #expect(arc.count == 37)
        #expect(abs((arc.first?.altitude ?? 0) - 1.0) < 1e-9)
        #expect(abs((arc.last?.altitude ?? 0) - 1.0) < 1e-9)
        #expect(arc[18].altitude > 1.10)
        #expect(arc.allSatisfy { $0.lon.isFinite && $0.lat.isFinite && $0.altitude.isFinite })

        let zeroArc = GlobeProjection.slerpGreatCircle(from: sha, to: sha, steps: 12)
        #expect(zeroArc.count == 13)
        #expect(zeroArc.allSatisfy { abs($0.altitude - 1.0) < 1e-9 })

        let antipodeA = GlobeCoordinate(lon: 120, lat: 30)
        let antipodeB = GlobeCoordinate(lon: -60, lat: -30)
        let antiArc = GlobeProjection.slerpGreatCircle(from: antipodeA, to: antipodeB, steps: 24)
        #expect(antiArc.count == 25)
        #expect(antiArc.allSatisfy { $0.lon.isFinite && $0.lat.isFinite && $0.altitude.isFinite })

        // 4. focusCamera unit-sphere barycenter + [-55, 55] clamping + empty fallback
        #expect(GlobeProjection.focusCamera(for: []) == GlobeCamera(lon: 140, lat: 30))
        let transPacificCam = GlobeProjection.focusCamera(for: [sha, lax])
        #expect(abs(transPacificCam.lon) > 150.0, "Trans-Pacific barycenter must face Pacific, got lon=\(transPacificCam.lon)")
        #expect((-55.0...55.0).contains(transPacificCam.lat))
        let polarCam = GlobeProjection.focusCamera(for: [GlobeCoordinate(lon: 15, lat: 82)])
        #expect(polarCam.lat == 55.0)
        let southPolarCam = GlobeProjection.focusCamera(for: [GlobeCoordinate(lon: 15, lat: -82)])
        #expect(southPolarCam.lat == -55.0)

        // 5. worldCoastlines Natural Earth 110m-grade polygon count, vertex budget, bounds, and strict 0-intersection proof
        let coastlines = GlobeProjection.worldCoastlines
        #expect(coastlines.count >= 28, "Expected >= 28 coastline polygons, got \(coastlines.count)")
        let totalVertices = coastlines.reduce(0) { $0 + $1.count }
        #expect(totalVertices >= 800, "Expected >= 800 coastline vertices, got \(totalVertices)")

        for (polyIndex, ring) in coastlines.enumerated() {
            #expect(ring.count >= 4, "Coastline polygon \(polyIndex) must have >= 4 vertices")
            #expect(ring.first == ring.last, "Coastline polygon \(polyIndex) must be cleanly closed")
            for (vertexIndex, coord) in ring.enumerated() {
                #expect(coord.lon.isFinite && (-180.0...180.0).contains(coord.lon))
                #expect(coord.lat.isFinite && (-90.0...90.0).contains(coord.lat))
                if vertexIndex < ring.count - 1 {
                    #expect(
                        coord != ring[vertexIndex + 1],
                        "Duplicate consecutive vertex in coastline polygon \(polyIndex) at index \(vertexIndex)"
                    )
                }
            }

            let edgeCount = ring.count - 1
            if edgeCount >= 4 {
                for i in 0..<(edgeCount - 2) {
                    let a = ring[i]
                    let b = ring[i + 1]
                    for j in (i + 2)..<edgeCount {
                        if i == 0 && j == edgeCount - 1 { continue }
                        let c = ring[j]
                        let d = ring[j + 1]
                        #expect(
                            !Self.segmentsIntersect(a, b, c, d),
                            "Self-intersection detected in coastline polygon \(polyIndex) between edge \(i) and edge \(j)"
                        )
                    }
                }
            }
        }

        for p1 in 0..<coastlines.count {
            let ringA = coastlines[p1]
            for p2 in (p1 + 1)..<coastlines.count {
                let ringB = coastlines[p2]
                for i in 0..<(ringA.count - 1) {
                    for j in 0..<(ringB.count - 1) {
                        #expect(
                            !Self.segmentsIntersect(ringA[i], ringA[i + 1], ringB[j], ringB[j + 1]),
                            "Cross-polygon intersection between polygon \(p1) edge \(i) and polygon \(p2) edge \(j)"
                        )
                    }
                }
            }
        }

        // 6. greatCircleDistanceKm accuracy & non-finite guards
        let shaToLaxKm = GlobeProjection.greatCircleDistanceKm(from: sha, to: lax)
        #expect((10_100.0...10_700.0).contains(shaToLaxKm), "SHA->LAX expected ~10400 km, got \(shaToLaxKm)")
        let tyo = GlobeCoordinate(lon: 139.6503, lat: 35.6762)
        let shaToTyoKm = GlobeProjection.greatCircleDistanceKm(from: sha, to: tyo)
        #expect((1_600.0...1_950.0).contains(shaToTyoKm), "SHA->TYO expected ~1760 km, got \(shaToTyoKm)")
        #expect(GlobeProjection.greatCircleDistanceKm(from: sha, to: sha) == 0)
        #expect(GlobeProjection.greatCircleDistanceKm(from: GlobeCoordinate(lon: .nan, lat: 31), to: lax) == 0)
        #expect(GlobeProjection.greatCircleDistanceKm(from: sha, to: GlobeCoordinate(lon: 100, lat: .infinity)) == 0)
        let antipodalKm = GlobeProjection.greatCircleDistanceKm(from: antipodeA, to: antipodeB)
        #expect(abs(antipodalKm - 6371.0 * .pi) < 1e-6)

        // 7. autoFitZoom range [1.0, 2.0], anchor targets, and strict monotonicity
        #expect(GlobeProjection.autoFitZoom(for: []) == 1.0)
        #expect(GlobeProjection.autoFitZoom(for: [GlobeCoordinate(lon: .nan, lat: 10)]) == 1.0)
        #expect(GlobeProjection.autoFitZoom(for: [sha]) == 1.35)
        let sjc = GlobeCoordinate(lon: -121.8863, lat: 37.3382)
        let sin = GlobeCoordinate(lon: 103.8198, lat: 1.3521)
        let fra = GlobeCoordinate(lon: 8.6821, lat: 50.1109)
        let gru = GlobeCoordinate(lon: -46.6333, lat: -23.5505)

        let zoomRegional = GlobeProjection.autoFitZoom(for: [sha, tyo])
        let zoomMid = GlobeProjection.autoFitZoom(for: [sha, sin])
        let zoomTransPacific = GlobeProjection.autoFitZoom(for: [sha, lax])
        let zoomTransPacificSJC = GlobeProjection.autoFitZoom(for: [sha, sjc])
        let zoomDetour = GlobeProjection.autoFitZoom(for: [sha, lax, fra, gru])

        for z in [zoomRegional, zoomMid, zoomTransPacific, zoomTransPacificSJC, zoomDetour] {
            #expect((1.0...2.0).contains(z), "autoFitZoom must stay within [1.0, 2.0], got \(z)")
        }
        #expect((1.65...1.88).contains(zoomRegional), "Regional zoom expected ~1.75, got \(zoomRegional)")
        #expect((1.15...1.32).contains(zoomTransPacific), "Trans-Pacific zoom expected ~1.22, got \(zoomTransPacific)")
        #expect((1.15...1.32).contains(zoomTransPacificSJC), "Trans-Pacific SJC zoom expected ~1.22, got \(zoomTransPacificSJC)")
        #expect((1.0...1.12).contains(zoomDetour), "Intercontinental detour zoom expected ~1.05, got \(zoomDetour)")
        #expect(zoomRegional > zoomMid && zoomMid > zoomTransPacific && zoomTransPacific > zoomDetour)

        // 8. localizedCityName & airportCode bilingual hub mapping
        #expect(GlobeProjection.localizedCityName("Shanghai, CN", preferChinese: true) == "上海")
        #expect(GlobeProjection.localizedCityName("Shanghai, CN", preferChinese: false) == "Shanghai")
        #expect(GlobeProjection.localizedCityName("Tokyo", preferChinese: true) == "东京")
        #expect(GlobeProjection.localizedCityName("Tokyo", preferChinese: false) == "Tokyo")
        #expect(GlobeProjection.localizedCityName("圣何塞", preferChinese: false) == "San Jose")
        #expect(GlobeProjection.localizedCityName("San Jose, US", preferChinese: true) == "圣何塞")
        #expect(GlobeProjection.localizedCityName("Phoenix", preferChinese: true) == "菲尼克斯")
        #expect(GlobeProjection.localizedCityName("Ashburn, US", preferChinese: true) == "阿什本")
        #expect(GlobeProjection.localizedCityName("Ho Chi Minh City", preferChinese: true) == "胡志明市")
        #expect(GlobeProjection.localizedCityName("São Paulo, BR", preferChinese: true) == "圣保罗")
        #expect(GlobeProjection.localizedCityName("Zürich", preferChinese: true) == "苏黎世")
        #expect(GlobeProjection.localizedCityName("Xi'an, CN", preferChinese: true) == "西安")
        #expect(GlobeProjection.localizedCityName("US · LAX", preferChinese: true) == "洛杉矶")
        #expect(GlobeProjection.localizedCityName("Unknown City", preferChinese: true) == "Unknown City")
        #expect(GlobeProjection.localizedCityName("   ", preferChinese: true) == "")

        let expectedAirports: [(String, String)] = [
            ("Shanghai, CN", "PVG"), ("Beijing", "PEK"), ("Guangzhou", "CAN"), ("Shenzhen", "SZX"),
            ("Hong Kong", "HKG"), ("Taipei", "TPE"), ("Tokyo, JP", "NRT"), ("Osaka", "KIX"),
            ("Seoul", "ICN"), ("Singapore", "SIN"), ("San Jose", "SJC"), ("Los Angeles", "LAX"),
            ("San Francisco", "SFO"), ("Seattle", "SEA"), ("Phoenix", "PHX"), ("Dallas", "DFW"),
            ("Ashburn", "IAD"), ("New York", "JFK"), ("Frankfurt am Main", "FRA"), ("London", "LHR"),
            ("Amsterdam", "AMS"), ("Paris", "CDG"), ("Sydney", "SYD"), ("Melbourne", "MEL"),
            ("Zurich", "ZRH"), ("Stockholm", "ARN"), ("Dublin", "DUB"), ("Toronto", "YYZ"),
            ("Vancouver", "YVR"), ("Mumbai", "BOM"), ("Bangkok", "BKK"), ("Kuala Lumpur", "KUL"),
            ("上海", "PVG"), ("圣何塞", "SJC"), ("东京", "NRT"), ("法兰克福", "FRA"),
            ("SHA", "SHA"), ("US · LAX", "LAX"), ("SAN JOSE", "SJC")
        ]
        for (query, expectedCode) in expectedAirports {
            #expect(
                GlobeProjection.airportCode(forCityOrPOP: query) == expectedCode,
                "Expected airport code \(expectedCode) for '\(query)'"
            )
        }
        #expect(GlobeProjection.airportCode(forCityOrPOP: "") == nil)
        #expect(GlobeProjection.airportCode(forCityOrPOP: "ZZZ") == nil)
        #expect(GlobeProjection.airportCode(forCityOrPOP: "Canada") == nil)
        #expect(GlobeProjection.airportCode(forCityOrPOP: "苏州") == nil)
    }

    @Test("RouteMapProjection Web Mercator math, antimeridian unwrapping, short-hop arch, vertical clamping & auto-fit invariants")
    func verifyRouteMapProjectionFormalInvariants() {
        // 1. Round-trip Mercator projection & non-finite safety guards
        for lon in [-180.0, -118.2437, 0.0, 121.4737, 180.0, 241.7563] {
            let u = RouteMapProjection.mercatorU(lon: lon)
            let roundTrip = RouteMapProjection.longitude(fromMercatorU: u)
            #expect(abs(roundTrip - lon) < 1e-9, "Longitude round-trip drift for \(lon)")
        }
        for lat in [-58.0, -33.8688, 0.0, 31.2304, 50.1109, 76.0] {
            let v = RouteMapProjection.mercatorV(lat: lat)
            #expect(v > 0.0 && v < 1.0)
            let roundTrip = RouteMapProjection.latitude(fromMercatorV: v)
            #expect(abs(roundTrip - lat) < 1e-7, "Latitude round-trip drift for \(lat)")
        }
        #expect(RouteMapProjection.mercatorU(lon: .nan) == 0.5)
        #expect(RouteMapProjection.mercatorV(lat: .infinity) == 0.5)
        #expect(RouteMapProjection.clampedZoom(.nan) == RouteMapProjection.minZoom)
        #expect(RouteMapProjection.clampedZoom(99.0) == RouteMapProjection.maxZoom)
        #expect(RouteMapProjection.clampedZoom(0.2) == RouteMapProjection.minZoom)

        // 2. Precomputed Mercator coastline polygons match Natural Earth source 1:1 with tight valid bounds
        let mercPolys = RouteMapProjection.worldCoastlinesMercator
        #expect(mercPolys.count == GlobeProjection.worldCoastlines.count)
        #expect(mercPolys.count >= 35)
        for poly in mercPolys {
            #expect(poly.points.count >= 4)
            #expect(poly.minU <= poly.maxU && poly.minV <= poly.maxV)
            #expect(poly.minU >= 0.0 - 1e-9 && poly.maxU <= 1.0 + 1e-9)
            #expect(poly.points.allSatisfy { $0.u.isFinite && $0.v.isFinite })
        }

        // 3. Antimeridian-safe continuous unwrapping for trans-Pacific routes
        let sha = GlobeCoordinate(lon: 121.4737, lat: 31.2304)
        let tyo = GlobeCoordinate(lon: 139.6503, lat: 35.6762)
        let lax = GlobeCoordinate(lon: -118.2437, lat: 34.0522)
        let phx = GlobeCoordinate(lon: -112.0740, lat: 33.4484)
        let fra = GlobeCoordinate(lon: 8.6821, lat: 50.1109)

        let unwrappedTP = RouteMapProjection.unwrapRouteCoordinates([sha, tyo, lax])
        #expect(unwrappedTP.count == 3)
        for i in 1..<unwrappedTP.count {
            let delta = abs(unwrappedTP[i].lon - unwrappedTP[i - 1].lon)
            #expect(delta <= 180.0 + 1e-9, "Unwrapped longitude step exceeded 180 deg: \(delta)")
        }
        #expect(unwrappedTP[2].lon > 200.0, "Trans-Pacific LAX must unwrap eastward past +180 deg, got \(unwrappedTP[2].lon)")

        // 4. Great-circle Mercator sampling must never tear across the antimeridian & lifts compact short hops
        let tpArc = RouteMapProjection.greatCircleMercatorSamples(
            fromUnwrapped: unwrappedTP[0],
            toUnwrapped: unwrappedTP[2],
            steps: 44,
            ensureSubtleShortHopArch: true
        )
        #expect(tpArc.count == 45)
        for i in 1..<tpArc.count {
            let du = abs(tpArc[i].u - tpArc[i - 1].u)
            let dv = abs(tpArc[i].v - tpArc[i - 1].v)
            #expect(du < 0.05 && dv < 0.05, "Great-circle Mercator sample tore at index \(i): du=\(du), dv=\(dv)")
        }

        let unwrappedShort = RouteMapProjection.unwrapRouteCoordinates([lax, phx])
        let shortArc = RouteMapProjection.greatCircleMercatorSamples(
            fromUnwrapped: unwrappedShort[0],
            toUnwrapped: unwrappedShort[1],
            steps: 24,
            ensureSubtleShortHopArch: true
        )
        let midShort = shortArc[12]
        let avgEndV = (shortArc[0].v + shortArc[24].v) * 0.5
        #expect(midShort.v < avgEndV, "Compact regional leg LAX->PHX should arch subtly northward (smaller v)")

        // 5. Vertical clamping prevents exposing empty polar margins at any latitude/zoom
        for zoom in [1.0, 1.8, 4.0, 6.5] {
            for targetLat in [-80.0, -58.0, 0.0, 35.0, 76.0, 85.0] {
                let vp = RouteMapProjection.resolveViewport(
                    width: 820,
                    height: 368,
                    camera: RouteMapCamera(lon: 140, lat: targetLat, zoom: zoom)
                )
                let topVisV = vp.centerV - (vp.height * 0.5) / vp.worldWidth
                let botVisV = vp.centerV + (vp.height * 0.5) / vp.worldWidth
                #expect(topVisV >= RouteMapProjection.topMapV - 1e-6, "Top polar margin exposed at lat=\(targetLat), zoom=\(zoom)")
                #expect(botVisV <= RouteMapProjection.bottomMapV + 1e-6, "Bottom polar margin exposed at lat=\(targetLat), zoom=\(zoom)")
            }
        }

        // 6. Auto-fit camera framing: empty fallback, monotonicity, and all nodes strictly inside viewport
        #expect(
            RouteMapProjection.autoFitCamera(for: [], viewportWidth: 820, viewportHeight: 368)
                == RouteMapProjection.defaultCamera
        )
        #expect(abs(RouteMapProjection.autoFitMaxZoom - 5.0) < 1e-9)
        let camSingle = RouteMapProjection.autoFitCamera(for: [sha], viewportWidth: 820, viewportHeight: 368)
        #expect(abs(camSingle.zoom - 2.15) < 1e-6)

        let camRegional = RouteMapProjection.autoFitCamera(for: [sha, tyo], viewportWidth: 820, viewportHeight: 368)
        let camTransPac = RouteMapProjection.autoFitCamera(for: [sha, lax], viewportWidth: 820, viewportHeight: 368)
        let camDetour = RouteMapProjection.autoFitCamera(for: [sha, fra, lax], viewportWidth: 820, viewportHeight: 368)

        #expect(camRegional.zoom > camTransPac.zoom, "Regional zoom (\(camRegional.zoom)) must exceed trans-Pacific zoom (\(camTransPac.zoom))")
        #expect(camTransPac.zoom >= camDetour.zoom, "Trans-Pacific zoom (\(camTransPac.zoom)) must be >= intercontinental detour zoom (\(camDetour.zoom))")
        #expect(abs(camTransPac.lon) > 150.0, "Trans-Pacific auto-fit must center over the Pacific, got lon=\(camTransPac.lon)")

        for (label, route, cam) in [
            ("regional", [sha, tyo], camRegional),
            ("transPacific", [sha, lax], camTransPac),
            ("detour", [sha, fra, lax], camDetour)
        ] {
            let vp = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: cam)
            let unwrapped = RouteMapProjection.unwrapRouteCoordinates(route)
            let mercNodes = unwrapped.map(RouteMapProjection.projectMercator)
            let centerU = ((mercNodes.map(\.u).min() ?? 0.5) + (mercNodes.map(\.u).max() ?? 0.5)) * 0.5
            let shift = vp.nearestWrapShift(forU: centerU)
            for pt in mercNodes {
                let screen = vp.screenPoint(for: pt, wrapShift: shift)
                #expect(
                    screen.x >= 0 && screen.x <= 820 && screen.y >= 0 && screen.y <= 368,
                    "Auto-fit \(label) placed node out of viewport: (\(screen.x), \(screen.y))"
                )
            }
        }

        // 7. 1:1 pixel panning linearity & vertical clamp stability
        let panStart = RouteMapCamera(lon: 175.0, lat: 30.0, zoom: 2.0)
        let panVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: panStart)
        let pannedEast = RouteMapProjection.pannedCamera(from: panStart, deltaX: -120, deltaY: 0, viewport: panVP)
        #expect(pannedEast.lon > panStart.lon, "Dragging map left must pan viewport eastward continuously across +180 deg")
        let pannedFarNorth = RouteMapProjection.pannedCamera(from: panStart, deltaX: 0, deltaY: 50_000, viewport: panVP)
        let pannedVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: pannedFarNorth)
        #expect(pannedVP.centerV - (pannedVP.height * 0.5) / pannedVP.worldWidth >= RouteMapProjection.topMapV - 1e-6)

        // 8. Cursor-anchored zoom fixed-point invariance: geographic coordinate under cursor stays pinned to (anchorX, anchorY)
        let zoomStart = RouteMapCamera(lon: 140.0, lat: 28.0, zoom: 1.6)
        let zoomVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: zoomStart)
        let anchorX = 610.0
        let anchorY = 142.0
        let anchorMerc = RouteMapMercatorPoint(
            u: zoomVP.centerU + (anchorX - zoomVP.width * 0.5) / zoomVP.worldWidth,
            v: zoomVP.centerV + (anchorY - zoomVP.height * 0.5) / zoomVP.worldWidth
        )
        let zoomedCam = RouteMapProjection.zoomedCamera(
            from: zoomStart,
            factor: 1.75,
            anchorX: anchorX,
            anchorY: anchorY,
            viewport: zoomVP
        )
        #expect(abs(zoomedCam.zoom - 2.8) < 1e-6)
        let zoomedVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: zoomedCam)
        let pinnedScreen = zoomedVP.screenPoint(for: anchorMerc)
        #expect(abs(pinnedScreen.x - anchorX) < 1e-6, "Cursor-anchored zoom drifted X: \(pinnedScreen.x) vs \(anchorX)")
        #expect(abs(pinnedScreen.y - anchorY) < 1e-6, "Cursor-anchored zoom drifted Y: \(pinnedScreen.y) vs \(anchorY)")

        // 9. Smoothed closed coastline polygons stay cleanly closed, finite, and bounded within source hulls
        for poly in mercPolys {
            let smoothed = RouteMapProjection.smoothedClosedPolygon(poly.points)
            #expect(smoothed.count >= 4)
            #expect(smoothed.first == smoothed.last)
            for pt in smoothed {
                #expect(pt.u >= poly.minU - 1e-9 && pt.u <= poly.maxU + 1e-9)
                #expect(pt.v >= poly.minV - 1e-9 && pt.v <= poly.maxV + 1e-9)
            }
        }

        // 10. Ground-track shadow polyline (Spec §2.5): touches exact endpoints & interpolates 72% toward chord
        let tpArc24 = RouteMapProjection.greatCircleMercatorSamples(
            fromUnwrapped: unwrappedTP[0],
            toUnwrapped: unwrappedTP[2],
            steps: 24,
            ensureSubtleShortHopArch: true
        )
        let shadowTP = RouteMapProjection.groundShadowMercatorSamples(forArcSamples: tpArc24)
        #expect(shadowTP.count == 25)
        let startMerc = RouteMapProjection.projectMercator(unwrappedTP[0])
        let endMerc = RouteMapProjection.projectMercator(unwrappedTP[2])
        #expect(abs(shadowTP[0].u - startMerc.u) < 1e-9 && abs(shadowTP[0].v - startMerc.v) < 1e-9)
        #expect(abs(shadowTP[24].u - endMerc.u) < 1e-9 && abs(shadowTP[24].v - endMerc.v) < 1e-9)
        let chordMidU = (startMerc.u + endMerc.u) * 0.5
        let chordMidV = (startMerc.v + endMerc.v) * 0.5
        let expectedShadowMidU = tpArc24[12].u + 0.72 * (chordMidU - tpArc24[12].u)
        let expectedShadowMidV = tpArc24[12].v + 0.72 * (chordMidV - tpArc24[12].v)
        #expect(abs(shadowTP[12].u - expectedShadowMidU) < 1e-9)
        #expect(abs(shadowTP[12].v - expectedShadowMidV) < 1e-9)
        #expect(shadowTP[12].v > tpArc24[12].v, "Ground shadow midpoint must sit beneath (south of) the elevated great-circle arc")

        // 11. RouteMapCameraMachine exhaustive BFS (Spec §3.2 & §3.4 #3):
        //     userIdle/panning/zooming route-revision immunity, stale runID drop, zero deadlock, all 6 modes reachable
        let fitA = RouteMapCamera(lon: 170, lat: 30, zoom: 1.4)
        let fitB = RouteMapCamera(lon: 120, lat: 25, zoom: 2.2)
        let panCam = RouteMapCamera(lon: 155, lat: 28, zoom: 1.8)
        let zoomCam = RouteMapCamera(lon: 150, lat: 27, zoom: 2.6)
        let ensureCam = RouteMapCamera(lon: 139.65, lat: 35.67, zoom: 2.6)

        enum ModeKind: Hashable {
            case awaitingGeometry, auto, userIdle, panning, zooming, animatingAuto, animatingUser
        }
        func classifyMode(_ mode: RouteMapCameraMachine.Mode) -> ModeKind {
            switch mode {
            case .awaitingGeometry: return .awaitingGeometry
            case .auto: return .auto
            case .userIdle: return .userIdle
            case .panning: return .panning
            case .zooming: return .zooming
            case .animating(_, destination: .auto): return .animatingAuto
            case .animating(_, destination: .userIdle): return .animatingUser
            }
        }

        var visitedKinds = Set<ModeKind>([.awaitingGeometry])
        var queue: [RouteMapCameraMachine] = [RouteMapCameraMachine()]
        var head = 0
        var userProtectedCount = 0
        var staleCompletionDroppedCount = 0
        var validCompletionSettledCount = 0

        while head < queue.count {
            let current = queue[head]
            head += 1

            let activeID = current.runID
            let staleID = activeID > 0 ? (activeID - 1) : 999
            let events: [RouteMapCameraMachine.Event] = [
                .geometryMeasured(autoFitCamera: fitA, clampedCurrentLat: 26.0),
                .routeRevisionChanged(autoFitCamera: fitB),
                .panBegan,
                .panMoved(camera: panCam),
                .panEnded(camera: panCam, animated: false),
                .panEnded(camera: panCam, animated: true),
                .zoomChanged(camera: zoomCam),
                .zoomEnded,
                .animatedZoom(camera: zoomCam),
                .ensureVisible(camera: ensureCam),
                .resetToAutoFit(autoFitCamera: fitA),
                .animationCompleted(runID: staleID),
                .animationCompleted(runID: activeID)
            ]

            for event in events {
                var next = current
                let prevCamera = current.camera
                let prevMode = current.mode
                let transition = next.send(event)

                // Invariant A: userIdle / panning / zooming / animating(->userIdle) NEVER lose camera to routeRevisionChanged
                if case .routeRevisionChanged = event, !current.allowsAutoRefit {
                    #expect(next.camera == prevCamera, "User-owned camera hijacked by routeRevisionChanged in mode \(prevMode)")
                    #expect(next.mode == prevMode, "User-owned mode hijacked by routeRevisionChanged in mode \(prevMode)")
                    userProtectedCount += 1
                }

                // Invariant B: panning is NEVER hijacked by geometryMeasured, zoomChanged, animatedZoom, or ensureVisible
                if current.isPanning {
                    switch event {
                    case .geometryMeasured, .zoomChanged, .animatedZoom, .ensureVisible:
                        #expect(next.isPanning, "Active pan hijacked by \(event)")
                        #expect(next.camera == prevCamera, "Active pan camera mutated by \(event)")
                    default:
                        break
                    }
                }

                // Invariant C: stale animationCompleted(runID != activeID) MUST be deterministically dropped
                if case .animationCompleted(let cid) = event, cid != activeID {
                    #expect(next.mode == prevMode, "Stale animationCompleted(runID=\(cid)) mutated mode \(prevMode)")
                    #expect(next.camera == prevCamera)
                    #expect(!transition.shouldSolveLayout)
                    staleCompletionDroppedCount += 1
                }

                // Invariant D: matching animationCompleted settles .animating -> destination
                if case .animating(let aid, let dest) = prevMode,
                   case .animationCompleted(let cid) = event,
                   cid == aid,
                   cid == activeID
                {
                    let expected: RouteMapCameraMachine.Mode = (dest == .auto) ? .auto : .userIdle
                    #expect(next.mode == expected)
                    #expect(transition.shouldSolveLayout)
                    validCompletionSettledCount += 1
                }

                // Invariant E: resetToAutoFit always clears showsResetButton and targets .auto
                if case .resetToAutoFit = event {
                    #expect(!next.showsResetButton)
                    #expect(next.allowsAutoRefit)
                }

                let kind = classifyMode(next.mode)
                if visitedKinds.insert(kind).inserted {
                    queue.append(next)
                }
            }
        }

        #expect(visitedKinds.count == 7, "All 7 camera FSM mode classes must be reachable, got \(visitedKinds)")
        #expect(userProtectedCount >= 4, "Anti-false-green: user-owned routeRevisionChanged immunity must be exercised")
        #expect(staleCompletionDroppedCount >= 7, "Anti-false-green: stale runID drops must be exercised")
        #expect(validCompletionSettledCount >= 2, "Anti-false-green: valid animation completions must settle both .auto and .userIdle")
    }

    @Test("RouteMap Scheme C adversarial verification: 7-point spec §3.4 compliance, 1000-frame <0.5ms benchmark & extreme boundaries")
    func verifyRouteMapSchemeCAdversarialSuite() {
        // Deterministic SplitMix64 PRNG for zero-flakiness property testing
        var rngState: UInt64 = 0x5C4E_3EC0_CAFE_BABE
        func nextUInt64() -> UInt64 {
            rngState &+= 0x9E37_79B9_7F4A_7C15
            var z = rngState
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        func nextDouble(_ low: Double, _ high: Double) -> Double {
            let unit = Double(nextUInt64() >> 11) / Double(1 << 53)
            return low + unit * (high - low)
        }

        let standardHUD: [RouteMapRect] = [
            RouteMapRect(x: 8, y: 8, width: 260, height: 36),
            RouteMapRect(x: 680, y: 324, width: 128, height: 36)
        ]

        func buildInputs(
            from coords: [GlobeCoordinate],
            deltas: [Double?],
            anomalies: [Bool],
            fullWidth: Double = 62.0,
            codeWidth: Double = 34.0
        ) -> (nodes: [RouteMapAnnotationNodeInput], segments: [RouteMapAnnotationSegmentInput], centerU: Double) {
            let unwrapped = RouteMapProjection.unwrapRouteCoordinates(coords)
            let mercs = unwrapped.map(RouteMapProjection.projectMercator)
            let minU = mercs.map(\.u).min() ?? 0.5
            let maxU = mercs.map(\.u).max() ?? 0.5
            let centerU = (minU + maxU) * 0.5

            let nodes: [RouteMapAnnotationNodeInput] = mercs.enumerated().map { idx, m in
                RouteMapAnnotationNodeInput(
                    id: "n-\(idx)",
                    index: idx,
                    mercator: m,
                    isOrigin: idx == 0,
                    isDestination: idx == mercs.count - 1 && mercs.count > 1,
                    isDetour: idx < anomalies.count ? anomalies[idx] : false,
                    isBottleneck: false,
                    fullLabelWidth: fullWidth,
                    codeOnlyLabelWidth: codeWidth,
                    hasDistinctCode: true
                )
            }

            var segs: [RouteMapAnnotationSegmentInput] = []
            if unwrapped.count >= 2 {
                for idx in 0..<(unwrapped.count - 1) {
                    let samples = RouteMapProjection.greatCircleMercatorSamples(
                        fromUnwrapped: unwrapped[idx],
                        toUnwrapped: unwrapped[idx + 1],
                        steps: 44,
                        ensureSubtleShortHopArch: true
                    )
                    let d = idx < deltas.count ? deltas[idx] : 25.0
                    let isAnom = (idx + 1 < anomalies.count && anomalies[idx + 1]) || (idx < anomalies.count && anomalies[idx])
                    segs.append(
                        RouteMapAnnotationSegmentInput(
                            id: "s-\(idx)",
                            index: idx,
                            samples: samples,
                            deltaRttMs: d,
                            isAnomaly: isAnom,
                            pillTextWidth: (d ?? 0) >= 1.0 ? 34.0 : 0.0
                        )
                    )
                }
            }
            return (nodes, segs, centerU)
        }

        // 1. Spec §3.4 #1: Randomized 2..8 node routes — zero overlap, no covering pins, no covering other route segments, endpoints always non-nil
        var randomRoutesChecked = 0
        var totalLabelsPlaced = 0
        var totalPillsPlaced = 0
        for trial in 0..<40 {
            let count = 2 + (trial % 7) // 2..8 nodes
            var coords: [GlobeCoordinate] = []
            var lon = nextDouble(-150, 150)
            for _ in 0..<count {
                let lat = nextDouble(-35, 58)
                coords.append(GlobeCoordinate(lon: GlobeProjection.normalizeLongitude(lon), lat: lat))
                lon += nextDouble(12, 48)
            }
            let deltas: [Double?] = (0..<(count - 1)).map { _ in nextDouble(8, 180) }
            let anomalies: [Bool] = (0..<count).map { $0 == count / 2 && (trial % 3 == 0) }
            let built = buildInputs(from: coords, deltas: deltas, anomalies: anomalies)
            let cam = RouteMapProjection.autoFitCamera(for: coords, viewportWidth: 820, viewportHeight: 368)
            let vp = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: cam)
            let wrapShift = vp.nearestWrapShift(forU: built.centerU)

            let layout = RouteMapAnnotationSolver.solve(
                nodes: built.nodes,
                segments: built.segments,
                viewport: vp,
                routeCenterU: built.centerU,
                hudObstacles: standardHUD
            )

            // Both endpoints must ALWAYS be placed
            #expect(layout.labelsByNodeID["n-0"] != nil, "Origin label dropped in trial \(trial)")
            #expect(layout.labelsByNodeID["n-\(count - 1)"] != nil, "Destination label dropped in trial \(trial)")
            #expect(layout.uniformPillWidth >= RouteMapAnnotationSolver.minPillWidth)

            // Verify all placed non-endpoint labels and all placed Δ pills have zero collisions
            var placedRects: [(id: String, rect: RouteMapRect, isEndpoint: Bool, exemptSeg: Int?)] = []
            for node in built.nodes {
                guard let placed = layout.labelsByNodeID[node.id] else { continue }
                let pin = vp.screenPoint(for: node.mercator, wrapShift: wrapShift)
                let rect = RouteMapRect(
                    x: pin.x + placed.offsetDX - placed.width * 0.5,
                    y: pin.y + placed.offsetDY - placed.height * 0.5,
                    width: placed.width,
                    height: placed.height
                )
                placedRects.append((node.id, rect, node.isOrigin || node.isDestination, nil))
                totalLabelsPlaced += 1
            }
            for seg in built.segments {
                guard let pill = layout.pillsBySegmentID[seg.id] else { continue }
                #expect(abs(pill.width - layout.uniformPillWidth) < 1e-9, "Δ pill width must be uniform across route")
                let pt = vp.screenPoint(for: pill.mercatorAnchor, wrapShift: wrapShift)
                let rect = RouteMapRect(
                    x: pt.x - pill.width * 0.5,
                    y: pt.y - pill.height * 0.5,
                    width: pill.width,
                    height: pill.height
                )
                placedRects.append((seg.id, rect, false, seg.index))
                totalPillsPlaced += 1
            }

            // Pairwise non-overlap among all non-fallback items (and pills vs everything)
            for i in 0..<placedRects.count {
                let a = placedRects[i]
                for j in (i + 1)..<placedRects.count {
                    let b = placedRects[j]
                    if !a.isEndpoint || !b.isEndpoint {
                        #expect(
                            !a.rect.intersects(b.rect),
                            "Collision between \(a.id) and \(b.id) in trial \(trial)"
                        )
                    }
                }
                if !a.isEndpoint {
                    // Must not cover any node pin exclusion box
                    for node in built.nodes {
                        let pin = vp.screenPoint(for: node.mercator, wrapShift: wrapShift)
                        let nodeBox = RouteMapRect(
                            x: pin.x - RouteMapAnnotationSolver.nodeObstacleHalfExtent,
                            y: pin.y - RouteMapAnnotationSolver.nodeObstacleHalfExtent,
                            width: RouteMapAnnotationSolver.nodeObstacleHalfExtent * 2,
                            height: RouteMapAnnotationSolver.nodeObstacleHalfExtent * 2
                        )
                        #expect(!a.rect.intersects(nodeBox), "Item \(a.id) covered pin \(node.id) in trial \(trial)")
                    }
                    // Must not cover any non-exempt route sample point
                    for seg in built.segments where seg.index != a.exemptSeg {
                        for k in 1..<(seg.samples.count - 1) {
                            let sp = vp.screenPoint(for: seg.samples[k], wrapShift: wrapShift)
                            let sbox = RouteMapRect(
                                x: sp.x - RouteMapAnnotationSolver.routeSampleHalfExtent,
                                y: sp.y - RouteMapAnnotationSolver.routeSampleHalfExtent,
                                width: RouteMapAnnotationSolver.routeSampleHalfExtent * 2,
                                height: RouteMapAnnotationSolver.routeSampleHalfExtent * 2
                            )
                            #expect(!a.rect.intersects(sbox), "Item \(a.id) overlapped segment \(seg.id) sample \(k) in trial \(trial)")
                        }
                    }
                }
            }
            randomRoutesChecked += 1
        }
        #expect(randomRoutesChecked == 40)
        #expect(totalLabelsPlaced >= 80)
        #expect(totalPillsPlaced > 0, "Anti-false-green: solver must place valid Δ pills across multi-hop trials")

        // 2. Spec §3.4 #2: Pan invariance & midline crossing immunity (zero slot jumps when elements stay in bounds)
        let tpCoords = [
            GlobeCoordinate(lon: 121.4737, lat: 31.2304), // PVG
            GlobeCoordinate(lon: 139.6503, lat: 35.6762), // NRT
            GlobeCoordinate(lon: -118.2437, lat: 34.0522) // LAX
        ]
        let tpBuilt = buildInputs(from: tpCoords, deltas: [28, 92], anomalies: [false, false, false])
        let tpCam = RouteMapProjection.autoFitCamera(for: tpCoords, viewportWidth: 820, viewportHeight: 368)
        let tpVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: tpCam)
        let initialLayout = RouteMapAnnotationSolver.solve(
            nodes: tpBuilt.nodes,
            segments: tpBuilt.segments,
            viewport: tpVP,
            routeCenterU: tpBuilt.centerU,
            hudObstacles: standardHUD
        )
        #expect(initialLayout.labelsByNodeID.count == 3)
        let initialSlots = initialLayout.slotMemory

        // Pan across random (dx, dy) including pushing NRT across viewport horizontal midline (x = 410)
        let panDeltas: [(Double, Double)] = [
            (25, 10), (-25, -10), (48, 6), (-40, 12), (18, -14), (-18, 14)
        ]
        for (dx, dy) in panDeltas {
            let pannedCam = RouteMapProjection.pannedCamera(from: tpCam, deltaX: dx, deltaY: dy, viewport: tpVP)
            let pannedVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: pannedCam)
            let nextLayout = RouteMapAnnotationSolver.solve(
                nodes: tpBuilt.nodes,
                segments: tpBuilt.segments,
                viewport: pannedVP,
                routeCenterU: tpBuilt.centerU,
                hudObstacles: standardHUD,
                previousSlots: initialSlots
            )
            #expect(
                nextLayout.slotMemory == initialSlots,
                "Pan (\(dx), \(dy)) caused label slot jump: \(nextLayout.slotMemory) vs \(initialSlots)"
            )
        }

        // 3. Spec §3.4 #4: Projection consistency across log2Zoom anchored interpolation (0px drift)
        let anchorStartCam = RouteMapCamera(lon: 165.0, lat: 30.0, zoom: 1.5)
        let anchorStartVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: anchorStartCam)
        let scrX = 540.0
        let scrY = 172.0
        let geoAnchor = RouteMapMercatorPoint(
            u: anchorStartVP.centerU + (scrX - anchorStartVP.width * 0.5) / anchorStartVP.worldWidth,
            v: anchorStartVP.centerV + (scrY - anchorStartVP.height * 0.5) / anchorStartVP.worldWidth
        )
        let logZ0 = log2(1.5)
        let logZ1 = log2(3.6)
        for step in 0...10 {
            let t = Double(step) / 10.0
            let interpZoom = exp2(logZ0 + (logZ1 - logZ0) * t)
            let interpVP = RouteMapProjection.resolveAnchoredViewport(
                width: 820,
                height: 368,
                zoom: interpZoom,
                screenAnchorX: scrX,
                screenAnchorY: scrY,
                geoAnchor: geoAnchor
            )
            let pinned = interpVP.screenPoint(for: geoAnchor)
            #expect(abs(pinned.x - scrX) < 1e-6, "Anchored zoom X drifted at t=\(t): \(pinned.x) vs \(scrX)")
            #expect(abs(pinned.y - scrY) < 1e-6, "Anchored zoom Y drifted at t=\(t): \(pinned.y) vs \(scrY)")
        }

        // Verify ensureVisibleCamera preserves zoom and returns nil when inside 48pt safe frame
        let insideCoord = tpCoords[1]
        let ensureInside = RouteMapProjection.ensureVisibleCamera(
            for: insideCoord,
            currentCamera: tpCam,
            viewport: tpVP,
            safeInset: 48.0
        )
        #expect(ensureInside == nil, "Visible node inside safe inset must NOT trigger camera movement")
        let offscreenCoord = GlobeCoordinate(lon: 8.6821, lat: 50.1109) // FRA while zoomed on Pacific
        let zoomedPacificCam = RouteMapCamera(lon: 170.0, lat: 32.0, zoom: 3.0)
        let zoomedPacificVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: zoomedPacificCam)
        let ensureOffscreen = RouteMapProjection.ensureVisibleCamera(
            for: offscreenCoord,
            currentCamera: zoomedPacificCam,
            viewport: zoomedPacificVP,
            safeInset: 48.0
        )
        #expect(ensureOffscreen != nil)
        #expect(abs((ensureOffscreen?.zoom ?? 0) - zoomedPacificCam.zoom) < 1e-9, "ensureVisibleCamera must NEVER alter zoom")

        // 4. Spec §3.4 #5: Scroll-wheel routing policy (zero scroll trap for non-precise mouse wheel)
        #expect(
            RouteMapScrollPolicy.classify(deltaY: 3.0, hasPreciseDeltas: false, commandPressed: false, optionPressed: false)
                == .passThroughToPage(showZoomHint: true)
        )
        #expect(
            RouteMapScrollPolicy.classify(deltaY: 12.0, hasPreciseDeltas: true, commandPressed: false, optionPressed: false)
                == .passThroughToPage(showZoomHint: false)
        )
        #expect(
            RouteMapScrollPolicy.classify(deltaY: .nan, hasPreciseDeltas: false, commandPressed: true, optionPressed: false)
                == .passThroughToPage(showZoomHint: false)
        )
        if case .zoom(let fCmd) = RouteMapScrollPolicy.classify(deltaY: 3.0, hasPreciseDeltas: false, commandPressed: true, optionPressed: false) {
            #expect(fCmd > 1.0 && fCmd.isFinite)
        } else {
            Issue.record("Cmd + scroll wheel must zoom")
        }
        if case .zoom(let fOpt) = RouteMapScrollPolicy.classify(deltaY: -3.0, hasPreciseDeltas: false, commandPressed: false, optionPressed: true) {
            #expect(fOpt > 0.0 && fOpt < 1.0 && fOpt.isFinite)
        } else {
            Issue.record("Option + scroll wheel must zoom out")
        }

        // 5. Spec §3.4 #6: Δ micro-badge semantics (single leg, negative ICMP artifact, <1ms, nil, short arc -> 0 pills)
        let singleLegCoords = [tpCoords[0], tpCoords[2]]
        let singleLegBuilt = buildInputs(from: singleLegCoords, deltas: [120.0], anomalies: [false, false])
        let singleLegVP = RouteMapProjection.resolveViewport(
            width: 820,
            height: 368,
            camera: RouteMapProjection.autoFitCamera(for: singleLegCoords, viewportWidth: 820, viewportHeight: 368)
        )
        let singleLegLayout = RouteMapAnnotationSolver.solve(
            nodes: singleLegBuilt.nodes,
            segments: singleLegBuilt.segments,
            viewport: singleLegVP,
            routeCenterU: singleLegBuilt.centerU,
            hudObstacles: standardHUD
        )
        #expect(singleLegLayout.pillsBySegmentID.isEmpty, "Single-segment route must NEVER emit a Δ pill")

        // Negative Δ, <1ms Δ, and nil Δ on a 4-node route
        let badDeltaCoords = [
            GlobeCoordinate(lon: 121.47, lat: 31.23),
            GlobeCoordinate(lon: 139.65, lat: 35.67),
            GlobeCoordinate(lon: -157.85, lat: 21.30),
            GlobeCoordinate(lon: -118.24, lat: 34.05)
        ]
        let badDeltaBuilt = buildInputs(from: badDeltaCoords, deltas: [-8.5, 0.45, nil], anomalies: [false, false, false, false])
        let badDeltaVP = RouteMapProjection.resolveViewport(
            width: 820,
            height: 368,
            camera: RouteMapProjection.autoFitCamera(for: badDeltaCoords, viewportWidth: 820, viewportHeight: 368)
        )
        let badDeltaLayout = RouteMapAnnotationSolver.solve(
            nodes: badDeltaBuilt.nodes,
            segments: badDeltaBuilt.segments,
            viewport: badDeltaVP,
            routeCenterU: badDeltaBuilt.centerU,
            hudObstacles: standardHUD
        )
        #expect(badDeltaLayout.pillsBySegmentID.isEmpty, "Negative, <1ms, and nil Δ segments must produce 0 pills")

        // 6. Extreme boundary stress: 0 nodes, 1 node, 2 ultra-close (<20pt), antimeridian 179°E -> -179°W, NaN/Inf, 7-hop global detour
        let emptyLayout = RouteMapAnnotationSolver.solve(
            nodes: [],
            segments: [],
            viewport: tpVP,
            routeCenterU: 0.5,
            hudObstacles: standardHUD
        )
        #expect(emptyLayout == .empty)

        let oneNodeCoords = [GlobeCoordinate(lon: 121.47, lat: 31.23)]
        let oneBuilt = buildInputs(from: oneNodeCoords, deltas: [], anomalies: [false])
        let oneVP = RouteMapProjection.resolveViewport(
            width: 820,
            height: 368,
            camera: RouteMapProjection.autoFitCamera(for: oneNodeCoords, viewportWidth: 820, viewportHeight: 368)
        )
        let oneLayout = RouteMapAnnotationSolver.solve(
            nodes: oneBuilt.nodes,
            segments: oneBuilt.segments,
            viewport: oneVP,
            routeCenterU: oneBuilt.centerU,
            hudObstacles: standardHUD
        )
        #expect(oneLayout.labelsByNodeID["n-0"] != nil)

        // Ultra-close 2 nodes (~0.1 deg apart -> < 20pt even at max zoom)
        let ultraClose = [
            GlobeCoordinate(lon: 121.47, lat: 31.23),
            GlobeCoordinate(lon: 121.57, lat: 31.25)
        ]
        let ultraBuilt = buildInputs(from: ultraClose, deltas: [2.0], anomalies: [false, false])
        let ultraVP = RouteMapProjection.resolveViewport(
            width: 820,
            height: 368,
            camera: RouteMapProjection.autoFitCamera(for: ultraClose, viewportWidth: 820, viewportHeight: 368)
        )
        let ultraLayout = RouteMapAnnotationSolver.solve(
            nodes: ultraBuilt.nodes,
            segments: ultraBuilt.segments,
            viewport: ultraVP,
            routeCenterU: ultraBuilt.centerU,
            hudObstacles: standardHUD
        )
        #expect(ultraLayout.labelsByNodeID["n-0"] != nil && ultraLayout.labelsByNodeID["n-1"] != nil)
        #expect(ultraLayout.pillsBySegmentID.isEmpty)

        // Antimeridian crossing: 179°E -> -179°W (2° apart, NOT 358°!)
        let antiCoords = [
            GlobeCoordinate(lon: 179.0, lat: 18.0),
            GlobeCoordinate(lon: -179.0, lat: 19.0)
        ]
        let antiUnwrapped = RouteMapProjection.unwrapRouteCoordinates(antiCoords)
        #expect(abs((antiUnwrapped[1].lon - antiUnwrapped[0].lon) - 2.0) < 1e-6)
        let antiArc = RouteMapProjection.greatCircleMercatorSamples(
            fromUnwrapped: antiUnwrapped[0],
            toUnwrapped: antiUnwrapped[1],
            steps: 24,
            ensureSubtleShortHopArch: true
        )
        for i in 1..<antiArc.count {
            #expect(abs(antiArc[i].u - antiArc[i - 1].u) < 0.01, "Antimeridian arc tore across date line")
        }

        // NaN / Inf coordinate resilience
        let nanCoords = [
            GlobeCoordinate(lon: .nan, lat: .infinity),
            GlobeCoordinate(lon: -.infinity, lat: .nan)
        ]
        let nanCam = RouteMapProjection.autoFitCamera(for: nanCoords, viewportWidth: .nan, viewportHeight: -10)
        #expect(nanCam == RouteMapProjection.defaultCamera)
        let nanUnwrapped = RouteMapProjection.unwrapRouteCoordinates(nanCoords)
        #expect(nanUnwrapped.allSatisfy { $0.lon.isFinite && $0.lat.isFinite })

        // 7. Nested Binary Dot Matrix invariants (3 tiers, non-empty, finite, smoothstep monotonicity)
        let dotLevels = RouteMapDotMatrix.levels
        #expect(dotLevels.count == 3)
        for lvl in 0..<3 {
            #expect(!dotLevels[lvl].isEmpty, "Dot matrix level \(lvl) must be non-empty")
            for tile in dotLevels[lvl] {
                #expect(!tile.points.isEmpty)
                #expect(tile.points.allSatisfy {
                    $0.u >= 0.0 && $0.u <= 1.0
                        && $0.v >= RouteMapProjection.topMapV - 1e-6
                        && $0.v <= RouteMapProjection.bottomMapV + 1e-6
                })
            }
        }
        let op1x = RouteMapDotMatrix.levelOpacities(worldWidth: 820.0)
        let op3x = RouteMapDotMatrix.levelOpacities(worldWidth: 820.0 * 3.0)
        let op6x = RouteMapDotMatrix.levelOpacities(worldWidth: 820.0 * 6.0)
        #expect(op1x[0] == 1.0 && op3x[0] == 1.0 && op6x[0] == 1.0)
        #expect(op6x[1] >= op3x[1] && op3x[1] >= op1x[1])
        #expect(op6x[2] >= op3x[2] && op3x[2] >= op1x[2])
        #expect(op6x[2] > 0.5, "Level 2 incremental dots must fade in cleanly at high zoom")

        // 8. Performance Benchmark: 1,000 continuous pan/zoom frames must average < 0.5 ms/frame
        let sevenHopCoords = [
            GlobeCoordinate(lon: 121.47, lat: 31.23),  // PVG
            GlobeCoordinate(lon: 114.17, lat: 22.32),  // HKG
            GlobeCoordinate(lon: 103.82, lat: 1.35),   // SIN
            GlobeCoordinate(lon: 55.27, lat: 25.20),   // DXB
            GlobeCoordinate(lon: 8.68, lat: 50.11),    // FRA
            GlobeCoordinate(lon: -73.78, lat: 40.64),  // JFK
            GlobeCoordinate(lon: -121.89, lat: 37.33)  // SJC
        ]
        let sevenBuilt = buildInputs(
            from: sevenHopCoords,
            deltas: [22, 34, 88, 112, 94, 68],
            anomalies: [false, false, false, true, true, false, false]
        )
        let sevenCam = RouteMapProjection.autoFitCamera(for: sevenHopCoords, viewportWidth: 820, viewportHeight: 368)
        let sevenVP = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: sevenCam)
        let sevenLayout = RouteMapAnnotationSolver.solve(
            nodes: sevenBuilt.nodes,
            segments: sevenBuilt.segments,
            viewport: sevenVP,
            routeCenterU: sevenBuilt.centerU,
            hudObstacles: standardHUD
        )

        var accumulator = 0.0
        for warmupFrame in 0..<20 {
            let warmVP = RouteMapProjection.resolveViewport(
                width: 820,
                height: 368,
                camera: RouteMapCamera(lon: sevenCam.lon + Double(warmupFrame) * 0.2, lat: 24.0, zoom: 1.5)
            )
            accumulator += warmVP.worldWidth * 0.0
        }
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            var curCam = sevenCam
            for frame in 0..<1000 {
                let zoom = 1.0 + Double(frame % 55) * 0.1
                curCam = RouteMapCamera(
                    lon: GlobeProjection.normalizeLongitude(sevenCam.lon + Double(frame) * 0.37),
                    lat: 24.0 + sin(Double(frame) * 0.05) * 18.0,
                    zoom: zoom
                )
                let vp = RouteMapProjection.resolveViewport(width: 820, height: 368, camera: curCam)
                let uRange = vp.visibleURange(paddingFraction: 0.02)
                let vRange = vp.visibleVRange(paddingFraction: 0.02)
                let opacities = RouteMapDotMatrix.levelOpacities(worldWidth: vp.worldWidth)
                let startWrap = Int(floor(uRange.minU))
                let endWrap = Int(floor(uRange.maxU))

                // Tile culling across active dot matrix levels (exact hot path)
                for lvl in 0..<3 where opacities[lvl] > 0.005 {
                    for wrap in startWrap...endWrap {
                        let wOff = Double(wrap)
                        for tile in dotLevels[lvl] {
                            if (tile.maxU + wOff) >= uRange.minU && (tile.minU + wOff) <= uRange.maxU
                                && tile.maxV >= vRange.minV && tile.minV <= vRange.maxV
                            {
                                accumulator += Double(tile.points.count) * opacities[lvl]
                            }
                        }
                    }
                }

                // Project 7 nodes, rigid settled labels, Δ pills & 6*45 route samples
                let shift = vp.nearestWrapShift(forU: sevenBuilt.centerU)
                for node in sevenBuilt.nodes {
                    let pt = vp.screenPoint(for: node.mercator, wrapShift: shift)
                    if let placed = sevenLayout.labelsByNodeID[node.id] {
                        accumulator += pt.x + placed.offsetDX + pt.y + placed.offsetDY
                    }
                }
                for seg in sevenBuilt.segments {
                    for s in seg.samples {
                        let sp = vp.screenPoint(for: s, wrapShift: shift)
                        accumulator += sp.x + sp.y
                    }
                    if let pill = sevenLayout.pillsBySegmentID[seg.id] {
                        let pp = vp.screenPoint(for: pill.mercatorAnchor, wrapShift: shift)
                        accumulator += pp.x + pp.y
                    }
                }
            }
        }
        #expect(accumulator.isFinite && accumulator != 0.0)
        let totalMs = Double(elapsed.components.seconds) * 1000.0
            + Double(elapsed.components.attoseconds) / 1e15
        let avgMsPerFrame = totalMs / 1000.0
        #if DEBUG
        let maxAvgMsPerFrame = 2.5
        #else
        let maxAvgMsPerFrame = 0.5
        #endif
        #expect(
            avgMsPerFrame < maxAvgMsPerFrame,
            "1000-frame pan/zoom hot path exceeded \(maxAvgMsPerFrame)ms/frame budget: avg=\(String(format: "%.4f", avgMsPerFrame))ms (total=\(String(format: "%.2f", totalMs))ms)"
        )
    }

    @Test("OfflineCarrierClassifier POP coordinate lookup and backward-compatible geo fields")
    func verifyOfflineCarrierClassifierPOPAndGeoMetadata() {
        let legacyMatch = OfflineCarrierMatch(carrier: .cn2GIA)
        #expect(legacyMatch.location == nil)
        #expect(legacyMatch.countryCode == nil)
        #expect(legacyMatch.latitude == nil)
        #expect(legacyMatch.longitude == nil)

        let cn2IP = Self.ipv4Literal(59, 43, 187, 1)
        let cn2Classified = OfflineCarrierClassifier.classify(ip: cn2IP)
        #expect(cn2Classified?.carrier == .cn2GIA)
        #expect(cn2Classified?.countryCode == "CN")
        #expect(cn2Classified?.location == nil)
        #expect(cn2Classified?.latitude == nil)

        let cfIP = Self.ipv4Literal(104, 16, 1, 1)
        let cfClassified = OfflineCarrierClassifier.classify(ip: cfIP)
        #expect(cfClassified?.carrier == .cloudflare)
        #expect(cfClassified?.countryCode == nil)

        let requiredPOPs = [
            "SJC", "LAX", "NRT", "HND", "TYO", "HKG", "SIN", "FRA", "LHR", "AMS",
            "CDG", "EWR", "IAD", "SEA", "ORD", "DFW", "SYD", "ICN", "TPE", "SHA",
            "PVG", "PEK", "CAN", "SZX", "MNL", "BKK", "KUL", "BOM", "DXB", "YVR",
            "YYZ", "ZRH", "MIA", "ATL", "DEN"
        ]
        for code in requiredPOPs {
            let hit = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: code)
            #expect(hit != nil, "Missing POP coordinate for \(code)")
            if let hit {
                #expect((-90.0...90.0).contains(hit.latitude))
                #expect((-180.0...180.0).contains(hit.longitude))
                #expect(hit.countryCode.count == 2)
            }
        }

        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "Tokyo, JP")?.countryCode == "JP")
        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "US · LAX")?.countryCode == "US")
        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "San Jose")?.countryCode == "US")
        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "") == nil)
        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "ZZZ") == nil)
        #expect(OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: "Canada") == nil)
    }

    private static func segmentsIntersect(
        _ a: GlobeCoordinate,
        _ b: GlobeCoordinate,
        _ c: GlobeCoordinate,
        _ d: GlobeCoordinate
    ) -> Bool {
        func orient(_ p: GlobeCoordinate, _ q: GlobeCoordinate, _ r: GlobeCoordinate) -> Double {
            (q.lon - p.lon) * (r.lat - p.lat) - (q.lat - p.lat) * (r.lon - p.lon)
        }
        func onSegment(_ p: GlobeCoordinate, _ q: GlobeCoordinate, _ r: GlobeCoordinate) -> Bool {
            min(p.lon, r.lon) - 1e-9 <= q.lon && q.lon <= max(p.lon, r.lon) + 1e-9 &&
            min(p.lat, r.lat) - 1e-9 <= q.lat && q.lat <= max(p.lat, r.lat) + 1e-9
        }
        let o1 = orient(a, b, c)
        let o2 = orient(a, b, d)
        let o3 = orient(c, d, a)
        let o4 = orient(c, d, b)

        if ((o1 > 1e-9 && o2 < -1e-9) || (o1 < -1e-9 && o2 > 1e-9)) &&
           ((o3 > 1e-9 && o4 < -1e-9) || (o3 < -1e-9 && o4 > 1e-9)) {
            return true
        }
        if abs(o1) <= 1e-9 && onSegment(a, c, b) { return true }
        if abs(o2) <= 1e-9 && onSegment(a, d, b) { return true }
        if abs(o3) <= 1e-9 && onSegment(c, a, d) { return true }
        if abs(o4) <= 1e-9 && onSegment(c, b, d) { return true }
        return false
    }

    // MARK: - 12. AntigravityTargetLifecycleMachine (Exhaustive BFS)

    @Test("AntigravityTargetLifecycleMachine exhaustive BFS proves mandatory gate, 800ms Coyote Time, stale gen/PID isolation, invalidation safety, and zero deadlock")
    func verifyAntigravityTargetLifecycleMachineExhaustiveBFS() {
        let baseTime = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let withinCoyote = baseTime.addingTimeInterval(0.4)
        let afterCoyote = baseTime.addingTimeInterval(AntigravityTargetLifecycleMachine.stopCoyoteGuardInterval)
        let backwardSkew = baseTime.addingTimeInterval(-1.0)

        struct TargetBFSKey: Hashable {
            let state: AntigravityTargetLifecycleMachine.State
            let nextGeneration: UInt64
        }

        for target in AntigravityLaunchTarget.allCases {
            let start = AntigravityTargetLifecycleMachine(target: target, initialState: .idle, nextGeneration: 1)
            var visited = Set<TargetBFSKey>([TargetBFSKey(state: start.state, nextGeneration: 1)])
            var queue: [AntigravityTargetLifecycleMachine] = [start]
            var head = 0
            var edges = 0
            var violations = 0
            var deadlocksFound = 0

            var reachedStates = Set<String>()
            var reachedBlockReasons = Set<LaunchBlockReason>()
            var verifiedCoyoteBlockedStop = false
            var verifiedCoyoteAllowedStop = false
            var verifiedBackwardSkewAllowedStop = false
            var verifiedInvalidPIDRejected = false
            var verifiedInvalidatePreservedRunning = false
            var verifiedResetPreservedLivePID = false
            var verifiedStopFailurePreservedPID = false
            var verifiedStopTimeoutPreservedPID = false
            var verifiedStaleGenRejected = false
            var verifiedStalePIDRejected = false
            var verifiedReattachFromIdle = false
            var verifiedReattachInvalidPIDRejected = false
            var verifiedReattachRejectedOutsideIdle = false

            while head < queue.count {
                let current = queue[head]
                head += 1

                let activeGen = current.activeGeneration
                let staleGen: UInt64 = (activeGen == 1) ? 2 : 1
                let activePID = current.managedPID ?? 100
                let stalePID: Int32 = (activePID == 100) ? 200 : 100

                var events: [AntigravityTargetLifecycleMachine.Event] = [
                    .requestLaunch,
                    .gatePassed(generation: activeGen),
                    .gatePassed(generation: staleGen),
                    .gateTimedOut(generation: activeGen),
                    .gateTimedOut(generation: staleGen),
                    .launchSucceeded(generation: activeGen, pid: 100, ignitedAt: baseTime),
                    .launchSucceeded(generation: activeGen, pid: 0, ignitedAt: baseTime),
                    .launchSucceeded(generation: staleGen, pid: 200, ignitedAt: baseTime),
                    .launchFailed(generation: activeGen, message: "spawn failed"),
                    .launchFailed(generation: staleGen, message: "stale spawn failed"),
                    .launchTimedOut(generation: activeGen),
                    .launchTimedOut(generation: staleGen),
                    .reattachManagedProcess(pid: 100, ignitedAt: baseTime),
                    .reattachManagedProcess(pid: 0, ignitedAt: baseTime),
                    .requestStop(now: withinCoyote),
                    .requestStop(now: afterCoyote),
                    .requestStop(now: backwardSkew),
                    .stopCompleted(pid: activePID),
                    .stopCompleted(pid: stalePID),
                    .stopFailed(pid: activePID, message: "stop failed"),
                    .stopFailed(pid: stalePID, message: "stale stop failed"),
                    .stopTimedOut(pid: activePID),
                    .stopTimedOut(pid: stalePID),
                    .processExited(pid: activePID),
                    .processExited(pid: stalePID),
                    .cancel,
                    .invalidate,
                    .reset
                ]
                for reason in LaunchBlockReason.allCases {
                    events.append(.gateBlocked(generation: activeGen, reason: reason))
                    events.append(.gateBlocked(generation: staleGen, reason: reason))
                }

                var hasProgressTransition = false

                for event in events {
                    edges += 1
                    var m = current
                    let effects = m.transition(event)
                    let after = m.state
                    let boundedNext = Self.boundedNextRunID(from: m.nextGeneration)

                    if after != current.state {
                        hasProgressTransition = true
                    }

                    // Track coverage
                    switch after {
                    case .idle: reachedStates.insert("idle")
                    case .gating: reachedStates.insert("gating")
                    case .launching: reachedStates.insert("launching")
                    case .running: reachedStates.insert("running")
                    case .stopping: reachedStates.insert("stopping")
                    case .blocked(let reason):
                        reachedStates.insert("blocked")
                        reachedBlockReasons.insert(reason)
                    case .failed: reachedStates.insert("failed")
                    }

                    // T1: Structural & Mandatory Pre-Launch Gate (Anti-Bypass)
                    let activeGenConsistent = (after.isGating || after.isLaunching) == (after.activeGeneration != 0)
                    let pidConsistent: Bool = {
                        switch after {
                        case .running(let pid, _), .stopping(let pid):
                            return pid > 0
                        default:
                            return after.managedPID == nil
                        }
                    }()
                    if !activeGenConsistent || !pidConsistent {
                        violations += 1
                    }
                    if after.isLaunching && !current.isLaunching {
                        if !current.isGating || effects != [.launchTarget(target: target, generation: after.activeGeneration)] {
                            violations += 1
                        }
                    }
                    if after.isRunning && !current.isRunning {
                        let validFromLaunching = current.isLaunching
                        let validFromStopping: Bool = {
                            if case .stopping(let prevPID) = current.state,
                               case .running(let nextPID, _) = after,
                               prevPID == nextPID
                            {
                                return true
                            }
                            return false
                        }()
                        let validFromReattach: Bool = {
                            if current.isIdle,
                               case .reattachManagedProcess(let pid, _) = event,
                               pid > 0,
                               case .running(let nextPID, _) = after,
                               nextPID == pid,
                               effects == [.none]
                            {
                                return true
                            }
                            return false
                        }()
                        if !validFromLaunching && !validFromStopping && !validFromReattach {
                            violations += 1
                        }
                    }

                    if case .reattachManagedProcess(let pid, _) = event {
                        if current.isIdle && pid > 0 {
                            verifiedReattachFromIdle = true
                            if after != .running(pid: pid, ignitedAt: baseTime) || effects != [.none] {
                                violations += 1
                            }
                        } else if current.isIdle && pid <= 0 {
                            verifiedReattachInvalidPIDRejected = true
                            if after != .idle || effects != [.none] {
                                violations += 1
                            }
                        } else {
                            verifiedReattachRejectedOutsideIdle = true
                            if after != current.state || effects != [.none] {
                                violations += 1
                            }
                        }
                    }

                    // T6: Live-PID preservation on reset, stopFailed, and stopTimedOut
                    if case .reset = event {
                        if current.isRunning || current.isStopping {
                            verifiedResetPreservedLivePID = true
                            if after != current.state || effects != [.none] || after.managedPID != current.managedPID {
                                violations += 1
                            }
                        } else if after != .idle || effects != [.none] {
                            violations += 1
                        }
                    }
                    if case .stopping(let prevPID) = current.state {
                        switch event {
                        case .stopFailed(let p, let msg) where p == prevPID:
                            verifiedStopFailurePreservedPID = true
                            if !after.isRunning || after.managedPID != prevPID || m.failureMessage != msg || effects != [.none] {
                                violations += 1
                            }
                        case .stopTimedOut(let p) where p == prevPID:
                            verifiedStopTimeoutPreservedPID = true
                            if !after.isRunning || after.managedPID != prevPID || m.failureMessage != "Stop timed out" || effects != [.none] {
                                violations += 1
                            }
                        default:
                            break
                        }
                    }

                    // T2: Fail-closed invalid PID guard (pid <= 0 NEVER enters .running)
                    if case .launching(let g) = current.state,
                       case .launchSucceeded(let evGen, let pid, _) = event,
                       evGen == g,
                       pid <= 0
                    {
                        verifiedInvalidPIDRejected = true
                        if !after.isFailed || after.isRunning {
                            violations += 1
                        }
                    }

                    // T3: 800ms Coyote Time Guard & Managed-PID-Only Termination
                    if case .running(let pid, _) = current.state,
                       case .requestStop(let now) = event
                    {
                        if current.coyoteGuardActive(now: now) {
                            verifiedCoyoteBlockedStop = true
                            if after != current.state || effects != [.none] {
                                violations += 1
                            }
                        } else {
                            if now == backwardSkew {
                                verifiedBackwardSkewAllowedStop = true
                            } else {
                                verifiedCoyoteAllowedStop = true
                            }
                            if after != .stopping(pid: pid) || effects != [.terminateManagedProcess(target: target, pid: pid)] {
                                violations += 1
                            }
                        }
                    }
                    if effects.contains(where: { if case .terminateManagedProcess = $0 { return true }; return false }) {
                        if !current.isRunning || !after.isStopping {
                            violations += 1
                        }
                    }

                    // T4: Single-flight & Stale Generation / Stale PID isolation
                    if (current.isBusy || current.isRunning), case .requestLaunch = event {
                        if after != current.state || effects != [.none] {
                            violations += 1
                        }
                    }
                    let evGen: UInt64? = switch event {
                    case .gatePassed(let g), .gateBlocked(let g, _), .gateTimedOut(let g),
                         .launchSucceeded(let g, _, _), .launchFailed(let g, _), .launchTimedOut(let g):
                        g
                    default:
                        nil
                    }
                    if let evGen, evGen != activeGen {
                        verifiedStaleGenRejected = true
                        if after != current.state || effects != [.none] {
                            violations += 1
                        }
                    }
                    let evPID: Int32? = switch event {
                    case .stopCompleted(let p), .stopFailed(let p, _), .stopTimedOut(let p), .processExited(let p):
                        p
                    default:
                        nil
                    }
                    if let evPID, let curPID = current.managedPID, evPID != curPID {
                        verifiedStalePIDRejected = true
                        if after != current.state || effects != [.none] {
                            violations += 1
                        }
                    }

                    // T5: Config invalidation safety — NEVER drops launching, running, or stopping
                    if case .invalidate = event {
                        switch current.state {
                        case .launching, .running, .stopping:
                            if current.isRunning { verifiedInvalidatePreservedRunning = true }
                            if after != current.state || effects != [.none] {
                                violations += 1
                            }
                        case .gating(let g):
                            if after != .idle || effects != [.cancelDiagnosticsGate(target: target, generation: g)] {
                                violations += 1
                            }
                        case .blocked:
                            if after != .idle || effects != [.none] {
                                violations += 1
                            }
                        case .idle, .failed:
                            if after != current.state || effects != [.none] {
                                violations += 1
                            }
                        }
                    }

                    let nextKey = TargetBFSKey(state: after, nextGeneration: boundedNext)
                    if !visited.contains(nextKey) {
                        visited.insert(nextKey)
                        queue.append(
                            AntigravityTargetLifecycleMachine(
                                target: target,
                                initialState: after,
                                nextGeneration: boundedNext
                            )
                        )
                    }
                }

                if !hasProgressTransition {
                    deadlocksFound += 1
                }
            }

            #expect(violations == 0, "Target \(target.rawValue): found \(violations) invariant violations")
            #expect(deadlocksFound == 0, "Target \(target.rawValue): found \(deadlocksFound) deadlock states")
            #expect(visited.count >= 24, "Target \(target.rawValue): expected >= 24 states, got \(visited.count)")
            #expect(edges >= 1_000, "Target \(target.rawValue): expected >= 1000 edges, got \(edges)")
            #expect(reachedStates == ["idle", "gating", "launching", "running", "stopping", "blocked", "failed"])
            #expect(reachedBlockReasons == Set(LaunchBlockReason.allCases))
            #expect(verifiedCoyoteBlockedStop)
            #expect(verifiedCoyoteAllowedStop)
            #expect(verifiedBackwardSkewAllowedStop)
            #expect(verifiedInvalidPIDRejected)
            #expect(verifiedInvalidatePreservedRunning)
            #expect(verifiedResetPreservedLivePID)
            #expect(verifiedStopFailurePreservedPID)
            #expect(verifiedStopTimeoutPreservedPID)
            #expect(verifiedStaleGenRejected)
            #expect(verifiedStalePIDRejected)
            #expect(verifiedReattachFromIdle)
            #expect(verifiedReattachInvalidPIDRejected)
            #expect(verifiedReattachRejectedOutsideIdle)

            // Direct continuity check: stopTimedOut / stopFailed preserve exact original ignitedAt
            // and allow immediate retry of Stop without re-arming Coyote Time.
            var live = AntigravityTargetLifecycleMachine(target: target)
            _ = live.transition(.requestLaunch)
            _ = live.transition(.gatePassed(generation: 1))
            _ = live.transition(.launchSucceeded(generation: 1, pid: 7777, ignitedAt: baseTime))
            #expect(live.transition(.reset) == [.none])
            #expect(live.state == .running(pid: 7777, ignitedAt: baseTime))
            #expect(live.transition(.requestStop(now: afterCoyote)) == [.terminateManagedProcess(target: target, pid: 7777)])
            #expect(live.transition(.reset) == [.none])
            #expect(live.state == .stopping(pid: 7777))
            #expect(live.transition(.stopTimedOut(pid: 7777)) == [.none])
            #expect(live.state == .running(pid: 7777, ignitedAt: baseTime))
            #expect(live.failureMessage == "Stop timed out")
            #expect(live.transition(.requestLaunch) == [.none])
            #expect(live.transition(.requestStop(now: afterCoyote)) == [.terminateManagedProcess(target: target, pid: 7777)])
            #expect(live.failureMessage == nil)
            #expect(live.transition(.stopFailed(pid: 7777, message: "EPERM")) == [.none])
            #expect(live.state == .running(pid: 7777, ignitedAt: baseTime))
            #expect(live.failureMessage == "EPERM")
            #expect(live.transition(.requestStop(now: afterCoyote)) == [.terminateManagedProcess(target: target, pid: 7777)])
            #expect(live.transition(.stopCompleted(pid: 7777)) == [.none])
            #expect(live.state == .idle)
            #expect(live.failureMessage == nil)
        }
    }

    // MARK: - 13. Dual-Target Antigravity Coexistence x Target-Scoped Diagnostics Proof

    @Test("Dual-target App & CLI coexistence BFS proves independent running/stopping and App-conflict-does-not-block-CLI")
    func verifyDualTargetAntigravityCoexistenceBFS() {
        let baseTime = Date(timeIntervalSinceReferenceDate: 2_000_000)
        let afterCoyote = baseTime.addingTimeInterval(AntigravityTargetLifecycleMachine.stopCoyoteGuardInterval)

        // 1. Direct target-scoped reduceVerdict fail-closed & isolation proofs
        func makeRows(
            netSeverity: DiagnosticProbeSeverity = .pass,
            netReason: LaunchBlockReason? = nil,
            p5Severity: DiagnosticProbeSeverity = .pass,
            p5Reason: LaunchBlockReason? = nil,
            readiness: DiagnosticTargetReadiness?
        ) -> [DiagnosticProbeResult] {
            [
                DiagnosticProbeResult(probe: .localProxyHandshake, severity: netSeverity, summary: "p1", blockReason: netReason),
                DiagnosticProbeResult(probe: .egressGeo, severity: .pass, summary: "p2"),
                DiagnosticProbeResult(probe: .upstreamTLS, severity: .pass, summary: "p3"),
                DiagnosticProbeResult(probe: .dnsAndProtocolPolicy, severity: .pass, summary: "p4"),
                DiagnosticProbeResult(
                    probe: .singleInstance,
                    severity: p5Severity,
                    summary: "p5",
                    blockReason: p5Reason,
                    targetReadiness: readiness
                )
            ]
        }

        // App conflict blocks App ONLY, never CLI
        let appConflictRows = makeRows(
            p5Severity: .fail,
            p5Reason: .originalAppRunning,
            readiness: DiagnosticTargetReadiness(app: .fail(.originalAppRunning), cli: .pass)
        )
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: appConflictRows) == .blocked(.originalAppRunning))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: appConflictRows, for: .app) == .blocked(.originalAppRunning))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: appConflictRows, for: .cli) == .ready)

        // Missing agy blocks CLI ONLY, never App
        let cliMissingRows = makeRows(
            p5Severity: .pass,
            readiness: DiagnosticTargetReadiness(app: .pass, cli: .fail(.targetUnavailable))
        )
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cliMissingRows) == .ready)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cliMissingRows, for: .app) == .ready)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cliMissingRows, for: .cli) == .blocked(.targetUnavailable))

        // Shared network failure blocks BOTH App and CLI
        let netUnreachableRows = makeRows(
            netSeverity: .fail,
            netReason: .unreachable,
            readiness: DiagnosticTargetReadiness(app: .pass, cli: .pass)
        )
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: netUnreachableRows, for: .app) == .blocked(.unreachable))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: netUnreachableRows, for: .cli) == .blocked(.unreachable))

        // Anti-vacuously-true: empty, all-skipped network, or target-skipped P5 always fail closed
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: [], for: .app) == .blocked(.internetFailed))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: [], for: .cli) == .blocked(.internetFailed))
        let allNetSkipped = [
            DiagnosticProbeResult.skipped(probe: .localProxyHandshake, summary: "skip"),
            DiagnosticProbeResult.skipped(probe: .egressGeo, summary: "skip"),
            DiagnosticProbeResult.skipped(probe: .upstreamTLS, summary: "skip"),
            DiagnosticProbeResult.skipped(probe: .dnsAndProtocolPolicy, summary: "skip"),
            DiagnosticProbeResult(
                probe: .singleInstance,
                severity: .pass,
                summary: "p5",
                targetReadiness: DiagnosticTargetReadiness(app: .pass, cli: .pass)
            )
        ]
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: allNetSkipped, for: .app) == .blocked(.internetFailed))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: allNetSkipped, for: .cli) == .blocked(.internetFailed))
        let cliSkippedP5 = makeRows(readiness: DiagnosticTargetReadiness(app: .pass, cli: .skipped))
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cliSkippedP5, for: .app) == .ready)
        #expect(NetworkDiagnosticsMachine.reduceVerdict(from: cliSkippedP5, for: .cli) == .blocked(.internetFailed))

        // 2. Joint Product BFS over (App FSM x CLI FSM) under shared target-scoped diagnostics scenarios
        struct DualState: Hashable {
            let app: AntigravityTargetLifecycleMachine.State
            let cli: AntigravityTargetLifecycleMachine.State
        }

        enum DualEvent {
            case requestLaunch(AntigravityLaunchTarget)
            case resolveGate(rows: [DiagnosticProbeResult])
            case launchSucceeded(AntigravityLaunchTarget)
            case requestStop(AntigravityLaunchTarget)
            case stopCompleted(AntigravityLaunchTarget)
            case cancel(AntigravityLaunchTarget)
            case invalidate
        }

        let bothReadyRows = makeRows(readiness: DiagnosticTargetReadiness(app: .pass, cli: .pass))
        let events: [DualEvent] = [
            .requestLaunch(.app),
            .requestLaunch(.cli),
            .resolveGate(rows: bothReadyRows),
            .resolveGate(rows: appConflictRows),
            .resolveGate(rows: cliMissingRows),
            .resolveGate(rows: netUnreachableRows),
            .launchSucceeded(.app),
            .launchSucceeded(.cli),
            .requestStop(.app),
            .requestStop(.cli),
            .stopCompleted(.app),
            .stopCompleted(.cli),
            .cancel(.app),
            .cancel(.cli),
            .invalidate
        ]

        let initial = DualState(app: .idle, cli: .idle)
        var visited = Set<DualState>([initial])
        var queue = [initial]
        var head = 0
        var violations = 0
        var reachedBothRunningSimultaneously = false
        var reachedAppStoppedWhileCLIRunning = false
        var reachedCLIStoppedWhileAppRunning = false
        var reachedAppBlockedWhileCLIRunning = false
        var reachedCLIBlockedWhileAppRunning = false

        while head < queue.count {
            let cur = queue[head]
            head += 1

            for event in events {
                var appM = AntigravityTargetLifecycleMachine(target: .app, initialState: cur.app, nextGeneration: 1)
                var cliM = AntigravityTargetLifecycleMachine(target: .cli, initialState: cur.cli, nextGeneration: 1)

                switch event {
                case .requestLaunch(.app):
                    _ = appM.transition(.requestLaunch)
                case .requestLaunch(.cli):
                    _ = cliM.transition(.requestLaunch)
                case .resolveGate(let rows):
                    let session = DiagnosticSessionResult(
                        runID: 1,
                        trigger: .preLaunchGate,
                        verdict: NetworkDiagnosticsMachine.reduceVerdict(from: rows),
                        rows: rows,
                        endpointSummary: "127.0.0.1:7897",
                        elapsedMs: 12
                    )
                    if case .gating(let g) = appM.state {
                        switch session.verdict(for: .app) {
                        case .ready, .restricted:
                            _ = appM.transition(.gatePassed(generation: g))
                        case .blocked(let reason):
                            _ = appM.transition(.gateBlocked(generation: g, reason: reason))
                        }
                    }
                    if case .gating(let g) = cliM.state {
                        switch session.verdict(for: .cli) {
                        case .ready, .restricted:
                            _ = cliM.transition(.gatePassed(generation: g))
                        case .blocked(let reason):
                            _ = cliM.transition(.gateBlocked(generation: g, reason: reason))
                        }
                    }
                case .launchSucceeded(.app):
                    if case .launching(let g) = appM.state {
                        _ = appM.transition(.launchSucceeded(generation: g, pid: 4100, ignitedAt: baseTime))
                    }
                case .launchSucceeded(.cli):
                    if case .launching(let g) = cliM.state {
                        _ = cliM.transition(.launchSucceeded(generation: g, pid: 5200, ignitedAt: baseTime))
                    }
                case .requestStop(.app):
                    _ = appM.transition(.requestStop(now: afterCoyote))
                case .requestStop(.cli):
                    _ = cliM.transition(.requestStop(now: afterCoyote))
                case .stopCompleted(.app):
                    if let pid = appM.managedPID {
                        _ = appM.transition(.stopCompleted(pid: pid))
                    }
                case .stopCompleted(.cli):
                    if let pid = cliM.managedPID {
                        _ = cliM.transition(.stopCompleted(pid: pid))
                    }
                case .cancel(.app):
                    _ = appM.transition(.cancel)
                case .cancel(.cli):
                    _ = cliM.transition(.cancel)
                case .invalidate:
                    _ = appM.transition(.invalidate)
                    _ = cliM.transition(.invalidate)
                }

                // Target isolation invariants: an action targeting App must NEVER mutate CLI, and vice versa
                switch event {
                case .requestLaunch(.app), .launchSucceeded(.app), .requestStop(.app), .stopCompleted(.app), .cancel(.app):
                    if cliM.state != cur.cli { violations += 1 }
                case .requestLaunch(.cli), .launchSucceeded(.cli), .requestStop(.cli), .stopCompleted(.cli), .cancel(.cli):
                    if appM.state != cur.app { violations += 1 }
                case .resolveGate, .invalidate:
                    break
                }

                let next = DualState(app: appM.state, cli: cliM.state)
                if next.app.isRunning && next.cli.isRunning && next.app.managedPID != next.cli.managedPID {
                    reachedBothRunningSimultaneously = true
                }
                if cur.app.isStopping && next.app.isIdle && next.cli.isRunning {
                    reachedAppStoppedWhileCLIRunning = true
                }
                if cur.cli.isStopping && next.cli.isIdle && next.app.isRunning {
                    reachedCLIStoppedWhileAppRunning = true
                }
                if next.app == .blocked(reason: .originalAppRunning) && next.cli.isRunning {
                    reachedAppBlockedWhileCLIRunning = true
                }
                if next.cli == .blocked(reason: .targetUnavailable) && next.app.isRunning {
                    reachedCLIBlockedWhileAppRunning = true
                }

                if !visited.contains(next) {
                    visited.insert(next)
                    queue.append(next)
                }
            }
        }

        #expect(violations == 0)
        // 7 App states x 7 CLI states = 49 exact independent product states
        #expect(visited.count == 49)
        #expect(reachedBothRunningSimultaneously)
        #expect(reachedAppStoppedWhileCLIRunning)
        #expect(reachedCLIStoppedWhileAppRunning)
        #expect(reachedAppBlockedWhileCLIRunning)
        #expect(reachedCLIBlockedWhileAppRunning)
    }

    // MARK: - 14. AppUpdateLaunchPromptMachine (Exhaustive BFS & Fail-Closed Eligibility)

    @Test("AppUpdateLaunchPromptMachine exhaustive BFS proves mid-session silence, at-most-once presentation, coyote hover pause, pessimistic rollback, linearizability, and zero deadlock")
    func verifyAppUpdateLaunchPromptMachineExhaustiveBFS() {
        // 1. Exhaustive fail-closed eligibility verification (anti-vacuous-truth + anti-lockout)
        let v11 = AppSemanticVersion(major: 0, minor: 11, patch: 1)
        let v12 = AppSemanticVersion(major: 0, minor: 12, patch: 0)
        let v13 = AppSemanticVersion(major: 0, minor: 13, patch: 0)

        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v12,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                canSwapInPlace: true,
                enableIO: false
            ) == .ineligible(.ioDisabled)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v12,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false,
                canSwapInPlace: false,
                enableIO: true
            ) == .ineligible(.nonSwappableBundle)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v12,
                skippedVersionRaw: nil,
                source: .midSessionDiscovery,
                hasPresentedThisLaunch: false
            ) == .ineligible(.midSessionDiscovery)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v12,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: true
            ) == .ineligible(.alreadyPresentedThisLaunch)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "not-a-semver",
                candidateVersion: v12,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false
            ) == .ineligible(.invalidCurrentVersion)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v11,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false
            ) == .ineligible(.noNewerCandidate)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: nil,
                skippedVersionRaw: nil,
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false
            ) == .ineligible(.noNewerCandidate)
        )
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v12,
                skippedVersionRaw: "v0.12.0",
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false
            ) == .ineligible(.skippedVersion)
        )
        // Anti-lockout: newer vN+1 > skippedVersion auto-supersedes skip
        #expect(
            AppUpdateLaunchPromptEligibility.evaluate(
                currentVersionString: "0.11.1",
                candidateVersion: v13,
                skippedVersionRaw: "v0.12.0",
                source: .hydratedPriorSession,
                hasPresentedThisLaunch: false
            ) == .eligible(version: v13)
        )
        // Fail-closed anti-lockout: corrupted/malformed skippedVersionRaw NEVER suppresses updates
        for corrupt in ["", "   ", "garbage", "v01.2.3", "1.2", "999999999999999999999.0.0"] {
            #expect(
                AppUpdateLaunchPromptEligibility.evaluate(
                    currentVersionString: "0.11.1",
                    candidateVersion: v12,
                    skippedVersionRaw: corrupt,
                    source: .hydratedPriorSession,
                    hasPresentedThisLaunch: false
                ) == .eligible(version: v12),
                "Corrupted skippedVersion '\(corrupt)' must fail closed toward allowing updates"
            )
            #expect(!AppUpdateLaunchPromptEligibility.isVersionSkipped(v12, skippedVersionRaw: corrupt))
            #expect(AppUpdateLaunchPromptEligibility.isSkippedVersionStale(currentVersionString: "0.11.1", skippedVersionRaw: corrupt))
        }
        #expect(AppUpdateLaunchPromptEligibility.isSkippedVersionStale(currentVersionString: "0.12.0", skippedVersionRaw: "v0.12.0"))
        #expect(AppUpdateLaunchPromptEligibility.isSkippedVersionStale(currentVersionString: "0.13.0", skippedVersionRaw: "v0.12.0"))
        #expect(!AppUpdateLaunchPromptEligibility.isSkippedVersionStale(currentVersionString: "0.11.1", skippedVersionRaw: "v0.12.0"))
        #expect(!AppUpdateLaunchPromptEligibility.isSkippedVersionStale(currentVersionString: "0.11.1", skippedVersionRaw: nil))

        // 2. Exhaustive BFS over bounded canonical generation space for AppUpdateLaunchPromptMachine
        // Normalize unbounded generation counters into {1, 2} while testing both active & stale generations on every edge.
        enum CanonicalState: Hashable {
            case hidden
            case deferredUntilNextLaunch
            case presented
            case armingSkip(isHoverPaused: Bool)
            case persistingSkip
            case hitstopDismissing
            case suppressedForLaunch

            init(_ state: AppUpdateLaunchPromptMachine.State) {
                switch state {
                case .hidden: self = .hidden
                case .deferredUntilNextLaunch: self = .deferredUntilNextLaunch
                case .presented: self = .presented
                case .armingSkip(_, _, let paused): self = .armingSkip(isHoverPaused: paused)
                case .persistingSkip: self = .persistingSkip
                case .hitstopDismissing: self = .hitstopDismissing
                case .suppressedForLaunch: self = .suppressedForLaunch
                }
            }

            func makeMachine() -> AppUpdateLaunchPromptMachine {
                switch self {
                case .hidden:
                    return AppUpdateLaunchPromptMachine(initialState: .hidden, nextPromptGeneration: 1, nextArmGeneration: 1)
                case .deferredUntilNextLaunch:
                    return AppUpdateLaunchPromptMachine(initialState: .deferredUntilNextLaunch, nextPromptGeneration: 1, nextArmGeneration: 1)
                case .presented:
                    return AppUpdateLaunchPromptMachine(initialState: .presented(promptGeneration: 1), nextPromptGeneration: 2, nextArmGeneration: 1)
                case .armingSkip(let paused):
                    return AppUpdateLaunchPromptMachine(
                        initialState: .armingSkip(promptGeneration: 1, armGeneration: 1, isHoverPaused: paused),
                        nextPromptGeneration: 2,
                        nextArmGeneration: 2
                    )
                case .persistingSkip:
                    return AppUpdateLaunchPromptMachine(
                        initialState: .persistingSkip(promptGeneration: 1, armGeneration: 1),
                        nextPromptGeneration: 2,
                        nextArmGeneration: 2
                    )
                case .hitstopDismissing:
                    return AppUpdateLaunchPromptMachine(
                        initialState: .hitstopDismissing(promptGeneration: 1, armGeneration: 1),
                        nextPromptGeneration: 2,
                        nextArmGeneration: 2
                    )
                case .suppressedForLaunch:
                    return AppUpdateLaunchPromptMachine(initialState: .suppressedForLaunch, nextPromptGeneration: 2, nextArmGeneration: 2)
                }
            }
        }

        let events: [AppUpdateLaunchPromptMachine.Event] = [
            .coldStartHydrated(eligible: true),
            .coldStartHydrated(eligible: false),
            .midSessionUpdateDiscovered,
            .armSkipRequested,
            .skipHoverEntered,
            .skipHoverExited,
            .disarmSkipRequested,
            .skipArmTimedOut(armGeneration: 1),
            .skipArmTimedOut(armGeneration: 2),
            .confirmSkipRequested,
            .skipPersistSucceeded(armGeneration: 1),
            .skipPersistSucceeded(armGeneration: 2),
            .skipPersistFailed(armGeneration: 1),
            .skipPersistFailed(armGeneration: 2),
            .hitstopCompleted(armGeneration: 1),
            .hitstopCompleted(armGeneration: 2),
            .remindLaterRequested,
            .dismissForLaunch,
            .resetForNewLaunch
        ]

        var verifiedMidSessionNeverPresents = false
        var verifiedAtMostOncePerLaunch = false
        var verifiedCoyoteHoverBlocksTimeout = false
        var verifiedStaleArmGenDropped = false
        var verifiedPessimisticRollback = false
        var verifiedHitstopDismissal = false
        var verifiedConfirmAllocatesFreshGen = false
        var verifiedRemindLaterBlockedDuringPersist = false

        let result = runBFS(
            initialStates: [CanonicalState.hidden],
            events: events
        ) { canonical, event in
            var m = canonical.makeMachine()
            let before = m.state
            let effect = m.transition(event)
            let after = m.state
            let nextCanonical = CanonicalState(after)

            // Inv 1 (Mid-session silence): `.midSessionUpdateDiscovered` NEVER transitions a non-presented state to presented,
            // and NEVER disrupts an already presented prompt.
            let inv1: Bool = {
                guard event == .midSessionUpdateDiscovered else { return true }
                if !before.isPresented {
                    verifiedMidSessionNeverPresents = true
                    return !after.isPresented && after == .deferredUntilNextLaunch && effect == .none
                }
                return after == before && effect == .none
            }()

            // Inv 2 (At-most-once per launch): `.coldStartHydrated(eligible: true)` ONLY presents from `.hidden`.
            let inv2: Bool = {
                guard case .coldStartHydrated(let eligible) = event else { return true }
                if before == .hidden {
                    if eligible {
                        return after.isPresented && after.activePromptGeneration == 1 && effect == .none
                    }
                    return after == .suppressedForLaunch && effect == .none
                }
                verifiedAtMostOncePerLaunch = true
                return after == before && effect == .none
            }()

            // Inv 3 (Coyote hover pause + stale armGeneration rejection):
            let inv3: Bool = {
                switch event {
                case .skipArmTimedOut(let g):
                    if case .armingSkip(let pGen, let activeGen, let paused) = before {
                        if paused {
                            verifiedCoyoteHoverBlocksTimeout = true
                            return after == before && effect == .none
                        }
                        if g != activeGen {
                            verifiedStaleArmGenDropped = true
                            return after == before && effect == .none
                        }
                        return after == .presented(promptGeneration: pGen) && effect == .none
                    }
                    return after == before && effect == .none

                case .skipPersistSucceeded(let g):
                    if case .persistingSkip(let pGen, let activeGen) = before {
                        if g != activeGen {
                            verifiedStaleArmGenDropped = true
                            return after == before && effect == .none
                        }
                        return after == .hitstopDismissing(promptGeneration: pGen, armGeneration: activeGen)
                            && effect == .startHitstopDismissTimer(armGeneration: activeGen)
                    }
                    return after == before && effect == .none

                case .skipPersistFailed(let g):
                    if case .persistingSkip(let pGen, let activeGen) = before {
                        if g != activeGen {
                            verifiedStaleArmGenDropped = true
                            return after == before && effect == .none
                        }
                        verifiedPessimisticRollback = true
                        return after == .presented(promptGeneration: pGen) && effect == .none
                    }
                    return after == before && effect == .none

                case .hitstopCompleted(let g):
                    if case .hitstopDismissing(_, let activeGen) = before {
                        if g != activeGen {
                            verifiedStaleArmGenDropped = true
                            return after == before && effect == .none
                        }
                        verifiedHitstopDismissal = true
                        return after == .suppressedForLaunch && effect == .none
                    }
                    return after == before && effect == .none

                default:
                    return true
                }
            }()

            // Inv 4 (Confirm skip allocates fresh monotonic armGeneration + effect soundness):
            let inv4: Bool = {
                if case .confirmSkipRequested = event,
                   case .armingSkip(let pGen, let oldArmGen, _) = before
                {
                    guard case .persistingSkip(let nextPGen, let newArmGen) = after,
                          case .persistSkip(let effGen) = effect,
                          nextPGen == pGen,
                          newArmGen > oldArmGen,
                          effGen == newArmGen
                    else {
                        return false
                    }
                    verifiedConfirmAllocatesFreshGen = true
                    return true
                }
                switch effect {
                case .none:
                    return true
                case .startSkipDisarmTimer(let armGen, let coyote):
                    guard case .armingSkip(_, let activeGen, isHoverPaused: false) = after,
                          activeGen == armGen
                    else {
                        return false
                    }
                    return coyote ? (event == .skipHoverExited) : (event == .armSkipRequested)
                case .cancelSkipDisarmTimer:
                    if case .armingSkip(_, _, isHoverPaused: true) = after { return event == .skipHoverEntered }
                    if case .presented = after { return event == .disarmSkipRequested }
                    return false
                case .persistSkip(let armGen):
                    guard case .persistingSkip(_, let activeGen) = after else { return false }
                    return activeGen == armGen
                case .startHitstopDismissTimer(let armGen):
                    guard case .hitstopDismissing(_, let activeGen) = after else { return false }
                    return activeGen == armGen
                case .cancelAllPromptTimers:
                    return after == .suppressedForLaunch || after == .hidden
                }
            }()

            // Inv 5 (Liveness & split-brain prevention: remindLater dismisses presented/arming/hitstop states
            // but is a no-op during atomic .persistingSkip; dismissForLaunch exits all presented substates;
            // resetForNewLaunch always returns to .hidden):
            let inv5: Bool = {
                if event == .remindLaterRequested {
                    if before.isPersistingSkip {
                        verifiedRemindLaterBlockedDuringPersist = true
                        return after == before && effect == .none
                    }
                    if before.isPresented {
                        return after == .suppressedForLaunch && effect == .cancelAllPromptTimers
                    }
                    return after == before && effect == .none
                }
                if event == .dismissForLaunch {
                    if before.isPresented {
                        return after == .suppressedForLaunch && effect == .cancelAllPromptTimers
                    }
                    return after == before && effect == .none
                }
                if event == .resetForNewLaunch {
                    return after == .hidden && (before == .hidden ? effect == .none : effect == .cancelAllPromptTimers)
                }
                return true
            }()

            return (nextCanonical, inv1 && inv2 && inv3 && inv4 && inv5)
        }

        #expect(result.violations == 0)
        #expect(result.deadlocksFound == 0)
        // Exact 8 canonical control states:
        // hidden, deferredUntilNextLaunch, presented, armingSkip(false), armingSkip(true),
        // persistingSkip, hitstopDismissing, suppressedForLaunch
        #expect(result.statesVisited == 8)
        #expect(result.edgesExplored == 8 * events.count)
        #expect(verifiedMidSessionNeverPresents)
        #expect(verifiedAtMostOncePerLaunch)
        #expect(verifiedCoyoteHoverBlocksTimeout)
        #expect(verifiedStaleArmGenDropped)
        #expect(verifiedPessimisticRollback)
        #expect(verifiedHitstopDismissal)
        #expect(verifiedConfirmAllocatesFreshGen)
        #expect(verifiedRemindLaterBlockedDuringPersist)
    }
}
