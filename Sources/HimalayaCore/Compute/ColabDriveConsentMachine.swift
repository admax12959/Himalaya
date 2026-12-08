/// Explicit `Sendable` finite state machine governing per-VM Google Drive (`dfs_ephemeral`) consent
/// and `/proc/mounts` `fuse.drive` anti-vacuous verification.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `CombinedColabSpec` and verified by BFS):
/// 1. **Anti-vacuous mount verification**: `.mounted` is reachable EXCLUSIVELY from `.verifyingMount(generation:)`
///    when BOTH `hasFuseDriveInProcMounts == true` AND `hasMyDriveDirectory == true`; an empty `fuse.drive`
///    mount without `MyDrive` fails closed to `.linkExpired` and NEVER enters `.mounted`.
/// 2. **120-second bounded liveness**: Ticking down to `0` seconds (or firing `.countdownExpired`) from
///    `.waitingForAuthLink`, `.awaitingUserConsent`, `.linkExpired`, or `.verifyingMount` transitions
///    deterministically to `.timedOut` and emits `.abortDriveMountAndCancelPipeline`.
/// 3. **Missed-link renewal**: `.renewAuthLink` bumps `generation` and restarts a fresh 120s window once
///    the new link arrives.
/// 4. **Skip safety**: `.skipDrive` cleanly aborts the consent process and emits `.continuePipelineWithoutDrive`.
/// 5. **Monotonic generation**: Stale callbacks from superseded consent links are strict no-ops (`[]`).
public struct ColabDriveConsentMachine: Sendable, Equatable, Hashable {
    public static let consentTimeoutSeconds: Int = 120

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case waitingForAuthLink(generation: UInt64, remainingSeconds: Int)
        case awaitingUserConsent(generation: UInt64, remainingSeconds: Int)
        case linkExpired(generation: UInt64, remainingSeconds: Int)
        case verifyingMount(generation: UInt64, remainingSeconds: Int)
        case mounted
        case skipped
        case timedOut
        case cancelled

        public var activeGeneration: UInt64 {
            switch self {
            case .waitingForAuthLink(let gen, _),
                 .awaitingUserConsent(let gen, _),
                 .linkExpired(let gen, _),
                 .verifyingMount(let gen, _):
                return gen
            case .idle, .mounted, .skipped, .timedOut, .cancelled:
                return 0
            }
        }

        public var remainingSeconds: Int {
            switch self {
            case .waitingForAuthLink(_, let sec),
                 .awaitingUserConsent(_, let sec),
                 .linkExpired(_, let sec),
                 .verifyingMount(_, let sec):
                return sec
            case .idle, .mounted, .skipped, .timedOut, .cancelled:
                return 0
            }
        }

        public var isInFlight: Bool {
            activeGeneration != 0
        }

        public var isTerminal: Bool {
            switch self {
            case .mounted, .skipped, .timedOut, .cancelled:
                return true
            case .idle, .waitingForAuthLink, .awaitingUserConsent, .linkExpired, .verifyingMount:
                return false
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startConsent
        case authLinkReceived(generation: UInt64)
        case authLinkExpired(generation: UInt64)
        case userConfirmedConsent
        case renewAuthLink
        case mountVerificationCompleted(
            generation: UInt64,
            hasFuseDriveInProcMounts: Bool,
            hasMyDriveDirectory: Bool
        )
        case tickSecond
        /// Generation-scoped countdown tick that drops cross-generation ticks (e.g. across `.renewAuthLink`).
        case tickSecondForGeneration(generation: UInt64)
        case countdownExpired(generation: UInt64)
        case skipDrive
        case cancel
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case requestDriveAuthLink(generation: UInt64)
        case verifyProcMountsFuseDrive(generation: UInt64)
        case notifyDriveMounted
        case abortDriveMountProcess
        case continuePipelineWithoutDrive
        case abortDriveMountAndCancelPipeline
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .idle, nextGeneration: UInt64 = 1) {
        let sanitizedNext = nextGeneration == 0 ? 1 : nextGeneration
        func sanitizeActive(_ gen: UInt64, _ sec: Int) -> (gen: UInt64, sec: Int, timedOut: Bool) {
            let validGen = gen == 0 ? 1 : gen
            if sec <= 0 {
                return (validGen, 0, true)
            }
            return (validGen, min(Self.consentTimeoutSeconds, sec), false)
        }

        let sanitizedState: State
        switch state {
        case .waitingForAuthLink(let gen, let sec):
            let res = sanitizeActive(gen, sec)
            sanitizedState = res.timedOut ? .timedOut : .waitingForAuthLink(generation: res.gen, remainingSeconds: res.sec)
        case .awaitingUserConsent(let gen, let sec):
            let res = sanitizeActive(gen, sec)
            sanitizedState = res.timedOut ? .timedOut : .awaitingUserConsent(generation: res.gen, remainingSeconds: res.sec)
        case .linkExpired(let gen, let sec):
            let res = sanitizeActive(gen, sec)
            sanitizedState = res.timedOut ? .timedOut : .linkExpired(generation: res.gen, remainingSeconds: res.sec)
        case .verifyingMount(let gen, let sec):
            let res = sanitizeActive(gen, sec)
            sanitizedState = res.timedOut ? .timedOut : .verifyingMount(generation: res.gen, remainingSeconds: res.sec)
        case .idle, .mounted, .skipped, .timedOut, .cancelled:
            sanitizedState = state
        }

        self.state = sanitizedState
        let active = sanitizedState.activeGeneration
        if active > 0 {
            let minNext = active &+ 1 == 0 ? 1 : active &+ 1
            self.nextGeneration = max(sanitizedNext, minNext)
        } else {
            self.nextGeneration = sanitizedNext
        }
    }

    public var activeGeneration: UInt64 { state.activeGeneration }
    public var remainingSeconds: Int { state.remainingSeconds }
    public var isInFlight: Bool { state.isInFlight }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch (state, event) {
        case (_, .reset):
            let wasInFlight = state.isInFlight
            state = .idle
            return wasInFlight ? [.abortDriveMountProcess] : []

        // MARK: Idle
        case (.idle, .startConsent):
            let gen = allocateGeneration()
            state = .waitingForAuthLink(generation: gen, remainingSeconds: Self.consentTimeoutSeconds)
            return [.requestDriveAuthLink(generation: gen)]

        // MARK: Waiting for Auth Link
        case (.waitingForAuthLink(let activeGen, let remaining), .authLinkReceived(let gen)):
            guard gen == activeGen else { return [] }
            let clamped = max(1, min(Self.consentTimeoutSeconds, remaining))
            state = .awaitingUserConsent(generation: activeGen, remainingSeconds: clamped)
            return []

        case (.waitingForAuthLink(let activeGen, let remaining), .authLinkExpired(let gen)):
            guard gen == activeGen else { return [] }
            let clamped = max(1, min(Self.consentTimeoutSeconds, remaining))
            state = .linkExpired(generation: activeGen, remainingSeconds: clamped)
            return []

        case (.waitingForAuthLink(let activeGen, let remaining), .tickSecond):
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .waitingForAuthLink(generation: activeGen, remainingSeconds: $0)
            }

        case (.waitingForAuthLink(let activeGen, let remaining), .tickSecondForGeneration(let gen)):
            guard gen == activeGen else { return [] }
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .waitingForAuthLink(generation: activeGen, remainingSeconds: $0)
            }

        case (.waitingForAuthLink(let activeGen, _), .countdownExpired(let gen)):
            guard gen == activeGen else { return [] }
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]

        // MARK: Awaiting User Consent
        case (.awaitingUserConsent(let activeGen, let remaining), .userConfirmedConsent):
            state = .verifyingMount(generation: activeGen, remainingSeconds: max(1, remaining))
            return [.verifyProcMountsFuseDrive(generation: activeGen)]

        case (.awaitingUserConsent(let activeGen, let remaining), .authLinkExpired(let gen)):
            guard gen == activeGen else { return [] }
            state = .linkExpired(generation: activeGen, remainingSeconds: max(1, remaining))
            return []

        case (.awaitingUserConsent, .renewAuthLink):
            let gen = allocateGeneration()
            state = .waitingForAuthLink(generation: gen, remainingSeconds: Self.consentTimeoutSeconds)
            return [.abortDriveMountProcess, .requestDriveAuthLink(generation: gen)]

        case (.awaitingUserConsent(let activeGen, let remaining), .tickSecond):
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .awaitingUserConsent(generation: activeGen, remainingSeconds: $0)
            }

        case (.awaitingUserConsent(let activeGen, let remaining), .tickSecondForGeneration(let gen)):
            guard gen == activeGen else { return [] }
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .awaitingUserConsent(generation: activeGen, remainingSeconds: $0)
            }

        case (.awaitingUserConsent(let activeGen, _), .countdownExpired(let gen)):
            guard gen == activeGen else { return [] }
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]

        // MARK: Link Expired (DriveStep::Missed)
        case (.linkExpired, .renewAuthLink):
            let gen = allocateGeneration()
            state = .waitingForAuthLink(generation: gen, remainingSeconds: Self.consentTimeoutSeconds)
            return [.abortDriveMountProcess, .requestDriveAuthLink(generation: gen)]

        case (.linkExpired(let activeGen, let remaining), .tickSecond):
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .linkExpired(generation: activeGen, remainingSeconds: $0)
            }

        case (.linkExpired(let activeGen, let remaining), .tickSecondForGeneration(let gen)):
            guard gen == activeGen else { return [] }
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .linkExpired(generation: activeGen, remainingSeconds: $0)
            }

        case (.linkExpired(let activeGen, _), .countdownExpired(let gen)):
            guard gen == activeGen else { return [] }
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]

        // MARK: Verifying /proc/mounts fuse.drive + MyDrive presence
        case (.verifyingMount(let activeGen, let remaining), .mountVerificationCompleted(let gen, let hasFuseDrive, let hasMyDrive)):
            guard gen == activeGen else { return [] }
            if hasFuseDrive && hasMyDrive {
                state = .mounted
                return [.notifyDriveMounted]
            } else {
                // Fail-closed: exit 0 or empty `fuse.drive` without `MyDrive` NEVER counts as mounted.
                state = .linkExpired(generation: activeGen, remainingSeconds: max(1, remaining))
                return []
            }

        case (.verifyingMount(let activeGen, let remaining), .tickSecond):
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .verifyingMount(generation: activeGen, remainingSeconds: $0)
            }

        case (.verifyingMount(let activeGen, let remaining), .tickSecondForGeneration(let gen)):
            guard gen == activeGen else { return [] }
            return applyTick(activeGen: activeGen, remaining: remaining) {
                .verifyingMount(generation: activeGen, remainingSeconds: $0)
            }

        case (.verifyingMount(let activeGen, _), .countdownExpired(let gen)):
            guard gen == activeGen else { return [] }
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]

        // MARK: Skip & Cancel (from any active consent phase)
        case (.waitingForAuthLink, .skipDrive),
             (.awaitingUserConsent, .skipDrive),
             (.linkExpired, .skipDrive),
             (.verifyingMount, .skipDrive):
            state = .skipped
            return [.abortDriveMountProcess, .continuePipelineWithoutDrive]

        case (.waitingForAuthLink, .cancel),
             (.awaitingUserConsent, .cancel),
             (.linkExpired, .cancel),
             (.verifyingMount, .cancel):
            state = .cancelled
            return [.abortDriveMountProcess]

        default:
            return []
        }
    }

    private mutating func applyTick(
        activeGen: UInt64,
        remaining: Int,
        rebuild: (Int) -> State
    ) -> [Effect] {
        _ = activeGen
        let nextRemaining = remaining - 1
        if nextRemaining <= 0 {
            state = .timedOut
            return [.abortDriveMountAndCancelPipeline]
        }
        state = rebuild(nextRemaining)
        return []
    }
}
