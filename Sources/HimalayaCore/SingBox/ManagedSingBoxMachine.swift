import Foundation

/// Explicit 6-state finite state machine for the managed sing-box engine.
public struct ManagedSingBoxMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case notInstalled
        case installing
        case stopped(hasValidConfig: Bool, manuallyPaused: Bool)
        case validating(hadPreviousGood: Bool)
        case running(pid: Int32, port: UInt16)
        case failed(hadPreviousGood: Bool, reason: FailureReason)
    }

    public enum FailureReason: String, Sendable, Equatable, Hashable, CaseIterable {
        case installFailed
        case validationFailed
        case launchFailed
        case processCrashed
    }

    public enum Event: Sendable, Equatable, Hashable {
        case beginInstall
        case installSucceeded(hasExistingConfig: Bool)
        case installFailed
        case beginValidate
        case validationSucceeded
        case validationFailed
        case startRequested(pid: Int32, port: UInt16)
        case startFailed
        case stopRequested
        case processExited(unexpected: Bool)
        case watchdogTick(pid: Int32, port: UInt16)
        case binaryRemoved
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case downloadOrImportBinary
        case runSingBoxCheck
        case atomicPromoteConfig
        case keepPreviousGoodConfig
        case spawnProcess(port: UInt16)
        case terminateProcess(pid: Int32)
        case recordManualPause(Bool)
    }

    public private(set) var state: State

    public init(initialState: State = .notInstalled) {
        self.state = initialState
    }

    public var hasValidConfig: Bool {
        switch state {
        case .notInstalled, .installing:
            return false
        case .stopped(let hasValid, _):
            return hasValid
        case .validating(let hadGood):
            return hadGood
        case .running:
            return true
        case .failed(let hadGood, _):
            return hadGood
        }
    }

    public var isManuallyPaused: Bool {
        if case .stopped(_, let paused) = state {
            return paused
        }
        return false
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        // Binary removed from any state
        case (_, .binaryRemoved):
            state = .notInstalled
            return [.none]

        // Install lifecycle
        case (.notInstalled, .beginInstall), (.failed(_, .installFailed), .beginInstall):
            state = .installing
            return [.downloadOrImportBinary]

        case (.installing, .installSucceeded(let hasExisting)):
            state = .stopped(hasValidConfig: hasExisting, manuallyPaused: false)
            return [.none]

        case (.installing, .installFailed):
            state = .failed(hadPreviousGood: false, reason: .installFailed)
            return [.none]

        // Config validation lifecycle
        case (.stopped(let hasValid, _), .beginValidate):
            state = .validating(hadPreviousGood: hasValid)
            return [.runSingBoxCheck]

        case (.running(let pid, _), .beginValidate):
            // Validate staged config while existing process runs; caller restarts after promotion
            state = .validating(hadPreviousGood: true)
            return [.runSingBoxCheck, .terminateProcess(pid: pid)]

        case (.failed(let hadGood, let reason), .beginValidate) where reason != .installFailed:
            state = .validating(hadPreviousGood: hadGood)
            return [.runSingBoxCheck]

        case (.validating, .validationSucceeded):
            state = .stopped(hasValidConfig: true, manuallyPaused: false)
            return [.atomicPromoteConfig]

        case (.validating(let hadGood), .validationFailed):
            // Safety invariant: NEVER lose previous good config on validation failure
            state = .failed(hadPreviousGood: hadGood, reason: .validationFailed)
            return hadGood ? [.keepPreviousGoodConfig] : [.none]

        // Start lifecycle (only reachable with valid config)
        case (.stopped(true, _), .startRequested(let pid, let port)):
            state = .running(pid: pid, port: port)
            return [.recordManualPause(false), .spawnProcess(port: port)]

        case (.failed(true, let reason), .startRequested(let pid, let port)) where reason != .installFailed:
            state = .running(pid: pid, port: port)
            return [.recordManualPause(false), .spawnProcess(port: port)]

        case (.stopped(true, _), .startFailed), (.failed(true, _), .startFailed):
            state = .failed(hadPreviousGood: true, reason: .launchFailed)
            return [.none]

        // Stop lifecycle
        case (.running(let pid, _), .stopRequested):
            state = .stopped(hasValidConfig: true, manuallyPaused: true)
            return [.recordManualPause(true), .terminateProcess(pid: pid)]

        case (.stopped(let hasValid, _), .stopRequested):
            state = .stopped(hasValidConfig: hasValid, manuallyPaused: true)
            return [.recordManualPause(true)]

        // Process exit
        case (.running, .processExited(let unexpected)):
            if unexpected {
                state = .failed(hadPreviousGood: true, reason: .processCrashed)
            } else {
                state = .stopped(hasValidConfig: true, manuallyPaused: true)
            }
            return [.none]

        // Watchdog tick: ONLY revives crashed/unpaused valid config, NEVER when manually paused / uninstalled / validating
        case (.stopped(true, false), .watchdogTick(let pid, let port)):
            state = .running(pid: pid, port: port)
            return [.spawnProcess(port: port)]

        case (.failed(true, .processCrashed), .watchdogTick(let pid, let port)):
            state = .running(pid: pid, port: port)
            return [.spawnProcess(port: port)]

        default:
            return [.none]
        }
    }
}
