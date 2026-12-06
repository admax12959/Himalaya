// MARK: - Usage P1 Explicit Total UI State Machines (Zero Implicit State)

/// Attribution card lens inside the Usage Overview tab (`项目 | 模型 | 档位 | 客户端`).
public enum UsageAttributionLens: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case workspaces
    case models
    case effortTiers
    case clientSurfaces

    public var id: String { rawValue }
}

/// Activity Rhythm heatmap lens inside the Usage Overview tab (`星期×小时 | 24 周日历`).
public enum UsageActivityViewMode: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case weekdayHour
    case calendar24Weeks

    public var id: String { rawValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? ""
        switch raw {
        case "weekdayHour":
            self = .weekdayHour
        case "calendar24Weeks", "calendar13Weeks":
            self = .calendar24Weeks
        default:
            self = .weekdayHour
        }
    }
}

/// Session list sort order inside the Usage Sessions tab.
public enum UsageSessionSortKey: String, Sendable, Equatable, Hashable, Codable, CaseIterable, Identifiable {
    case costDescending
    case recentDescending
    case amplificationDescending
    case tokensDescending

    public var id: String { rawValue }
}

/// Mutually exclusive inspection sheet target for the Usage workspace.
/// Simultaneous session + request sheet presentation is compile-time impossible.
public enum UsageInspectionTarget: Sendable, Equatable, Hashable, Identifiable {
    case session(rootConversationID: String)
    case request(turnKey: TurnKey)

    public var id: String {
        switch self {
        case .session(let rootID):
            return "session:\(rootID)"
        case .request(let key):
            return "request:\(key.conversationID)#\(key.stepIndex)"
        }
    }

    public var sessionID: String? {
        if case .session(let rootID) = self { return rootID }
        return nil
    }

    public var requestKey: TurnKey? {
        if case .request(let key) = self { return key }
        return nil
    }
}

/// Explicit workspace filter state for the Usage Sessions tab (zero loose optional ID/name pairs).
public enum UsageWorkspaceFilterState: Sendable, Equatable, Hashable {
    case all
    case workspace(id: String, displayName: String)

    public var workspaceID: String? {
        if case .workspace(let id, _) = self { return id }
        return nil
    }

    public var displayName: String? {
        if case .workspace(_, let name) = self { return name }
        return nil
    }

    public var isFiltered: Bool {
        self != .all
    }
}

/// Pure total finite state machine owning all Usage workspace navigation, filtering,
/// tree expansion, and mutually-exclusive sheet inspection state.
public struct UsageNavigationMachine: Sendable, Equatable, Hashable {
    public enum Event: Sendable, Equatable, Hashable {
        case selectTab(UsageViewTab)
        case selectAttributionLens(UsageAttributionLens)
        case selectActivityViewMode(UsageActivityViewMode)
        case drillIntoWorkspace(id: String, displayName: String)
        case clearWorkspaceFilter
        case selectSessionSort(UsageSessionSortKey)
        case toggleSessionExpanded(rootConversationID: String)
        case openInspection(UsageInspectionTarget)
        case dismissInspection
        case reconcileSnapshot(
            validWorkspaceIDs: Set<String>,
            validSessionIDs: Set<String>,
            validRequestKeys: Set<TurnKey>,
            workspaceDisplayNames: [String: String] = [:]
        )
    }

    public private(set) var activeTab: UsageViewTab
    public private(set) var attributionLens: UsageAttributionLens
    public private(set) var activityViewMode: UsageActivityViewMode
    public private(set) var workspaceFilter: UsageWorkspaceFilterState
    public private(set) var sessionSort: UsageSessionSortKey
    public private(set) var inspectionTarget: UsageInspectionTarget?
    public private(set) var expandedSessionIDs: Set<String>

    public init(
        activeTab: UsageViewTab = .overview,
        attributionLens: UsageAttributionLens = .workspaces,
        activityViewMode: UsageActivityViewMode = .weekdayHour,
        workspaceFilter: UsageWorkspaceFilterState = .all,
        sessionSort: UsageSessionSortKey = .costDescending,
        inspectionTarget: UsageInspectionTarget? = nil,
        expandedSessionIDs: Set<String> = []
    ) {
        self.activeTab = activeTab
        self.attributionLens = attributionLens
        self.activityViewMode = activityViewMode
        self.workspaceFilter = workspaceFilter
        self.sessionSort = sessionSort
        self.inspectionTarget = inspectionTarget
        self.expandedSessionIDs = expandedSessionIDs
    }

    public mutating func transition(_ event: Event) {
        self = Self.next(from: self, on: event)
    }

    public static func next(from state: UsageNavigationMachine, on event: Event) -> UsageNavigationMachine {
        var next = state
        switch event {
        case .selectTab(let tab):
            next.activeTab = tab

        case .selectAttributionLens(let lens):
            next.attributionLens = lens

        case .selectActivityViewMode(let mode):
            next.activityViewMode = mode

        case .drillIntoWorkspace(let id, let displayName):
            next.workspaceFilter = .workspace(id: id, displayName: displayName)
            next.activeTab = .sessions

        case .clearWorkspaceFilter:
            next.workspaceFilter = .all

        case .selectSessionSort(let sort):
            next.sessionSort = sort

        case .toggleSessionExpanded(let rootID):
            if next.expandedSessionIDs.contains(rootID) {
                next.expandedSessionIDs.remove(rootID)
            } else {
                next.expandedSessionIDs.insert(rootID)
            }

        case .openInspection(let target):
            next.inspectionTarget = target

        case .dismissInspection:
            next.inspectionTarget = nil

        case .reconcileSnapshot(
            let validWorkspaceIDs,
            let validSessionIDs,
            let validRequestKeys,
            let workspaceDisplayNames
        ):
            if case .workspace(let id, let existingName) = next.workspaceFilter {
                if !validWorkspaceIDs.contains(id) {
                    next.workspaceFilter = .all
                } else if let updatedName = workspaceDisplayNames[id], updatedName != existingName {
                    next.workspaceFilter = .workspace(id: id, displayName: updatedName)
                }
            }

            if let target = next.inspectionTarget {
                switch target {
                case .session(let rootID):
                    if !validSessionIDs.contains(rootID) {
                        next.inspectionTarget = nil
                    }
                case .request(let key):
                    if !validRequestKeys.contains(key) {
                        next.inspectionTarget = nil
                    }
                }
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
    public enum HoverPhase: Sendable, Equatable, Hashable {
        case idle
        case hovering(pointID: String, generation: UInt64)
        case leavingGrace(pointID: String, generation: UInt64)

        public var pointID: String? {
            switch self {
            case .idle:
                return nil
            case .hovering(let id, _), .leavingGrace(let id, _):
                return id
            }
        }

        public var activeGeneration: UInt64? {
            switch self {
            case .idle:
                return nil
            case .hovering(_, let gen), .leavingGrace(_, let gen):
                return gen
            }
        }
    }

    public enum SelectionState: Sendable, Equatable, Hashable {
        case none
        case selected(pointID: String)

        public var pointID: String? {
            if case .selected(let id) = self { return id }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case pointerHovered(nearestID: String?)
        case pointerExited
        case graceTimerFired(generation: UInt64)
        case pointTapped(pointID: String)
        case clearSelection
        case reconcilePoints(validIDs: Set<String>)
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case scheduleGraceTimer(generation: UInt64)
        case cancelGraceTimer
        case openTarget(pointID: String)
    }

    public private(set) var hoverPhase: HoverPhase
    public private(set) var selection: SelectionState
    public private(set) var nextGeneration: UInt64

    public init(
        hoverPhase: HoverPhase = .idle,
        selection: SelectionState = .none,
        nextGeneration: UInt64 = 1
    ) {
        self.hoverPhase = hoverPhase
        self.selection = selection
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    /// Active point displayed in the readout bar & focus ring: hovered point takes precedence over selected ring.
    public var activePointID: String? {
        hoverPhase.pointID ?? selection.pointID
    }

    public var hoveredPointID: String? {
        hoverPhase.pointID
    }

    public var selectedPointID: String? {
        selection.pointID
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event)
        self = nextState
        return effects
    }

    private static func allocateGeneration(_ counter: inout UInt64) -> UInt64 {
        let allocated = counter == 0 ? 1 : counter
        var incremented = allocated &+ 1
        if incremented == 0 { incremented = 1 }
        counter = incremented
        return allocated
    }

    public static func next(
        from state: UsageScatterInteractionMachine,
        on event: Event
    ) -> (UsageScatterInteractionMachine, [Effect]) {
        var next = state

        switch event {
        case .pointerHovered(let nearestID):
            if let pointID = nearestID {
                switch state.hoverPhase {
                case .hovering(let existingID, _) where existingID == pointID:
                    return (state, [.none])

                case .leavingGrace:
                    let gen = allocateGeneration(&next.nextGeneration)
                    next.hoverPhase = .hovering(pointID: pointID, generation: gen)
                    return (next, [.cancelGraceTimer])

                case .idle, .hovering:
                    let gen = allocateGeneration(&next.nextGeneration)
                    next.hoverPhase = .hovering(pointID: pointID, generation: gen)
                    return (next, [.none])
                }
            } else {
                switch state.hoverPhase {
                case .hovering(let existingID, _):
                    let gen = allocateGeneration(&next.nextGeneration)
                    next.hoverPhase = .leavingGrace(pointID: existingID, generation: gen)
                    return (next, [.scheduleGraceTimer(generation: gen)])
                case .idle, .leavingGrace:
                    return (state, [.none])
                }
            }

        case .pointerExited:
            if case .hovering(let existingID, _) = state.hoverPhase {
                let gen = allocateGeneration(&next.nextGeneration)
                next.hoverPhase = .leavingGrace(pointID: existingID, generation: gen)
                return (next, [.scheduleGraceTimer(generation: gen)])
            }
            return (state, [.none])

        case .graceTimerFired(let firedGen):
            if case .leavingGrace(_, let activeGen) = state.hoverPhase, activeGen == firedGen {
                next.hoverPhase = .idle
                return (next, [.none])
            }
            return (state, [.none])

        case .pointTapped(let pointID):
            var effects: [Effect] = []
            if case .leavingGrace = state.hoverPhase {
                effects.append(.cancelGraceTimer)
            }
            let gen = allocateGeneration(&next.nextGeneration)
            next.hoverPhase = .hovering(pointID: pointID, generation: gen)
            next.selection = .selected(pointID: pointID)
            effects.append(.openTarget(pointID: pointID))
            return (next, effects)

        case .clearSelection:
            guard state.selection != .none else { return (state, [.none]) }
            next.selection = .none
            return (next, [.none])

        case .reconcilePoints(let validIDs):
            var effects: [Effect] = []
            if case .selected(let selectedID) = next.selection, !validIDs.contains(selectedID) {
                next.selection = .none
            }
            if let hoveredID = next.hoverPhase.pointID, !validIDs.contains(hoveredID) {
                if case .leavingGrace = next.hoverPhase {
                    effects.append(.cancelGraceTimer)
                }
                next.hoverPhase = .idle
            }
            return (next, effects.isEmpty ? [.none] : effects)

        case .reset:
            var effects: [Effect] = []
            if case .leavingGrace = state.hoverPhase {
                effects.append(.cancelGraceTimer)
            }
            let gen = allocateGeneration(&next.nextGeneration)
            _ = gen
            next.hoverPhase = .idle
            next.selection = .none
            return (next, effects.isEmpty ? [.none] : effects)
        }
    }
}

// MARK: - Explicit Hysteresis Responsive Layout FSMs (Zero Loose `hasMeasuredWidth` Booleans)

/// Explicit 3-state hysteresis layout FSM for the 3-tab Usage toolbar row (`Overview | Sessions | Requests`).
/// `.unmeasured` defaults to two-row presentation so remounting across `.scrolling` <-> `.fillViewport`
/// can never trigger a `minWidth` feedback deadlock on 640×560 viewports.
public enum UsageTabToolbarLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured
    case twoRows
    case singleRow

    public static let breakpoint: Double = 620.0
    public static let hysteresisHalfBand: Double = 7.0

    public var isTwoRows: Bool {
        self != .singleRow
    }

    public mutating func transition(width: Double) {
        self = Self.next(from: self, width: width)
    }

    public static func next(from state: UsageTabToolbarLayoutMachine, width: Double) -> UsageTabToolbarLayoutMachine {
        guard width.isFinite, width > 0 else { return state }
        switch state {
        case .unmeasured:
            return width < breakpoint ? .twoRows : .singleRow
        case .singleRow:
            return width < (breakpoint - hysteresisHalfBand) ? .twoRows : .singleRow
        case .twoRows:
            return width >= (breakpoint + hysteresisHalfBand) ? .singleRow : .twoRows
        }
    }
}

/// Explicit 3-state hysteresis layout FSM for the Hero FinOps 3-item ledger row (`<560pt` stacked 3-row fallback).
public enum UsageFinOpsLedgerLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured
    case stacked
    case inline

    public static let breakpoint: Double = 560.0
    public static let hysteresisHalfBand: Double = 7.0

    public var isStacked: Bool {
        self == .stacked
    }

    public mutating func transition(width: Double) {
        self = Self.next(from: self, width: width)
    }

    public static func next(from state: UsageFinOpsLedgerLayoutMachine, width: Double) -> UsageFinOpsLedgerLayoutMachine {
        guard width.isFinite, width > 0 else { return state }
        switch state {
        case .unmeasured:
            return width < breakpoint ? .stacked : .inline
        case .inline:
            return width < (breakpoint - hysteresisHalfBand) ? .stacked : .inline
        case .stacked:
            return width >= (breakpoint + hysteresisHalfBand) ? .inline : .stacked
        }
    }
}

/// Explicit 3-state hysteresis layout FSM for compact (`<520pt`) vs regular table/scatter rows.
public enum UsageCompactRowLayoutMachine: Sendable, Equatable, Hashable {
    case unmeasured
    case compact
    case regular

    public static let breakpoint: Double = 520.0
    public static let hysteresisHalfBand: Double = 7.0

    public var isCompact: Bool {
        self == .compact
    }

    public mutating func transition(width: Double) {
        self = Self.next(from: self, width: width)
    }

    public static func next(from state: UsageCompactRowLayoutMachine, width: Double) -> UsageCompactRowLayoutMachine {
        guard width.isFinite, width > 0 else { return state }
        switch state {
        case .unmeasured:
            return width < breakpoint ? .compact : .regular
        case .regular:
            return width < (breakpoint - hysteresisHalfBand) ? .compact : .regular
        case .compact:
            return width >= (breakpoint + hysteresisHalfBand) ? .regular : .compact
        }
    }
}

// MARK: - Explicit Structured Export FSM (Single-Flight + Monotonic Generation Immunity)

/// Pure total finite state machine guarding off-main-actor CSV/JSON usage exports.
/// Guarantees single-flight execution, monotonic generation immunity (stale completions are pure no-ops),
/// and bounded liveness back to `.idle` on finish, cancel, or failure.
public struct UsageExportMachine: Sendable, Equatable, Hashable {
    public enum Phase: Sendable, Equatable, Hashable {
        case idle
        case running(generation: UInt64, scope: UsageExportScope, format: UsageExportFormat)

        public var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        public var activeGeneration: UInt64? {
            if case .running(let gen, _, _) = self { return gen }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start(scope: UsageExportScope, format: UsageExportFormat)
        case finish(generation: UInt64)
        case cancel(generation: UInt64)
        case fail(generation: UInt64)
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case beginExport(generation: UInt64, scope: UsageExportScope, format: UsageExportFormat)
        case cancelActiveExport(generation: UInt64)
    }

    public private(set) var phase: Phase
    public private(set) var nextGeneration: UInt64

    public init(phase: Phase = .idle, nextGeneration: UInt64 = 1) {
        self.phase = phase
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    public var isRunning: Bool {
        phase.isRunning
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        let (nextState, effects) = Self.next(from: self, on: event)
        self = nextState
        return effects
    }

    private static func allocateGeneration(_ counter: inout UInt64) -> UInt64 {
        let allocated = counter == 0 ? 1 : counter
        var incremented = allocated &+ 1
        if incremented == 0 { incremented = 1 }
        counter = incremented
        return allocated
    }

    public static func next(
        from state: UsageExportMachine,
        on event: Event
    ) -> (UsageExportMachine, [Effect]) {
        var next = state

        switch event {
        case .start(let scope, let format):
            // Single-flight guard: ignore overlapping export requests while one is already active.
            guard state.phase == .idle else {
                return (state, [.none])
            }
            let gen = allocateGeneration(&next.nextGeneration)
            next.phase = .running(generation: gen, scope: scope, format: format)
            return (next, [.beginExport(generation: gen, scope: scope, format: format)])

        case .finish(let gen):
            guard case .running(let activeGen, _, _) = state.phase, activeGen == gen else {
                return (state, [.none])
            }
            next.phase = .idle
            return (next, [.none])

        case .cancel(let gen):
            guard case .running(let activeGen, _, _) = state.phase, activeGen == gen else {
                return (state, [.none])
            }
            next.phase = .idle
            return (next, [.cancelActiveExport(generation: activeGen)])

        case .fail(let gen):
            guard case .running(let activeGen, _, _) = state.phase, activeGen == gen else {
                return (state, [.none])
            }
            next.phase = .idle
            return (next, [.none])

        case .reset:
            if case .running(let activeGen, _, _) = state.phase {
                _ = allocateGeneration(&next.nextGeneration)
                next.phase = .idle
                return (next, [.cancelActiveExport(generation: activeGen)])
            }
            return (state, [.none])
        }
    }
}
