// MARK: - First-Principles Explicit Total State Machines (Implicit-State Elimination)
//
// Formally specified in `specs/HimalayaImplicitMachines.tla` and exhaustively verified via
// forward BFS (TypeInvariant, SafetyInvariant, Deadlock Freedom), reverse BFS (Temporal Liveness),
// linearizability (stale-generation immunity), and anti-vacuously-true witness checks in
// `Tests/HimalayaFormalTests/ImplicitStateTLAFormalTests.swift`.

// MARK: - 1. HTTPTransferPhaseMachine (ProxyAwareHTTPClient Bounded Collectors)

/// Pure total finite state machine replacing loose `(isCancelled: Bool, isFinished: Bool)` pairs
/// in `BoundedChunkedTransferDelegate` and `BoundedFileDownloadDelegate`.
///
/// Proven properties:
/// - **Exactly-once continuation resume**: Every started transfer resumes its `CheckedContinuation`
///   at most once and reaches terminal `.completed` or `.cancelled` in bounded steps.
/// - **Zero leaked `FileHandle` / partial file**: Cancelling before `start()` cleans up resources
///   exactly once in `.pendingStart -> .cancelledBeforeStart`; subsequent `start()` only resumes
///   with `CancellationError` and NEVER performs a duplicate `removeItem`.
/// - **Zero post-completion file deletion**: Once `.completed` claims ownership of the finalized
///   file, late `.cancel`, `.redirect`, `.receiveResponse`, `.receiveData`, or `.complete` events
///   never emit `.cleanupResources` or `.resumeCancelled`.
public struct HTTPTransferPhaseMachine: Sendable, Equatable, Hashable {
    public enum Phase: String, Sendable, Equatable, Hashable, CaseIterable {
        case pendingStart
        case running
        case cancelledBeforeStart
        case completed
        case cancelled

        public var isTerminal: Bool {
            self == .completed || self == .cancelled
        }

        public var isRunning: Bool {
            self == .running
        }
    }

    public enum ResponseDecision: String, Sendable, Equatable, Hashable, CaseIterable {
        case allow
        case shortCircuitSuccess
        case reject
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start
        case cancel
        case redirect(allowed: Bool)
        case receiveResponse(ResponseDecision)
        case receiveData(accepted: Bool)
        case complete(succeeded: Bool)
    }

    public enum Effect: String, Sendable, Equatable, Hashable, CaseIterable {
        case resumeTask
        case cancelTask
        case allowRedirect
        case denyRedirect
        case allowResponseDisposition
        case cancelResponseDisposition
        case finalizeResources
        case cleanupResources
        case resumeSuccess
        case resumeFailure
        case resumeCancelled
    }

    public private(set) var phase: Phase

    public init(phase: Phase = .pendingStart) {
        self.phase = phase
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch (phase, event) {
        // MARK: pendingStart
        case (.pendingStart, .start):
            phase = .running
            return [.resumeTask]

        case (.pendingStart, .cancel):
            phase = .cancelledBeforeStart
            return [.cleanupResources]

        case (.pendingStart, .redirect):
            return [.denyRedirect]

        case (.pendingStart, .receiveResponse):
            return [.cancelResponseDisposition]

        case (.pendingStart, .receiveData),
             (.pendingStart, .complete):
            return []

        // MARK: cancelledBeforeStart
        case (.cancelledBeforeStart, .start):
            phase = .cancelled
            return [.resumeCancelled]

        case (.cancelledBeforeStart, .cancel):
            return []

        case (.cancelledBeforeStart, .redirect):
            return [.denyRedirect]

        case (.cancelledBeforeStart, .receiveResponse):
            return [.cancelResponseDisposition]

        case (.cancelledBeforeStart, .receiveData),
             (.cancelledBeforeStart, .complete):
            return []

        // MARK: running
        case (.running, .start):
            return []

        case (.running, .cancel):
            phase = .cancelled
            return [.cancelTask, .cleanupResources, .resumeCancelled]

        case (.running, .redirect(allowed: true)):
            return [.allowRedirect]

        case (.running, .redirect(allowed: false)):
            phase = .cancelled
            return [.denyRedirect, .cancelTask, .cleanupResources, .resumeFailure]

        case (.running, .receiveResponse(.allow)):
            return [.allowResponseDisposition]

        case (.running, .receiveResponse(.shortCircuitSuccess)):
            phase = .completed
            return [.cancelResponseDisposition, .finalizeResources, .resumeSuccess]

        case (.running, .receiveResponse(.reject)):
            phase = .cancelled
            return [.cancelResponseDisposition, .cleanupResources, .resumeFailure]

        case (.running, .receiveData(accepted: true)):
            return []

        case (.running, .receiveData(accepted: false)):
            phase = .cancelled
            return [.cancelTask, .cleanupResources, .resumeFailure]

        case (.running, .complete(succeeded: true)):
            phase = .completed
            return [.finalizeResources, .resumeSuccess]

        case (.running, .complete(succeeded: false)):
            phase = .cancelled
            return [.cleanupResources, .resumeFailure]

        // MARK: terminal (.completed / .cancelled)
        case (.completed, .redirect),
             (.cancelled, .redirect):
            return [.denyRedirect]

        case (.completed, .receiveResponse),
             (.cancelled, .receiveResponse):
            return [.cancelResponseDisposition]

        case (.completed, .start),
             (.completed, .cancel),
             (.completed, .receiveData),
             (.completed, .complete),
             (.cancelled, .start),
             (.cancelled, .cancel),
             (.cancelled, .receiveData),
             (.cancelled, .complete):
            return []
        }
    }
}

// MARK: - 2. NoProxyEditorMachine (LaunchArgumentsSheet NO_PROXY Editor)

/// Pure total finite state machine replacing loose `(isRawNoProxyMode, isRawNoProxySyncPending)`
/// booleans and unstamped debounce tasks in `LaunchArgumentsSheet`.
///
/// Proven properties:
/// - **Zero lost raw edits**: Switching back to Chips, switching tabs, or clicking Save while in
///   `.rawPendingSync` synchronously emits `.flushRawToDraftAndCompile` before proceeding.
/// - **Fail-closed validation**: Saving or returning to Chips with a blocking syntax/protected-host
///   error NEVER emits `.proceedSave` or `.normalizeAndCommitToChips` and keeps the user in raw mode.
/// - **Monotonic generation immunity**: Stale `.debounceFired(generation:)` callbacks from superseded
///   edits, mode switches, or resets are strictly ignored with zero side effects.
public struct NoProxyEditorMachine: Sendable, Equatable, Hashable {
    public static let debounceMs: Int = 150

    public enum State: Sendable, Equatable, Hashable {
        case chips
        case rawSynced
        case rawPendingSync(generation: UInt64)

        public var isRawMode: Bool {
            switch self {
            case .chips:
                return false
            case .rawSynced, .rawPendingSync:
                return true
            }
        }

        public var isPendingSync: Bool {
            if case .rawPendingSync = self { return true }
            return false
        }

        public var activeGeneration: UInt64? {
            if case .rawPendingSync(let gen) = self { return gen }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case enterRawMode
        case rawTextEdited
        case debounceFired(generation: UInt64)
        case flushRequested
        case exitRawModeRequested(hasBlockingErrorAfterFlush: Bool)
        case saveRequested(hasBlockingErrorAfterFlush: Bool)
        case applyExternalMutation
        case resetToDefaults
        case disappear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case cancelDebounce
        case scheduleDebounce(generation: UInt64)
        case syncRawFromDraft
        case flushRawToDraftAndCompile
        case normalizeAndCommitToChips
        case proceedSave
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .chips, nextGeneration: UInt64 = 1) {
        self.state = state
        if case .rawPendingSync(let gen) = state {
            let minNext = gen &+ 1 == 0 ? 1 : gen &+ 1
            self.nextGeneration = nextGeneration == 0 ? minNext : nextGeneration
        } else {
            self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        }
    }

    public var isRawMode: Bool { state.isRawMode }
    public var isPendingSync: Bool { state.isPendingSync }
    public var activeGeneration: UInt64? { state.activeGeneration }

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
        // MARK: .chips
        case (.chips, .enterRawMode):
            state = .rawSynced
            return [.syncRawFromDraft]

        case (.chips, .rawTextEdited),
             (.chips, .debounceFired),
             (.chips, .flushRequested),
             (.chips, .exitRawModeRequested):
            return []

        case (.chips, .saveRequested(hasBlockingErrorAfterFlush: false)):
            return [.proceedSave]

        case (.chips, .saveRequested(hasBlockingErrorAfterFlush: true)):
            return []

        case (.chips, .applyExternalMutation):
            return [.syncRawFromDraft]

        case (.chips, .resetToDefaults):
            return [.cancelDebounce, .syncRawFromDraft]

        case (.chips, .disappear):
            return [.cancelDebounce]

        // MARK: .rawSynced
        case (.rawSynced, .enterRawMode),
             (.rawSynced, .debounceFired),
             (.rawSynced, .flushRequested):
            return []

        case (.rawSynced, .rawTextEdited):
            let gen = allocateGeneration()
            state = .rawPendingSync(generation: gen)
            return [.cancelDebounce, .scheduleDebounce(generation: gen)]

        case (.rawSynced, .exitRawModeRequested(hasBlockingErrorAfterFlush: false)):
            state = .chips
            return [.cancelDebounce, .normalizeAndCommitToChips]

        case (.rawSynced, .exitRawModeRequested(hasBlockingErrorAfterFlush: true)):
            return []

        case (.rawSynced, .saveRequested(hasBlockingErrorAfterFlush: false)):
            return [.proceedSave]

        case (.rawSynced, .saveRequested(hasBlockingErrorAfterFlush: true)):
            return []

        case (.rawSynced, .applyExternalMutation):
            return [.cancelDebounce, .syncRawFromDraft]

        case (.rawSynced, .resetToDefaults):
            state = .chips
            return [.cancelDebounce, .syncRawFromDraft]

        case (.rawSynced, .disappear):
            return [.cancelDebounce]

        // MARK: .rawPendingSync
        case (.rawPendingSync, .enterRawMode):
            return []

        case (.rawPendingSync, .rawTextEdited):
            let gen = allocateGeneration()
            state = .rawPendingSync(generation: gen)
            return [.cancelDebounce, .scheduleDebounce(generation: gen)]

        case (.rawPendingSync(let activeGen), .debounceFired(let firedGen)):
            guard firedGen == activeGen else { return [] }
            state = .rawSynced
            return [.flushRawToDraftAndCompile]

        case (.rawPendingSync, .flushRequested):
            state = .rawSynced
            return [.cancelDebounce, .flushRawToDraftAndCompile]

        case (.rawPendingSync, .exitRawModeRequested(hasBlockingErrorAfterFlush: false)):
            state = .chips
            return [.cancelDebounce, .flushRawToDraftAndCompile, .normalizeAndCommitToChips]

        case (.rawPendingSync, .exitRawModeRequested(hasBlockingErrorAfterFlush: true)):
            state = .rawSynced
            return [.cancelDebounce, .flushRawToDraftAndCompile]

        case (.rawPendingSync, .saveRequested(hasBlockingErrorAfterFlush: false)):
            state = .rawSynced
            return [.cancelDebounce, .flushRawToDraftAndCompile, .proceedSave]

        case (.rawPendingSync, .saveRequested(hasBlockingErrorAfterFlush: true)):
            state = .rawSynced
            return [.cancelDebounce, .flushRawToDraftAndCompile]

        case (.rawPendingSync, .applyExternalMutation):
            state = .rawSynced
            return [.cancelDebounce, .syncRawFromDraft]

        case (.rawPendingSync, .resetToDefaults):
            state = .chips
            return [.cancelDebounce, .syncRawFromDraft]

        case (.rawPendingSync, .disappear):
            state = .rawSynced
            return [.cancelDebounce]
        }
    }
}

// MARK: - 3. SmartEndpointDraftMachine (ProxyHubExternalCard Smart Endpoint Editor)

/// Pure total finite state machine replacing loose `(isSmartEndpointInvalid, smartEndpointCommitTask)`
/// state in `ExternalSmartEndpointSectionView`.
///
/// Proven properties:
/// - **Monotonic generation immunity**: A stale debounce timer after channel selection, routing mode
///   switch, submit, or validation pulse is a pure no-op and never mutates config or invalid state.
/// - **Fail-closed validation**: `.commitEndpoint` is ONLY emitted when `isValid == true` and
///   entering `.committed`; invalid drafts transition to `.invalid` without committing.
/// - **Zero stuck invalid state**: Selecting a discovered channel, switching routing mode, reverting
///   to the committed endpoint text, or disappearing immediately clears `.invalid` back to `.clean`.
public struct SmartEndpointDraftMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case clean
        case debouncing(generation: UInt64)
        case invalid
        case committed

        public var isInvalid: Bool {
            self == .invalid
        }

        public var isDebouncing: Bool {
            if case .debouncing = self { return true }
            return false
        }

        public var activeGeneration: UInt64? {
            if case .debouncing(let gen) = self { return gen }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case textEdited(matchesCommitted: Bool)
        case debounceFired(generation: UInt64, isValid: Bool)
        case submitRequested(isValid: Bool)
        case validationPulse(isExternalProxy: Bool, isValid: Bool)
        case channelSelected
        case routingModeChanged(isExternalProxy: Bool)
        case disappear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case cancelDebounce
        case scheduleDebounce(generation: UInt64)
        case commitEndpoint(runProbe: Bool)
        case reportInvalid
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .clean, nextGeneration: UInt64 = 1) {
        self.state = state
        if case .debouncing(let gen) = state {
            let minNext = gen &+ 1 == 0 ? 1 : gen &+ 1
            self.nextGeneration = nextGeneration == 0 ? minNext : nextGeneration
        } else {
            self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        }
    }

    public var isInvalid: Bool { state.isInvalid }
    public var isDebouncing: Bool { state.isDebouncing }
    public var activeGeneration: UInt64? { state.activeGeneration }

    private mutating func allocateGeneration() -> UInt64 {
        let current = nextGeneration == 0 ? 1 : nextGeneration
        var next = current &+ 1
        if next == 0 { next = 1 }
        nextGeneration = next
        return current
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .textEdited(matchesCommitted: true):
            let wasDebouncing = state.isDebouncing
            state = .clean
            return wasDebouncing ? [.cancelDebounce] : []

        case .textEdited(matchesCommitted: false):
            let gen = allocateGeneration()
            state = .debouncing(generation: gen)
            return [.cancelDebounce, .scheduleDebounce(generation: gen)]

        case .debounceFired(let firedGen, let isValid):
            guard case .debouncing(let activeGen) = state, firedGen == activeGen else {
                return []
            }
            if isValid {
                state = .committed
                return [.commitEndpoint(runProbe: false)]
            } else {
                state = .invalid
                return [.reportInvalid]
            }

        case .submitRequested(let isValid):
            if isValid {
                state = .committed
                return [.cancelDebounce, .commitEndpoint(runProbe: true)]
            } else {
                state = .invalid
                return [.cancelDebounce, .reportInvalid]
            }

        case .validationPulse(let isExternalProxy, let isValid):
            guard isExternalProxy else {
                let wasDebouncing = state.isDebouncing
                state = .clean
                return wasDebouncing ? [.cancelDebounce] : []
            }
            if isValid {
                state = .committed
                return [.cancelDebounce, .commitEndpoint(runProbe: false)]
            } else {
                state = .invalid
                return [.cancelDebounce, .reportInvalid]
            }

        case .channelSelected,
             .routingModeChanged,
             .disappear:
            let wasDebouncing = state.isDebouncing
            state = .clean
            return wasDebouncing ? [.cancelDebounce] : []
        }
    }
}

// MARK: - 4. CoyoteHoverActionMachine (RidgelineNodeRowView 120ms Coyote Hover Actions)

/// Pure total finite state machine replacing loose `(isHovered, showQuickActions, coyoteDismissTask)`
/// state in `RidgelineNodeRowView`.
///
/// Proven properties:
/// - **120ms Coyote Time**: Leaving a hovered row enters `.leavingGrace(generation:)` and keeps
///   quick actions visible until `graceExpired(generation:)` fires, allowing pointer glide without flicker.
/// - **Monotonic generation immunity**: Re-entering within 120ms cancels the grace timer and bumps
///   generation, ensuring any racing stale timer callback can NEVER dismiss active quick actions.
/// - **Liveness on disappear**: `.disappear` unconditionally returns to `.hidden` and cancels any
///   in-flight grace timer (eliminating stuck-visible quick actions across view reuse).
public struct CoyoteHoverActionMachine: Sendable, Equatable, Hashable {
    public static let coyoteGraceMs: Int = 120

    public enum State: Sendable, Equatable, Hashable {
        case hidden
        case visibleHovered(generation: UInt64)
        case leavingGrace(generation: UInt64)

        public var isHovered: Bool {
            if case .visibleHovered = self { return true }
            return false
        }

        public var showQuickActions: Bool {
            switch self {
            case .hidden:
                return false
            case .visibleHovered, .leavingGrace:
                return true
            }
        }

        public var activeGeneration: UInt64? {
            switch self {
            case .hidden:
                return nil
            case .visibleHovered(let gen), .leavingGrace(let gen):
                return gen
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case hoverEntered
        case hoverExited
        case graceExpired(generation: UInt64)
        case disappear
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case cancelGraceTimer
        case scheduleGraceTimer(generation: UInt64, delayMs: Int)
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .hidden, nextGeneration: UInt64 = 1) {
        self.state = state
        if let gen = state.activeGeneration {
            let minNext = gen &+ 1 == 0 ? 1 : gen &+ 1
            self.nextGeneration = nextGeneration == 0 ? minNext : nextGeneration
        } else {
            self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        }
    }

    public var isHovered: Bool { state.isHovered }
    public var showQuickActions: Bool { state.showQuickActions }
    public var activeGeneration: UInt64? { state.activeGeneration }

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
        case (.hidden, .hoverEntered):
            let gen = allocateGeneration()
            state = .visibleHovered(generation: gen)
            return []

        case (.hidden, .hoverExited),
             (.hidden, .graceExpired),
             (.hidden, .disappear):
            return []

        case (.visibleHovered, .hoverEntered),
             (.visibleHovered, .graceExpired):
            return []

        case (.visibleHovered(let gen), .hoverExited):
            state = .leavingGrace(generation: gen)
            return [.scheduleGraceTimer(generation: gen, delayMs: Self.coyoteGraceMs)]

        case (.visibleHovered, .disappear):
            state = .hidden
            return [.cancelGraceTimer]

        case (.leavingGrace, .hoverEntered):
            let gen = allocateGeneration()
            state = .visibleHovered(generation: gen)
            return [.cancelGraceTimer]

        case (.leavingGrace, .hoverExited):
            return []

        case (.leavingGrace(let activeGen), .graceExpired(let firedGen)):
            guard firedGen == activeGen else { return [] }
            state = .hidden
            return []

        case (.leavingGrace, .disappear):
            state = .hidden
            return [.cancelGraceTimer]
        }
    }
}

// MARK: - 5. SentinelSweepSleepMachine (ProxySentinelViewModel Power + Sweep Lifecycle)

/// Pure total finite state machine coupling macOS power sleep/wake grace with concurrent
/// sentinel sweeps and single-target probes in `ProxySentinelViewModel`.
///
/// Proven properties:
/// - **Sleep silence (fail-closed)**: While `.sleeping`, NO sweep or single-target probe may start;
///   entering `.sleeping` always cancels active sweeps, single-target probes, network debounce, and
///   wake-grace timers so `probingTargetIDs` clears cleanly (Liveness).
/// - **Wake-grace coalescing (Coyote Time)**: Background `.scheduled` and `.networkChange` triggers
///   are suppressed during `.wakeGrace(generation:)` so Wi-Fi/VPN reconnect storms never launch
///   overlapping sweeps; explicit `.manual` sweeps escape `.wakeGrace` immediately.
/// - **Linearizability**: At most one sweep generation is active at any time; superseding a sweep
///   cancels the prior generation first; stale `sweepCompleted`, `sweepFailed`, and
///   `wakeGraceExpired` callbacks are strictly ignored.
public struct SentinelSweepSleepMachine: Sendable, Equatable, Hashable {
    public enum Trigger: String, Sendable, Equatable, Hashable, CaseIterable {
        case manual
        case scheduled
        case networkChange
    }

    public enum State: Sendable, Equatable, Hashable {
        case awakeIdle
        case awakeSweeping(generation: UInt64)
        case sleeping
        case wakeGrace(generation: UInt64)

        public var isSleeping: Bool {
            self == .sleeping
        }

        public var isInWakeGrace: Bool {
            if case .wakeGrace = self { return true }
            return false
        }

        public var isSweeping: Bool {
            if case .awakeSweeping = self { return true }
            return false
        }

        public var canStartSingleTargetProbe: Bool {
            self != .sleeping
        }

        public var activeSweepGeneration: UInt64? {
            if case .awakeSweeping(let gen) = self { return gen }
            return nil
        }

        public var activeWakeGraceGeneration: UInt64? {
            if case .wakeGrace(let gen) = self { return gen }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case requestSweep(trigger: Trigger)
        case sweepCompleted(generation: UInt64)
        case sweepFailed(generation: UInt64)
        case cancelSweep
        case systemWillSleep
        case systemDidWake
        case wakeGraceExpired(generation: UInt64)
        case shutdown
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case cancelActiveSweepAndProbes
        case cancelPendingNetworkDebounce
        case cancelWakeGraceTimer
        case startSweep(generation: UInt64, trigger: Trigger)
        case scheduleWakeGraceTimer(generation: UInt64)
        case notifyAlertSleep
        case notifyAlertWake
        case notifyAlertWakeGraceExpired
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(state: State = .awakeIdle, nextGeneration: UInt64 = 1) {
        self.state = state
        switch state {
        case .awakeSweeping(let gen), .wakeGrace(let gen):
            let minNext = gen &+ 1 == 0 ? 1 : gen &+ 1
            self.nextGeneration = nextGeneration == 0 ? minNext : nextGeneration
        case .awakeIdle, .sleeping:
            self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
        }
    }

    public var isSleeping: Bool { state.isSleeping }
    public var isInWakeGrace: Bool { state.isInWakeGrace }
    public var isSweeping: Bool { state.isSweeping }
    public var canStartSingleTargetProbe: Bool { state.canStartSingleTargetProbe }
    public var activeSweepGeneration: UInt64? { state.activeSweepGeneration }
    public var activeWakeGraceGeneration: UInt64? { state.activeWakeGraceGeneration }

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
        // MARK: .awakeIdle
        case (.awakeIdle, .requestSweep(let trigger)):
            let gen = allocateGeneration()
            state = .awakeSweeping(generation: gen)
            return [.startSweep(generation: gen, trigger: trigger)]

        case (.awakeIdle, .sweepCompleted),
             (.awakeIdle, .sweepFailed),
             (.awakeIdle, .cancelSweep),
             (.awakeIdle, .wakeGraceExpired):
            return []

        case (.awakeIdle, .systemWillSleep):
            state = .sleeping
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer,
                .notifyAlertSleep
            ]

        case (.awakeIdle, .systemDidWake):
            let gen = allocateGeneration()
            state = .wakeGrace(generation: gen)
            return [
                .cancelPendingNetworkDebounce,
                .notifyAlertWake,
                .scheduleWakeGraceTimer(generation: gen)
            ]

        case (.awakeIdle, .shutdown):
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer
            ]

        // MARK: .awakeSweeping
        case (.awakeSweeping, .requestSweep(let trigger)):
            let gen = allocateGeneration()
            state = .awakeSweeping(generation: gen)
            return [
                .cancelActiveSweepAndProbes,
                .startSweep(generation: gen, trigger: trigger)
            ]

        case (.awakeSweeping(let activeGen), .sweepCompleted(let gen)):
            guard gen == activeGen else { return [] }
            state = .awakeIdle
            return []

        case (.awakeSweeping(let activeGen), .sweepFailed(let gen)):
            guard gen == activeGen else { return [] }
            state = .awakeIdle
            return []

        case (.awakeSweeping, .cancelSweep):
            state = .awakeIdle
            return [.cancelActiveSweepAndProbes]

        case (.awakeSweeping, .systemWillSleep):
            state = .sleeping
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer,
                .notifyAlertSleep
            ]

        case (.awakeSweeping, .systemDidWake):
            let gen = allocateGeneration()
            state = .wakeGrace(generation: gen)
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .notifyAlertWake,
                .scheduleWakeGraceTimer(generation: gen)
            ]

        case (.awakeSweeping, .wakeGraceExpired):
            return []

        case (.awakeSweeping, .shutdown):
            state = .awakeIdle
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer
            ]

        // MARK: .sleeping
        case (.sleeping, .requestSweep),
             (.sleeping, .sweepCompleted),
             (.sleeping, .sweepFailed),
             (.sleeping, .systemWillSleep),
             (.sleeping, .wakeGraceExpired):
            return []

        case (.sleeping, .cancelSweep):
            return [.cancelActiveSweepAndProbes]

        case (.sleeping, .systemDidWake):
            let gen = allocateGeneration()
            state = .wakeGrace(generation: gen)
            return [
                .cancelPendingNetworkDebounce,
                .notifyAlertWake,
                .scheduleWakeGraceTimer(generation: gen)
            ]

        case (.sleeping, .shutdown):
            state = .awakeIdle
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer
            ]

        // MARK: .wakeGrace
        case (.wakeGrace, .requestSweep(.manual)):
            let gen = allocateGeneration()
            state = .awakeSweeping(generation: gen)
            return [
                .cancelWakeGraceTimer,
                .notifyAlertWakeGraceExpired,
                .startSweep(generation: gen, trigger: .manual)
            ]

        case (.wakeGrace, .requestSweep(.scheduled)),
             (.wakeGrace, .requestSweep(.networkChange)),
             (.wakeGrace, .sweepCompleted),
             (.wakeGrace, .sweepFailed):
            return []

        case (.wakeGrace, .cancelSweep):
            return [.cancelActiveSweepAndProbes]

        case (.wakeGrace, .systemWillSleep):
            state = .sleeping
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer,
                .notifyAlertSleep
            ]

        case (.wakeGrace, .systemDidWake):
            let gen = allocateGeneration()
            state = .wakeGrace(generation: gen)
            return [
                .cancelWakeGraceTimer,
                .cancelPendingNetworkDebounce,
                .notifyAlertWake,
                .scheduleWakeGraceTimer(generation: gen)
            ]

        case (.wakeGrace(let activeGraceGen), .wakeGraceExpired(let firedGen)):
            guard firedGen == activeGraceGen else { return [] }
            let sweepGen = allocateGeneration()
            state = .awakeSweeping(generation: sweepGen)
            return [
                .notifyAlertWakeGraceExpired,
                .startSweep(generation: sweepGen, trigger: .networkChange)
            ]

        case (.wakeGrace, .shutdown):
            state = .awakeIdle
            return [
                .cancelActiveSweepAndProbes,
                .cancelPendingNetworkDebounce,
                .cancelWakeGraceTimer
            ]
        }
    }
}

// MARK: - 6. WidthHysteresisState (Responsive Container ±7pt Hysteresis)

/// Pure total width-classification state with deterministic `±halfBand` hysteresis deadband.
/// Replaces loose `(hasMeasuredWidth: Bool, isCompact/widthTier)` pairs across
/// `AntigravityModuleView`, `AntigravityNetworkCheckCard`, and `ProxyHubExternalCard`.
///
/// Proven properties:
/// - **Monotonic measurement**: Once measured (`.compact` or `.regular`), never reverts to `.unmeasured`.
/// - **Deadband oscillation immunity**: Once measured, widths in `[breakpoint - halfBand, breakpoint + halfBand)`
///   NEVER flip state (preventing 1px resize boundary thrashing).
/// - **Graceful degradation**: Non-finite (`NaN`, `inf`) or non-positive (`<= 0`) widths are strict no-ops.
public enum WidthHysteresisState: String, Sendable, Equatable, Hashable, CaseIterable {
    case unmeasured
    case compact
    case regular

    public static let defaultHysteresisHalfBand: Double = 7.0

    public enum WidthZone: String, Sendable, Equatable, Hashable, CaseIterable {
        case invalidNonPositiveOrNonFinite
        case belowCompactThreshold
        case deadbandBelowBreakpoint
        case deadbandAtOrAboveBreakpoint
        case atOrAboveRegularThreshold

        public static func classify(
            width: Double,
            breakpoint: Double,
            halfBand: Double = WidthHysteresisState.defaultHysteresisHalfBand
        ) -> WidthZone {
            guard width.isFinite, width > 0, breakpoint.isFinite, halfBand.isFinite, halfBand >= 0 else {
                return .invalidNonPositiveOrNonFinite
            }
            let lower = breakpoint - halfBand
            let upper = breakpoint + halfBand
            if width < lower {
                return .belowCompactThreshold
            }
            if width < breakpoint {
                return .deadbandBelowBreakpoint
            }
            if width < upper {
                return .deadbandAtOrAboveBreakpoint
            }
            return .atOrAboveRegularThreshold
        }
    }

    public var isCompact: Bool {
        self == .compact
    }

    public var isRegular: Bool {
        self == .regular
    }

    public var isMeasured: Bool {
        self != .unmeasured
    }

    public func next(for zone: WidthZone) -> WidthHysteresisState {
        switch (self, zone) {
        case (_, .invalidNonPositiveOrNonFinite):
            return self
        case (.unmeasured, .belowCompactThreshold),
             (.unmeasured, .deadbandBelowBreakpoint):
            return .compact
        case (.unmeasured, .deadbandAtOrAboveBreakpoint),
             (.unmeasured, .atOrAboveRegularThreshold):
            return .regular
        case (.regular, .belowCompactThreshold):
            return .compact
        case (.regular, .deadbandBelowBreakpoint),
             (.regular, .deadbandAtOrAboveBreakpoint),
             (.regular, .atOrAboveRegularThreshold):
            return .regular
        case (.compact, .atOrAboveRegularThreshold):
            return .regular
        case (.compact, .belowCompactThreshold),
             (.compact, .deadbandBelowBreakpoint),
             (.compact, .deadbandAtOrAboveBreakpoint):
            return .compact
        }
    }

    @discardableResult
    public mutating func update(
        width: Double,
        breakpoint: Double,
        halfBand: Double = WidthHysteresisState.defaultHysteresisHalfBand
    ) -> Bool {
        let zone = WidthZone.classify(width: width, breakpoint: breakpoint, halfBand: halfBand)
        let updated = next(for: zone)
        if updated != self {
            self = updated
            return true
        }
        return false
    }
}
