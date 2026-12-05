/// Exhaustive set of fail-closed block reasons for launching Antigravity (App or CLI).
public enum LaunchBlockReason: String, Sendable, Equatable, Hashable, CaseIterable {
    case unreachable
    case httpOnlyPort
    case authRequired
    case egressBlocked
    case internetFailed
    case policyViolation
    case originalAppRunning
    case targetUnavailable
    case cancelled
}

/// Explicit lifecycle state for the direct-launched original Antigravity process.
/// Replaces loose boolean + optional PID combinations in UI state.
public enum DirectLaunchProcessState: Sendable, Equatable, Hashable {
    case notRunning
    case launching
    case running(pid: Int32)

    public var isRunning: Bool {
        if case .running = self {
            return true
        }
        return false
    }

    public var isLaunching: Bool {
        self == .launching
    }

    public var pid: Int32? {
        if case .running(let pid) = self {
            return pid
        }
        return nil
    }
}

/// v2 explicit finite state machine governing the Antigravity direct-launch gate.
///
/// Key invariants:
/// 1. Single-instance conflict check is NEVER skipped: `.startLaunch` from `.idle` or `.blocked`
///    always enters `.checkingConflict` first.
/// 2. Zero duplicate probing: when pre-launch diagnostics are enabled, the gate delegates to
///    `NetworkDiagnosticsMachine` keyed by a strict `runID`.
/// 3. Stale `runID` isolation: `.diagnosticsPassed` / `.diagnosticsBlocked` callbacks whose `runID`
///    does not match the active `.runningDiagnostics(runID:)` are ignored as no-ops (`[.none]`).
/// 4. Effect soundness & 100% reachability: `.execTarget` is emitted exclusively upon entering
///    `.readyToExec(viaDiagnosticsGate:)`, `.reportBlocked(reason)` is emitted exclusively upon
///    entering `.blocked(reason:)`, and all 9 `LaunchBlockReason.allCases` are reachable with zero deadlock.
public struct LaunchGateMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case checkingConflict
        case runningDiagnostics(runID: UInt64)
        case readyToExec(viaDiagnosticsGate: Bool)
        case blocked(reason: LaunchBlockReason)

        public var isBusy: Bool {
            switch self {
            case .checkingConflict, .runningDiagnostics:
                return true
            case .idle, .readyToExec, .blocked:
                return false
            }
        }

        public var isReadyToExec: Bool {
            if case .readyToExec = self {
                return true
            }
            return false
        }

        public var activeDiagnosticsRunID: UInt64? {
            if case .runningDiagnostics(let runID) = self {
                return runID
            }
            return nil
        }

        public var blockReason: LaunchBlockReason? {
            if case .blocked(let reason) = self {
                return reason
            }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startLaunch(requireDiagnostics: Bool)
        case conflictDetected
        case conflictCleared(requireDiagnostics: Bool, diagnosticsRunID: UInt64)
        /// Diagnostics session produced a launch-permitting verdict (`.ready` or `.restricted`).
        case diagnosticsPassed(runID: UInt64)
        case diagnosticsBlocked(runID: UInt64, reason: LaunchBlockReason)
        case cancel
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case checkSingleInstanceConflict
        case triggerDiagnostics(runID: UInt64)
        case cancelDiagnostics(runID: UInt64)
        case execTarget
        case reportBlocked(LaunchBlockReason)
    }

    public private(set) var state: State

    public init(initialState: State = .idle) {
        self.state = initialState
    }

    public var isBusy: Bool {
        state.isBusy
    }

    public var activeDiagnosticsRunID: UInt64? {
        state.activeDiagnosticsRunID
    }

    public var blockReason: LaunchBlockReason? {
        state.blockReason
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (_, .reset):
            state = .idle
            return [.none]

        case (.idle, .startLaunch), (.blocked, .startLaunch):
            // Single-instance check is mandatory regardless of `requireDiagnostics`.
            state = .checkingConflict
            return [.checkSingleInstanceConflict]

        case (.checkingConflict, .conflictDetected):
            state = .blocked(reason: .originalAppRunning)
            return [.reportBlocked(.originalAppRunning)]

        case (.checkingConflict, .conflictCleared(let requireDiagnostics, let diagnosticsRunID)):
            if requireDiagnostics {
                state = .runningDiagnostics(runID: diagnosticsRunID)
                return [.triggerDiagnostics(runID: diagnosticsRunID)]
            } else {
                state = .readyToExec(viaDiagnosticsGate: false)
                return [.execTarget]
            }

        case (.checkingConflict, .cancel):
            state = .blocked(reason: .cancelled)
            return [.reportBlocked(.cancelled)]

        case (.runningDiagnostics(let activeRunID), .diagnosticsPassed(let runID)):
            guard runID == activeRunID else {
                return [.none]
            }
            state = .readyToExec(viaDiagnosticsGate: true)
            return [.execTarget]

        case (.runningDiagnostics(let activeRunID), .diagnosticsBlocked(let runID, let reason)):
            guard runID == activeRunID else {
                return [.none]
            }
            state = .blocked(reason: reason)
            return [.reportBlocked(reason)]

        case (.runningDiagnostics(let activeRunID), .cancel):
            state = .blocked(reason: .cancelled)
            return [.cancelDiagnostics(runID: activeRunID), .reportBlocked(.cancelled)]

        default:
            return [.none]
        }
    }
}
