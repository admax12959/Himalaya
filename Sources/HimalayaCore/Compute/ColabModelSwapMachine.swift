/// Orthogonal pure-value finite state machine governing in-place model hot-swapping on a live Colab GPU.
///
/// Key formal invariants (mirrored in `specs/HimalayaMachines.tla` `ModelSwapSpec` and verified by BFS):
/// 1. **Hard Preserve-GPU-First (`SwapNeverStopsGPU`)**: `Effect` structurally forbids ANY GPU release,
///    VM unassign, or SSH/Cloudflare tunnel teardown effect. Download errors, OOM, health-check timeouts,
///    and user cancellations NEVER destroy an acquired GPU or disconnect dual channels.
/// 2. **Orthogonality**: Operates alongside `ColabPipelineMachine` without expanding its 15 states;
///    accepts `.startSwap` and `.restorePreviousModel` ONLY when `pipelineIsRunning == true` and `runID > 0`.
/// 3. **Monotonic `oldModelStillServing` (`OldModelServingMonotonic`)**: Within a single swap (`swapID`),
///    once `oldServerStopped == true` or `stage != .downloading`, `oldModelStillServing` flips to `false`
///    and NEVER reverts to `true`.
/// 4. **Monotonic `swapID` linearizability**: Every swap allocates a strictly increasing `swapID`;
///    stale `(runID, swapID)` callbacks are dropped as strict no-ops (`[]`), and duplicate clicks during
///    `.swapping` or `.canceling` are ignored to prevent concurrent swap races.
/// 5. **Bounded liveness (`NoStuckCanceling`)**: `.canceling` always exits via `.cancelCompleted`
///    (to `.idle` if old model is still serving, or `.failed(..., reason: .canceledAfterOldStopped, oldModelStillServing: false)`
///    offering one-click restore), `.swapSucceeded` (late-commit when the remote server already finished
///    restarting and passed `/health` before cancel arrived, preventing local/remote split-brain),
///    or `.abortForPipelineExit` (back to `.idle`).
public struct ColabModelSwapMachine: Sendable, Equatable, Hashable {
    public static let successHitstopMs: Int = 2_000

    /// Monotonic sub-stage of an in-flight model hot-swap.
    public enum Stage: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        /// Downloading target weights while the previous model server continues serving uninterrupted.
        case downloading
        /// Previous model server has been stopped; starting the new model server on the same GPU.
        case restartingServer
        /// Waiting for the newly started model server to pass local health verification.
        case healthChecking

        internal var order: Int {
            switch self {
            case .downloading: return 0
            case .restartingServer: return 1
            case .healthChecking: return 2
            }
        }
    }

    /// Finite failure taxonomy for in-place model hot-swapping.
    public enum FailureReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case missingHFToken
        case vramOverflow
        case downloadFailed
        case serverStartOrOOMFailed
        case healthCheckTimeout
        case sessionLost404
        case canceledAfterOldStopped
        case backendError

        /// Whether this failure reason inherently implies the previously serving remote model server is no longer live.
        internal var impliesOldServerStopped: Bool {
            switch self {
            case .serverStartOrOOMFailed, .healthCheckTimeout, .sessionLost404, .canceledAfterOldStopped:
                return true
            case .missingHFToken, .vramOverflow, .downloadFailed, .backendError:
                return false
            }
        }
    }

    /// Explicit 5-state lifecycle for in-place model hot-swapping.
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case swapping(
            runID: UInt64,
            swapID: UInt64,
            target: ComputeModelSwapTarget,
            stage: Stage,
            oldModelStillServing: Bool,
            previousConfig: ComputeDraftConfig
        )
        case canceling(
            runID: UInt64,
            swapID: UInt64,
            target: ComputeModelSwapTarget,
            oldModelStillServing: Bool,
            previousConfig: ComputeDraftConfig
        )
        /// Brief 2-second hitstop confirmation after a successful hot-swap.
        case succeeded(
            runID: UInt64,
            swapID: UInt64,
            target: ComputeModelSwapTarget
        )
        case failed(
            runID: UInt64,
            swapID: UInt64,
            target: ComputeModelSwapTarget,
            reason: FailureReason,
            oldModelStillServing: Bool,
            previousConfig: ComputeDraftConfig
        )

        public var isSwapping: Bool {
            if case .swapping = self { return true }
            return false
        }

        public var isCanceling: Bool {
            if case .canceling = self { return true }
            return false
        }

        public var isBusy: Bool {
            switch self {
            case .swapping, .canceling:
                return true
            case .idle, .succeeded, .failed:
                return false
            }
        }

        public var activeSwapID: UInt64 {
            switch self {
            case .idle:
                return 0
            case .swapping(_, let swapID, _, _, _, _),
                 .canceling(_, let swapID, _, _, _),
                 .succeeded(_, let swapID, _),
                 .failed(_, let swapID, _, _, _, _):
                return swapID
            }
        }

        public var activeRunID: UInt64 {
            switch self {
            case .idle:
                return 0
            case .swapping(let runID, _, _, _, _, _),
                 .canceling(let runID, _, _, _, _),
                 .succeeded(let runID, _, _),
                 .failed(let runID, _, _, _, _, _):
                return runID
            }
        }

        public var oldModelStillServing: Bool {
            switch self {
            case .swapping(_, _, _, _, let stillServing, _),
                 .canceling(_, _, _, let stillServing, _),
                 .failed(_, _, _, _, let stillServing, _):
                return stillServing
            case .idle, .succeeded:
                return false
            }
        }

        public var canRestorePreviousModel: Bool {
            guard case .failed(_, _, _, let reason, false, let previousConfig) = self else {
                return false
            }
            return reason != .sessionLost404 && previousConfig.recipe.supportsModelHotSwap
        }

        public var activeTarget: ComputeModelSwapTarget? {
            switch self {
            case .idle:
                return nil
            case .swapping(_, _, let target, _, _, _),
                 .canceling(_, _, let target, _, _),
                 .succeeded(_, _, let target),
                 .failed(_, _, let target, _, _, _):
                return target
            }
        }

        public var activeStage: Stage? {
            if case .swapping(_, _, _, let stage, _, _) = self {
                return stage
            }
            return nil
        }

        public var failureReason: FailureReason? {
            if case .failed(_, _, _, let reason, _, _) = self {
                return reason
            }
            return nil
        }

        public var previousConfig: ComputeDraftConfig? {
            switch self {
            case .swapping(_, _, _, _, _, let previousConfig),
                 .canceling(_, _, _, _, let previousConfig),
                 .failed(_, _, _, _, _, let previousConfig):
                return previousConfig
            case .idle, .succeeded:
                return nil
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startSwap(
            runID: UInt64,
            target: ComputeModelSwapTarget,
            previousConfig: ComputeDraftConfig,
            pipelineIsRunning: Bool
        )
        case progressUpdated(
            runID: UInt64,
            swapID: UInt64,
            stage: Stage,
            oldServerStopped: Bool
        )
        case swapSucceeded(runID: UInt64, swapID: UInt64)
        case swapFailed(
            runID: UInt64,
            swapID: UInt64,
            reason: FailureReason,
            oldServerStopped: Bool
        )
        case requestCancel
        case cancelCompleted(
            runID: UInt64,
            swapID: UInt64,
            oldModelStillServing: Bool
        )
        case restorePreviousModel(runID: UInt64, pipelineIsRunning: Bool)
        case successHitstopElapsed(runID: UInt64, swapID: UInt64)
        case dismissFailure
        case abortForPipelineExit
    }

    /// Side effects emitted by `ColabModelSwapMachine`.
    /// HARD INVARIANT: This enum intentionally contains ZERO GPU teardown or tunnel close effects.
    public enum Effect: Sendable, Equatable, Hashable {
        case executeModelSwap(
            runID: UInt64,
            swapID: UInt64,
            target: ComputeModelSwapTarget,
            previousConfig: ComputeDraftConfig
        )
        case cancelSwapTask(runID: UInt64, swapID: UInt64)
        case commitSwappedConfig(runID: UInt64, target: ComputeModelSwapTarget)
        case rebindCodingAgents(runID: UInt64)
        case scheduleSuccessHitstop(runID: UInt64, swapID: UInt64)
    }

    public private(set) var state: State
    public private(set) var nextSwapID: UInt64

    public init(state: State = .idle, nextSwapID: UInt64 = 1) {
        self.state = state
        let active = state.activeSwapID
        if active > 0 {
            let minNext = active == UInt64.max ? 1 : (active + 1)
            self.nextSwapID = max(nextSwapID, minNext)
        } else {
            self.nextSwapID = nextSwapID == 0 ? 1 : nextSwapID
        }
    }

    public var isSwapping: Bool { state.isSwapping }
    public var isCanceling: Bool { state.isCanceling }
    public var isBusy: Bool { state.isBusy }
    public var activeSwapID: UInt64 { state.activeSwapID }
    public var activeRunID: UInt64 { state.activeRunID }
    public var oldModelStillServing: Bool { state.oldModelStillServing }
    public var canRestorePreviousModel: Bool { state.canRestorePreviousModel }
    public var activeTarget: ComputeModelSwapTarget? { state.activeTarget }
    public var activeStage: Stage? { state.activeStage }
    public var failureReason: FailureReason? { state.failureReason }
    public var previousConfig: ComputeDraftConfig? { state.previousConfig }

    private mutating func allocateSwapID() -> UInt64 {
        let id = nextSwapID == 0 ? 1 : nextSwapID
        nextSwapID = id == UInt64.max ? 1 : (id + 1)
        return id
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startSwap(let runID, let target, let previousConfig, let pipelineIsRunning):
            guard pipelineIsRunning,
                  runID > 0,
                  previousConfig.recipe.supportsModelHotSwap,
                  target.recipe == previousConfig.recipe
            else {
                return []
            }
            switch state {
            case .idle, .succeeded:
                let swapID = allocateSwapID()
                state = .swapping(
                    runID: runID,
                    swapID: swapID,
                    target: target,
                    stage: .downloading,
                    oldModelStillServing: true,
                    previousConfig: previousConfig
                )
                return [
                    .executeModelSwap(
                        runID: runID,
                        swapID: swapID,
                        target: target,
                        previousConfig: previousConfig
                    )
                ]
            case .failed(let failedRunID, _, _, _, let failedStillServing, _):
                let swapID = allocateSwapID()
                let initialStillServing = (failedRunID == runID) ? failedStillServing : true
                state = .swapping(
                    runID: runID,
                    swapID: swapID,
                    target: target,
                    stage: .downloading,
                    oldModelStillServing: initialStillServing,
                    previousConfig: previousConfig
                )
                return [
                    .executeModelSwap(
                        runID: runID,
                        swapID: swapID,
                        target: target,
                        previousConfig: previousConfig
                    )
                ]
            case .swapping, .canceling:
                return []
            }

        case .progressUpdated(let runID, let swapID, let stage, let oldServerStopped):
            switch state {
            case .swapping(let activeRunID, let activeSwapID, let target, let currentStage, let currentStillServing, let previousConfig)
                where runID == activeRunID && swapID == activeSwapID:
                let nextStage = stage.order >= currentStage.order ? stage : currentStage
                let nextStillServing = currentStillServing && !oldServerStopped && nextStage == .downloading
                state = .swapping(
                    runID: activeRunID,
                    swapID: activeSwapID,
                    target: target,
                    stage: nextStage,
                    oldModelStillServing: nextStillServing,
                    previousConfig: previousConfig
                )
                return []

            case .canceling(let activeRunID, let activeSwapID, let target, let currentStillServing, let previousConfig)
                where runID == activeRunID && swapID == activeSwapID:
                let nextStillServing = currentStillServing && !oldServerStopped && stage == .downloading
                state = .canceling(
                    runID: activeRunID,
                    swapID: activeSwapID,
                    target: target,
                    oldModelStillServing: nextStillServing,
                    previousConfig: previousConfig
                )
                return []

            default:
                return []
            }

        case .swapSucceeded(let runID, let swapID):
            let matchedTarget: ComputeModelSwapTarget?
            switch state {
            case .swapping(let activeRunID, let activeSwapID, let target, _, _, _)
                where runID == activeRunID && swapID == activeSwapID:
                matchedTarget = target
            case .canceling(let activeRunID, let activeSwapID, let target, _, _)
                where runID == activeRunID && swapID == activeSwapID:
                // Late-commit: remote server already passed /health == 200 before cancel took effect;
                // commit faithfully so local state and Coding Agents never split-brain with the live GPU.
                matchedTarget = target
            default:
                matchedTarget = nil
            }
            guard let target = matchedTarget else {
                return []
            }
            state = .succeeded(runID: runID, swapID: swapID, target: target)
            return [
                .commitSwappedConfig(runID: runID, target: target),
                .rebindCodingAgents(runID: runID),
                .scheduleSuccessHitstop(runID: runID, swapID: swapID)
            ]

        case .swapFailed(let runID, let swapID, let reason, let oldServerStopped):
            guard case .swapping(let activeRunID, let activeSwapID, let target, _, let currentStillServing, let previousConfig) = state,
                  runID == activeRunID && swapID == activeSwapID
            else {
                return []
            }
            let finalStillServing = currentStillServing && !oldServerStopped && !reason.impliesOldServerStopped
            state = .failed(
                runID: activeRunID,
                swapID: activeSwapID,
                target: target,
                reason: reason,
                oldModelStillServing: finalStillServing,
                previousConfig: previousConfig
            )
            return []

        case .requestCancel:
            guard case .swapping(let activeRunID, let activeSwapID, let target, _, let currentStillServing, let previousConfig) = state else {
                return []
            }
            state = .canceling(
                runID: activeRunID,
                swapID: activeSwapID,
                target: target,
                oldModelStillServing: currentStillServing,
                previousConfig: previousConfig
            )
            return [.cancelSwapTask(runID: activeRunID, swapID: activeSwapID)]

        case .cancelCompleted(let runID, let swapID, let reportedStillServing):
            guard case .canceling(let activeRunID, let activeSwapID, let target, let recordedStillServing, let previousConfig) = state,
                  runID == activeRunID && swapID == activeSwapID
            else {
                return []
            }
            let effectiveStillServing = recordedStillServing && reportedStillServing
            if effectiveStillServing {
                state = .idle
            } else {
                state = .failed(
                    runID: activeRunID,
                    swapID: activeSwapID,
                    target: target,
                    reason: .canceledAfterOldStopped,
                    oldModelStillServing: false,
                    previousConfig: previousConfig
                )
            }
            return []

        case .restorePreviousModel(let runID, let pipelineIsRunning):
            guard pipelineIsRunning,
                  runID > 0,
                  case .failed(let failedRunID, _, _, let reason, false, let previousConfig) = state,
                  runID == failedRunID,
                  reason != .sessionLost404,
                  previousConfig.recipe.supportsModelHotSwap
            else {
                return []
            }
            let restoreTarget = ComputeModelSwapTarget.fromConfig(previousConfig)
            let swapID = allocateSwapID()
            state = .swapping(
                runID: runID,
                swapID: swapID,
                target: restoreTarget,
                stage: .downloading,
                oldModelStillServing: false,
                previousConfig: previousConfig
            )
            return [
                .executeModelSwap(
                    runID: runID,
                    swapID: swapID,
                    target: restoreTarget,
                    previousConfig: previousConfig
                )
            ]

        case .successHitstopElapsed(let runID, let swapID):
            guard case .succeeded(let activeRunID, let activeSwapID, _) = state,
                  runID == activeRunID && swapID == activeSwapID
            else {
                return []
            }
            state = .idle
            return []

        case .dismissFailure:
            guard case .failed = state else {
                return []
            }
            state = .idle
            return []

        case .abortForPipelineExit:
            switch state {
            case .swapping(let activeRunID, let activeSwapID, _, _, _, _),
                 .canceling(let activeRunID, let activeSwapID, _, _, _):
                state = .idle
                return [.cancelSwapTask(runID: activeRunID, swapID: activeSwapID)]
            case .succeeded, .failed:
                state = .idle
                return []
            case .idle:
                return []
            }
        }
    }
}
