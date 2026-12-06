import Foundation
import HimalayaCore
import Testing

@Suite("Usage P1/P2 UI Explicit FSM Exhaustive BFS Model Checks")
struct UsageUIFSMFormalTests {

    // MARK: - 1. UsageNavigationMachine Exhaustive BFS

    @Test("BFS 1: UsageNavigationMachine proves deadlock freedom, reachability, orthogonal mutex, cross-window C3 drill, layered Esc, and zero-dangling reconciliation")
    func verifyUsageNavigationMachineExhaustiveBFS() throws {
        let k1 = TurnKey(conversationID: "s1", stepIndex: 1)
        let k2 = TurnKey(conversationID: "s2", stepIndex: 1)
        let customDay1 = try #require(UsageCustomDateRange.singleDay("2026-12-05"))
        let customWindow = UsageTimeWindowSelection.custom(customDay1)
        let dayDrillFilter = UsageHeatmapDrillFilter.calendarDay(dayKey: "2026-12-05")
        let pairDrillFilter = UsageHeatmapDrillFilter.weekdayHourPair(weekday: 0, hourPairStart: 10)

        let initial = UsageNavigationMachine()
        var visited: Set<UsageNavigationMachine> = [initial]
        var queue: [UsageNavigationMachine] = [initial]
        var adjacency: [UsageNavigationMachine: Set<UsageNavigationMachine>] = [:]

        let events: [UsageNavigationMachine.Event] = [
            .selectTab(.overview),
            .selectTab(.sessions),
            .selectTab(.requests),
            .selectTimeWindow(.preset(.days7)),
            .selectTimeWindow(.preset(.all)),
            .selectTimeWindow(customWindow),
            .toggleFocusedBucket("b1"),
            .toggleFocusedBucket("b2"),
            .clearFocusedBucket,
            .drillIntoHeatmapCell(dayDrillFilter, timeWindow: customWindow),
            .drillIntoHeatmapCell(pairDrillFilter, timeWindow: .preset(.all)),
            .drillIntoHeatmapCell(pairDrillFilter, timeWindow: nil),
            .clearHeatmapDrillFilter,
            .returnFromHeatmapDrill,
            .drillIntoWorkspace(id: "ws1", displayName: "Himalaya"),
            .clearWorkspaceFilter,
            .selectRequestDiagnosticFilter(.all),
            .selectRequestDiagnosticFilter(.longContext),
            .drillIntoDiagnosticRequests(.lowCache),
            .selectRequestAttributionFilter(nil),
            .selectRequestAttributionFilter(.modelFamily("gemini")),
            .drillIntoAttributionRequests(.effortTier(.high)),
            .drillIntoAttributionRequests(.clientSurface(.antigravityCLI)),
            .clearTimeWindowScopedFilters,
            .resetAllFilters,
            .handleEscape,
            .handleTabShortcut(1),
            .handleTabShortcut(2),
            .handleTabShortcut(3),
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
                workspaceDisplayNames: ["ws1": "Himalaya"],
                validBucketIDs: ["b1"],
                validHeatmapDrillFilters: [dayDrillFilter],
                validAttributionFilters: [.modelFamily("gemini"), .effortTier(.high)]
            ),
            .reconcileSnapshot(
                validWorkspaceIDs: [],
                validSessionIDs: [],
                validRequestKeys: [],
                validDetailActorIDs: [],
                validDetailStepIDs: [],
                workspaceDisplayNames: [:],
                validBucketIDs: [],
                validHeatmapDrillFilters: [],
                validAttributionFilters: []
            ),
            .reconcileSnapshot(
                validWorkspaceIDs: ["ws2"],
                validSessionIDs: ["s2"],
                validRequestKeys: [k2],
                validDetailActorIDs: ["s2"],
                validDetailStepIDs: ["st2"],
                workspaceDisplayNames: ["ws2": "ColabFleet"],
                validBucketIDs: ["b2"],
                validHeatmapDrillFilters: [pairDrillFilter],
                validAttributionFilters: [.clientSurface(.antigravityCLI)]
            )
        ]

        var edges = 0
        var violations = 0
        var reconcileEmptyChecks = 0
        var drillDownChecks = 0
        var focusClearedHeatmapWitnesses = 0
        var heatmapClearedFocusWitnesses = 0
        var crossWindowDrillWitnesses = 0
        var returnFromHeatmapWitnesses = 0
        var windowSwitchClearedScopedWitnesses = 0
        var resetAllFiltersWitnesses = 0
        var escapePoppedDetailWitnesses = 0
        var escapeClearedRootFilterWitnesses = 0
        var shortcutBlockedInDetailWitnesses = 0
        var shortcutSwitchedTabAtRootWitnesses = 0
        var reconcileClearedFocusWitnesses = 0
        var reconcileClearedHeatmapWitnesses = 0
        var reconcileClearedAttributionWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let state = queue[cursor]
            cursor += 1

            var outgoing: Set<UsageNavigationMachine> = []
            for event in events {
                let next = UsageNavigationMachine.next(from: state, on: event)
                edges += 1
                outgoing.insert(next)

                // Invariant 0 (Global Structural Safety):
                // 1. focusedBucketID and heatmapDrillFilter NEVER coexist
                if next.focusedBucketID != nil && next.heatmapDrillFilter != nil {
                    violations += 1
                }
                // 2. heatmapDrillReturnTab exists IFF heatmapDrillFilter exists
                if (next.heatmapDrillFilter == nil) != (next.heatmapDrillReturnTab == nil) {
                    violations += 1
                }

                // Invariant A: drillIntoWorkspace always enters .sessions with matching workspaceFilter
                if case .drillIntoWorkspace(let id, let name) = event {
                    drillDownChecks += 1
                    if next.activeTab != .sessions || next.workspaceFilter != .workspace(id: id, displayName: name) || !next.detailRoute.isRoot {
                        violations += 1
                    }
                }

                // Invariant A2: toggleFocusedBucket atomically clears heatmapDrillFilter
                if case .toggleFocusedBucket(let bucketID) = event {
                    if state.focusedBucketID == bucketID {
                        if next.focusedBucketID != nil {
                            violations += 1
                        }
                    } else {
                        if state.heatmapDrillFilter != nil {
                            focusClearedHeatmapWitnesses += 1
                        }
                        if next.focusedBucketID != bucketID || next.heatmapDrillFilter != nil {
                            violations += 1
                        }
                    }
                }

                // Invariant A3: drillIntoHeatmapCell (C3 cross-window or in-window) clears focusedBucketID,
                // records returnTab, sets requests tab, and applies switched window atomically
                if case .drillIntoHeatmapCell(let filter, let switchedWindow) = event {
                    let expectedOrigin = state.detailRoute.returnTab ?? state.activeTab
                    if state.focusedBucketID != nil {
                        heatmapClearedFocusWitnesses += 1
                    }
                    if switchedWindow != nil && switchedWindow != state.timeWindowSelection {
                        crossWindowDrillWitnesses += 1
                    }
                    if next.activeTab != .requests
                        || !next.detailRoute.isRoot
                        || next.focusedBucketID != nil
                        || next.heatmapDrillFilter != filter
                        || next.heatmapDrillReturnTab != expectedOrigin
                    {
                        violations += 1
                    }
                    if let switchedWindow, next.timeWindowSelection != switchedWindow {
                        violations += 1
                    }
                }

                // Invariant A4: returnFromHeatmapDrill restores origin returnTab and clears drill state
                if case .returnFromHeatmapDrill = event, let originTab = state.heatmapDrillReturnTab {
                    returnFromHeatmapWitnesses += 1
                    if next.activeTab != originTab
                        || next.heatmapDrillFilter != nil
                        || next.heatmapDrillReturnTab != nil
                        || !next.detailRoute.isRoot
                    {
                        violations += 1
                    }
                }

                // Invariant A5: selectTimeWindow atomically clears window-scoped filters
                if case .selectTimeWindow(let selection) = event {
                    if state.focusedBucketID != nil || state.heatmapDrillFilter != nil {
                        windowSwitchClearedScopedWitnesses += 1
                    }
                    if next.timeWindowSelection != selection
                        || next.focusedBucketID != nil
                        || next.heatmapDrillFilter != nil
                    {
                        violations += 1
                    }
                }

                // Invariant A6: resetAllFilters clears ALL 5 scope/diagnostic/attribution filters
                if case .resetAllFilters = event {
                    if state.hasActiveScopeFilters {
                        resetAllFiltersWitnesses += 1
                    }
                    if next.hasActiveScopeFilters
                        || next.focusedBucketID != nil
                        || next.heatmapDrillFilter != nil
                        || next.workspaceFilter != .all
                        || next.requestDiagnosticFilter != .all
                        || next.requestAttributionFilter != nil
                    {
                        violations += 1
                    }
                }

                // Invariant A7: handleEscape pops detail first, else peels root filters; handleTabShortcut only switches at root
                if case .handleEscape = event {
                    if !state.detailRoute.isRoot {
                        escapePoppedDetailWitnesses += 1
                        if !next.detailRoute.isRoot || next.activeTab != state.detailRoute.returnTab {
                            violations += 1
                        }
                    } else if state.hasActiveScopeFilters {
                        escapeClearedRootFilterWitnesses += 1
                        if next == state {
                            violations += 1
                        }
                    } else if next != state {
                        violations += 1
                    }
                }
                if case .handleTabShortcut(let key) = event {
                    if !state.detailRoute.isRoot {
                        shortcutBlockedInDetailWitnesses += 1
                        if next != state {
                            violations += 1
                        }
                    } else if (1...3).contains(key) {
                        shortcutSwitchedTabAtRootWitnesses += 1
                        let expected: UsageViewTab = key == 1 ? .overview : (key == 2 ? .sessions : .requests)
                        if next.activeTab != expected || !next.detailRoute.isRoot {
                            violations += 1
                        }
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

                // Invariant D: reconcileSnapshot NEVER leaves dangling filters, routes, or expansions
                if case .reconcileSnapshot(
                    let validWS,
                    let validSessions,
                    let validReqs,
                    let validActors,
                    let validSteps,
                    _,
                    let validBuckets,
                    let validDrills,
                    let validAttrs
                ) = event {
                    if validWS.isEmpty && validSessions.isEmpty && validReqs.isEmpty {
                        reconcileEmptyChecks += 1
                    }
                    if let prevBucket = state.focusedBucketID, !validBuckets.contains(prevBucket) {
                        reconcileClearedFocusWitnesses += 1
                    }
                    if let prevDrill = state.heatmapDrillFilter, !validDrills.contains(prevDrill) {
                        reconcileClearedHeatmapWitnesses += 1
                    }
                    if let prevAttr = state.requestAttributionFilter, !validAttrs.contains(prevAttr) {
                        reconcileClearedAttributionWitnesses += 1
                    }
                    if case .workspace(let wsID, _) = next.workspaceFilter, !validWS.contains(wsID) {
                        violations += 1
                    }
                    if let b = next.focusedBucketID, !validBuckets.contains(b) {
                        violations += 1
                    }
                    if let d = next.heatmapDrillFilter, !validDrills.contains(d) {
                        violations += 1
                    }
                    if let a = next.requestAttributionFilter, !validAttrs.contains(a) {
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

        #expect(visited.count >= 200, "Anti-vacuous-truth guard: expected rich reachable navigation state space >= 200 (got \(visited.count))")
        #expect(edges > 5_000)
        #expect(drillDownChecks > 0)
        #expect(reconcileEmptyChecks > 0)
        #expect(focusClearedHeatmapWitnesses > 0)
        #expect(heatmapClearedFocusWitnesses > 0)
        #expect(crossWindowDrillWitnesses > 0)
        #expect(returnFromHeatmapWitnesses > 0)
        #expect(windowSwitchClearedScopedWitnesses > 0)
        #expect(resetAllFiltersWitnesses > 0)
        #expect(escapePoppedDetailWitnesses > 0)
        #expect(escapeClearedRootFilterWitnesses > 0)
        #expect(shortcutBlockedInDetailWitnesses > 0)
        #expect(shortcutSwitchedTabAtRootWitnesses > 0)
        #expect(reconcileClearedFocusWitnesses > 0)
        #expect(reconcileClearedHeatmapWitnesses > 0)
        #expect(reconcileClearedAttributionWitnesses > 0)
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
                if case .reconcileSnapshot(_, let validSessions, let validReqs, let validActors, let validSteps, _, _, _, _) = event {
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

    @Test("BFS 1c: UsageNavigationMachine view lenses, all presets/diagnostic filters, session expansion, and layered Esc unwind cover 100% of enum cases")
    func verifyUsageNavigationViewLensesAndLayeredEscapeBFS() throws {
        let initial = UsageNavigationMachine()
        var reachedExploreLenses: Set<UsageExploreLens> = [initial.exploreLens]
        var reachedHeatmapMetrics: Set<UsageHeatmapMetric> = [initial.heatmapMetric]
        var reachedAttributionLenses: Set<UsageAttributionLens> = [initial.attributionLens]
        var reachedActivityModes: Set<UsageActivityViewMode> = [initial.activityViewMode]
        var reachedSessionSorts: Set<UsageSessionSortKey> = [initial.sessionSort]
        var reachedDiagFilters: Set<UsageRequestDiagnosticFilter> = [initial.requestDiagnosticFilter]
        var reachedPresets: Set<UsageRangePreset> = []
        if let p = initial.selectedRangePreset {
            reachedPresets.insert(p)
        }

        var machine = initial
        for lens in UsageExploreLens.allCases {
            machine.transition(.selectExploreLens(lens))
            reachedExploreLenses.insert(machine.exploreLens)
        }
        for metric in UsageHeatmapMetric.allCases {
            machine.transition(.selectHeatmapMetric(metric))
            reachedHeatmapMetrics.insert(machine.heatmapMetric)
        }
        for lens in UsageAttributionLens.allCases {
            machine.transition(.selectAttributionLens(lens))
            reachedAttributionLenses.insert(machine.attributionLens)
        }
        for mode in UsageActivityViewMode.allCases {
            machine.transition(.selectActivityViewMode(mode))
            reachedActivityModes.insert(machine.activityViewMode)
        }
        for sort in UsageSessionSortKey.allCases {
            machine.transition(.selectSessionSort(sort))
            reachedSessionSorts.insert(machine.sessionSort)
        }
        for filter in UsageRequestDiagnosticFilter.allCases {
            machine.transition(.selectRequestDiagnosticFilter(filter))
            reachedDiagFilters.insert(machine.requestDiagnosticFilter)
        }
        for preset in UsageRangePreset.allCases {
            machine.transition(.selectTimeWindow(.preset(preset)))
            if let activePreset = machine.selectedRangePreset {
                reachedPresets.insert(activePreset)
            }
        }

        #expect(reachedExploreLenses == Set(UsageExploreLens.allCases))
        #expect(reachedHeatmapMetrics == Set(UsageHeatmapMetric.allCases))
        #expect(reachedAttributionLenses == Set(UsageAttributionLens.allCases))
        #expect(reachedActivityModes == Set(UsageActivityViewMode.allCases))
        #expect(reachedSessionSorts == Set(UsageSessionSortKey.allCases))
        #expect(reachedDiagFilters == Set(UsageRequestDiagnosticFilter.allCases))
        #expect(reachedPresets == Set(UsageRangePreset.allCases))

        // Verify layered Esc unwind terminates cleanly at root with zero active filters:
        let customRange = try #require(UsageCustomDateRange(startDay: "2026-12-01", endDay: "2026-12-05"))
        var stacked = UsageNavigationMachine(
            activeTab: .overview,
            timeWindowSelection: .custom(customRange),
            workspaceFilter: .workspace(id: "ws1", displayName: "Himalaya"),
            focusedBucketID: "b1",
            requestDiagnosticFilter: .longContext,
            requestAttributionFilter: .modelFamily("gemini")
        )
        stacked.transition(.pushSessionDetail(rootConversationID: "s1"))
        #expect(!stacked.detailRoute.isRoot)
        stacked.transition(.handleEscape)
        #expect(stacked.detailRoute.isRoot && stacked.activeTab == .overview)
        stacked.transition(.handleEscape)
        #expect(stacked.focusedBucketID == nil)
        stacked.transition(.handleEscape)
        #expect(stacked.workspaceFilter == .all)
        stacked.transition(.handleEscape)
        #expect(stacked.requestAttributionFilter == nil)
        stacked.transition(.handleEscape)
        #expect(stacked.requestDiagnosticFilter == .all)
        #expect(!stacked.hasActiveScopeFilters)
        // Idempotent when already clean
        let cleanSnapshot = stacked
        stacked.transition(.handleEscape)
        #expect(stacked == cleanSnapshot)

        // Verify toggleSessionExpanded + reconcileSnapshot cleanup
        stacked.transition(.toggleSessionExpanded(rootConversationID: "s1"))
        #expect(stacked.expandedSessionIDs == ["s1"])
        stacked.transition(.reconcileSnapshot(validWorkspaceIDs: [], validSessionIDs: [], validRequestKeys: []))
        #expect(stacked.expandedSessionIDs.isEmpty)
    }

    // MARK: - 2. UsageScatterInteractionMachine Exhaustive BFS

    private struct ScatterBFSNode: Hashable {
        let hoverPhase: UsageScatterInteractionMachine.HoverPhase
        let selection: UsageScatterInteractionMachine.SelectionState
    }

    @Test("BFS 2: UsageScatterInteractionMachine proves deadlock freedom, liveness to idle, monotonic generation immunity, and zero-dangling reconciliation")
    func verifyUsageScatterInteractionMachineExhaustiveBFS() {
        #expect(UsageScatterInteractionMachine.coyoteGraceMs == 120)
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

        #expect(UsageExploreGridLayoutMachine.unmeasured.isSingleColumn == true)
        auditHysteresis(
            initial: UsageExploreGridLayoutMachine.unmeasured,
            compactState: .singleColumn,
            regularState: .twoColumn,
            breakpoint: UsageExploreGridLayoutMachine.breakpoint,
            halfBand: UsageExploreGridLayoutMachine.hysteresisHalfBand,
            step: UsageExploreGridLayoutMachine.next(from:width:)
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

    // MARK: - 5. UsageCustomDateDraftMachine Exhaustive BFS (Pessimistic Validation & Rollback)

    @Test("BFS 5: UsageCustomDateDraftMachine proves fail-closed pessimistic validation, zero invalid commits, seed initialization, and liveness back to closed")
    func verifyUsageCustomDateDraftMachineExhaustiveBFS() throws {
        let maxDay = "2026-12-06"
        let seedCustom = UsageTimeWindowSelection.custom(
            try #require(UsageCustomDateRange(startDay: "2026-12-04", endDay: "2026-12-05"))
        )
        let dayInputs = ["2026-12-05", "2026-12-06", "2026-12-07", "bad-date"]

        var events: [UsageCustomDateDraftMachine.Event] = [
            .open(seedStartDay: "2026-12-05", seedEndDay: "2026-12-06", maxDay: maxDay),
            .openFromSelection(seedCustom, defaultStartDay: "2026-12-06", defaultEndDay: "2026-12-06", maxDay: maxDay),
            .openFromSelection(.preset(.today), defaultStartDay: "2026-12-06", defaultEndDay: "2026-12-06", maxDay: maxDay),
            .commit(maxDay: maxDay),
            .cancel,
            .reset
        ]
        for day in dayInputs {
            events.append(.updateStartDay(day, maxDay: maxDay))
            events.append(.updateEndDay(day, maxDay: maxDay))
        }
        for s in dayInputs {
            for e in dayInputs {
                events.append(.applyQuickRange(startDay: s, endDay: e, maxDay: maxDay))
            }
        }

        let initial = UsageCustomDateDraftMachine()
        var visited: Set<UsageCustomDateDraftMachine> = [initial]
        var queue: [UsageCustomDateDraftMachine] = [initial]
        var adjacency: [UsageCustomDateDraftMachine: Set<UsageCustomDateDraftMachine>] = [:]

        var edges = 0
        var violations = 0
        var reachedValidations: Set<UsageCustomDateDraftMachine.Validation> = []
        var validCommitWitnesses = 0
        var invalidCommitBlockedWitnesses = 0
        var quickRangeValidWitnesses = 0
        var quickRangeInvalidBlockedWitnesses = 0
        var cancelRollbackWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let cur = queue[cursor]
            cursor += 1
            if let v = cur.validation {
                reachedValidations.insert(v)
            }

            var outgoing: Set<UsageCustomDateDraftMachine> = []
            for event in events {
                var machine = cur
                let effects = machine.transition(event)
                edges += 1
                outgoing.insert(machine)

                let committed = effects.contains {
                    if case .commitRange = $0 { return true }
                    return false
                }

                // Invariant A: .commitRange ONLY when closed after a valid commit/quickRange from open editing
                if committed && (!cur.isOpen || machine.isOpen) {
                    violations += 1
                }

                // Invariant B: fail-closed commit — invalid drafts NEVER emit .commitRange and NEVER close
                if case .commit(let commitMax) = event, case .editing(let s, let e, _) = cur.state {
                    let expectedV = UsageCustomDateDraftMachine.validate(startDay: s, endDay: e, maxDay: commitMax)
                    if expectedV == .valid {
                        validCommitWitnesses += 1
                        if machine.isOpen || !committed {
                            violations += 1
                        }
                    } else {
                        invalidCommitBlockedWitnesses += 1
                        if committed || !machine.isOpen || machine.validation != expectedV {
                            violations += 1
                        }
                    }
                }

                // Invariant C: fail-closed quick range — invalid quick ranges NEVER emit .commitRange
                if case .applyQuickRange(let s, let e, let qMax) = event, cur.isOpen {
                    let expectedV = UsageCustomDateDraftMachine.validate(startDay: s, endDay: e, maxDay: qMax)
                    if expectedV == .valid {
                        quickRangeValidWitnesses += 1
                        if machine.isOpen || !committed {
                            violations += 1
                        }
                    } else {
                        quickRangeInvalidBlockedWitnesses += 1
                        if committed || !machine.isOpen || machine.validation != expectedV {
                            violations += 1
                        }
                    }
                }

                // Invariant D: cancel / reset rolls back atomically to .closed with zero commit
                if event == .cancel || event == .reset {
                    if cur.isOpen {
                        cancelRollbackWitnesses += 1
                    }
                    if machine.isOpen || committed || effects != [.none] {
                        violations += 1
                    }
                }

                if visited.insert(machine).inserted {
                    queue.append(machine)
                }
            }

            if outgoing.isEmpty {
                violations += 1
            }
            adjacency[cur] = outgoing
        }

        // Reverse-BFS Liveness: every reachable draft state returns to .closed
        var reverseAdj: [UsageCustomDateDraftMachine: Set<UsageCustomDateDraftMachine>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        var canReachClosed: Set<UsageCustomDateDraftMachine> = [initial]
        var revQueue: [UsageCustomDateDraftMachine] = [initial]
        var revCursor = 0
        while revCursor < revQueue.count {
            let cur = revQueue[revCursor]
            revCursor += 1
            for prev in reverseAdj[cur] ?? [] {
                if canReachClosed.insert(prev).inserted {
                    revQueue.append(prev)
                }
            }
        }

        #expect(visited.count >= 12, "Anti-vacuous-truth guard: expected closed + editing states across validation modes (got \(visited.count))")
        #expect(edges > 300)
        #expect(reachedValidations == Set(UsageCustomDateDraftMachine.Validation.allCases))
        #expect(validCommitWitnesses > 0)
        #expect(invalidCommitBlockedWitnesses > 0)
        #expect(quickRangeValidWitnesses > 0)
        #expect(quickRangeInvalidBlockedWitnesses > 0)
        #expect(cancelRollbackWitnesses > 0)
        #expect(violations == 0, "UsageCustomDateDraftMachine violated \(violations) invariants")
        #expect(canReachClosed.count == visited.count, "Every reachable custom date draft state must have a liveness path back to .closed")

        // Fail-closed commit re-validation when maxDay rolls backward before user clicks Apply
        var rollover = UsageCustomDateDraftMachine()
        _ = rollover.transition(.open(seedStartDay: "2026-12-05", seedEndDay: "2026-12-05", maxDay: "2026-12-06"))
        #expect(rollover.canCommit)
        let rolloverEffects = rollover.transition(.commit(maxDay: "2026-12-04"))
        #expect(rolloverEffects == [.none])
        #expect(rollover.isOpen && rollover.validation == .invalidFutureDate)
    }

    // MARK: - 6. UsageDebouncedSearchMachine Exhaustive BFS (150ms Linearized Search)

    private struct SearchBFSNode: Hashable {
        let phase: UsageDebouncedSearchMachine.Phase
        let nextGeneration: UInt64
    }

    @Test("BFS 6: UsageDebouncedSearchMachine proves 150ms debounce, monotonic generation linearizability, deadlock freedom & reverse-BFS liveness to idle")
    func verifyUsageDebouncedSearchMachineExhaustiveBFS() {
        #expect(UsageDebouncedSearchMachine.debounceMs == 150)
        let initial = SearchBFSNode(phase: .idle, nextGeneration: 1)
        var visited: Set<SearchBFSNode> = [initial]
        var queue: [SearchBFSNode] = [initial]
        var adjacency: [SearchBFSNode: Set<SearchBFSNode>] = [:]

        let gens: [UInt64] = [0, 1, 2, 3]
        var events: [UsageDebouncedSearchMachine.Event] = [
            .queryChanged(""),
            .queryChanged("  "),
            .queryChanged("opus"),
            .queryChanged("sonnet"),
            .submitImmediate("opus"),
            .submitImmediate(""),
            .clear,
            .cancel,
            .reset
        ]
        for g in gens {
            events.append(.debounceFired(generation: g))
            events.append(.applyCompleted(generation: g))
            events.append(.applyFailedOrCancelled(generation: g))
        }

        var edges = 0
        var violations = 0
        var reachedPhaseKinds: Set<String> = []
        var staleDebounceWitnesses = 0
        var currentDebounceWitnesses = 0
        var staleApplyCompleteWitnesses = 0
        var currentApplyCompleteWitnesses = 0
        var staleApplyFailWitnesses = 0
        var clearConvergedWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let node = queue[cursor]
            cursor += 1
            switch node.phase {
            case .idle: reachedPhaseKinds.insert("idle")
            case .debouncing: reachedPhaseKinds.insert("debouncing")
            case .applying: reachedPhaseKinds.insert("applying")
            case .applied: reachedPhaseKinds.insert("applied")
            }

            var outgoing: Set<SearchBFSNode> = []
            for event in events {
                var machine = UsageDebouncedSearchMachine(phase: node.phase, nextGeneration: node.nextGeneration)
                let effects = machine.transition(event)
                edges += 1

                let wrappedNextGen: UInt64 = machine.nextGeneration > 3 ? 1 : machine.nextGeneration
                let nextNode = SearchBFSNode(phase: machine.phase, nextGeneration: wrappedNextGen)
                outgoing.insert(nextNode)

                // Invariant A: .idle never holds active generation; non-idle always holds non-zero generation
                if machine.phase.isIdle != (machine.activeGeneration == nil) {
                    violations += 1
                }

                // Invariant B: Linearizability for debounceFired
                if case .debounceFired(let g) = event {
                    if case .debouncing(let q, let activeGen) = node.phase, g == activeGen {
                        currentDebounceWitnesses += 1
                        if machine.phase != .applying(query: q, generation: activeGen)
                            || effects != [.beginApply(query: q, generation: activeGen)] {
                            violations += 1
                        }
                    } else {
                        staleDebounceWitnesses += 1
                        if machine.phase != node.phase || effects != [.none] {
                            violations += 1
                        }
                    }
                }

                // Invariant C: Linearizability for applyCompleted & applyFailedOrCancelled
                if case .applyCompleted(let g) = event {
                    if case .applying(let q, let activeGen) = node.phase, g == activeGen {
                        currentApplyCompleteWitnesses += 1
                        if machine.phase != .applied(query: q, generation: activeGen) || effects != [.none] {
                            violations += 1
                        }
                    } else {
                        staleApplyCompleteWitnesses += 1
                        if machine.phase != node.phase || effects != [.none] {
                            violations += 1
                        }
                    }
                }
                if case .applyFailedOrCancelled(let g) = event {
                    if case .applying(_, let activeGen) = node.phase, g == activeGen {
                        if machine.phase != .idle || effects != [.clearAppliedQuery] {
                            violations += 1
                        }
                    } else {
                        staleApplyFailWitnesses += 1
                        if machine.phase != node.phase || effects != [.none] {
                            violations += 1
                        }
                    }
                }

                // Invariant D: Empty query / clear / cancel / reset ALWAYS converges immediately to .idle
                switch event {
                case .clear, .cancel, .reset, .queryChanged(""), .queryChanged("  "), .submitImmediate(""):
                    if !node.phase.isIdle {
                        clearConvergedWitnesses += 1
                    }
                    if machine.phase != .idle {
                        violations += 1
                    }
                default:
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

        // Reverse-BFS Liveness back to .idle
        var reverseAdj: [SearchBFSNode: Set<SearchBFSNode>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        let idleTargets = visited.filter { $0.phase == .idle }
        var canReachIdle: Set<SearchBFSNode> = idleTargets
        var revQueue: [SearchBFSNode] = Array(idleTargets)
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

        #expect(visited.count >= 15, "Anti-vacuous-truth guard: expected rich search FSM state space (got \(visited.count))")
        #expect(edges > 300)
        #expect(reachedPhaseKinds == ["idle", "debouncing", "applying", "applied"])
        #expect(staleDebounceWitnesses > 0)
        #expect(currentDebounceWitnesses > 0)
        #expect(staleApplyCompleteWitnesses > 0)
        #expect(currentApplyCompleteWitnesses > 0)
        #expect(staleApplyFailWitnesses > 0)
        #expect(clearConvergedWitnesses > 0)
        #expect(violations == 0, "UsageDebouncedSearchMachine violated \(violations) invariants")
        #expect(canReachIdle.count == visited.count, "Every reachable search state must have a liveness path back to .idle")
    }

    // MARK: - 7. UsageHitstopConfirmationMachine Exhaustive BFS (900ms Confirmation)

    private struct HitstopBFSNode: Hashable {
        let phase: UsageHitstopConfirmationMachine.Phase
        let nextGeneration: UInt64
    }

    @Test("BFS 7: UsageHitstopConfirmationMachine proves 900ms hitstop duration, stale-timer immunity, generation refresh, and reverse-BFS liveness to idle")
    func verifyUsageHitstopConfirmationMachineExhaustiveBFS() {
        #expect(UsageHitstopConfirmationMachine.hitstopDurationMs == 900)
        let initial = HitstopBFSNode(phase: .idle, nextGeneration: 1)
        var visited: Set<HitstopBFSNode> = [initial]
        var queue: [HitstopBFSNode] = [initial]
        var adjacency: [HitstopBFSNode: Set<HitstopBFSNode>] = [:]

        let gens: [UInt64] = [0, 1, 2, 3]
        var events: [UsageHitstopConfirmationMachine.Event] = [.cancel, .reset]
        for target in UsageHitstopTarget.allCases {
            events.append(.trigger(target))
            events.append(.clearTarget(target))
        }
        for g in gens {
            events.append(.timerFired(generation: g))
        }

        var edges = 0
        var violations = 0
        var reachedTargets: Set<UsageHitstopTarget> = []
        var staleTimerWitnesses = 0
        var matchingTimerWitnesses = 0
        var retriggerBumpedGenWitnesses = 0
        var clearMatchingTargetWitnesses = 0
        var clearNonMatchingIgnoredWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let node = queue[cursor]
            cursor += 1
            if let t = node.phase.target {
                reachedTargets.insert(t)
            }

            var outgoing: Set<HitstopBFSNode> = []
            for event in events {
                var machine = UsageHitstopConfirmationMachine(phase: node.phase, nextGeneration: node.nextGeneration)
                let effects = machine.transition(event)
                edges += 1

                let wrappedNextGen: UInt64 = machine.nextGeneration > 3 ? 1 : machine.nextGeneration
                let nextNode = HitstopBFSNode(phase: machine.phase, nextGeneration: wrappedNextGen)
                outgoing.insert(nextNode)

                // Invariant A: .trigger always enters .confirmed with fresh generation and schedules 900ms timer
                if case .trigger(let target) = event {
                    guard case .confirmed(let activeTarget, let newGen) = machine.phase,
                          activeTarget == target,
                          effects.contains(.scheduleTimer(generation: newGen, durationMs: 900)) else {
                        violations += 1
                        continue
                    }
                    if let oldGen = node.phase.activeGeneration {
                        retriggerBumpedGenWitnesses += 1
                        if newGen == oldGen || !effects.contains(.cancelTimer) {
                            violations += 1
                        }
                    }
                }

                // Invariant B: stale timerFired immunity
                if case .timerFired(let firedGen) = event {
                    if case .confirmed(_, let activeGen) = node.phase, firedGen == activeGen {
                        matchingTimerWitnesses += 1
                        if machine.phase != .idle || effects != [.none] {
                            violations += 1
                        }
                    } else {
                        staleTimerWitnesses += 1
                        if machine.phase != node.phase || effects != [.none] {
                            violations += 1
                        }
                    }
                }

                // Invariant C: clearTarget only clears matching target
                if case .clearTarget(let target) = event {
                    if node.phase.isConfirmed(target) {
                        clearMatchingTargetWitnesses += 1
                        if machine.phase != .idle || effects != [.cancelTimer] {
                            violations += 1
                        }
                    } else {
                        if node.phase.isConfirmed {
                            clearNonMatchingIgnoredWitnesses += 1
                        }
                        if machine.phase != node.phase || effects != [.none] {
                            violations += 1
                        }
                    }
                }

                // Invariant D: cancel / reset unconditionally yields .idle
                if event == .cancel || event == .reset {
                    if machine.phase != .idle {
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

        // Reverse-BFS Liveness back to .idle
        var reverseAdj: [HitstopBFSNode: Set<HitstopBFSNode>] = [:]
        for (src, dests) in adjacency {
            for dst in dests {
                reverseAdj[dst, default: []].insert(src)
            }
        }
        let idleTargets = visited.filter { $0.phase == .idle }
        var canReachIdle: Set<HitstopBFSNode> = idleTargets
        var revQueue: [HitstopBFSNode] = Array(idleTargets)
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

        #expect(reachedTargets == Set(UsageHitstopTarget.allCases))
        #expect(visited.count >= 25, "Anti-vacuous-truth guard: expected rich hitstop confirmation state space (got \(visited.count))")
        #expect(edges > 500)
        #expect(staleTimerWitnesses > 0)
        #expect(matchingTimerWitnesses > 0)
        #expect(retriggerBumpedGenWitnesses > 0)
        #expect(clearMatchingTargetWitnesses > 0)
        #expect(clearNonMatchingIgnoredWitnesses > 0)
        #expect(violations == 0, "UsageHitstopConfirmationMachine violated \(violations) invariants")
        #expect(canReachIdle.count == visited.count, "Every reachable hitstop state must have a liveness path back to .idle")
    }
}
