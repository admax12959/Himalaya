import Foundation

public enum LaunchedAppKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case originalTarget
    case himalayaRuntimeCopy
    case himalayaSelf
    case unrelated
}

/// Explicit finite state machine guarding against accidental direct launch of the original app.
///
/// Safety invariants:
/// 1. Unconditional target isolation: NEVER intercepts `himalayaRuntimeCopy`, `himalayaSelf`,
///    `unrelated`, or invalid (`pid <= 0`) processes regardless of `safeMode`.
/// 2. Single-flight protection (`safeMode == true`): while `.intercepting`, ignores overlapping
///    launches until `.interceptionCompleted` returns the machine to `.watching`, preventing
///    re-entrant terminate/relaunch storms. When `safeMode == false`, a distinct `.originalTarget`
///    PID may preempt an in-flight interception while still enforcing invariant (1) and never
///    re-terminating the same active PID.
public struct OriginalAppGuardMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case disabled
        case watching
        case intercepting(pid: Int32)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case enable
        case disable
        case appLaunched(pid: Int32, kind: LaunchedAppKind)
        case interceptionCompleted
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case terminateOriginalAndRelaunchIsolated(pid: Int32)
    }

    public let safeMode: Bool
    public private(set) var state: State

    public init(safeMode: Bool = true, initialState: State = .disabled) {
        self.safeMode = safeMode
        self.state = initialState
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (.disabled, .enable):
            state = .watching
            return [.none]

        case (.watching, .disable), (.intercepting, .disable):
            state = .disabled
            return [.none]

        case (.watching, .appLaunched(let pid, let kind)):
            // Unconditional safety invariant: NEVER intercept himalayaRuntimeCopy, himalayaSelf, or unrelated apps.
            guard kind == .originalTarget, pid > 0 else {
                return [.none]
            }
            state = .intercepting(pid: pid)
            return [.terminateOriginalAndRelaunchIsolated(pid: pid)]

        case (.intercepting(let activePid), .appLaunched(let pid, let kind)):
            // Single-flight protection in safeMode prevents overlapping terminate/relaunch storms.
            guard !safeMode, kind == .originalTarget, pid > 0, pid != activePid else {
                return [.none]
            }
            state = .intercepting(pid: pid)
            return [.terminateOriginalAndRelaunchIsolated(pid: pid)]

        case (.intercepting, .interceptionCompleted):
            state = .watching
            return [.none]

        default:
            return [.none]
        }
    }
}
