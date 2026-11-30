/// Explicit 3-state finite state machine governing macOS Dock (`NSApplication.ActivationPolicy`)
/// and Menu Bar visibility.
///
/// Compile-time anti-ghost-process invariant:
/// There is NO state in which both Dock (`isDockVisible`) and Menu Bar (`isMenuBarVisible`) are
/// hidden. Every representable `State` guarantees at least one user-visible entry point.
public struct AppPresentationPolicyMachine: Sendable, Equatable, Hashable {
    public enum State: String, Sendable, Equatable, Hashable, CaseIterable {
        case dockAndMenuBar
        case dockOnly
        case menuBarAccessoryOnly

        public var isDockVisible: Bool {
            switch self {
            case .dockAndMenuBar, .dockOnly:
                return true
            case .menuBarAccessoryOnly:
                return false
            }
        }

        public var isMenuBarVisible: Bool {
            switch self {
            case .dockAndMenuBar, .menuBarAccessoryOnly:
                return true
            case .dockOnly:
                return false
            }
        }

        /// Type-level anti-ghost-process guarantee: always `true` for every representable state.
        public var hasVisibleEntryPoint: Bool {
            isDockVisible || isMenuBarVisible
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case mainWindowVisibilityChanged(isVisible: Bool)
        case menuBarPreferenceChanged(enabled: Bool)
        case reopenRequested
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case setActivationPolicyRegular
        case setActivationPolicyAccessory
        case activateAndOpenMainWindow
    }

    public private(set) var state: State

    public init(initialState: State = .dockAndMenuBar) {
        self.state = initialState
    }

    public init(menuBarEnabled: Bool, mainWindowVisible: Bool = true) {
        if menuBarEnabled {
            self.state = mainWindowVisible ? .dockAndMenuBar : .menuBarAccessoryOnly
        } else {
            self.state = .dockOnly
        }
    }

    public var isDockVisible: Bool {
        state.isDockVisible
    }

    public var isMenuBarVisible: Bool {
        state.isMenuBarVisible
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        // MARK: Main window visibility changes
        case (.dockAndMenuBar, .mainWindowVisibilityChanged(isVisible: true)):
            return []

        case (.dockAndMenuBar, .mainWindowVisibilityChanged(isVisible: false)):
            state = .menuBarAccessoryOnly
            return [.setActivationPolicyAccessory]

        case (.dockOnly, .mainWindowVisibilityChanged(isVisible: true)):
            return []

        case (.dockOnly, .mainWindowVisibilityChanged(isVisible: false)):
            // Without a menu bar entry, the Dock icon MUST remain regular.
            return [.setActivationPolicyRegular]

        case (.menuBarAccessoryOnly, .mainWindowVisibilityChanged(isVisible: true)):
            state = .dockAndMenuBar
            return [.setActivationPolicyRegular]

        case (.menuBarAccessoryOnly, .mainWindowVisibilityChanged(isVisible: false)):
            return []

        // MARK: Menu bar preference changes
        case (.dockAndMenuBar, .menuBarPreferenceChanged(enabled: true)):
            return []

        case (.dockAndMenuBar, .menuBarPreferenceChanged(enabled: false)):
            state = .dockOnly
            return [.setActivationPolicyRegular]

        case (.dockOnly, .menuBarPreferenceChanged(enabled: true)):
            state = .dockAndMenuBar
            return []

        case (.dockOnly, .menuBarPreferenceChanged(enabled: false)):
            return [.setActivationPolicyRegular]

        case (.menuBarAccessoryOnly, .menuBarPreferenceChanged(enabled: true)):
            return []

        case (.menuBarAccessoryOnly, .menuBarPreferenceChanged(enabled: false)):
            // Anti-ghost recovery: menu bar disabled while main window is hidden
            // MUST restore Dock (.regular) AND wake/open the main window immediately.
            state = .dockOnly
            return [.setActivationPolicyRegular, .activateAndOpenMainWindow]

        // MARK: Reopen requests
        case (.dockAndMenuBar, .reopenRequested):
            return [.setActivationPolicyRegular, .activateAndOpenMainWindow]

        case (.dockOnly, .reopenRequested):
            return [.setActivationPolicyRegular, .activateAndOpenMainWindow]

        case (.menuBarAccessoryOnly, .reopenRequested):
            state = .dockAndMenuBar
            return [.setActivationPolicyRegular, .activateAndOpenMainWindow]
        }
    }
}
