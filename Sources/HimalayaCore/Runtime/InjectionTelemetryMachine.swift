public enum TelemetryReceiverFailure: String, CaseIterable, Sendable, Equatable, Hashable {
    case socketPathTooLong
    case insecureDirectory
    case bindFailed
    case tokenUnavailable
}

/// Explicit finite state machine governing the background AF_UNIX injection telemetry receiver.
/// Strictly fail-open: receiver failures NEVER block proxy routing or `LaunchGateMachine`.
public struct InjectionTelemetryMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case stopped
        case binding
        case listening
        case paused
        case failed(TelemetryReceiverFailure)

        public var isSocketActive: Bool {
            switch self {
            case .binding, .listening, .paused:
                return true
            case .stopped, .failed:
                return false
            }
        }

        public var isListening: Bool {
            if case .listening = self { return true }
            return false
        }

        public var isPaused: Bool {
            if case .paused = self { return true }
            return false
        }

        public var failureReason: TelemetryReceiverFailure? {
            if case .failed(let reason) = self { return reason }
            return nil
        }

        /// Observability Fail-Open invariant: telemetry NEVER blocks target launches.
        public var blocksLaunchGate: Bool { false }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start
        case bindSucceeded
        case bindFailed(TelemetryReceiverFailure)
        case pause
        case resume
        case stop
        case retry
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case bindSocket
        case unbindSocket
    }

    public private(set) var state: State

    public init(initialState: State = .stopped) {
        self.state = initialState
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (.stopped, .start):
            state = .binding
            return [.bindSocket]

        case (.failed, .retry), (.failed, .start):
            state = .binding
            return [.bindSocket]

        case (.binding, .bindSucceeded):
            state = .listening
            return [.none]

        case (.binding, .bindFailed(let reason)):
            state = .failed(reason)
            return [.unbindSocket]

        case (.listening, .pause):
            state = .paused
            return [.none]

        case (.paused, .resume):
            state = .listening
            return [.none]

        case (.binding, .stop), (.listening, .stop), (.paused, .stop):
            state = .stopped
            return [.unbindSocket]

        case (.failed, .stop):
            state = .stopped
            return [.none]

        case (.listening, .bindFailed(let reason)), (.paused, .bindFailed(let reason)):
            state = .failed(reason)
            return [.unbindSocket]

        // Idempotent no-ops: never duplicate bind/unlink when already active or stopped
        default:
            return [.none]
        }
    }
}

/// Explicit UI drawer presentation state decoupled from background telemetry lifecycle.
public enum InjectionDrawerState: String, CaseIterable, Sendable, Equatable, Hashable {
    case closed
    case open

    public enum Event: Sendable, Equatable, Hashable {
        case open
        case close
        case toggle
    }

    public var isOpen: Bool {
        self == .open
    }

    public mutating func transition(event: Event) {
        switch (self, event) {
        case (.closed, .open), (.closed, .toggle):
            self = .open
        case (.open, .close), (.open, .toggle):
            self = .closed
        case (.open, .open), (.closed, .close):
            break
        }
    }
}
