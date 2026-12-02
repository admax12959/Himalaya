import Foundation

/// Build strategy for the isolated Antigravity runtime bundle.
public enum RuntimeBuildMode: String, Sendable, Equatable, Hashable, CaseIterable {
    /// Builds into a sibling staging directory and atomically swaps on success.
    /// Any failure preserves the previously valid runtime bundle.
    case standard
    /// Purges the existing runtime bundle, stale staging directories, and transient runtime state first,
    /// then performs a fresh full build from the source app.
    case clean
}

/// Structured diagnosis explaining whether the isolated runtime copy is fresh or why it needs a rebuild.
public enum RuntimeFreshnessReason: String, Sendable, Equatable, Hashable, CaseIterable {
    case upToDate
    case notBuilt
    case manifestMissingOrCorrupt
    case sourceAppChanged
    case hostAppUpdated
    case payloadsChanged
    case executableMissing
    case entitlementsDrifted
    case signatureInvalid

    public var isUpToDate: Bool {
        self == .upToDate
    }
}

public enum RuntimeBuildStage: Int, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case purgingExisting = 0
    case stagingCopy = 1
    case installingPayloads = 2
    case rewritingPlists = 3
    case signing = 4
    case verifying = 5
    case swapping = 6

    public static let standardStages: [RuntimeBuildStage] = [
        .stagingCopy,
        .installingPayloads,
        .rewritingPlists,
        .signing,
        .verifying,
        .swapping
    ]

    public static let cleanStages: [RuntimeBuildStage] = allCases

    public static func stages(for mode: RuntimeBuildMode) -> [RuntimeBuildStage] {
        switch mode {
        case .standard:
            return standardStages
        case .clean:
            return cleanStages
        }
    }

    public static func < (lhs: RuntimeBuildStage, rhs: RuntimeBuildStage) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var next: RuntimeBuildStage? {
        RuntimeBuildStage(rawValue: rawValue + 1)
    }
}

/// Explicit finite state machine for isolated runtime copy builds (`standard` rollback-safe rebuild and `clean` full rebuild).
public struct RuntimeBuildMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case notBuilt
        case checking(hadPreviousValid: Bool)
        case hotReady
        case rebuilding(mode: RuntimeBuildMode, stage: RuntimeBuildStage, hadPreviousValid: Bool)
        case ready
        case failed(preservedValid: Bool)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case checkRuntime
        case runtimeUpToDate
        case runtimeNeedsRebuild
        case forceRebuild
        case cleanRebuild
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
        case .checking(let had), .rebuilding(_, _, let had):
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
            state = .rebuilding(mode: .standard, stage: .stagingCopy, hadPreviousValid: hadValid)
            return [.executeStage(.stagingCopy)]

        case (.notBuilt, .forceRebuild):
            state = .rebuilding(mode: .standard, stage: .stagingCopy, hadPreviousValid: false)
            return [.executeStage(.stagingCopy)]

        case (.hotReady, .forceRebuild), (.ready, .forceRebuild):
            state = .rebuilding(mode: .standard, stage: .stagingCopy, hadPreviousValid: true)
            return [.executeStage(.stagingCopy)]

        case (.failed(let preserved), .forceRebuild):
            state = .rebuilding(mode: .standard, stage: .stagingCopy, hadPreviousValid: preserved)
            return [.executeStage(.stagingCopy)]

        case (.notBuilt, .cleanRebuild):
            state = .rebuilding(mode: .clean, stage: .purgingExisting, hadPreviousValid: false)
            return [.executeStage(.purgingExisting)]

        case (.hotReady, .cleanRebuild), (.ready, .cleanRebuild):
            state = .rebuilding(mode: .clean, stage: .purgingExisting, hadPreviousValid: true)
            return [.executeStage(.purgingExisting)]

        case (.failed(let preserved), .cleanRebuild):
            state = .rebuilding(mode: .clean, stage: .purgingExisting, hadPreviousValid: preserved)
            return [.executeStage(.purgingExisting)]

        case (.rebuilding(let mode, let stage, let hadValid), .stageSucceeded):
            if let nextStage = stage.next {
                // Once purgingExisting completes in clean mode, no previous copy remains on disk.
                let nextHadValid = (mode == .clean && stage == .purgingExisting) ? false : hadValid
                state = .rebuilding(mode: mode, stage: nextStage, hadPreviousValid: nextHadValid)
                return [.executeStage(nextStage)]
            } else {
                state = .ready
                return [.notifyReady]
            }

        case (.rebuilding(let mode, _, let hadValid), .stageFailed):
            // Safety invariant:
            // - Standard rebuild preserves previously valid copy if one existed.
            // - Clean rebuild purges the existing copy upfront, so failure never claims a preserved copy.
            let preserved = (mode == .standard) ? hadValid : false
            state = .failed(preservedValid: preserved)
            return [.cleanupStagingAndPreservePrevious(preserved)]

        default:
            return [.none]
        }
    }
}
