/// Explicit `Sendable` FSM governing per-VM Google Drive (`dfs_ephemeral`) consent and `/proc/mounts` verification.
public struct ColabDriveConsentMachine: Sendable, Equatable, Hashable {
    public static let consentTimeoutSeconds: Int = 120

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case waitingForAuthLink(generation: UInt64, remainingSeconds: Int)
        case awaitingUserConsent(generation: UInt64, remainingSeconds: Int)
        case linkExpired(generation: UInt64, remainingSeconds: Int)
        case verifyingMount(generation: UInt64, remainingSeconds: Int)
        case mounted, skipped, timedOut, cancelled

        public var activeGeneration: UInt64 {
            switch self {
            case .waitingForAuthLink(let g, _), .awaitingUserConsent(let g, _), .linkExpired(let g, _), .verifyingMount(let g, _): g
            case .idle, .mounted, .skipped, .timedOut, .cancelled: 0
            }
        }

        public var remainingSeconds: Int {
            switch self {
            case .waitingForAuthLink(_, let s), .awaitingUserConsent(_, let s), .linkExpired(_, let s), .verifyingMount(_, let s): s
            case .idle, .mounted, .skipped, .timedOut, .cancelled: 0
            }
        }

        public var isInFlight: Bool { activeGeneration != 0 }
        public var isTerminal: Bool { switch self { case .mounted, .skipped, .timedOut, .cancelled: true; default: false } }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startConsent, authLinkReceived(generation: UInt64), authCompletedImmediately(generation: UInt64), authLinkExpired(generation: UInt64)
        case userConfirmedConsent, renewAuthLink
        case mountVerificationCompleted(generation: UInt64, hasFuseDriveInProcMounts: Bool, hasMyDriveDirectory: Bool)
        case tickSecond, tickSecondForGeneration(generation: UInt64), countdownExpired(generation: UInt64)
        case skipDrive, cancel, reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case requestDriveAuthLink(generation: UInt64), verifyProcMountsFuseDrive(generation: UInt64)
        case notifyDriveMounted, abortDriveMountProcess, continuePipelineWithoutDrive, abortDriveMountAndCancelPipeline
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .idle, nextGeneration: UInt64 = 1) {
        let sanitized: State
        if !state.isTerminal && state != .idle {
            let gen = state.activeGeneration == 0 ? 1 : state.activeGeneration
            let sec = state.remainingSeconds
            if sec <= 0 {
                sanitized = .timedOut
            } else {
                let c = min(Self.consentTimeoutSeconds, sec)
                sanitized = switch state {
                case .waitingForAuthLink: .waitingForAuthLink(generation: gen, remainingSeconds: c)
                case .awaitingUserConsent: .awaitingUserConsent(generation: gen, remainingSeconds: c)
                case .linkExpired: .linkExpired(generation: gen, remainingSeconds: c)
                case .verifyingMount: .verifyingMount(generation: gen, remainingSeconds: c)
                default: state
                }
            }
        } else {
            sanitized = state
        }
        self.state = sanitized
        self.nextGeneration = nextNonZeroAfter(sanitized.activeGeneration, minimum: nextGeneration)
    }

    public var activeGeneration: UInt64 { state.activeGeneration }
    public var remainingSeconds: Int { state.remainingSeconds }
    public var isInFlight: Bool { state.isInFlight }

    private mutating func applyTick(requiredGen: UInt64? = nil) -> [Effect] {
        guard state.isInFlight else { return [] }
        let g = state.activeGeneration
        if let requiredGen, requiredGen != g { return [] }
        // Pause countdown while actively verifying `/proc/mounts` so a verification near t=0 is never killed mid-flight.
        if case .verifyingMount = state { return [] }
        let next = state.remainingSeconds - 1
        if next <= 0 { state = .timedOut; return [.abortDriveMountAndCancelPipeline] }
        switch state {
        case .waitingForAuthLink: state = .waitingForAuthLink(generation: g, remainingSeconds: next)
        case .awaitingUserConsent: state = .awaitingUserConsent(generation: g, remainingSeconds: next)
        case .linkExpired: state = .linkExpired(generation: g, remainingSeconds: next)
        default: break
        }
        return []
    }

    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            let wasInFlight = state.isInFlight; state = .idle
            return wasInFlight ? [.abortDriveMountProcess] : []

        case .startConsent:
            guard case .idle = state else { return [] }
            let gen = allocateNonZeroGeneration(&nextGeneration)
            state = .waitingForAuthLink(generation: gen, remainingSeconds: Self.consentTimeoutSeconds)
            return [.requestDriveAuthLink(generation: gen)]

        case .authLinkReceived(let gen):
            guard case .waitingForAuthLink(let g, let rem) = state, gen == g else { return [] }
            state = .awaitingUserConsent(generation: g, remainingSeconds: max(1, min(Self.consentTimeoutSeconds, rem)))
            return []

        case .authCompletedImmediately(let gen):
            guard case .waitingForAuthLink(let g, let rem) = state, gen == g else { return [] }
            state = .verifyingMount(generation: g, remainingSeconds: max(1, min(Self.consentTimeoutSeconds, rem)))
            return [.verifyProcMountsFuseDrive(generation: g)]

        case .authLinkExpired(let gen):
            switch state {
            case .waitingForAuthLink(let g, let rem) where gen == g, .awaitingUserConsent(let g, let rem) where gen == g:
                state = .linkExpired(generation: g, remainingSeconds: max(1, min(Self.consentTimeoutSeconds, rem)))
            default: break
            }
            return []

        case .userConfirmedConsent:
            guard case .awaitingUserConsent(let g, let rem) = state else { return [] }
            state = .verifyingMount(generation: g, remainingSeconds: max(1, rem))
            return [.verifyProcMountsFuseDrive(generation: g)]

        case .renewAuthLink:
            switch state {
            case .awaitingUserConsent, .linkExpired:
                let gen = allocateNonZeroGeneration(&nextGeneration)
                state = .waitingForAuthLink(generation: gen, remainingSeconds: Self.consentTimeoutSeconds)
                return [.abortDriveMountProcess, .requestDriveAuthLink(generation: gen)]
            default: return []
            }

        case .mountVerificationCompleted(let gen, let hasFuseDrive, let hasMyDrive):
            guard case .verifyingMount(let g, let rem) = state, gen == g else { return [] }
            if hasFuseDrive && hasMyDrive { state = .mounted; return [.notifyDriveMounted] }
            state = .linkExpired(generation: g, remainingSeconds: max(1, rem))
            return []

        case .tickSecond: return applyTick()
        case .tickSecondForGeneration(let gen): return applyTick(requiredGen: gen)

        case .countdownExpired(let gen):
            guard state.isInFlight, gen == state.activeGeneration else { return [] }
            if case .verifyingMount = state { return [] }
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]

        case .skipDrive:
            if state.isInFlight {
                state = .skipped
                return [.abortDriveMountProcess, .continuePipelineWithoutDrive]
            }
            if case .timedOut = state {
                state = .skipped
                return []
            }
            return []

        case .cancel:
            guard state.isInFlight else { return [] }
            state = .cancelled
            return [.abortDriveMountProcess]
        }
    }
}
