import Foundation
import HimalayaCore
import Testing

@Suite("Usage P1/P2 UI Explicit FSM Exhaustive BFS Model Checks")
struct UsageUIFSMFormalTests {

    // MARK: - 1. UsageNavigationMachine Exhaustive BFS

    @Test("BFS 1: UsageNavigationMachine proves deadlock freedom, reachability, mutual exclusion, and zero-dangling reconciliation")
    func verifyUsageNavigationMachineExhaustiveBFS() {
        let k1 = TurnKey(conversationID: "s1", stepIndex: 1)
        let k2 = TurnKey(conversationID: "s2", stepIndex: 1)

        let initial = UsageNavigationMachine()
        var visited: Set<UsageNavigationMachine> = [initial]
        var queue: [UsageNavigationMachine] = [initial]
        var adjacency: [UsageNavigationMachine: Set<UsageNavigationMachine>] = [:]

        let events: [UsageNavigationMachine.Event] = [
            .selectTab(.overview),
            .selectTab(.sessions),
            .selectTab(.requests),
            .selectAttributionLens(.workspaces),
            .selectAttributionLens(.models),
            .selectAttributionLens(.effortTiers),
            .selectAttributionLens(.clientSurfaces),
            .selectActivityViewMode(.weekdayHour),
            .selectActivityViewMode(.calendar24Weeks),
            .drillIntoWorkspace(id: "ws1", displayName: "Himalaya"),
            .drillIntoWorkspace(id: "ws2", displayName: "ColabFleet"),
            .clearWorkspaceFilter,
            .selectSessionSort(.costDescending),
            .selectSessionSort(.recentDescending),
            .toggleSessionExpanded(rootConversationID: "s1"),
            .pushSessionDetail(rootConversationID: "s1"),
            .pushRequestDetail(turnKey: k1),
            .popDetail,
            .openInspection(.session(rootConversationID: "s1")),
            .openInspection(.request(turnKey: k1)),
            .dismissInspection,
            .reconcileSnapshot(
                validWorkspaceIDs: ["ws1"],
                validSessionIDs: ["s1"],
                validRequestKeys: [k1],
                validDetailActorIDs: ["s1", "a1"],
                validDetailStepIDs: ["st1"],
                workspaceDisplayNames: ["ws1": "Himalaya"]
            ),
            .reconcileSnapshot(
                validWorkspaceIDs: [],
                validSessionIDs: [],
                validRequestKeys: [],
                validDetailActorIDs: [],
                validDetailStepIDs: [],
                workspaceDisplayNames: [:]
            ),
            .reconcileSnapshot(
                validWorkspaceIDs: ["ws2"],
                validSessionIDs: ["s2"],
                validRequestKeys: [k2],
                validDetailActorIDs: ["s2"],
                validDetailStepIDs: ["st2"],
                workspaceDisplayNames: ["ws2": "ColabFleet"]
            )
        ]

        var edges = 0
        var violations = 0
        var reconcileEmptyChecks = 0
        var drillDownChecks = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            var outgoing: Set<UsageNavigationMachine> = []
            for event in events {
                let next = UsageNavigationMachine.next(from: state, on: event)
                edges += 1
                outgoing.insert(next)

                // Invariant A: drillIntoWorkspace always enters .sessions with matching workspaceFilter
                if case .drillIntoWorkspace(let id, let name) = event {
                    drillDownChecks += 1
                    if next.activeTab != .sessions || next.workspaceFilter != .workspace(id: id, displayName: name) {
                        violations += 1
                    }
                }

                // Invariant B: openInspection enforces strict mutual exclusion (only one variant active)
                if case .openInspection(let target) = event {
                    if next.inspectionTarget != target {
                        violations += 1
                    }
                    switch target {
                    case .session(let sid):
                        if next.inspectionTarget?.sessionID != sid || next.inspectionTarget?.requestKey != nil {
                            violations += 1
                        }
                    case .request(let key):
                        if next.inspectionTarget?.requestKey != key || next.inspectionTarget?.sessionID != nil {
                            violations += 1
                        }
                    }
                }

                // Invariant C: dismissInspection always clears inspectionTarget
                if case .dismissInspection = event, next.inspectionTarget != nil {
                    violations += 1
                }

                // Invariant D: reconcileSnapshot NEVER leaves dangling filter, dangling detail route, or dangling expansion
                if case .reconcileSnapshot(let validWS, let validSessions, let validReqs, let validActors, let validSteps, _) = event {
                    if validWS.isEmpty && validSessions.isEmpty && validReqs.isEmpty {
                        reconcileEmptyChecks += 1
                    }
                    if case .workspace(let wsID, _) = next.workspaceFilter, !validWS.contains(wsID) {
                        violations += 1
                    }
                    switch next.detailRoute {
                    case .root:
                        break
                    case .sessionDetail(let sid, _, let actorID, _, let stepID):
                        if !validSessions.contains(sid) {
                            violations += 1
                        }
                        if let actorID, !validActors.contains(actorID) {
                            violations += 1
                        }
                        if let stepID, !validSteps.contains(stepID) {
                            violations += 1
                        }
                    case .requestDetail(let key, _):
                        if !validReqs.contains(key) {
                            violations += 1
                        }
                    }
                    if !next.expandedSessionIDs.isSubset(of: validSessions) {
                        violations += 1
                    }
                }

                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }

            if outgoing.isEmpty {
                violations += 1
            }
            adjacency[state] = outgoing
        }

        // Liveness check: reverse BFS from clean baseline state proves every reachable state can return to baseline
        var reverseAdj: [UsageNavigationMachine: Set<UsageNavigationMachine>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        var canReachInitial: Set<UsageNavigationMachine> = [initial]
        var revQueue: [UsageNavigationMachine] = [initial]
        var revCursor = 0
        while revCursor < revQueue.count {
            let cur = revQueue[revCursor]
            revCursor += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachInitial.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(visited.count >= 100, "Anti-vacuous-truth guard: expected rich reachable state space (got \(visited.count))")
        #expect(edges > 1_000)
        #expect(drillDownChecks > 0)
        #expect(reconcileEmptyChecks > 0)
        #expect(violations == 0, "UsageNavigationMachine violated \(violations) invariants")
        #expect(canReachInitial.count == visited.count, "Every reachable navigation state must have a liveness path back to initial")
    }

    @Test("BFS 1b: UsageNavigationMachine in-page push/pop detail route proves returnTab restoration, single-row top-step expansion, actor filter clearing, and zero-dangling reconciliation")
    func verifyUsageDetailPushNavigationExhaustiveBFS() {
        let k1 = TurnKey(conversationID: "s1", stepIndex: 1)
        let initial = UsageNavigationMachine()
        var visited: Set<UsageNavigationMachine> = [initial]
        var queue: [UsageNavigationMachine] = [initial]
        var adjacency: [UsageNavigationMachine: Set<UsageNavigationMachine>] = [:]

        let events: [UsageNavigationMachine.Event] = [
            .selectTab(.overview),
            .selectTab(.sessions),
            .selectTab(.requests),
            .pushSessionDetail(rootConversationID: "s1"),
            .pushSessionDetail(rootConversationID: "s2"),
            .pushRequestDetail(turnKey: k1),
            .popDetail,
            .selectDetailActorFilter(nil),
            .selectDetailActorFilter("s1"),
            .selectDetailActorFilter("sub1"),
            .selectDetailTopStepSort(.costDescending),
            .selectDetailTopStepSort(.promptDescending),
            .toggleDetailExpandedStep("st1"),
            .toggleDetailExpandedStep("st2"),
            .reconcileSnapshot(
                validWorkspaceIDs: [],
                validSessionIDs: ["s1"],
                validRequestKeys: [k1],
                validDetailActorIDs: ["s1"],
                validDetailStepIDs: ["st1"],
                workspaceDisplayNames: [:]
            ),
            .reconcileSnapshot(
                validWorkspaceIDs: [],
                validSessionIDs: [],
                validRequestKeys: [],
                validDetailActorIDs: [],
                validDetailStepIDs: [],
                workspaceDisplayNames: [:]
            )
        ]

        var edges = 0
        var violations = 0
        var popReturnChecks = 0
        var singleRowExpandChecks = 0
        var actorChangeClearsStepChecks = 0
        var staleDetailReconcileChecks = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            var outgoing: Set<UsageNavigationMachine> = []
            for event in events {
                let next = UsageNavigationMachine.next(from: state, on: event)
                edges += 1
                outgoing.insert(next)

                // Invariant 1: popDetail always returns to .root and restores returnTab
                if case .popDetail = event {
                    if !next.detailRoute.isRoot {
                        violations += 1
                    }
                    if let expectedReturn = state.detailRoute.returnTab {
                        popReturnChecks += 1
                        if next.activeTab != expectedReturn {
                            violations += 1
                        }
                    }
                }

                // Invariant 2: toggleDetailExpandedStep enforces single-row expansion (toggle same -> nil, different -> new)
                if case .toggleDetailExpandedStep(let stepID) = event {
                    if case .sessionDetail(_, _, _, _, let prevStep) = state.detailRoute {
                        singleRowExpandChecks += 1
                        let expected: String? = (prevStep == stepID) ? nil : stepID
                        if next.detailRoute.expandedStepID != expected {
                            violations += 1
                        }
                    } else if next.detailRoute != state.detailRoute {
                        violations += 1
                    }
                }

                // Invariant 3: changing selectedActorID clears expandedStepID so no hidden row remains expanded
                if case .selectDetailActorFilter(let newActor) = event,
                   case .sessionDetail(_, _, let prevActor, _, _) = state.detailRoute,
                   prevActor != newActor
                {
                    actorChangeClearsStepChecks += 1
                    if next.detailRoute.expandedStepID != nil || next.detailRoute.selectedActorID != newActor {
                        violations += 1
                    }
                }

                // Invariant 4: reconcileSnapshot pops disappearing session/request and restores returnTab,
                // and strips stale selectedActorID / expandedStepID when session remains valid.
                if case .reconcileSnapshot(_, let validSessions, let validReqs, let validActors, let validSteps, _) = event {
                    switch state.detailRoute {
                    case .root:
                        break
                    case .sessionDetail(let sid, let retTab, _, _, _):
                        if !validSessions.contains(sid) {
                            staleDetailReconcileChecks += 1
                            if !next.detailRoute.isRoot || next.activeTab != retTab {
                                violations += 1
                            }
                        } else {
                            if let a = next.detailRoute.selectedActorID, !validActors.contains(a) {
                                violations += 1
                            }
                            if let st = next.detailRoute.expandedStepID, !validSteps.contains(st) {
                                violations += 1
                            }
                        }
                    case .requestDetail(let key, let retTab):
                        if !validReqs.contains(key) {
                            staleDetailReconcileChecks += 1
                            if !next.detailRoute.isRoot || next.activeTab != retTab {
                                violations += 1
                            }
                        }
                    }
                }

                if visited.insert(next).inserted {
                    queue.append(next)
                }
            }

            if outgoing.isEmpty {
                violations += 1
            }
            adjacency[state] = outgoing
        }

        // Reverse-BFS liveness proof from clean initial state
        var reverseAdj: [UsageNavigationMachine: Set<UsageNavigationMachine>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        var canReachInitial: Set<UsageNavigationMachine> = [initial]
        var revQueue: [UsageNavigationMachine] = [initial]
        var revCursor = 0
        while revCursor < revQueue.count {
            let cur = revQueue[revCursor]
            revCursor += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachInitial.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(visited.count == 114, "Anti-vacuous-truth guard: expected exact 3 root + 108 sessionDetail + 3 requestDetail states (got \(visited.count))")
        #expect(edges > 1_500)
        #expect(popReturnChecks > 0)
        #expect(singleRowExpandChecks > 0)
        #expect(actorChangeClearsStepChecks > 0)
        #expect(staleDetailReconcileChecks > 0)
        #expect(violations == 0, "UsageDetailRoute push navigation violated \(violations) invariants")
        #expect(canReachInitial.count == visited.count, "Every reachable detail route state must have a liveness path back to initial")
    }

    // MARK: - 2. UsageScatterInteractionMachine Exhaustive BFS

    private struct ScatterBFSNode: Hashable {
        let hoverPhase: UsageScatterInteractionMachine.HoverPhase
        let selection: UsageScatterInteractionMachine.SelectionState
    }

    @Test("BFS 2: UsageScatterInteractionMachine proves deadlock freedom, liveness to idle, monotonic generation immunity, and zero-dangling reconciliation")
    func verifyUsageScatterInteractionMachineExhaustiveBFS() {
        let initialNode = ScatterBFSNode(hoverPhase: .idle, selection: .none)
        var visited: Set<ScatterBFSNode> = [initialNode]
        var queue: [ScatterBFSNode] = [initialNode]
        var adjacency: [ScatterBFSNode: Set<ScatterBFSNode>] = [:]

        let gens: [UInt64] = [0, 1, 2, 3]
        var edges = 0
        var violations = 0
        var staleTimerChecks = 0
        var matchingTimerChecks = 0
        var steadyHoverNoOpChecks = 0
        var tapOpenChecks = 0
        var reconcileChecks = 0

        var cursor = 0
        while cursor < queue.count {
            let node = queue[cursor]
            cursor += 1

            let activeGen = node.hoverPhase.activeGeneration ?? 0
            // Wrap nextGeneration inside {1, 2, 3} for finite-state exhaustive BFS while preserving strict inequality with activeGen
            let nextGen: UInt64 = activeGen >= 3 ? 1 : (activeGen + 1)

            var events: [UsageScatterInteractionMachine.Event] = [
                .pointerHovered(nearestID: "p1"),
                .pointerHovered(nearestID: "p2"),
                .pointerHovered(nearestID: nil),
                .pointerExited,
                .pointTapped(pointID: "p1"),
                .pointTapped(pointID: "p2"),
                .clearSelection,
                .reconcilePoints(validIDs: ["p1"]),
                .reconcilePoints(validIDs: []),
                .reset
            ]
            for g in gens {
                events.append(.graceTimerFired(generation: g))
            }

            var outgoing: Set<ScatterBFSNode> = []
            for event in events {
                var machine = UsageScatterInteractionMachine(
                    hoverPhase: node.hoverPhase,
                    selection: node.selection,
                    nextGeneration: nextGen
                )
                let effects = machine.transition(event)
                edges += 1

                let nextNode = ScatterBFSNode(hoverPhase: machine.hoverPhase, selection: machine.selection)
                outgoing.insert(nextNode)

                // Invariant A: steady hover on same point is a strict no-op (zero state write churn at 120Hz)
                if case .pointerHovered(let incomingID) = event,
                   let id = incomingID,
                   case .hovering(let currentID, _) = node.hoverPhase,
                   currentID == id
                {
                    steadyHoverNoOpChecks += 1
                    if nextNode != node || effects != [.none] {
                        violations += 1
                    }
                }

                // Invariant B: monotonic generation immunity for graceTimerFired
                if case .graceTimerFired(let firedGen) = event {
                    if case .leavingGrace(_, let expectedGen) = node.hoverPhase {
                        if firedGen == expectedGen {
                            matchingTimerChecks += 1
                            if machine.hoverPhase != .idle {
                                violations += 1
                            }
                        } else {
                            staleTimerChecks += 1
                            if machine.hoverPhase != node.hoverPhase {
                                violations += 1
                            }
                        }
                    } else if machine.hoverPhase != node.hoverPhase {
                        violations += 1
                    }
                }

                // Invariant C: entering .leavingGrace MUST emit .scheduleGraceTimer(generation:) matching state gen
                if case .leavingGrace(_, let scheduledGen) = machine.hoverPhase,
                   node.hoverPhase != machine.hoverPhase
                {
                    if !effects.contains(.scheduleGraceTimer(generation: scheduledGen)) {
                        violations += 1
                    }
                }

                // Invariant D: re-entering from .leavingGrace MUST cancel the pending grace timer
                if case .leavingGrace = node.hoverPhase,
                   case .hovering = machine.hoverPhase
                {
                    if !effects.contains(.cancelGraceTimer) {
                        violations += 1
                    }
                }

                // Invariant E: pointTapped ALWAYS sets selection and emits .openTarget(pointID)
                if case .pointTapped(let id) = event {
                    tapOpenChecks += 1
                    if machine.selection != .selected(pointID: id) || !effects.contains(.openTarget(pointID: id)) {
                        violations += 1
                    }
                }

                // Invariant F: reconcilePoints NEVER retains dangling hovered or selected IDs
                if case .reconcilePoints(let validIDs) = event {
                    reconcileChecks += 1
                    if let hID = machine.hoveredPointID, !validIDs.contains(hID) {
                        violations += 1
                    }
                    if let sID = machine.selectedPointID, !validIDs.contains(sID) {
                        violations += 1
                    }
                }

                if visited.insert(nextNode).inserted {
                    queue.append(nextNode)
                }
            }

            if outgoing.isEmpty {
                violations += 1
            }
            adjacency[node] = outgoing
        }

        // Liveness: reverse BFS proves EVERY reachable state can reach clean idle+none state
        var reverseAdj: [ScatterBFSNode: Set<ScatterBFSNode>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        var canReachIdle: Set<ScatterBFSNode> = [initialNode]
        var revQueue: [ScatterBFSNode] = [initialNode]
        var revCursor = 0
        while revCursor < revQueue.count {
            let cur = revQueue[revCursor]
            revCursor += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachIdle.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(visited.count >= 25, "Anti-vacuous-truth guard: expected complete hover x selection state space (got \(visited.count))")
        #expect(edges > 300)
        #expect(staleTimerChecks > 0)
        #expect(matchingTimerChecks > 0)
        #expect(steadyHoverNoOpChecks > 0)
        #expect(tapOpenChecks > 0)
        #expect(reconcileChecks > 0)
        #expect(violations == 0, "UsageScatterInteractionMachine violated \(violations) invariants")
        #expect(canReachIdle.count == visited.count, "Every reachable scatter state must have a liveness path to idle")
    }

    // MARK: - 3. Hysteresis Responsive Layout FSMs Exhaustive BFS

    @Test("BFS 3: UsageTabToolbarLayoutMachine, UsageFinOpsLedgerLayoutMachine, and UsageCompactRowLayoutMachine prove hysteresis deadband immunity and fail-safe unmeasured defaults")
    func verifyResponsiveHysteresisLayoutMachinesBFS() {
        // 1. Fail-safe unmeasured default for 3-tab toolbar prevents 640px minWidth deadlock
        #expect(UsageTabToolbarLayoutMachine.unmeasured.isTwoRows == true)

        func auditHysteresis<S: Hashable>(
            initial: S,
            compactState: S,
            regularState: S,
            breakpoint: Double,
            halfBand: Double,
            step: (S, Double) -> S
        ) {
            let widths: [Double] = [
                -10, 0, .nan, .infinity,
                breakpoint - 40,
                breakpoint - halfBand - 1,
                breakpoint - halfBand,
                breakpoint - 1,
                breakpoint,
                breakpoint + 1,
                breakpoint + halfBand - 0.5,
                breakpoint + halfBand,
                breakpoint + halfBand + 1,
                breakpoint + 40
            ]

            var visited: Set<S> = [initial]
            var queue: [S] = [initial]
            var cursor = 0
            var deadbandChecks = 0

            while cursor < queue.count {
                let state = queue[cursor]
                cursor += 1

                for w in widths {
                    let next = step(state, w)
                    // Invalid widths are strict no-ops
                    if !w.isFinite || w <= 0 {
                        #expect(next == state, "Invalid width \(w) must be a pure no-op")
                    }
                    // Strict deadband immunity against 1px boundary jitter
                    if state == regularState && w.isFinite && w >= (breakpoint - halfBand) {
                        deadbandChecks += 1
                        #expect(next == regularState, "Regular state must not flap inside hysteresis band at width \(w)")
                    }
                    if state == compactState && w.isFinite && w > 0 && w < (breakpoint + halfBand) {
                        deadbandChecks += 1
                        #expect(next == compactState, "Compact state must not flap inside hysteresis band at width \(w)")
                    }
                    if visited.insert(next).inserted {
                        queue.append(next)
                    }
                }
            }

            #expect(visited.count == 3, "All 3 layout phases (.unmeasured, compact, regular) must be reachable")
            #expect(deadbandChecks >= 10)
            // Symmetric expand/collapse liveness
            #expect(step(compactState, breakpoint + halfBand + 1) == regularState)
            #expect(step(regularState, breakpoint - halfBand - 1) == compactState)
        }

        auditHysteresis(
            initial: UsageTabToolbarLayoutMachine.unmeasured,
            compactState: .twoRows,
            regularState: .singleRow,
            breakpoint: UsageTabToolbarLayoutMachine.breakpoint,
            halfBand: UsageTabToolbarLayoutMachine.hysteresisHalfBand,
            step: UsageTabToolbarLayoutMachine.next(from:width:)
        )

        auditHysteresis(
            initial: UsageFinOpsLedgerLayoutMachine.unmeasured,
            compactState: .stacked,
            regularState: .inline,
            breakpoint: UsageFinOpsLedgerLayoutMachine.breakpoint,
            halfBand: UsageFinOpsLedgerLayoutMachine.hysteresisHalfBand,
            step: UsageFinOpsLedgerLayoutMachine.next(from:width:)
        )

        auditHysteresis(
            initial: UsageCompactRowLayoutMachine.unmeasured,
            compactState: .compact,
            regularState: .regular,
            breakpoint: UsageCompactRowLayoutMachine.breakpoint,
            halfBand: UsageCompactRowLayoutMachine.hysteresisHalfBand,
            step: UsageCompactRowLayoutMachine.next(from:width:)
        )

        auditHysteresis(
            initial: UsageCostAnatomyLegendLayoutMachine.unmeasured,
            compactState: .twoByTwo,
            regularState: .fourColumns,
            breakpoint: UsageCostAnatomyLegendLayoutMachine.breakpoint,
            halfBand: UsageCostAnatomyLegendLayoutMachine.hysteresisHalfBand,
            step: UsageCostAnatomyLegendLayoutMachine.next(from:width:)
        )

        auditHysteresis(
            initial: UsageHeroGridLayoutMachine.unmeasured,
            compactState: .twoByTwo,
            regularState: .fourColumns,
            breakpoint: UsageHeroGridLayoutMachine.breakpoint,
            halfBand: UsageHeroGridLayoutMachine.hysteresisHalfBand,
            step: UsageHeroGridLayoutMachine.next(from:width:)
        )

        auditHysteresis(
            initial: UsageControlBarLayoutMachine.unmeasured,
            compactState: .twoRows,
            regularState: .singleRow,
            breakpoint: UsageControlBarLayoutMachine.breakpoint,
            halfBand: UsageControlBarLayoutMachine.hysteresisHalfBand,
            step: UsageControlBarLayoutMachine.next(from:width:)
        )
    }

    // MARK: - 4. UsageExportMachine Exhaustive BFS (P2 Structured Export FSM)

    private struct ExportBFSNode: Hashable {
        let phase: UsageExportMachine.Phase
        let nextGeneration: UInt64
    }

    @Test("BFS 4: UsageExportMachine proves single-flight concurrency guard, deadlock freedom, liveness to idle, and monotonic generation immunity")
    func verifyUsageExportMachineExhaustiveBFS() {
        let initial = ExportBFSNode(phase: .idle, nextGeneration: 1)
        var visited: Set<ExportBFSNode> = [initial]
        var queue: [ExportBFSNode] = [initial]
        var adjacency: [ExportBFSNode: Set<ExportBFSNode>] = [:]

        let gens: [UInt64] = [0, 1, 2, 3]
        var edges = 0
        var violations = 0
        var singleFlightBlocks = 0
        var staleCompletionIgnores = 0
        var matchingCompletions = 0
        var cancelTransitions = 0

        var cursor = 0
        while cursor < queue.count {
            let node = queue[cursor]
            cursor += 1

            var events: [UsageExportMachine.Event] = [
                .start(scope: .requests, format: .csv),
                .start(scope: .sessions, format: .csv),
                .start(scope: .summary, format: .json),
                .reset
            ]
            for g in gens {
                events.append(.finish(generation: g))
                events.append(.cancel(generation: g))
                events.append(.fail(generation: g))
            }

            var outgoing: Set<ExportBFSNode> = []
            for event in events {
                var machine = UsageExportMachine(phase: node.phase, nextGeneration: node.nextGeneration)
                let effects = machine.transition(event)
                edges += 1
                // Wrap nextGeneration into {1, 2, 3} for finite-state BFS while preserving strict gen progression
                let wrappedNextGen: UInt64 = machine.nextGeneration > 3 ? 1 : machine.nextGeneration
                let nextNode = ExportBFSNode(phase: machine.phase, nextGeneration: wrappedNextGen)
                outgoing.insert(nextNode)

                // Invariant A: Single-flight guard — .start while already .running is a strict no-op
                if case .start = event, case .running = node.phase {
                    singleFlightBlocks += 1
                    if machine.phase != node.phase || effects != [.none] {
                        violations += 1
                    }
                }

                // Invariant B: .start from .idle MUST enter .running and emit matching .beginExport
                if case .start(let scope, let format) = event, case .idle = node.phase {
                    guard case .running(let g, let s, let f) = machine.phase,
                          s == scope,
                          f == format,
                          effects == [.beginExport(generation: g, scope: scope, format: format)] else {
                        violations += 1
                        continue
                    }
                }

                // Invariant C: Monotonic generation immunity for .finish / .fail / .cancel
                switch event {
                case .finish(let g), .fail(let g):
                    if case .running(let expected, _, _) = node.phase {
                        if g == expected {
                            matchingCompletions += 1
                            if machine.phase != .idle || effects != [.none] {
                                violations += 1
                            }
                        } else {
                            staleCompletionIgnores += 1
                            if machine.phase != node.phase || effects != [.none] {
                                violations += 1
                            }
                        }
                    } else if machine.phase != .idle || effects != [.none] {
                        violations += 1
                    }
                case .cancel(let g):
                    if case .running(let expected, _, _) = node.phase {
                        if g == expected {
                            cancelTransitions += 1
                            if machine.phase != .idle || effects != [.cancelActiveExport(generation: expected)] {
                                violations += 1
                            }
                        } else {
                            staleCompletionIgnores += 1
                            if machine.phase != node.phase || effects != [.none] {
                                violations += 1
                            }
                        }
                    } else if machine.phase != .idle || effects != [.none] {
                        violations += 1
                    }
                case .reset:
                    if machine.phase != .idle {
                        violations += 1
                    }
                case .start:
                    break
                }

                if visited.insert(nextNode).inserted {
                    queue.append(nextNode)
                }
            }

            if outgoing.isEmpty {
                violations += 1
            }
            adjacency[node] = outgoing
        }

        // Liveness check: reverse BFS from .idle proves every reachable export state returns cleanly to .idle
        var reverseAdj: [ExportBFSNode: Set<ExportBFSNode>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        let idleStates = visited.filter { $0.phase == .idle }
        var canReachIdle: Set<ExportBFSNode> = idleStates
        var revQueue: [ExportBFSNode] = Array(idleStates)
        var revCursor = 0
        while revCursor < revQueue.count {
            let cur = revQueue[revCursor]
            revCursor += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachIdle.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(visited.count >= 10, "Anti-vacuous-truth guard: expected idle + running(gen x scope/format) states (got \(visited.count))")
        #expect(edges > 100)
        #expect(singleFlightBlocks > 0)
        #expect(staleCompletionIgnores > 0)
        #expect(matchingCompletions > 0)
        #expect(cancelTransitions > 0)
        #expect(violations == 0, "UsageExportMachine violated \(violations) invariants")
        #expect(canReachIdle.count == visited.count, "Every reachable export state must have a liveness path back to .idle")
    }
}
