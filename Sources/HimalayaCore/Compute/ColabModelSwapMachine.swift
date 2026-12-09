/// Orthogonal pure-value FSM governing in-place model hot-swapping on a live Colab GPU (CE #2 hardened).
public struct ColabModelSwapMachine: Sendable, Equatable, Hashable {
    public static let successHitstopMs: Int = 2_000

    public enum Stage: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case downloading, restartingServer, healthChecking
        internal var order: Int { switch self { case .downloading: 0; case .restartingServer: 1; case .healthChecking: 2 } }
    }

    public enum FailureReason: String, Sendable, Equatable, Hashable, Codable, CaseIterable {
        case missingHFToken, vramOverflow, downloadFailed, serverStartOrOOMFailed
        case healthCheckTimeout, sessionLost404, canceledAfterOldStopped, backendError

        internal var impliesOldServerStopped: Bool {
            switch self {
            case .serverStartOrOOMFailed, .healthCheckTimeout, .sessionLost404, .canceledAfterOldStopped: true
            case .missingHFToken, .vramOverflow, .downloadFailed, .backendError: false
            }
        }
    }

    public enum State: Sendable, Equatable, Hashable {
        case idle
        case swapping(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, stage: Stage, oldModelStillServing: Bool, previousConfig: ComputeDraftConfig)
        case canceling(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, oldModelStillServing: Bool, previousConfig: ComputeDraftConfig)
        case succeeded(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget)
        case failed(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, reason: FailureReason, oldModelStillServing: Bool, previousConfig: ComputeDraftConfig)

        public var isSwapping: Bool { if case .swapping = self { true } else { false } }
        public var isCanceling: Bool { if case .canceling = self { true } else { false } }
        public var isBusy: Bool { isSwapping || isCanceling }

        public var activeSwapID: UInt64 {
            switch self {
            case .idle: 0
            case .swapping(_, let id, _, _, _, _), .canceling(_, let id, _, _, _), .succeeded(_, let id, _), .failed(_, let id, _, _, _, _): id
            }
        }

        public var activeRunID: UInt64 {
            switch self {
            case .idle: 0
            case .swapping(let id, _, _, _, _, _), .canceling(let id, _, _, _, _), .succeeded(let id, _, _), .failed(let id, _, _, _, _, _): id
            }
        }

        public var oldModelStillServing: Bool {
            switch self {
            case .swapping(_, _, _, _, let s, _), .canceling(_, _, _, let s, _), .failed(_, _, _, _, let s, _): s
            case .idle, .succeeded: false
            }
        }

        public var canRestorePreviousModel: Bool {
            guard case .failed(_, _, _, let reason, false, let prev) = self else { return false }
            return reason != .sessionLost404 && prev.recipe.supportsModelHotSwap
        }

        public var activeTarget: ComputeModelSwapTarget? {
            switch self {
            case .idle: nil
            case .swapping(_, _, let t, _, _, _), .canceling(_, _, let t, _, _), .succeeded(_, _, let t), .failed(_, _, let t, _, _, _): t
            }
        }

        public var activeStage: Stage? { if case .swapping(_, _, _, let s, _, _) = self { s } else { nil } }
        public var failureReason: FailureReason? { if case .failed(_, _, _, let r, _, _) = self { r } else { nil } }

        public var previousConfig: ComputeDraftConfig? {
            switch self {
            case .swapping(_, _, _, _, _, let c), .canceling(_, _, _, _, let c), .failed(_, _, _, _, _, let c): c
            case .idle, .succeeded: nil
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case startSwap(runID: UInt64, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig, pipelineIsRunning: Bool)
        case progressUpdated(runID: UInt64, swapID: UInt64, stage: Stage, oldServerStopped: Bool)
        case swapSucceeded(runID: UInt64, swapID: UInt64)
        case swapFailed(runID: UInt64, swapID: UInt64, reason: FailureReason, oldServerStopped: Bool)
        case requestCancel
        case cancelCompleted(runID: UInt64, swapID: UInt64, oldModelStillServing: Bool)
        case restorePreviousModel(runID: UInt64, pipelineIsRunning: Bool)
        case successHitstopElapsed(runID: UInt64, swapID: UInt64)
        case dismissFailure, abortForPipelineExit
    }

    /// HARD INVARIANT: Intentionally contains ZERO GPU teardown or tunnel close effects.
    public enum Effect: Sendable, Equatable, Hashable {
        case executeModelSwap(runID: UInt64, swapID: UInt64, target: ComputeModelSwapTarget, previousConfig: ComputeDraftConfig)
        case cancelSwapTask(runID: UInt64, swapID: UInt64)
        case commitSwappedConfig(runID: UInt64, target: ComputeModelSwapTarget)
        case rebindCodingAgents(runID: UInt64)
        case scheduleSuccessHitstop(runID: UInt64, swapID: UInt64)
    }

    public private(set) var state: State
    public private(set) var nextSwapID: UInt64

    public init(state: State = .idle, nextSwapID: UInt64 = 1) {
        self.state = state
        self.nextSwapID = nextNonZeroAfter(state.activeSwapID, minimum: nextSwapID)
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

    private mutating func beginSwap(runID: UInt64, target: ComputeModelSwapTarget, oldModelStillServing: Bool, previousConfig: ComputeDraftConfig) -> [Effect] {
        let swapID = allocateNonZeroGeneration(&nextSwapID)
        state = .swapping(runID: runID, swapID: swapID, target: target, stage: .downloading, oldModelStillServing: oldModelStillServing, previousConfig: previousConfig)
        return [.executeModelSwap(runID: runID, swapID: swapID, target: target, previousConfig: previousConfig)]
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .startSwap(let runID, let target, let prev, let running):
            guard running, runID > 0, prev.recipe.supportsModelHotSwap, target.recipe == prev.recipe else { return [] }
            switch state {
            case .idle, .succeeded: return beginSwap(runID: runID, target: target, oldModelStillServing: true, previousConfig: prev)
            case .failed(let failedRID, _, _, _, let still, _):
                return beginSwap(runID: runID, target: target, oldModelStillServing: failedRID == runID ? still : true, previousConfig: prev)
            case .swapping, .canceling: return []
            }

        case .progressUpdated(let runID, let swapID, let stage, let oldServerStopped):
            switch state {
            case .swapping(let r, let s, let t, let curStage, let curStill, let prev) where r == runID && s == swapID:
                let nextStage = stage.order >= curStage.order ? stage : curStage
                state = .swapping(runID: r, swapID: s, target: t, stage: nextStage, oldModelStillServing: curStill && !oldServerStopped && nextStage == .downloading, previousConfig: prev)
            case .canceling(let r, let s, let t, let curStill, let prev) where r == runID && s == swapID:
                state = .canceling(runID: r, swapID: s, target: t, oldModelStillServing: curStill && !oldServerStopped && stage == .downloading, previousConfig: prev)
            default: break
            }
            return []

        case .swapSucceeded(let runID, let swapID):
            let matched: ComputeModelSwapTarget? = switch state {
            case .swapping(let r, let s, let t, _, _, _) where r == runID && s == swapID: t
            case .canceling(let r, let s, let t, _, _) where r == runID && s == swapID: t
            default: nil
            }
            guard let target = matched else { return [] }
            state = .succeeded(runID: runID, swapID: swapID, target: target)
            return [.commitSwappedConfig(runID: runID, target: target), .rebindCodingAgents(runID: runID), .scheduleSuccessHitstop(runID: runID, swapID: swapID)]

        case .swapFailed(let runID, let swapID, let reason, let oldServerStopped):
            guard case .swapping(let r, let s, let t, _, let curStill, let prev) = state, r == runID && s == swapID else { return [] }
            state = .failed(runID: r, swapID: s, target: t, reason: reason, oldModelStillServing: curStill && !oldServerStopped && !reason.impliesOldServerStopped, previousConfig: prev)
            return []

        case .requestCancel:
            guard case .swapping(let r, let s, let t, _, let curStill, let prev) = state else { return [] }
            state = .canceling(runID: r, swapID: s, target: t, oldModelStillServing: curStill, previousConfig: prev)
            return [.cancelSwapTask(runID: r, swapID: s)]

        case .cancelCompleted(let runID, let swapID, let reportedStill):
            // CE #2: handle matching `.cancelCompleted` in BOTH `.canceling` and `.swapping` (unexpected backend cancellation).
            switch state {
            case .canceling(let r, let s, let t, let recStill, let prev) where r == runID && s == swapID,
                 .swapping(let r, let s, let t, _, let recStill, let prev) where r == runID && s == swapID:
                state = (recStill && reportedStill) ? .idle : .failed(runID: r, swapID: s, target: t, reason: .canceledAfterOldStopped, oldModelStillServing: false, previousConfig: prev)
            default: break
            }
            return []

        case .restorePreviousModel(let runID, let running):
            guard running, runID > 0, case .failed(let failedRID, _, _, let reason, false, let prev) = state,
                  runID == failedRID, reason != .sessionLost404, prev.recipe.supportsModelHotSwap else { return [] }
            return beginSwap(runID: runID, target: ComputeModelSwapTarget.fromConfig(prev), oldModelStillServing: false, previousConfig: prev)

        case .successHitstopElapsed(let runID, let swapID):
            if case .succeeded(let r, let s, _) = state, r == runID && s == swapID { state = .idle }
            return []

        case .dismissFailure:
            if case .failed = state { state = .idle }
            return []

        case .abortForPipelineExit:
            switch state {
            case .swapping(let r, let s, _, _, _, _), .canceling(let r, let s, _, _, _):
                state = .idle
                return [.cancelSwapTask(runID: r, swapID: s)]
            case .succeeded, .failed: state = .idle; return []
            case .idle: return []
            }
        }
    }
}
