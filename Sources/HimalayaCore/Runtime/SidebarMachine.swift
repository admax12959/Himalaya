/// Discrete hysteresis zones for window-width driven sidebar auto-collapse.
/// Classifying inside `.onGeometryChange` guarantees zero redundant view rebuilds per dragged pixel.
public enum SidebarWidthZone: String, Sendable, Equatable, Hashable, CaseIterable {
    case below728
    case midBelow740
    case midAbove740
    case above752

    public static func classify(_ width: Double) -> SidebarWidthZone {
        if width < 728 { return .below728 }
        if width < 740 { return .midBelow740 }
        if width < 752 { return .midAbove740 }
        return .above752
    }
}

/// Origin of the current sidebar presentation state.
public enum SidebarStateOrigin: String, Sendable, Equatable, Hashable, CaseIterable {
    case auto
    case userOverride
}

/// Explicit 4-state finite state machine governing sidebar collapse/expand with hysteresis
/// and recoverable auto-collapse semantics.
///
/// Key invariants:
/// 1. Expanding manually and then narrowing below 728pt transitions to `.collapsed(origin: .auto)`,
///    so widening back above 752pt ALWAYS restores expansion (eliminates the permanent-lockout bug).
/// 2. Only an explicit user collapse (`.collapsed(origin: .userOverride)`) remains collapsed across
///    window width changes and auto-collapse setting changes until `.toggleCommand` is issued.
/// 3. The `[728, 752)` hysteresis deadband (`.midBelow740`, `.midAbove740`) never mutates state.
/// 4. Disabling `autoCollapse` releases `.collapsed(origin: .auto)` back to `.expanded(origin: .auto)`
///    while preserving `.collapsed(origin: .userOverride)`.
public struct SidebarMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case expanded(origin: SidebarStateOrigin)
        case collapsed(origin: SidebarStateOrigin)

        public var isCollapsed: Bool {
            switch self {
            case .expanded:
                return false
            case .collapsed:
                return true
            }
        }

        public var origin: SidebarStateOrigin {
            switch self {
            case .expanded(let origin), .collapsed(let origin):
                return origin
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case toggleCommand
        case widthZoneChanged(SidebarWidthZone, autoCollapseEnabled: Bool)
        case autoCollapseSettingChanged(Bool, currentZone: SidebarWidthZone)
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case setCollapsed(Bool)
    }

    public private(set) var state: State

    public init(initialState: State = .expanded(origin: .auto)) {
        self.state = initialState
    }

    public var isCollapsed: Bool {
        state.isCollapsed
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        let previousCollapsed = state.isCollapsed

        switch (state, event) {
        case (.expanded, .toggleCommand):
            state = .collapsed(origin: .userOverride)

        case (.collapsed, .toggleCommand):
            state = .expanded(origin: .userOverride)

        case (_, .widthZoneChanged(let zone, let autoCollapseEnabled)):
            guard autoCollapseEnabled else {
                return []
            }
            reconcileForAutoCollapse(zone: zone)

        case (_, .autoCollapseSettingChanged(let enabled, let currentZone)):
            if enabled {
                reconcileForAutoCollapse(zone: currentZone)
            } else if case .collapsed(origin: .auto) = state {
                state = .expanded(origin: .auto)
            }
        }

        if state.isCollapsed != previousCollapsed {
            return [.setCollapsed(state.isCollapsed)]
        }
        return []
    }

    private mutating func reconcileForAutoCollapse(zone: SidebarWidthZone) {
        switch (state, zone) {
        case (.expanded, .below728):
            state = .collapsed(origin: .auto)

        case (.collapsed(origin: .auto), .above752):
            state = .expanded(origin: .auto)

        case (.expanded(origin: .userOverride), .above752):
            state = .expanded(origin: .auto)

        case (.collapsed(origin: .userOverride), _):
            break

        case (.collapsed(origin: .auto), .below728),
             (.expanded(origin: .auto), .above752),
             (_, .midBelow740),
             (_, .midAbove740):
            break
        }
    }
}
