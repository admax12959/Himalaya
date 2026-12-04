import Testing
import HimalayaCore

@Suite("Exhaustive BFS Model Checker (7 Formal State Machines)")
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
        // 1 idle + 1 checkingConflict + 2 runningDiagnostics(runID: 1,2) + 2 readyToExec(direct/gated) + 8 blocked = 14 states
        #expect(result.statesVisited == 14)
        // 14 states x 26 events = 364 edges
        #expect(result.edgesExplored == 364)

        // Explicit 100% LaunchBlockReason.allCases reachability proof (all 8 cases)
        #expect(LaunchBlockReason.allCases.count == 8)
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

        // All 9 projected verdicts (ready, restricted, and all 7 non-cancelled block reasons) must be reached
        let expectedVerdicts: Set<DiagnosticVerdict> = [
            .ready,
            .restricted,
            .blocked(.unreachable),
            .blocked(.httpOnlyPort),
            .blocked(.authRequired),
            .blocked(.egressBlocked),
            .blocked(.internetFailed),
            .blocked(.policyViolation),
            .blocked(.originalAppRunning)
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
}
