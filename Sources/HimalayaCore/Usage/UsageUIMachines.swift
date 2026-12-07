// MARK: - Usage P1 Explicit Total UI State Machines (Zero Implicit State)

/// Attribution card lens inside the Usage Overview tab (`项目 | 模型 | 档位 | 客户端`).
public enum UsageAttributionLens: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case workspaces, models, effortTiers, clientSurfaces
    public var id: String { rawValue }
}

/// Activity Rhythm heatmap lens inside the Usage Overview tab (`星期×小时 | 24 周日历`).
public enum UsageActivityViewMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case weekdayHour, calendar24Weeks
    public var id: String { rawValue }
    public init(from decoder: any Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = (raw == "calendar24Weeks" || raw == "calendar13Weeks") ? .calendar24Weeks : .weekdayHour
    }
}

/// Session list sort order inside the Usage Sessions tab.
public enum UsageSessionSortKey: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case costDescending, recentDescending, amplificationDescending, tokensDescending
    public var id: String { rawValue }
}

/// Top-steps ranking lens inside the full-width in-page Session Detail view.
public enum UsageSessionTopStepSort: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case costDescending, promptDescending
    public var id: String { rawValue }
}

/// Mutually exclusive inspection target projection for backward compatibility.
/// Simultaneous session + request inspection is compile-time impossible.
public enum UsageInspectionTarget: Sendable, Equatable, Hashable, Identifiable {
    case session(rootConversationID: String)
    case request(turnKey: TurnKey)

    public var id: String {
        switch self {
        case .session(let rootID): "session:\(rootID)"
        case .request(let key): "request:\(key.conversationID)#\(key.stepIndex)"
        }
    }
    public var sessionID: String? { if case .session(let rootID) = self { return rootID }; return nil }
    public var requestKey: TurnKey? { if case .request(let key) = self { return key }; return nil }
}

/// Explicit total in-page push navigation route for the Usage workspace (zero modal popups).
/// Single-row top-step expansion (`expandedStepID`) and actor filter (`selectedActorID`) are
/// structurally scoped to `.sessionDetail` so dangling or multi-row state is compile-time impossible.
public enum UsageDetailRoute: Sendable, Equatable, Hashable {
    case root
    case sessionDetail(
        rootConversationID: String, returnTab: UsageViewTab,
        selectedActorID: String?, topStepsSort: UsageSessionTopStepSort, expandedStepID: String?
    )
    case requestDetail(turnKey: TurnKey, returnTab: UsageViewTab)

    public var isRoot: Bool { self == .root }
    public var sessionID: String? { if case .sessionDetail(let rootID, _, _, _, _) = self { return rootID }; return nil }
    public var requestKey: TurnKey? { if case .requestDetail(let key, _) = self { return key }; return nil }
    public var returnTab: UsageViewTab? {
        switch self { case .root: nil; case .sessionDetail(_, let tab, _, _, _), .requestDetail(_, let tab): tab }
    }
    public var selectedActorID: String? { if case .sessionDetail(_, _, let actorID, _, _) = self { return actorID }; return nil }
    public var topStepsSort: UsageSessionTopStepSort { if case .sessionDetail(_, _, _, let sort, _) = self { return sort }; return .costDescending }
    public var expandedStepID: String? { if case .sessionDetail(_, _, _, _, let stepID) = self { return stepID }; return nil }
    public var inspectionTarget: UsageInspectionTarget? {
        switch self {
        case .root: nil
        case .sessionDetail(let rootID, _, _, _, _): .session(rootConversationID: rootID)
        case .requestDetail(let key, _): .request(turnKey: key)
        }
    }

    fileprivate func updatingSession(
        actorID: String?? = nil, sort: UsageSessionTopStepSort? = nil, expandedStepID: String?? = nil
    ) -> UsageDetailRoute {
        guard case .sessionDetail(let rootID, let tab, let curActor, let curSort, let curStep) = self else { return self }
        let nextActor: String? = if case .some(let value) = actorID { value } else { curActor }
        let nextStep: String? = if case .some(let value) = expandedStepID { value } else { curStep }
        return .sessionDetail(
            rootConversationID: rootID, returnTab: tab,
            selectedActorID: nextActor, topStepsSort: sort ?? curSort, expandedStepID: nextStep
        )
    }
}

/// Explicit workspace filter state for the Usage Sessions tab (zero loose optional ID/name pairs).
public enum UsageWorkspaceFilterState: Sendable, Equatable, Hashable {
    case all
    case workspace(id: String, displayName: String)
    public var workspaceID: String? { if case .workspace(let id, _) = self { return id }; return nil }
    public var displayName: String? { if case .workspace(_, let name) = self { return name }; return nil }
    public var isFiltered: Bool { self != .all }
}

/// Explicit mutually-coupled heatmap drill state tying the active drill filter to its origin `returnTab`.
/// Makes dangling `returnTab` values without an active heatmap drill filter compile-time impossible.
public enum UsageHeatmapDrillState: Sendable, Equatable, Hashable {
    case none
    case active(filter: UsageHeatmapDrillFilter, returnTab: UsageViewTab)
    public var filter: UsageHeatmapDrillFilter? { if case .active(let f, _) = self { return f }; return nil }
    public var returnTab: UsageViewTab? { if case .active(_, let tab) = self { return tab }; return nil }
    public var isActive: Bool { self != .none }
}

/// Pure total finite state machine owning all Usage workspace navigation, filtering,
/// exploration/heatmap lenses, time-window selection, tree expansion, and in-page push detail navigation (zero modal popups).
public struct UsageNavigationMachine: Sendable, Equatable, Hashable {
    public enum Event: Sendable, Equatable, Hashable {
        case selectTab(UsageViewTab)
        case selectAttributionLens(UsageAttributionLens)
        case selectActivityViewMode(UsageActivityViewMode)
        case selectExploreLens(UsageExploreLens)
        case selectHeatmapMetric(UsageHeatmapMetric)
        case selectTimeWindow(UsageTimeWindowSelection)
        case toggleFocusedBucket(String)
        case clearFocusedBucket
        case drillIntoHeatmapCell(UsageHeatmapDrillFilter, timeWindow: UsageTimeWindowSelection? = nil)
        case clearHeatmapDrillFilter, returnFromHeatmapDrill
        case drillIntoWorkspace(id: String, displayName: String)
        case clearWorkspaceFilter
        case selectRequestDiagnosticFilter(UsageRequestDiagnosticFilter)
        case drillIntoDiagnosticRequests(UsageRequestDiagnosticFilter)
        case selectRequestAttributionFilter(UsageRequestAttributionFilter?)
        case drillIntoAttributionRequests(UsageRequestAttributionFilter)
        case clearTimeWindowScopedFilters, resetAllFilters, handleEscape
        case handleTabShortcut(Int)
        case selectSessionSort(UsageSessionSortKey)
        case toggleSessionExpanded(rootConversationID: String)
        case pushSessionDetail(rootConversationID: String)
        case pushRequestDetail(turnKey: TurnKey)
        case popDetail
        case selectDetailActorFilter(String?)
        case selectDetailTopStepSort(UsageSessionTopStepSort)
        case toggleDetailExpandedStep(String)
        case openInspection(UsageInspectionTarget)
        case dismissInspection
        case reconcileSnapshot(
            validWorkspaceIDs: Set<String>, validSessionIDs: Set<String>, validRequestKeys: Set<TurnKey>,
            validDetailActorIDs: Set<String> = [], validDetailStepIDs: Set<String> = [],
            workspaceDisplayNames: [String: String] = [:], validBucketIDs: Set<String> = [],
            validHeatmapDrillFilters: Set<UsageHeatmapDrillFilter> = [],
            validAttributionFilters: Set<UsageRequestAttributionFilter> = []
        )
    }

    public private(set) var activeTab: UsageViewTab
    public private(set) var attributionLens: UsageAttributionLens
    public private(set) var activityViewMode: UsageActivityViewMode
    public private(set) var exploreLens: UsageExploreLens
    public private(set) var heatmapMetric: UsageHeatmapMetric
    public private(set) var timeWindowSelection: UsageTimeWindowSelection
    public private(set) var workspaceFilter: UsageWorkspaceFilterState
    public private(set) var focusedBucketID: String?
    public private(set) var heatmapDrillState: UsageHeatmapDrillState
    public private(set) var requestDiagnosticFilter: UsageRequestDiagnosticFilter
    public private(set) var requestAttributionFilter: UsageRequestAttributionFilter?
    public private(set) var sessionSort: UsageSessionSortKey
    public private(set) var detailRoute: UsageDetailRoute
    public private(set) var expandedSessionIDs: Set<String>

    public var heatmapDrillFilter: UsageHeatmapDrillFilter? { heatmapDrillState.filter }
    public var heatmapDrillReturnTab: UsageViewTab? { heatmapDrillState.returnTab }
    public var selectedRangePreset: UsageRangePreset? { timeWindowSelection.preset }
    public var customDateRange: UsageCustomDateRange? { timeWindowSelection.customRange }
    public var equivalentTimeRange: UsageTimeRange { timeWindowSelection.equivalentTimeRange }
    public var inspectionTarget: UsageInspectionTarget? { detailRoute.inspectionTarget }

    /// True when any scope, bucket focus, heatmap drill, diagnostic, or attribution filter is active.
    public var hasActiveScopeFilters: Bool {
        focusedBucketID != nil || heatmapDrillState.isActive || workspaceFilter.isFiltered
            || requestAttributionFilter != nil || requestDiagnosticFilter != .all
    }

    public init(
        activeTab: UsageViewTab = .overview, attributionLens: UsageAttributionLens = .workspaces,
        activityViewMode: UsageActivityViewMode = .weekdayHour, exploreLens: UsageExploreLens = .scatter,
        heatmapMetric: UsageHeatmapMetric = .cost, timeWindowSelection: UsageTimeWindowSelection = .preset(.days7),
        workspaceFilter: UsageWorkspaceFilterState = .all, focusedBucketID: String? = nil,
        heatmapDrillFilter: UsageHeatmapDrillFilter? = nil, heatmapDrillReturnTab: UsageViewTab? = nil,
        requestDiagnosticFilter: UsageRequestDiagnosticFilter = .all, requestAttributionFilter: UsageRequestAttributionFilter? = nil,
        sessionSort: UsageSessionSortKey = .costDescending, detailRoute: UsageDetailRoute = .root,
        expandedSessionIDs: Set<String> = []
    ) {
        self.activeTab = activeTab; self.attributionLens = attributionLens; self.activityViewMode = activityViewMode
        self.exploreLens = exploreLens; self.heatmapMetric = heatmapMetric; self.timeWindowSelection = timeWindowSelection
        self.workspaceFilter = workspaceFilter
        // Enforce orthogonal mutual exclusion between focusedBucketID and heatmapDrillFilter at construction.
        if let drillFilter = heatmapDrillFilter {
            self.heatmapDrillState = .active(filter: drillFilter, returnTab: heatmapDrillReturnTab ?? activeTab)
            self.focusedBucketID = nil
        } else {
            self.heatmapDrillState = .none
            self.focusedBucketID = focusedBucketID
        }
        self.requestDiagnosticFilter = requestDiagnosticFilter; self.requestAttributionFilter = requestAttributionFilter
        self.sessionSort = sessionSort; self.detailRoute = detailRoute; self.expandedSessionIDs = expandedSessionIDs
    }

    public init(
        activeTab: UsageViewTab = .overview, attributionLens: UsageAttributionLens = .workspaces,
        activityViewMode: UsageActivityViewMode = .weekdayHour, workspaceFilter: UsageWorkspaceFilterState = .all,
        sessionSort: UsageSessionSortKey = .costDescending, inspectionTarget: UsageInspectionTarget?,
        expandedSessionIDs: Set<String> = []
    ) {
        let route: UsageDetailRoute = switch inspectionTarget {
        case .none: .root
        case .session(let id): .sessionDetail(rootConversationID: id, returnTab: activeTab, selectedActorID: nil, topStepsSort: .costDescending, expandedStepID: nil)
        case .request(let key): .requestDetail(turnKey: key, returnTab: activeTab)
        }
        self.init(
            activeTab: activeTab, attributionLens: attributionLens, activityViewMode: activityViewMode,
            workspaceFilter: workspaceFilter, sessionSort: sessionSort, detailRoute: route, expandedSessionIDs: expandedSessionIDs
        )
    }

    public mutating func transition(_ event: Event) { self = Self.next(from: self, on: event) }

    public static func next(from state: UsageNavigationMachine, on event: Event) -> UsageNavigationMachine {
        var next = state
        switch event {
        case .selectTab(let tab): next.activeTab = tab; next.detailRoute = .root
        case .selectAttributionLens(let lens): next.attributionLens = lens
        case .selectActivityViewMode(let mode): next.activityViewMode = mode
        case .selectExploreLens(let lens): next.exploreLens = lens
        case .selectHeatmapMetric(let metric): next.heatmapMetric = metric
        case .selectTimeWindow(let sel): next.timeWindowSelection = sel; next.focusedBucketID = nil; next.heatmapDrillState = .none
        case .toggleFocusedBucket(let bucketID):
            if state.focusedBucketID == bucketID { next.focusedBucketID = nil }
            else { next.focusedBucketID = bucketID; next.heatmapDrillState = .none }
        case .clearFocusedBucket: next.focusedBucketID = nil
        case .drillIntoHeatmapCell(let filter, let switchedWindow):
            let originTab = state.detailRoute.returnTab ?? state.activeTab
            if let switchedWindow { next.timeWindowSelection = switchedWindow }
            next.focusedBucketID = nil; next.heatmapDrillState = .active(filter: filter, returnTab: originTab)
            next.activeTab = .requests; next.detailRoute = .root
        case .clearHeatmapDrillFilter: next.heatmapDrillState = .none
        case .returnFromHeatmapDrill:
            if case .active(_, let returnTab) = state.heatmapDrillState {
                next.activeTab = returnTab; next.heatmapDrillState = .none; next.detailRoute = .root
            }
        case .drillIntoWorkspace(let id, let name):
            next.workspaceFilter = .workspace(id: id, displayName: name); next.activeTab = .sessions; next.detailRoute = .root
        case .clearWorkspaceFilter: next.workspaceFilter = .all
        case .selectRequestDiagnosticFilter(let filter): next.requestDiagnosticFilter = filter
        case .drillIntoDiagnosticRequests(let filter): next.requestDiagnosticFilter = filter; next.activeTab = .requests; next.detailRoute = .root
        case .selectRequestAttributionFilter(let filter): next.requestAttributionFilter = filter
        case .drillIntoAttributionRequests(let filter): next.requestAttributionFilter = filter; next.activeTab = .requests; next.detailRoute = .root
        case .clearTimeWindowScopedFilters: next.focusedBucketID = nil; next.heatmapDrillState = .none
        case .resetAllFilters:
            next.focusedBucketID = nil; next.heatmapDrillState = .none; next.workspaceFilter = .all
            next.requestDiagnosticFilter = .all; next.requestAttributionFilter = nil
        case .handleEscape:
            if !state.detailRoute.isRoot { return Self.next(from: state, on: .popDetail) }
            else if state.focusedBucketID != nil { next.focusedBucketID = nil }
            else if state.heatmapDrillState.isActive { next.heatmapDrillState = .none }
            else if state.workspaceFilter.isFiltered { next.workspaceFilter = .all }
            else if state.requestAttributionFilter != nil { next.requestAttributionFilter = nil }
            else if state.requestDiagnosticFilter != .all { next.requestDiagnosticFilter = .all }
        case .handleTabShortcut(let keyNumber):
            guard state.detailRoute.isRoot else { return state }
            let target: [Int: UsageViewTab] = [1: .overview, 2: .sessions, 3: .requests]
            return target[keyNumber].map { Self.next(from: state, on: .selectTab($0)) } ?? state
        case .selectSessionSort(let sort): next.sessionSort = sort
        case .toggleSessionExpanded(let rootID):
            if next.expandedSessionIDs.remove(rootID) == nil { next.expandedSessionIDs.insert(rootID) }
        case .pushSessionDetail(let rootID):
            next.detailRoute = .sessionDetail(
                rootConversationID: rootID, returnTab: state.detailRoute.returnTab ?? state.activeTab,
                selectedActorID: nil, topStepsSort: .costDescending, expandedStepID: nil
            )
        case .pushRequestDetail(let key):
            next.detailRoute = .requestDetail(turnKey: key, returnTab: state.detailRoute.returnTab ?? state.activeTab)
        case .popDetail:
            if let returnTab = state.detailRoute.returnTab { next.activeTab = returnTab }
            next.detailRoute = .root
        case .selectDetailActorFilter(let actorID):
            if case .sessionDetail(_, _, let currentActor, _, let expandedStep) = state.detailRoute {
                next.detailRoute = state.detailRoute.updatingSession(
                    actorID: .some(actorID), expandedStepID: .some(currentActor == actorID ? expandedStep : nil)
                )
            }
        case .selectDetailTopStepSort(let sort): next.detailRoute = state.detailRoute.updatingSession(sort: sort)
        case .toggleDetailExpandedStep(let stepID):
            if case .sessionDetail(_, _, _, _, let cur) = state.detailRoute {
                next.detailRoute = state.detailRoute.updatingSession(expandedStepID: .some(cur == stepID ? nil : stepID))
            }
        case .openInspection(let target):
            switch target {
            case .session(let id): return Self.next(from: state, on: .pushSessionDetail(rootConversationID: id))
            case .request(let key): return Self.next(from: state, on: .pushRequestDetail(turnKey: key))
            }
        case .dismissInspection: return Self.next(from: state, on: .popDetail)
        case .reconcileSnapshot(
            let validWorkspaceIDs, let validSessionIDs, let validRequestKeys,
            let validDetailActorIDs, let validDetailStepIDs, let workspaceDisplayNames,
            let validBucketIDs, let validHeatmapDrillFilters, let validAttributionFilters
        ):
            if case .workspace(let id, let name) = next.workspaceFilter {
                if !validWorkspaceIDs.contains(id) { next.workspaceFilter = .all }
                else if let updated = workspaceDisplayNames[id], updated != name { next.workspaceFilter = .workspace(id: id, displayName: updated) }
            }
            if let b = next.focusedBucketID, !validBucketIDs.contains(b) { next.focusedBucketID = nil }
            if case .active(let f, _) = next.heatmapDrillState, !validHeatmapDrillFilters.contains(f) { next.heatmapDrillState = .none }
            if let a = next.requestAttributionFilter, !validAttributionFilters.contains(a) { next.requestAttributionFilter = nil }
            switch next.detailRoute {
            case .root: break
            case .sessionDetail(let rootID, let returnTab, let actorID, _, let expandedStep):
                if !validSessionIDs.contains(rootID) { next.activeTab = returnTab; next.detailRoute = .root }
                else {
                    next.detailRoute = next.detailRoute.updatingSession(
                        actorID: .some(actorID.flatMap { validDetailActorIDs.contains($0) ? $0 : nil }),
                        expandedStepID: .some(expandedStep.flatMap { validDetailStepIDs.contains($0) ? $0 : nil })
                    )
                }
            case .requestDetail(let key, let returnTab):
                if !validRequestKeys.contains(key) { next.activeTab = returnTab; next.detailRoute = .root }
            }
            next.expandedSessionIDs.formIntersection(validSessionIDs)
        }
        return next
    }
}

// MARK: - Scatter & Context-Growth Chart Hover + Selection FSM (Coyote-Time + Generation Immunity)

/// Pure total finite state machine for leaf chart pointer hover (with 120ms coyote-time exit grace
/// and monotonic generation immunity) paired with persistent tap selection.
/// Designed to live strictly in leaf view `@State` so sweeping across 2,000+ points triggers zero parent ViewModel invalidations.
public struct UsageScatterInteractionMachine: Sendable, Equatable, Hashable {
    public static let coyoteGraceMs: Int = 120

    public enum HoverPhase: Sendable, Equatable, Hashable {
        case idle
        case hovering(pointID: String, generation: UInt64)
        case leavingGrace(pointID: String, generation: UInt64)
        public var pointID: String? {
            switch self { case .idle: nil; case .hovering(let id, _), .leavingGrace(let id, _): id }
        }
        public var activeGeneration: UInt64? {
            switch self { case .idle: nil; case .hovering(_, let gen), .leavingGrace(_, let gen): gen }
        }
    }

    public enum SelectionState: Sendable, Equatable, Hashable {
        case none, selected(pointID: String)
        public var pointID: String? { if case .selected(let id) = self { return id }; return nil }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case pointerHovered(nearestID: String?), pointerExited, graceTimerFired(generation: UInt64)
        case pointTapped(pointID: String), clearSelection, reconcilePoints(validIDs: Set<String>), reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none, scheduleGraceTimer(generation: UInt64), cancelGraceTimer, openTarget(pointID: String)
    }

    public private(set) var hoverPhase: HoverPhase
    public private(set) var selection: SelectionState
    public private(set) var nextGeneration: UInt64

    public init(hoverPhase: HoverPhase = .idle, selection: SelectionState = .none, nextGeneration: UInt64 = 1) {
        self.hoverPhase = hoverPhase; self.selection = selection; self.nextGeneration = sanitizeNextGeneration(nextGeneration)
    }

    /// Active point displayed in the readout bar & focus ring: hovered point takes precedence over selected ring.
    public var activePointID: String? { hoverPhase.pointID ?? selection.pointID }
    public var hoveredPointID: String? { hoverPhase.pointID }
    public var selectedPointID: String? { selection.pointID }

    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event); self = nextState; return effects
    }

    public static func next(from state: Self, on event: Event) -> (Self, [Effect]) {
        var next = state
        switch event {
        case .pointerHovered(let nearestID):
            if let pointID = nearestID {
                if case .hovering(let existingID, _) = state.hoverPhase, existingID == pointID { return (state, [.none]) }
                let wasGrace: Bool = if case .leavingGrace = state.hoverPhase { true } else { false }
                let gen = allocateMonotonicGeneration(&next.nextGeneration)
                next.hoverPhase = .hovering(pointID: pointID, generation: gen)
                return (next, [wasGrace ? .cancelGraceTimer : .none])
            }
            guard case .hovering(let existingID, _) = state.hoverPhase else { return (state, [.none]) }
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.hoverPhase = .leavingGrace(pointID: existingID, generation: gen)
            return (next, [.scheduleGraceTimer(generation: gen)])

        case .pointerExited:
            guard case .hovering(let existingID, _) = state.hoverPhase else { return (state, [.none]) }
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.hoverPhase = .leavingGrace(pointID: existingID, generation: gen)
            return (next, [.scheduleGraceTimer(generation: gen)])

        case .graceTimerFired(let firedGen):
            guard case .leavingGrace(_, let activeGen) = state.hoverPhase, activeGen == firedGen else { return (state, [.none]) }
            next.hoverPhase = .idle; return (next, [.none])

        case .pointTapped(let pointID):
            var effects: [Effect] = []
            if case .leavingGrace = state.hoverPhase { effects.append(.cancelGraceTimer) }
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.hoverPhase = .hovering(pointID: pointID, generation: gen)
            next.selection = .selected(pointID: pointID)
            effects.append(.openTarget(pointID: pointID))
            return (next, effects)

        case .clearSelection:
            guard state.selection != .none else { return (state, [.none]) }
            next.selection = .none; return (next, [.none])

        case .reconcilePoints(let validIDs):
            var effects: [Effect] = []
            if case .selected(let id) = next.selection, !validIDs.contains(id) { next.selection = .none }
            if let hoveredID = next.hoverPhase.pointID, !validIDs.contains(hoveredID) {
                if case .leavingGrace = next.hoverPhase { effects.append(.cancelGraceTimer) }
                next.hoverPhase = .idle
            }
            return (next, effects.isEmpty ? [.none] : effects)

        case .reset:
            var effects: [Effect] = []
            if case .leavingGrace = state.hoverPhase { effects.append(.cancelGraceTimer) }
            _ = allocateMonotonicGeneration(&next.nextGeneration)
            next.hoverPhase = .idle; next.selection = .none
            return (next, effects.isEmpty ? [.none] : effects)
        }
    }
}

// MARK: - Explicit Hysteresis Responsive Layout FSMs (Zero Loose `hasMeasuredWidth` Booleans)

/// Explicit 3-state hysteresis layout FSM for the 3-tab Usage toolbar row (`Overview | Sessions | Requests`).
public enum UsageTabToolbarLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, twoRows, singleRow
    public static let breakpoint: Double = 620.0, hysteresisHalfBand: Double = 7.0
    public var isTwoRows: Bool { self != .singleRow }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .twoRows, .singleRow)
    }
}

/// Explicit 3-state hysteresis layout FSM for the Hero FinOps 3-item ledger row (`<560pt` stacked 3-row fallback).
public enum UsageFinOpsLedgerLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, stacked, inline
    public static let breakpoint: Double = 560.0, hysteresisHalfBand: Double = 7.0
    public var isStacked: Bool { self == .stacked }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .stacked, .inline)
    }
}

/// Explicit 3-state hysteresis layout FSM for compact (`<520pt`) vs regular table/scatter rows.
public enum UsageCompactRowLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, compact, regular
    public static let breakpoint: Double = 520.0, hysteresisHalfBand: Double = 7.0
    public var isCompact: Bool { self == .compact }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .compact, .regular)
    }
}

/// Explicit 3-state hysteresis layout FSM for the 4-bucket Cost Anatomy legend (`>=700pt` 4 columns, `<700pt` 2×2 grid).
public enum UsageCostAnatomyLegendLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, twoByTwo, fourColumns
    public static let breakpoint: Double = 700.0, hysteresisHalfBand: Double = 7.0
    public var isFourColumns: Bool { self == .fourColumns }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .twoByTwo, .fourColumns)
    }
}

/// Explicit 3-state hysteresis layout FSM for the Hero 4-tile grid (`<440pt` 2×2 vs `>=440pt` 4 columns).
public enum UsageHeroGridLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, twoByTwo, fourColumns
    public static let breakpoint: Double = 440.0, hysteresisHalfBand: Double = 7.0
    public var isTwoByTwo: Bool { self == .twoByTwo }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .twoByTwo, .fourColumns)
    }
}

/// Explicit 3-state hysteresis layout FSM for the top Usage time-range + pricing control bar (`<560pt` 2 rows vs `>=560pt` 1 row).
public enum UsageControlBarLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured, twoRows, singleRow
    public static let breakpoint: Double = 560.0, hysteresisHalfBand: Double = 7.0
    public var isTwoRows: Bool { self == .twoRows }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .twoRows, .singleRow)
    }
}

/// Explicit 3-state hysteresis layout FSM for the Overview Explore + Attribution 7:5 / single-column grid (`820pt ±7pt` deadband).
/// `.unmeasured` fails safe to `.singleColumn` so 640pt narrow windows never trigger initial multi-column overflow.
public enum UsageExploreGridLayoutMachine: Sendable, Equatable, Hashable, CaseIterable {
    case unmeasured, singleColumn, twoColumn
    public static let breakpoint: Double = 820.0, hysteresisHalfBand: Double = 7.0
    public var isSingleColumn: Bool { self != .twoColumn }
    public var isTwoColumn: Bool { self == .twoColumn }
    public mutating func transition(width: Double) { self = Self.next(from: self, width: width) }
    public static func next(from state: Self, width: Double) -> Self {
        nextTwoTierHysteresis(state, width, breakpoint, hysteresisHalfBand, .unmeasured, .singleColumn, .twoColumn)
    }
}

private func allocateMonotonicGeneration(_ counter: inout UInt64) -> UInt64 {
    let allocated = counter == 0 ? 1 : counter
    let incremented = allocated &+ 1
    counter = incremented == 0 ? 1 : incremented
    return allocated
}

private func sanitizeNextGeneration(_ nextGeneration: UInt64, activeGeneration: UInt64? = nil) -> UInt64 {
    if let active = activeGeneration {
        let minNext = (active &+ 1) == 0 ? 1 : (active &+ 1)
        return (nextGeneration == 0 || nextGeneration == active) ? minNext : nextGeneration
    }
    return nextGeneration == 0 ? 1 : nextGeneration
}

private func nextTwoTierHysteresis<S: Equatable>(
    _ state: S, _ width: Double, _ breakpoint: Double, _ halfBand: Double, _ unmeasured: S, _ compact: S, _ regular: S
) -> S {
    guard width.isFinite, width > 0 else { return state }
    if state == unmeasured { return width < breakpoint ? compact : regular }
    if state == regular { return width < (breakpoint - halfBand) ? compact : regular }
    return width >= (breakpoint + halfBand) ? regular : compact
}

// MARK: - Explicit Structured Export FSM (Single-Flight + Monotonic Generation Immunity)

/// Pure total finite state machine guarding off-main-actor CSV/JSON usage exports.
/// Guarantees single-flight execution, monotonic generation immunity, and bounded liveness back to `.idle`.
public struct UsageExportMachine: Sendable, Equatable, Hashable {
    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        case running(generation: UInt64, scope: UsageExportScope, format: UsageExportFormat)
        public var isRunning: Bool { if case .running = self { return true }; return false }
        public var activeGeneration: UInt64? { if case .running(let gen, _, _) = self { return gen }; return nil }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start(scope: UsageExportScope, format: UsageExportFormat)
        case finish(generation: UInt64), cancel(generation: UInt64), fail(generation: UInt64), reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none, beginExport(generation: UInt64, scope: UsageExportScope, format: UsageExportFormat), cancelActiveExport(generation: UInt64)
    }

    public private(set) var phase: Phase
    public private(set) var nextGeneration: UInt64

    public init(phase: Phase = .idle, nextGeneration: UInt64 = 1) {
        self.phase = phase; self.nextGeneration = sanitizeNextGeneration(nextGeneration)
    }
    public var isRunning: Bool { phase.isRunning }

    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event); self = nextState; return effects
    }

    public static func next(from state: Self, on event: Event) -> (Self, [Effect]) {
        var next = state
        switch event {
        case .start(let scope, let format):
            guard state.phase == .idle else { return (state, [.none]) }
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.phase = .running(generation: gen, scope: scope, format: format)
            return (next, [.beginExport(generation: gen, scope: scope, format: format)])
        case .finish(let gen), .fail(let gen):
            guard case .running(let activeGen, _, _) = state.phase, activeGen == gen else { return (state, [.none]) }
            next.phase = .idle; return (next, [.none])
        case .cancel(let gen):
            guard case .running(let activeGen, _, _) = state.phase, activeGen == gen else { return (state, [.none]) }
            next.phase = .idle; return (next, [.cancelActiveExport(generation: activeGen)])
        case .reset:
            guard case .running(let activeGen, _, _) = state.phase else { return (state, [.none]) }
            _ = allocateMonotonicGeneration(&next.nextGeneration)
            next.phase = .idle; return (next, [.cancelActiveExport(generation: activeGen)])
        }
    }
}

// MARK: - Explicit Custom Date Draft FSM (Pessimistic Validation + Atomic Rollback)

/// Pure total finite state machine owning the Custom Date Range popover draft lifecycle.
/// Enforces fail-closed pessimistic validation (`startDay <= endDay <= maxDay`, valid `yyyy-MM-dd` civil dates).
public struct UsageCustomDateDraftMachine: Sendable, Equatable, Hashable {
    public enum Validation: String, Sendable, Equatable, Hashable, CaseIterable {
        case valid, invalidFormat, invalidStartAfterEnd, invalidFutureDate
    }

    public enum State: Sendable, Equatable, Hashable {
        case closed
        case editing(startDay: String, endDay: String, validation: Validation)
        public var isOpen: Bool { self != .closed }
        public var canCommit: Bool { if case .editing(_, _, .valid) = self { return true }; return false }
        public var validation: Validation? { if case .editing(_, _, let v) = self { return v }; return nil }
        public var startDay: String? { if case .editing(let s, _, _) = self { return s }; return nil }
        public var endDay: String? { if case .editing(_, let e, _) = self { return e }; return nil }
        public var draftRange: UsageCustomDateRange? {
            guard case .editing(let start, let end, .valid) = self else { return nil }
            return UsageCustomDateRange(startDay: start, endDay: end)
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case open(seedStartDay: String, seedEndDay: String, maxDay: String)
        case openFromSelection(UsageTimeWindowSelection, defaultStartDay: String, defaultEndDay: String, maxDay: String)
        case updateStartDay(String, maxDay: String), updateEndDay(String, maxDay: String)
        case applyQuickRange(startDay: String, endDay: String, maxDay: String), commit(maxDay: String), cancel, reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none, commitRange(UsageCustomDateRange)
    }

    public private(set) var state: State
    public init(state: State = .closed) { self.state = state }
    public var isOpen: Bool { state.isOpen }
    public var canCommit: Bool { state.canCommit }
    public var validation: Validation? { state.validation }

    public static func validate(startDay: String, endDay: String, maxDay: String) -> Validation {
        guard UsageCustomDateRange.singleDay(startDay) != nil,
              UsageCustomDateRange.singleDay(endDay) != nil,
              UsageCustomDateRange.singleDay(maxDay) != nil else { return .invalidFormat }
        if startDay > endDay { return .invalidStartAfterEnd }
        if endDay > maxDay || startDay > maxDay { return .invalidFutureDate }
        return UsageCustomDateRange(startDay: startDay, endDay: endDay) != nil ? .valid : .invalidFormat
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event); self = nextState; return effects
    }

    private static func editingOrCommit(startDay: String, endDay: String, maxDay: String, commit: Bool) -> (Self, [Effect]) {
        let validation = validate(startDay: startDay, endDay: endDay, maxDay: maxDay)
        if commit, validation == .valid, let range = UsageCustomDateRange(startDay: startDay, endDay: endDay) {
            return (Self(state: .closed), [.commitRange(range)])
        }
        return (Self(state: .editing(startDay: startDay, endDay: endDay, validation: validation)), [.none])
    }

    public static func next(from machine: Self, on event: Event) -> (Self, [Effect]) {
        switch event {
        case .open(let s, let e, let maxDay): return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: false)
        case .openFromSelection(let sel, let defS, let defE, let maxDay):
            let (s, e) = if case .custom(let range) = sel { (range.startDay, range.endDay) } else { (defS, defE) }
            return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: false)
        case .updateStartDay(let s, let maxDay):
            guard case .editing(_, let e, _) = machine.state else { return (machine, [.none]) }
            return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: false)
        case .updateEndDay(let e, let maxDay):
            guard case .editing(let s, _, _) = machine.state else { return (machine, [.none]) }
            return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: false)
        case .applyQuickRange(let s, let e, let maxDay):
            guard machine.state.isOpen else { return (machine, [.none]) }
            return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: true)
        case .commit(let maxDay):
            guard case .editing(let s, let e, _) = machine.state else { return (machine, [.none]) }
            return editingOrCommit(startDay: s, endDay: e, maxDay: maxDay, commit: true)
        case .cancel, .reset:
            guard machine.state.isOpen else { return (machine, [.none]) }
            return (Self(state: .closed), [.none])
        }
    }
}

// MARK: - Explicit 150ms Linearized Debounced Search FSM

/// Pure total finite state machine governing the 150ms debounced request search pipeline.
/// Enforces monotonic `generation` immunity and immediate convergence to `.idle` on clear or cancel.
public struct UsageDebouncedSearchMachine: Sendable, Equatable, Hashable {
    public static let debounceMs: Int = 150

    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        case debouncing(query: String, generation: UInt64)
        case applying(query: String, generation: UInt64)
        case applied(query: String, generation: UInt64)
        public var isIdle: Bool { self == .idle }
        public var isDebouncing: Bool { if case .debouncing = self { return true }; return false }
        public var isApplying: Bool { if case .applying = self { return true }; return false }
        public var isApplied: Bool { if case .applied = self { return true }; return false }
        public var query: String {
            switch self { case .idle: ""; case .debouncing(let q, _), .applying(let q, _), .applied(let q, _): q }
        }
        public var appliedQuery: String { if case .applied(let q, _) = self { return q }; return "" }
        public var activeGeneration: UInt64? {
            switch self { case .idle: nil; case .debouncing(_, let g), .applying(_, let g), .applied(_, let g): g }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case queryChanged(String), debounceFired(generation: UInt64), submitImmediate(String)
        case applyCompleted(generation: UInt64), applyFailedOrCancelled(generation: UInt64), clear, cancel, reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none, cancelDebounce, scheduleDebounce(query: String, generation: UInt64, delayMs: Int)
        case cancelApply, beginApply(query: String, generation: UInt64), clearAppliedQuery
    }

    public private(set) var phase: Phase
    public private(set) var nextGeneration: UInt64

    public init(phase: Phase = .idle, nextGeneration: UInt64 = 1) {
        self.phase = phase
        self.nextGeneration = sanitizeNextGeneration(nextGeneration, activeGeneration: phase.activeGeneration)
    }

    public var isIdle: Bool { phase.isIdle }
    public var isDebouncing: Bool { phase.isDebouncing }
    public var isApplying: Bool { phase.isApplying }
    public var isApplied: Bool { phase.isApplied }
    public var activeQuery: String { phase.query }
    public var appliedQuery: String { phase.appliedQuery }
    public var activeGeneration: UInt64? { phase.activeGeneration }

    private static func normalizeQuery(_ raw: String) -> String {
        var s = raw.startIndex, e = raw.endIndex
        while s < e, raw[s].isWhitespace { raw.formIndex(after: &s) }
        while e > s { let p = raw.index(before: e); guard raw[p].isWhitespace else { break }; e = p }
        return String(raw[s..<e])
    }

    private static func cancellationEffects(for phase: Phase) -> [Effect] {
        var effects: [Effect] = []
        if phase.isDebouncing { effects.append(.cancelDebounce) }
        if phase.isApplying { effects.append(.cancelApply) }
        return effects
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event); self = nextState; return effects
    }

    public static func next(from state: Self, on event: Event) -> (Self, [Effect]) {
        var next = state
        switch event {
        case .queryChanged(let rawQuery):
            let query = normalizeQuery(rawQuery)
            guard !query.isEmpty else { return Self.next(from: state, on: .clear) }
            if state.phase.query == query && !state.phase.isIdle { return (state, [.none]) }
            var effects = cancellationEffects(for: state.phase)
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.phase = .debouncing(query: query, generation: gen)
            effects.append(.scheduleDebounce(query: query, generation: gen, delayMs: Self.debounceMs))
            return (next, effects)
        case .debounceFired(let firedGen):
            guard case .debouncing(let q, let activeGen) = state.phase, firedGen == activeGen else { return (state, [.none]) }
            next.phase = .applying(query: q, generation: activeGen)
            return (next, [.beginApply(query: q, generation: activeGen)])
        case .submitImmediate(let rawQuery):
            let query = normalizeQuery(rawQuery)
            guard !query.isEmpty else { return Self.next(from: state, on: .clear) }
            if case .applying(let active, _) = state.phase, active == query { return (state, [.none]) }
            if case .applied(let active, _) = state.phase, active == query { return (state, [.none]) }
            var effects = cancellationEffects(for: state.phase)
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.phase = .applying(query: query, generation: gen)
            effects.append(.beginApply(query: query, generation: gen))
            return (next, effects)
        case .applyCompleted(let finishedGen):
            guard case .applying(let q, let activeGen) = state.phase, finishedGen == activeGen else { return (state, [.none]) }
            next.phase = .applied(query: q, generation: activeGen); return (next, [.none])
        case .applyFailedOrCancelled(let cancelledGen):
            guard case .applying(_, let activeGen) = state.phase, cancelledGen == activeGen else { return (state, [.none]) }
            next.phase = .idle; return (next, [.clearAppliedQuery])
        case .clear, .cancel, .reset:
            guard !state.phase.isIdle else { return (state, [.none]) }
            var effects = cancellationEffects(for: state.phase); effects.append(.clearAppliedQuery)
            next.phase = .idle; return (next, effects)
        }
    }
}

// MARK: - Explicit 900ms Hitstop Confirmation FSM (Monotonic Generation Immunity)

/// Targets supporting 900ms in-place Hitstop checkmark confirmation across the Usage module.
public enum UsageHitstopTarget: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
    case rescan, refreshPrices, copySessionID, copySessionSummary
    case copyStepSummary, copyRequestJSON, copyRequestField, copyActivityCell
}

/// Pure total finite state machine owning 900ms Hitstop confirmations with monotonic `confirmationGeneration` immunity.
public struct UsageHitstopConfirmationMachine: Sendable, Equatable, Hashable {
    public static let hitstopDurationMs: Int = 900

    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        case confirmed(target: UsageHitstopTarget, generation: UInt64)
        public var isConfirmed: Bool { self != .idle }
        public var target: UsageHitstopTarget? { if case .confirmed(let t, _) = self { return t }; return nil }
        public var activeGeneration: UInt64? { if case .confirmed(_, let g) = self { return g }; return nil }
        public func isConfirmed(_ target: UsageHitstopTarget) -> Bool {
            if case .confirmed(let active, _) = self { return active == target }; return false
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case trigger(UsageHitstopTarget), timerFired(generation: UInt64), clearTarget(UsageHitstopTarget), cancel, reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none, cancelTimer, scheduleTimer(generation: UInt64, durationMs: Int)
    }

    public private(set) var phase: Phase
    public private(set) var nextGeneration: UInt64

    public init(phase: Phase = .idle, nextGeneration: UInt64 = 1) {
        self.phase = phase
        self.nextGeneration = sanitizeNextGeneration(nextGeneration, activeGeneration: phase.activeGeneration)
    }

    public var isConfirmed: Bool { phase.isConfirmed }
    public var activeTarget: UsageHitstopTarget? { phase.target }
    public var activeGeneration: UInt64? { phase.activeGeneration }
    public func isConfirmed(_ target: UsageHitstopTarget) -> Bool { phase.isConfirmed(target) }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event); self = nextState; return effects
    }

    public static func next(from state: Self, on event: Event) -> (Self, [Effect]) {
        var next = state
        switch event {
        case .trigger(let target):
            var effects: [Effect] = state.phase.isConfirmed ? [.cancelTimer] : []
            let gen = allocateMonotonicGeneration(&next.nextGeneration)
            next.phase = .confirmed(target: target, generation: gen)
            effects.append(.scheduleTimer(generation: gen, durationMs: Self.hitstopDurationMs))
            return (next, effects)
        case .timerFired(let firedGen):
            guard case .confirmed(_, let activeGen) = state.phase, firedGen == activeGen else { return (state, [.none]) }
            next.phase = .idle; return (next, [.none])
        case .clearTarget(let target):
            guard state.phase.isConfirmed(target) else { return (state, [.none]) }
            next.phase = .idle; return (next, [.cancelTimer])
        case .cancel, .reset:
            guard state.phase.isConfirmed else { return (state, [.none]) }
            next.phase = .idle; return (next, [.cancelTimer])
        }
    }
}
