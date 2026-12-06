// MARK: - Explicit Status Bar Popover Lifecycle & Appearance Deduplication Machines

/// Pure finite state machine governing `NSStatusItem` + `NSPopover` presentation lifecycle.
///
/// Key guarantees:
/// 1. **Anti-Bounce Suppression**: Clicking the menu bar icon while the popover is open can
///    trigger macOS `.transient` dismissal on `mouseDown` milliseconds before `leftMouseUp`
///    invokes `togglePopover`. A bounded `180ms` transient-close suppression window prevents
///    the popover from flickering right back open on the same click.
/// 2. **Monotonic `openID` Linearizability**: Delayed `popoverDidClose` callbacks from an
///    older open cycle are ignored and can never tear down a newly opened popover.
/// 3. **Zero-Cost Teardown & Liveness**: Every closing transition releases the SwiftUI hosting
///    tree (`releaseHostingTree`) and every reachable state can return cleanly to `.closed`.
public struct StatusBarPopoverLifecycleMachine: Sendable, Equatable {
    public static let transientCloseSuppressMs: UInt64 = 180

    public enum State: Sendable, Equatable {
        case closed
        case open(openID: UInt64)
        case closing(openID: UInt64)
    }

    public enum Event: Sendable, Equatable {
        case statusButtonClicked(nowMs: UInt64)
        case outsideClicked(nowMs: UInt64)
        case programmaticCloseRequested
        case popoverDidClose(openID: UInt64, nowMs: UInt64)
        case visibilityDisabled
    }

    public enum Effect: Sendable, Equatable {
        case openPopover(openID: UInt64)
        case closePopover(openID: UInt64)
        case releaseHostingTree
    }

    public private(set) var state: State
    public private(set) var nextOpenID: UInt64
    public private(set) var lastTransientCloseMs: UInt64?

    public init(initialState: State = .closed) {
        self.state = initialState
        switch initialState {
        case .closed:
            self.nextOpenID = 1
        case .open(let id), .closing(let id):
            self.nextOpenID = id &+ 1
        }
        self.lastTransientCloseMs = nil
    }

    public var activeOpenID: UInt64? {
        switch state {
        case .closed:
            return nil
        case .open(let id), .closing(let id):
            return id
        }
    }

    public var isOpen: Bool {
        if case .open = state { return true }
        return false
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (.closed, .statusButtonClicked(let nowMs)):
            if let closedAt = lastTransientCloseMs,
               nowMs >= closedAt,
               nowMs - closedAt < Self.transientCloseSuppressMs
            {
                lastTransientCloseMs = nil
                return []
            }
            lastTransientCloseMs = nil
            let openID = nextOpenID
            nextOpenID &+= 1
            if nextOpenID == 0 { nextOpenID = 1 }
            state = .open(openID: openID)
            return [.openPopover(openID: openID)]

        case (.closed, .outsideClicked),
             (.closed, .programmaticCloseRequested),
             (.closed, .popoverDidClose),
             (.closed, .visibilityDisabled):
            return []

        case (.open(let openID), .statusButtonClicked):
            lastTransientCloseMs = nil
            state = .closing(openID: openID)
            return [.closePopover(openID: openID), .releaseHostingTree]

        case (.open(let openID), .outsideClicked(let nowMs)):
            lastTransientCloseMs = nowMs
            state = .closing(openID: openID)
            return [.closePopover(openID: openID), .releaseHostingTree]

        case (.open(let openID), .programmaticCloseRequested):
            lastTransientCloseMs = nil
            state = .closing(openID: openID)
            return [.closePopover(openID: openID), .releaseHostingTree]

        case (.open(let activeID), .popoverDidClose(let closedID, let nowMs)):
            guard closedID == activeID else { return [] }
            lastTransientCloseMs = nowMs
            state = .closed
            return [.releaseHostingTree]

        case (.open(let openID), .visibilityDisabled):
            lastTransientCloseMs = nil
            state = .closed
            return [.closePopover(openID: openID), .releaseHostingTree]

        case (.closing(let closingID), .popoverDidClose(let closedID, _)):
            guard closedID == closingID else { return [] }
            state = .closed
            return [.releaseHostingTree]

        case (.closing(let closingID), .statusButtonClicked(let nowMs)):
            // Re-click during transient close window is suppressed; after window or programmatic close, open cleanly.
            if let closedAt = lastTransientCloseMs,
               nowMs >= closedAt,
               nowMs - closedAt < Self.transientCloseSuppressMs
            {
                state = .closed
                lastTransientCloseMs = nil
                return [.releaseHostingTree]
            }
            lastTransientCloseMs = nil
            let openID = nextOpenID
            nextOpenID &+= 1
            if nextOpenID == 0 { nextOpenID = 1 }
            state = .open(openID: openID)
            return [.closePopover(openID: closingID), .openPopover(openID: openID)]

        case (.closing, .outsideClicked):
            return []

        case (.closing, .programmaticCloseRequested):
            state = .closed
            lastTransientCloseMs = nil
            return [.releaseHostingTree]

        case (.closing(let closingID), .visibilityDisabled):
            state = .closed
            lastTransientCloseMs = nil
            return [.closePopover(openID: closingID), .releaseHostingTree]
        }
    }
}

/// Equality-guarded render key for `NSStatusItem` appearance updates.
/// Skips redundant AppKit image/title/tooltip mutations when nothing visually changed.
public struct StatusBarAppearanceKey: Sendable, Equatable, Hashable {
    public let severity: ProxySentinelSeverity
    public let primaryCause: ProxyAlertCause?
    public let shortTag: MenuBarAlertShortTag?
    public let isDarkMenuBar: Bool
    public let language: AppLanguage

    public init(
        severity: ProxySentinelSeverity,
        primaryCause: ProxyAlertCause?,
        shortTag: MenuBarAlertShortTag?,
        isDarkMenuBar: Bool,
        language: AppLanguage
    ) {
        self.severity = severity
        self.primaryCause = primaryCause
        self.shortTag = shortTag
        self.isDarkMenuBar = isDarkMenuBar
        self.language = language
    }
}

/// Static cache key for badged 18×18pt menu bar `NSImage` instances (max 4 entries per process).
public struct StatusBarBadgeCacheKey: Sendable, Equatable, Hashable {
    public enum Tone: Sendable, Equatable, Hashable {
        case warning
        case critical
    }

    public let tone: Tone
    public let isDarkMenuBar: Bool

    public init(tone: Tone, isDarkMenuBar: Bool) {
        self.tone = tone
        self.isDarkMenuBar = isDarkMenuBar
    }
}
