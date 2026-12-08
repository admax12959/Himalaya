/// Provenance of a candidate update version evaluated for the next-launch update prompt.
public enum AppUpdateLaunchPromptCandidateSource: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Hydrated during cold-start bootstrap from prior-session persisted cache or verified staged bundle.
    case hydratedPriorSession
    /// Discovered or staged during the currently running session (must stay silent until next launch).
    case midSessionDiscovery
}

/// Fail-closed eligibility evaluator for presenting the next-launch update prompt.
///
/// Anti-lockout guarantees:
/// 1. Only prior-session hydrated releases strictly newer than `currentVersion` may prompt.
/// 2. Mid-session discoveries NEVER trigger a prompt (silent until next launch).
/// 3. Corrupted or unparseable `skippedVersionRaw` fails closed toward allowing updates (treated as `nil`).
/// 4. Any newer release (`candidateVersion > skippedVersion`) automatically supersedes a prior skip.
/// 5. Invalid `currentVersionString`, disabled IO, non-swappable bundles, or already-presented launches
///    never present a prompt.
public enum AppUpdateLaunchPromptEligibility {
    public enum IneligibilityReason: String, Sendable, Equatable, Hashable, CaseIterable {
        case ioDisabled
        case nonSwappableBundle
        case midSessionDiscovery
        case alreadyPresentedThisLaunch
        case invalidCurrentVersion
        case noNewerCandidate
        case channelMismatch
        case skippedVersion
    }

    public enum Decision: Sendable, Equatable, Hashable {
        case eligible(version: AppSemanticVersion)
        case ineligible(IneligibilityReason)

        public var isEligible: Bool {
            if case .eligible = self {
                return true
            }
            return false
        }
    }

    public static func evaluate(
        currentVersionString: String,
        candidateVersion: AppSemanticVersion?,
        skippedVersionRaw: String?,
        source: AppUpdateLaunchPromptCandidateSource,
        hasPresentedThisLaunch: Bool,
        canSwapInPlace: Bool = true,
        enableIO: Bool = true,
        channel: AppUpdateChannel = .stable,
        candidateIsPrerelease: Bool = false
    ) -> Decision {
        guard enableIO else {
            return .ineligible(.ioDisabled)
        }
        guard canSwapInPlace else {
            return .ineligible(.nonSwappableBundle)
        }
        guard source == .hydratedPriorSession else {
            return .ineligible(.midSessionDiscovery)
        }
        guard !hasPresentedThisLaunch else {
            return .ineligible(.alreadyPresentedThisLaunch)
        }
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            return .ineligible(.invalidCurrentVersion)
        }
        guard let candidateVersion else {
            return .ineligible(.noNewerCandidate)
        }
        guard channel.accepts(version: candidateVersion, isGitHubPrerelease: candidateIsPrerelease) else {
            return .ineligible(.channelMismatch)
        }
        guard candidateVersion > currentVersion else {
            return .ineligible(.noNewerCandidate)
        }
        if isVersionSkipped(candidateVersion, skippedVersionRaw: skippedVersionRaw) {
            return .ineligible(.skippedVersion)
        }
        return .eligible(version: candidateVersion)
    }

    /// Returns `true` ONLY when `skippedVersionRaw` parses as a valid SemVer and `candidate <= skipped`.
    /// Malformed/corrupted skip strings fail closed to `false` so updates are never silenced by bad data.
    public static func isVersionSkipped(
        _ candidate: AppSemanticVersion,
        skippedVersionRaw: String?
    ) -> Bool {
        guard let skippedVersionRaw,
              let skippedVersion = AppSemanticVersion(parsing: skippedVersionRaw)
        else {
            return false
        }
        return candidate <= skippedVersion
    }

    /// Returns `true` when a persisted `skippedVersionRaw` is obsolete (`currentVersion >= skipped`)
    /// or corrupted/unparseable and should be automatically cleared on cold start.
    public static func isSkippedVersionStale(
        currentVersionString: String,
        skippedVersionRaw: String?
    ) -> Bool {
        guard let skippedVersionRaw else {
            return false
        }
        guard let skippedVersion = AppSemanticVersion(parsing: skippedVersionRaw) else {
            return true
        }
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            return false
        }
        return currentVersion >= skippedVersion
    }
}

/// Strictly finite, non-recursive explicit state machine governing the next-launch update prompt.
///
/// Key formal invariants:
/// 1. Mid-session silence: `.midSessionUpdateDiscovered` NEVER transitions to `.presented` (or any presented substate).
/// 2. At-most-once per launch: `.coldStartHydrated(eligible: true)` ONLY presents from `.hidden`; once presented,
///    deferred, or suppressed, the prompt cannot re-open until `.resetForNewLaunch`.
/// 3. Coyote-time arming safety: `.skipArmTimedOut(armGeneration:)` only disarms when `armGeneration` matches AND
///    `!isHoverPaused`; stale generations and hover-paused states are strict no-ops.
/// 4. Pessimistic persistence & rollback: `.confirmSkipRequested` allocates a fresh monotonic `armGeneration` and
///    waits in `.persistingSkip`; failure rolls back cleanly to `.presented` (never suppresses on failed write);
///    success enters `.hitstopDismissing` before settling into `.suppressedForLaunch`.
/// 5. Liveness & zero deadlocks: every presented substate can dismiss immediately via `.remindLaterRequested` /
///    `.dismissForLaunch`, and `.resetForNewLaunch` ensures every reachable state has a valid outgoing progress edge.
public struct AppUpdateLaunchPromptMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case hidden
        case deferredUntilNextLaunch
        case presented(promptGeneration: UInt64)
        case armingSkip(promptGeneration: UInt64, armGeneration: UInt64, isHoverPaused: Bool)
        case persistingSkip(promptGeneration: UInt64, armGeneration: UInt64)
        case hitstopDismissing(promptGeneration: UInt64, armGeneration: UInt64)
        case suppressedForLaunch

        public var isPresented: Bool {
            switch self {
            case .presented, .armingSkip, .persistingSkip, .hitstopDismissing:
                return true
            case .hidden, .deferredUntilNextLaunch, .suppressedForLaunch:
                return false
            }
        }

        public var isArmingSkip: Bool {
            if case .armingSkip = self {
                return true
            }
            return false
        }

        public var isPersistingSkip: Bool {
            if case .persistingSkip = self {
                return true
            }
            return false
        }

        public var isHitstopDismissing: Bool {
            if case .hitstopDismissing = self {
                return true
            }
            return false
        }

        public var activePromptGeneration: UInt64? {
            switch self {
            case .presented(let gen),
                 .armingSkip(let gen, _, _),
                 .persistingSkip(let gen, _),
                 .hitstopDismissing(let gen, _):
                return gen
            case .hidden, .deferredUntilNextLaunch, .suppressedForLaunch:
                return nil
            }
        }

        public var activeArmGeneration: UInt64? {
            switch self {
            case .armingSkip(_, let armGen, _),
                 .persistingSkip(_, let armGen),
                 .hitstopDismissing(_, let armGen):
                return armGen
            case .hidden, .deferredUntilNextLaunch, .presented, .suppressedForLaunch:
                return nil
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case coldStartHydrated(eligible: Bool)
        case midSessionUpdateDiscovered
        case armSkipRequested
        case skipHoverEntered
        case skipHoverExited
        case disarmSkipRequested
        case skipArmTimedOut(armGeneration: UInt64)
        case confirmSkipRequested
        case skipPersistSucceeded(armGeneration: UInt64)
        case skipPersistFailed(armGeneration: UInt64)
        case hitstopCompleted(armGeneration: UInt64)
        case remindLaterRequested
        case dismissForLaunch
        case resetForNewLaunch
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case startSkipDisarmTimer(armGeneration: UInt64, coyoteGrace: Bool)
        case cancelSkipDisarmTimer
        case persistSkip(armGeneration: UInt64)
        case startHitstopDismissTimer(armGeneration: UInt64)
        case cancelAllPromptTimers
    }

    public private(set) var state: State
    public private(set) var nextPromptGeneration: UInt64
    public private(set) var nextArmGeneration: UInt64

    public init(
        initialState: State = .hidden,
        nextPromptGeneration: UInt64 = 1,
        nextArmGeneration: UInt64 = 1
    ) {
        self.state = initialState
        self.nextPromptGeneration = nextPromptGeneration == 0 ? 1 : nextPromptGeneration
        self.nextArmGeneration = nextArmGeneration == 0 ? 1 : nextArmGeneration
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> Effect {
        switch event {
        case .coldStartHydrated(let eligible):
            guard case .hidden = state else {
                return .none
            }
            if eligible {
                let promptGen = allocatePromptGeneration()
                state = .presented(promptGeneration: promptGen)
            } else {
                state = .suppressedForLaunch
            }
            return .none

        case .midSessionUpdateDiscovered:
            switch state {
            case .hidden, .suppressedForLaunch:
                state = .deferredUntilNextLaunch
            case .deferredUntilNextLaunch, .presented, .armingSkip, .persistingSkip, .hitstopDismissing:
                break
            }
            return .none

        case .armSkipRequested:
            guard case .presented(let promptGen) = state else {
                return .none
            }
            let armGen = allocateArmGeneration()
            state = .armingSkip(promptGeneration: promptGen, armGeneration: armGen, isHoverPaused: false)
            return .startSkipDisarmTimer(armGeneration: armGen, coyoteGrace: false)

        case .skipHoverEntered:
            guard case .armingSkip(let promptGen, let armGen, isHoverPaused: false) = state else {
                return .none
            }
            state = .armingSkip(promptGeneration: promptGen, armGeneration: armGen, isHoverPaused: true)
            return .cancelSkipDisarmTimer

        case .skipHoverExited:
            guard case .armingSkip(let promptGen, let armGen, isHoverPaused: true) = state else {
                return .none
            }
            state = .armingSkip(promptGeneration: promptGen, armGeneration: armGen, isHoverPaused: false)
            return .startSkipDisarmTimer(armGeneration: armGen, coyoteGrace: true)

        case .disarmSkipRequested:
            guard case .armingSkip(let promptGen, _, _) = state else {
                return .none
            }
            state = .presented(promptGeneration: promptGen)
            return .cancelSkipDisarmTimer

        case .skipArmTimedOut(let armGen):
            guard case .armingSkip(let promptGen, let activeArmGen, isHoverPaused: false) = state,
                  activeArmGen == armGen
            else {
                return .none
            }
            state = .presented(promptGeneration: promptGen)
            return .none

        case .confirmSkipRequested:
            guard case .armingSkip(let promptGen, _, _) = state else {
                return .none
            }
            let persistGen = allocateArmGeneration()
            state = .persistingSkip(promptGeneration: promptGen, armGeneration: persistGen)
            return .persistSkip(armGeneration: persistGen)

        case .skipPersistSucceeded(let armGen):
            guard case .persistingSkip(let promptGen, let activeArmGen) = state,
                  activeArmGen == armGen
            else {
                return .none
            }
            state = .hitstopDismissing(promptGeneration: promptGen, armGeneration: activeArmGen)
            return .startHitstopDismissTimer(armGeneration: activeArmGen)

        case .skipPersistFailed(let armGen):
            guard case .persistingSkip(let promptGen, let activeArmGen) = state,
                  activeArmGen == armGen
            else {
                return .none
            }
            state = .presented(promptGeneration: promptGen)
            return .none

        case .hitstopCompleted(let armGen):
            guard case .hitstopDismissing(_, let activeArmGen) = state,
                  activeArmGen == armGen
            else {
                return .none
            }
            state = .suppressedForLaunch
            return .none

        case .remindLaterRequested:
            guard state.isPresented, !state.isPersistingSkip else {
                return .none
            }
            state = .suppressedForLaunch
            return .cancelAllPromptTimers

        case .dismissForLaunch:
            guard state.isPresented else {
                return .none
            }
            state = .suppressedForLaunch
            return .cancelAllPromptTimers

        case .resetForNewLaunch:
            if case .hidden = state {
                return .none
            }
            state = .hidden
            return .cancelAllPromptTimers
        }
    }

    private mutating func allocatePromptGeneration() -> UInt64 {
        let allocated = nextPromptGeneration == 0 ? 1 : nextPromptGeneration
        nextPromptGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }

    private mutating func allocateArmGeneration() -> UInt64 {
        let allocated = nextArmGeneration == 0 ? 1 : nextArmGeneration
        nextArmGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}
