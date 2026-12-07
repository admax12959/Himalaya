public import Foundation

/// Independent launch target inside the dual-target Antigravity cockpit.
/// `app` (`Antigravity.app`) and `cli` (`agy` interactive CLI) each own an independent
/// `AntigravityTargetLifecycleMachine` and may run, gate, and stop concurrently.
public enum AntigravityLaunchTarget: String, CaseIterable, Sendable, Equatable, Hashable, Codable, Identifiable {
    case app
    case cli

    public var id: String { rawValue }
}

/// Explicit per-target finite state machine governing one Antigravity launch target (`app` or `cli`).
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` and proven exhaustively by BFS):
/// 1. **Mandatory pre-launch gate (anti-bypass)**: `.launching` is reachable exclusively from
///    `.gating(generation:)` upon a matching `.gatePassed(generation:)`; `.running` is reachable
///    exclusively from `.launching(generation:)` upon a matching `.launchSucceeded(generation:pid:ignitedAt:)`
///    with strictly positive `pid > 0`, from `.stopping(pid:)` on stop failure/timeout (live-PID continuity),
///    or from `.idle` via verified post-restart `.reattachManagedProcess(pid:ignitedAt:)` with `pid > 0`.
/// 2. **Managed-PID-only graceful stop & 800ms Coyote Time**: `.terminateManagedProcess` is emitted
///    exclusively when transitioning from `.running(pid:ignitedAt:)` to `.stopping(pid:)` after
///    `stopCoyoteGuardInterval` (800ms) has elapsed (with negative clock skew failing open to preserve liveness).
/// 3. **Single-flight & linearizability**: `.requestLaunch` is ignored while busy or running; stale
///    `generation` or mismatched `pid` async completions are dropped as strict no-ops (`[.none]`).
/// 4. **Config invalidation safety**: `.invalidate` never drops an active `.launching`, `.running`,
///    or `.stopping` target; it cleanly cancels `.gating` and clears `.blocked` to `.idle`.
/// 5. **Liveness & deadlock freedom**: Every in-flight state (`.gating`, `.launching`, `.stopping`)
///    has bounded completion, timeout/failure, cancel (where applicable), and reset paths.
public struct AntigravityTargetLifecycleMachine: Sendable, Equatable, Hashable {
    /// Post-ignition Coyote Time window preventing accidental double-click stop right after launch.
    public static let stopCoyoteGuardInterval: TimeInterval = 0.8

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case gating(generation: UInt64)
        case launching(generation: UInt64)
        case running(pid: Int32, ignitedAt: Date)
        case stopping(pid: Int32)
        case blocked(reason: LaunchBlockReason)
        case failed(message: String)

        public var isIdle: Bool {
            if case .idle = self { return true }
            return false
        }

        public var isGating: Bool {
            if case .gating = self { return true }
            return false
        }

        public var isLaunching: Bool {
            if case .launching = self { return true }
            return false
        }

        public var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        public var isStopping: Bool {
            if case .stopping = self { return true }
            return false
        }

        public var isBlocked: Bool {
            if case .blocked = self { return true }
            return false
        }

        public var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }

        public var isBusy: Bool {
            switch self {
            case .gating, .launching, .stopping:
                return true
            case .idle, .running, .blocked, .failed:
                return false
            }
        }

        /// Active monotonic generation (`0` outside `.gating` and `.launching`).
        public var activeGeneration: UInt64 {
            switch self {
            case .gating(let generation), .launching(let generation):
                return generation
            case .idle, .running, .stopping, .blocked, .failed:
                return 0
            }
        }

        /// Himalaya-managed process identifier when `.running` or `.stopping`; `nil` otherwise.
        public var managedPID: Int32? {
            switch self {
            case .running(let pid, _), .stopping(let pid):
                return pid
            case .idle, .gating, .launching, .blocked, .failed:
                return nil
            }
        }

        /// Timestamp when the managed process entered `.running`.
        public var ignitedAt: Date? {
            if case .running(_, let ignitedAt) = self {
                return ignitedAt
            }
            return nil
        }

        public var blockReason: LaunchBlockReason? {
            if case .blocked(let reason) = self {
                return reason
            }
            return nil
        }

        public var failureMessage: String? {
            if case .failed(let message) = self {
                return message
            }
            return nil
        }

        /// Returns `true` during the 800ms post-ignition Coyote Time window while `.running`.
        /// Negative elapsed intervals (e.g., backward wall-clock jump) do not trap the guard.
        public func coyoteGuardActive(now: Date) -> Bool {
            guard case .running(_, let ignitedAt) = self else {
                return false
            }
            let elapsed = now.timeIntervalSince(ignitedAt)
            return elapsed >= 0 && elapsed < AntigravityTargetLifecycleMachine.stopCoyoteGuardInterval
        }

        /// Remaining Coyote Time seconds before `.requestStop(now:)` is accepted (`0` when ready to stop or not running).
        public func remainingCoyoteGuardInterval(now: Date) -> TimeInterval {
            guard case .running(_, let ignitedAt) = self else {
                return 0
            }
            let elapsed = now.timeIntervalSince(ignitedAt)
            guard elapsed >= 0, elapsed < AntigravityTargetLifecycleMachine.stopCoyoteGuardInterval else {
                return 0
            }
            return AntigravityTargetLifecycleMachine.stopCoyoteGuardInterval - elapsed
        }

        /// Returns `true` iff the target is `.running` and outside the 800ms Coyote Time guard.
        public func canStop(now: Date) -> Bool {
            guard case .running = self else {
                return false
            }
            return !coyoteGuardActive(now: now)
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case requestLaunch
        case gatePassed(generation: UInt64)
        case gateBlocked(generation: UInt64, reason: LaunchBlockReason)
        case gateTimedOut(generation: UInt64)
        case launchSucceeded(generation: UInt64, pid: Int32, ignitedAt: Date)
        case launchFailed(generation: UInt64, message: String)
        case launchTimedOut(generation: UInt64)
        case reattachManagedProcess(pid: Int32, ignitedAt: Date)
        case requestStop(now: Date)
        case stopCompleted(pid: Int32)
        case stopFailed(pid: Int32, message: String)
        case stopTimedOut(pid: Int32)
        case processExited(pid: Int32)
        case cancel
        case invalidate
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case beginDiagnosticsGate(target: AntigravityLaunchTarget, generation: UInt64)
        case cancelDiagnosticsGate(target: AntigravityLaunchTarget, generation: UInt64)
        case launchTarget(target: AntigravityLaunchTarget, generation: UInt64)
        case cancelLaunch(target: AntigravityLaunchTarget, generation: UInt64)
        case terminateManagedProcess(target: AntigravityLaunchTarget, pid: Int32)
    }

    public let target: AntigravityLaunchTarget
    public private(set) var state: State
    public private(set) var nextGeneration: UInt64
    private var lastIgnitedAt: Date?
    public private(set) var lastStopFailureMessage: String?

    public init(
        target: AntigravityLaunchTarget,
        initialState: State = .idle,
        nextGeneration: UInt64 = 1
    ) {
        self.target = target
        self.state = initialState
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        if case .running(_, let ignitedAt) = initialState {
            self.lastIgnitedAt = ignitedAt
        } else {
            self.lastIgnitedAt = nil
        }
        self.lastStopFailureMessage = nil
    }

    public var isIdle: Bool { state.isIdle }
    public var isGating: Bool { state.isGating }
    public var isLaunching: Bool { state.isLaunching }
    public var isRunning: Bool { state.isRunning }
    public var isStopping: Bool { state.isStopping }
    public var isBlocked: Bool { state.isBlocked }
    public var isFailed: Bool { state.isFailed }
    public var isBusy: Bool { state.isBusy }
    public var activeGeneration: UInt64 { state.activeGeneration }
    public var managedPID: Int32? { state.managedPID }
    public var ignitedAt: Date? { state.ignitedAt }
    public var blockReason: LaunchBlockReason? { state.blockReason }
    public var failureMessage: String? { state.failureMessage ?? lastStopFailureMessage }

    public func coyoteGuardActive(now: Date) -> Bool {
        state.coyoteGuardActive(now: now)
    }

    public func remainingCoyoteGuardInterval(now: Date) -> TimeInterval {
        state.remainingCoyoteGuardInterval(now: now)
    }

    public func canStop(now: Date) -> Bool {
        state.canStop(now: now)
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            switch state {
            case .running, .stopping:
                // Never silently discard a live Himalaya-managed PID; only process exit or
                // explicit user Stop -> stopCompleted clears a tracked process.
                return [.none]
            case .idle, .gating, .launching, .blocked, .failed:
                state = .idle
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                return [.none]
            }

        case .requestLaunch:
            switch state {
            case .idle, .blocked, .failed:
                let generation = allocateGeneration()
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                state = .gating(generation: generation)
                return [.beginDiagnosticsGate(target: target, generation: generation)]
            case .gating, .launching, .running, .stopping:
                return [.none]
            }

        case .gatePassed(let generation):
            guard case .gating(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            state = .launching(generation: activeGen)
            return [.launchTarget(target: target, generation: activeGen)]

        case .gateBlocked(let generation, let reason):
            guard case .gating(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            state = .blocked(reason: reason)
            return [.none]

        case .gateTimedOut(let generation):
            guard case .gating(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            state = .blocked(reason: .internetFailed)
            return [.cancelDiagnosticsGate(target: target, generation: activeGen)]

        case .launchSucceeded(let generation, let pid, let ignitedAt):
            guard case .launching(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            guard pid > 0 else {
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                state = .failed(message: "Invalid process identifier")
                return [.none]
            }
            lastIgnitedAt = ignitedAt
            lastStopFailureMessage = nil
            state = .running(pid: pid, ignitedAt: ignitedAt)
            return [.none]

        case .launchFailed(let generation, let message):
            guard case .launching(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            lastIgnitedAt = nil
            lastStopFailureMessage = nil
            state = .failed(message: message)
            return [.none]

        case .launchTimedOut(let generation):
            guard case .launching(let activeGen) = state, generation == activeGen else {
                return [.none]
            }
            lastIgnitedAt = nil
            lastStopFailureMessage = nil
            state = .failed(message: "Launch timed out")
            return [.cancelLaunch(target: target, generation: activeGen)]

        case .reattachManagedProcess(let pid, let ignitedAt):
            guard case .idle = state, pid > 0 else {
                return [.none]
            }
            lastIgnitedAt = ignitedAt
            lastStopFailureMessage = nil
            state = .running(pid: pid, ignitedAt: ignitedAt)
            return [.none]

        case .requestStop(let now):
            guard case .running(let pid, let ignitedAt) = state else {
                return [.none]
            }
            guard !state.coyoteGuardActive(now: now) else {
                return [.none]
            }
            guard pid > 0 else {
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                state = .idle
                return [.none]
            }
            lastIgnitedAt = ignitedAt
            lastStopFailureMessage = nil
            state = .stopping(pid: pid)
            return [.terminateManagedProcess(target: target, pid: pid)]

        case .stopCompleted(let pid):
            guard case .stopping(let activePID) = state, pid == activePID else {
                return [.none]
            }
            lastIgnitedAt = nil
            lastStopFailureMessage = nil
            state = .idle
            return [.none]

        case .stopFailed(let pid, let message):
            guard case .stopping(let activePID) = state, pid == activePID else {
                return [.none]
            }
            // Process may still be alive: retain managed PID in `.running` so a duplicate
            // instance cannot be launched and the user can retry Stop immediately.
            lastStopFailureMessage = message
            state = .running(pid: activePID, ignitedAt: lastIgnitedAt ?? .distantPast)
            return [.none]

        case .stopTimedOut(let pid):
            guard case .stopping(let activePID) = state, pid == activePID else {
                return [.none]
            }
            // Process did not exit within grace timeout: retain managed PID in `.running`
            // so a duplicate instance cannot be launched and Stop remains retryable.
            lastStopFailureMessage = "Stop timed out"
            state = .running(pid: activePID, ignitedAt: lastIgnitedAt ?? .distantPast)
            return [.none]

        case .processExited(let pid):
            switch state {
            case .running(let activePID, _) where pid == activePID:
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                state = .idle
                return [.none]
            case .stopping(let activePID) where pid == activePID:
                lastIgnitedAt = nil
                lastStopFailureMessage = nil
                state = .idle
                return [.none]
            default:
                return [.none]
            }

        case .cancel:
            switch state {
            case .gating(let activeGen):
                state = .idle
                return [.cancelDiagnosticsGate(target: target, generation: activeGen)]
            case .launching(let activeGen):
                state = .idle
                return [.cancelLaunch(target: target, generation: activeGen)]
            case .idle, .running, .stopping, .blocked, .failed:
                return [.none]
            }

        case .invalidate:
            switch state {
            case .gating(let activeGen):
                state = .idle
                return [.cancelDiagnosticsGate(target: target, generation: activeGen)]
            case .blocked:
                state = .idle
                return [.none]
            case .idle, .launching, .running, .stopping, .failed:
                return [.none]
            }
        }
    }

    private mutating func allocateGeneration() -> UInt64 {
        let allocated = nextGeneration == 0 ? 1 : nextGeneration
        nextGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}
