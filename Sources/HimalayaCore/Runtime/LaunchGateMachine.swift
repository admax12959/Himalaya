import Foundation

public enum LaunchBlockReason: String, Sendable, Equatable, Hashable, CaseIterable {
    case unreachable
    case httpOnlyPort
    case authRequired
    case internetFailed
    case cancelled
}

/// Explicit finite state machine for the pre-launch fail-closed gate.
public struct LaunchGateMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case probingSocks5(attempt: Int)
        case probingInternet
        case readyToExec
        case blocked(reason: LaunchBlockReason)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startGate(requireInternetProbe: Bool)
        case socks5Succeeded(requireInternetProbe: Bool)
        case socks5TransientFailure
        case socks5HttpOnlyDetected
        case socks5AuthRequired
        case internetSucceeded
        case internetFailed
        case cancel
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case probeSocks5(attempt: Int)
        case probeInternet
        case execTarget
        case reportBlocked(LaunchBlockReason)
    }

    public let maxAttempts: Int
    public private(set) var state: State

    public init(maxAttempts: Int = 3, initialState: State = .idle) {
        self.maxAttempts = max(1, maxAttempts)
        self.state = initialState
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (_, .reset):
            state = .idle
            return [.none]

        case (.idle, .startGate):
            state = .probingSocks5(attempt: 1)
            return [.probeSocks5(attempt: 1)]

        case (.probingSocks5, .socks5Succeeded(let requireInternet)):
            if requireInternet {
                state = .probingInternet
                return [.probeInternet]
            } else {
                state = .readyToExec
                return [.execTarget]
            }

        case (.probingSocks5(let attempt), .socks5TransientFailure):
            if attempt < maxAttempts {
                let next = attempt + 1
                state = .probingSocks5(attempt: next)
                return [.probeSocks5(attempt: next)]
            } else {
                state = .blocked(reason: .unreachable)
                return [.reportBlocked(.unreachable)]
            }

        case (.probingSocks5, .socks5HttpOnlyDetected):
            state = .blocked(reason: .httpOnlyPort)
            return [.reportBlocked(.httpOnlyPort)]

        case (.probingSocks5, .socks5AuthRequired):
            state = .blocked(reason: .authRequired)
            return [.reportBlocked(.authRequired)]

        case (.probingInternet, .internetSucceeded):
            state = .readyToExec
            return [.execTarget]

        case (.probingInternet, .internetFailed):
            state = .blocked(reason: .internetFailed)
            return [.reportBlocked(.internetFailed)]

        case (.probingSocks5, .cancel), (.probingInternet, .cancel):
            state = .blocked(reason: .cancelled)
            return [.reportBlocked(.cancelled)]

        default:
            return [.none]
        }
    }
}
