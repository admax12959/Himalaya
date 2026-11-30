import Foundation

public enum RuntimeBuildStage: Int, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case stagingCopy = 0
    case installingPayloads = 1
    case rewritingPlists = 2
    case signing = 3
    case verifying = 4
    case swapping = 5

    public static func < (lhs: RuntimeBuildStage, rhs: RuntimeBuildStage) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var next: RuntimeBuildStage? {
        RuntimeBuildStage(rawValue: rawValue + 1)
    }
}

/// Explicit finite state machine for isolated runtime copy builds with rollback preservation.
public struct RuntimeBuildMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case notBuilt
        case checking(hadPreviousValid: Bool)
        case hotReady
        case rebuilding(stage: RuntimeBuildStage, hadPreviousValid: Bool)
        case ready
        case failed(preservedValid: Bool)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case checkRuntime
        case runtimeUpToDate
        case runtimeNeedsRebuild
        case forceRebuild
        case stageSucceeded
        case stageFailed
        case invalidate
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case inspectExistingCopy
        case executeStage(RuntimeBuildStage)
        case cleanupStagingAndPreservePrevious(Bool)
        case notifyReady
    }

    public private(set) var state: State

    public init(initialState: State = .notBuilt) {
        self.state = initialState
    }

    public var hasUsableRuntime: Bool {
        switch state {
        case .hotReady, .ready:
            return true
        case .checking(let had), .rebuilding(_, let had):
            return had
        case .failed(let preserved):
            return preserved
        case .notBuilt:
            return false
        }
    }

    @discardableResult
    public mutating func transition(event: Event) -> [Effect] {
        switch (state, event) {
        case (_, .invalidate):
            state = .notBuilt
            return [.none]

        case (.notBuilt, .checkRuntime):
            state = .checking(hadPreviousValid: false)
            return [.inspectExistingCopy]

        case (.hotReady, .checkRuntime), (.ready, .checkRuntime):
            state = .checking(hadPreviousValid: true)
            return [.inspectExistingCopy]

        case (.failed(let preserved), .checkRuntime):
            state = .checking(hadPreviousValid: preserved)
            return [.inspectExistingCopy]

        case (.checking, .runtimeUpToDate):
            state = .hotReady
            return [.notifyReady]

        case (.checking(let hadValid), .runtimeNeedsRebuild):
            state = .rebuilding(stage: .stagingCopy, hadPreviousValid: hadValid)
            return [.executeStage(.stagingCopy)]

        case (.notBuilt, .forceRebuild):
            state = .rebuilding(stage: .stagingCopy, hadPreviousValid: false)
            return [.executeStage(.stagingCopy)]

        case (.hotReady, .forceRebuild), (.ready, .forceRebuild):
            state = .rebuilding(stage: .stagingCopy, hadPreviousValid: true)
            return [.executeStage(.stagingCopy)]

        case (.failed(let preserved), .forceRebuild):
            state = .rebuilding(stage: .stagingCopy, hadPreviousValid: preserved)
            return [.executeStage(.stagingCopy)]

        case (.rebuilding(let stage, let hadValid), .stageSucceeded):
            if let nextStage = stage.next {
                state = .rebuilding(stage: nextStage, hadPreviousValid: hadValid)
                return [.executeStage(nextStage)]
            } else {
                state = .ready
                return [.notifyReady]
            }

        case (.rebuilding(_, let hadValid), .stageFailed):
            // Safety invariant: failure at ANY stage preserves previously valid copy if one existed
            state = .failed(preservedValid: hadValid)
            return [.cleanupStagingAndPreservePrevious(hadValid)]

        default:
            return [.none]
        }
    }
}
