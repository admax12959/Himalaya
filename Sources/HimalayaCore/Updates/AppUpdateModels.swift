public import Foundation

/// Strict SemVer 2.0.0 version representation for Himalaya app updates.
///
/// Supports optional leading `"v"`/`"V"` prefix, prerelease identifiers (e.g. `"1.2.3-beta.1"`),
/// and optional build metadata (`"+build"` validated and ignored for precedence).
public struct AppSemanticVersion: Comparable, Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = max(0, major)
        self.minor = max(0, minor)
        self.patch = max(0, patch)
        if let prerelease, !prerelease.isEmpty {
            self.prerelease = prerelease
        } else {
            self.prerelease = nil
        }
    }

    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let withoutPrefix: Substring
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            withoutPrefix = trimmed.dropFirst()
        } else {
            withoutPrefix = trimmed[...]
        }
        guard !withoutPrefix.isEmpty else { return nil }

        // Separate optional SemVer build metadata (+build)
        let beforeBuild: Substring
        if let plusIdx = withoutPrefix.firstIndex(of: "+") {
            let buildPart = withoutPrefix[withoutPrefix.index(after: plusIdx)...]
            guard Self.isValidBuildMetadata(buildPart) else { return nil }
            beforeBuild = withoutPrefix[..<plusIdx]
        } else {
            beforeBuild = withoutPrefix
        }

        // Separate optional SemVer prerelease (-alpha.1)
        let corePart: Substring
        let prereleaseString: String?
        if let dashIdx = beforeBuild.firstIndex(of: "-") {
            let prePart = beforeBuild[beforeBuild.index(after: dashIdx)...]
            guard Self.isValidPrerelease(prePart) else { return nil }
            corePart = beforeBuild[..<dashIdx]
            prereleaseString = String(prePart)
        } else {
            corePart = beforeBuild
            prereleaseString = nil
        }

        let coreComponents = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard coreComponents.count == 3,
              let major = Self.parseStrictNonNegativeInt(coreComponents[0]),
              let minor = Self.parseStrictNonNegativeInt(coreComponents[1]),
              let patch = Self.parseStrictNonNegativeInt(coreComponents[2])
        else {
            return nil
        }

        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prereleaseString
    }

    public static func parse(_ raw: String) -> AppSemanticVersion? {
        AppSemanticVersion(parsing: raw)
    }

    public var description: String {
        if let prerelease, !prerelease.isEmpty {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public var tagString: String {
        "v\(description)"
    }

    public static func < (lhs: AppSemanticVersion, rhs: AppSemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            // Prerelease always has lower precedence than the matching stable release.
            return true
        case (nil, _?):
            return false
        case (let lPre?, let rPre?):
            return comparePrerelease(lPre, rPre)
        }
    }

    // MARK: - SemVer 2.0.0 Helpers

    private static func parseStrictNonNegativeInt(_ segment: Substring) -> Int? {
        guard !segment.isEmpty else { return nil }
        guard segment.unicodeScalars.allSatisfy(isASCIIDigit) else { return nil }
        if segment.count > 1 && segment.first == "0" {
            return nil
        }
        return Int(segment)
    }

    private static func isValidPrerelease(_ value: Substring) -> Bool {
        guard !value.isEmpty else { return false }
        let identifiers = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !identifiers.isEmpty else { return false }
        for ident in identifiers {
            guard !ident.isEmpty else { return false }
            guard ident.unicodeScalars.allSatisfy(isASCIIIdentifierChar) else { return false }
            if ident.unicodeScalars.allSatisfy(isASCIIDigit) && ident.count > 1 && ident.first == "0" {
                return false
            }
        }
        return true
    }

    private static func isValidBuildMetadata(_ value: Substring) -> Bool {
        guard !value.isEmpty else { return false }
        let identifiers = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !identifiers.isEmpty else { return false }
        for ident in identifiers {
            guard !ident.isEmpty else { return false }
            guard ident.unicodeScalars.allSatisfy(isASCIIIdentifierChar) else { return false }
        }
        return true
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Bool {
        let leftParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let rightParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        let count = min(leftParts.count, rightParts.count)

        for idx in 0..<count {
            let lPart = leftParts[idx]
            let rPart = rightParts[idx]
            if lPart == rPart { continue }

            let lIsNumeric = !lPart.isEmpty && lPart.unicodeScalars.allSatisfy(isASCIIDigit)
            let rIsNumeric = !rPart.isEmpty && rPart.unicodeScalars.allSatisfy(isASCIIDigit)

            switch (lIsNumeric, rIsNumeric) {
            case (true, true):
                if let lNum = UInt64(lPart), let rNum = UInt64(rPart), lNum != rNum {
                    return lNum < rNum
                }
                let lTrimmed = lPart.drop(while: { $0 == "0" })
                let rTrimmed = rPart.drop(while: { $0 == "0" })
                if lTrimmed.count != rTrimmed.count {
                    return lTrimmed.count < rTrimmed.count
                }
                if lTrimmed != rTrimmed {
                    return lTrimmed < rTrimmed
                }
                return lPart < rPart
            case (true, false):
                // Numeric identifiers always have lower precedence than non-numeric identifiers.
                return true
            case (false, true):
                return false
            case (false, false):
                return lPart < rPart
            }
        }

        return leftParts.count < rightParts.count
    }

    private static func isASCIIDigit(_ scalar: UnicodeScalar) -> Bool {
        scalar >= "0" && scalar <= "9"
    }

    private static func isASCIIIdentifierChar(_ scalar: UnicodeScalar) -> Bool {
        (scalar >= "0" && scalar <= "9")
            || (scalar >= "A" && scalar <= "Z")
            || (scalar >= "a" && scalar <= "z")
            || scalar == "-"
    }
}

public struct GitHubReleaseAsset: Codable, Sendable, Equatable, Hashable {
    public let name: String
    public let downloadURL: URL
    public let size: Int64

    public init(name: String, downloadURL: URL, size: Int64) {
        self.name = name
        self.downloadURL = downloadURL
        self.size = size
    }
}

public struct GitHubReleaseInfo: Codable, Sendable, Equatable, Hashable {
    public let tagName: String
    public let version: AppSemanticVersion
    public let title: String
    public let notes: String
    public let htmlURL: URL
    public let dmgAsset: GitHubReleaseAsset
    public let sha256Asset: GitHubReleaseAsset?
    public let publishedAt: String?

    public init(
        tagName: String,
        version: AppSemanticVersion,
        title: String,
        notes: String,
        htmlURL: URL,
        dmgAsset: GitHubReleaseAsset,
        sha256Asset: GitHubReleaseAsset? = nil,
        publishedAt: String? = nil
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.dmgAsset = dmgAsset
        self.sha256Asset = sha256Asset
        self.publishedAt = publishedAt
    }
}

public enum AppUpdateInstallStage: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case downloading
    case verifyingChecksum
    case mountingDMG
    case verifyingSignature
    case stagingApp
    case schedulingSwap

    public var stepIndex: Int {
        switch self {
        case .downloading: return 0
        case .verifyingChecksum: return 1
        case .mountingDMG: return 2
        case .verifyingSignature: return 3
        case .stagingApp: return 4
        case .schedulingSwap: return 5
        }
    }
}

public enum AppUpdateTriggerOrigin: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case automatic
    case manual
}

public enum AppUpdatePreparedBaseline: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case none
    case available
    case stagedReady
    case openedInstaller

    public var isStagedReady: Bool {
        self == .stagedReady
    }
}

public enum AppUpdateFailureKind: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case proxyBlockedFailClosed
    case networkError
    case rateLimited
    case checksumFailed
    case signatureFailed
    case installFailed
}

/// Persisted integrity manifest binding a staged `Himalaya.app` bundle to its verified
/// SHA-256 digests so TOCTOU tampering between background staging and apply-time is detected fail-closed.
public struct StagedUpdateManifest: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let release: GitHubReleaseInfo
    public let dmgSHA256: String
    public let stagedAppRelativePath: String
    public let criticalFileHashes: [String: String]
    public let stagedAt: Date

    public init(
        schemaVersion: Int = StagedUpdateManifest.currentSchemaVersion,
        release: GitHubReleaseInfo,
        dmgSHA256: String,
        stagedAppRelativePath: String = "Himalaya.app",
        criticalFileHashes: [String: String],
        stagedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.release = release
        self.dmgSHA256 = dmgSHA256
        self.stagedAppRelativePath = stagedAppRelativePath
        self.criticalFileHashes = criticalFileHashes
        self.stagedAt = stagedAt
    }
}

/// Strictly finite, non-recursive explicit state machine governing Himalaya's in-app update lifecycle.
///
/// Unbounded payloads (`GitHubReleaseInfo`, `Double` download progress, error strings, filesystem URLs)
/// are intentionally stored outside the control-plane FSM so `ExhaustiveBFSModelCheckerTests` and
/// `specs/HimalayaMachines.tla` can exhaustively verify every reachable state and edge.
///
/// Key formal invariants:
/// 1. Finite non-recursive domain: all states and events belong to bounded discrete enums.
/// 2. Single-flight exclusion: concurrent check/download requests never emit duplicate work;
///    a manual check during an automatic check coalesces into `pendingManualCheck = true`.
/// 3. Staged non-degradation: once `baseline == .stagedReady`, failures, backoff, or up-to-date
///    re-checks NEVER lose the staged artifact (only explicit invalidation or superseding install replaces it).
/// 4. Automatic silence & backoff: `.automatic` failures transition to `.backoff` (never user-facing `.failed`);
///    `.autoCheckRequested` in `.backoff` is strictly a no-op, while `.manualCheckRequested` escapes `.backoff`.
/// 5. Zero double-swap terminal lock: `.relaunchScheduled` and `.installOnQuitCompleted` are absorbing
///    (except `.reset`) and NEVER emit a second swap effect; system power-off (`isPoweringOff: true`)
///    NEVER triggers `.performSyncSwapOnQuit`.
/// 6. Effect soundness: every non-`.none` effect matches its exact resulting state.
public struct AppUpdateMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle(baseline: AppUpdatePreparedBaseline)
        case upToDate
        case checking(origin: AppUpdateTriggerOrigin, baseline: AppUpdatePreparedBaseline, pendingManualCheck: Bool)
        case downloading(origin: AppUpdateTriggerOrigin, baseline: AppUpdatePreparedBaseline, stage: AppUpdateInstallStage)
        case backoff(baseline: AppUpdatePreparedBaseline, reason: AppUpdateFailureKind)
        case failed(baseline: AppUpdatePreparedBaseline, reason: AppUpdateFailureKind)
        case relaunchScheduled
        case installOnQuitCompleted

        public var baseline: AppUpdatePreparedBaseline {
            switch self {
            case .idle(let baseline),
                 .checking(_, let baseline, _),
                 .downloading(_, let baseline, _),
                 .backoff(let baseline, _),
                 .failed(let baseline, _):
                return baseline
            case .upToDate, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }
        }

        public var isBusy: Bool {
            switch self {
            case .checking, .downloading:
                return true
            case .idle, .upToDate, .backoff, .failed, .relaunchScheduled, .installOnQuitCompleted:
                return false
            }
        }

        public var isTerminalSwapLocked: Bool {
            switch self {
            case .relaunchScheduled, .installOnQuitCompleted:
                return true
            case .idle, .upToDate, .checking, .downloading, .backoff, .failed:
                return false
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case hydrateStagedReady
        case invalidateStaged
        case autoCheckRequested
        case manualCheckRequested
        case checkUpToDate
        case checkFoundUpdate(autoDownloadEnabled: Bool)
        case checkFailed(reason: AppUpdateFailureKind)
        case manualInstallRequested
        case stageAdvanced(AppUpdateInstallStage)
        case downloadStagedReady(relaunchImmediately: Bool)
        case downloadOpenedInstaller
        case downloadFailed(reason: AppUpdateFailureKind)
        case relaunchStagedRequested
        case appWillTerminate(isPoweringOff: Bool)
        case backoffElapsed
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case performCheck(origin: AppUpdateTriggerOrigin)
        case performStageDownload(origin: AppUpdateTriggerOrigin)
        case launchRelaunchSwap
        case performSyncSwapOnQuit
    }

    public private(set) var state: State

    public init(initialState: State = .idle(baseline: .none)) {
        self.state = initialState
    }

    public var isBusy: Bool {
        state.isBusy
    }

    public var baseline: AppUpdatePreparedBaseline {
        state.baseline
    }

    @discardableResult
    public mutating func transition(event: Event) -> Effect {
        switch (state, event) {
        case (_, .reset):
            state = .idle(baseline: .none)
            return .none

        // Terminal swap states are strictly absorbing (zero double-swap invariant).
        case (.relaunchScheduled, _),
             (.installOnQuitCompleted, _):
            return .none

        // Hydrate an already verified staged artifact discovered on cold start.
        case (.idle(.none), .hydrateStagedReady),
             (.upToDate, .hydrateStagedReady):
            state = .idle(baseline: .stagedReady)
            return .none

        case (_, .hydrateStagedReady):
            return .none

        // Invalidate corrupted/superseded staged artifact (only when idle/backoff/failed).
        case (.idle(.stagedReady), .invalidateStaged):
            state = .idle(baseline: .none)
            return .none

        case (.backoff(.stagedReady, let reason), .invalidateStaged):
            state = .backoff(baseline: .none, reason: reason)
            return .none

        case (.failed(.stagedReady, let reason), .invalidateStaged):
            state = .failed(baseline: .none, reason: reason)
            return .none

        case (_, .invalidateStaged):
            return .none

        // Automatic background check: respects backoff & never runs while busy.
        case (.idle(let baseline), .autoCheckRequested):
            state = .checking(origin: .automatic, baseline: baseline, pendingManualCheck: false)
            return .performCheck(origin: .automatic)

        case (.upToDate, .autoCheckRequested):
            state = .checking(origin: .automatic, baseline: .none, pendingManualCheck: false)
            return .performCheck(origin: .automatic)

        case (.checking, .autoCheckRequested),
             (.downloading, .autoCheckRequested),
             (.backoff, .autoCheckRequested),
             (.failed, .autoCheckRequested):
            return .none

        // Manual check: escapes backoff/failed; coalesces if an automatic check is already in flight.
        case (.idle(let baseline), .manualCheckRequested),
             (.backoff(let baseline, _), .manualCheckRequested),
             (.failed(let baseline, _), .manualCheckRequested):
            state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
            return .performCheck(origin: .manual)

        case (.upToDate, .manualCheckRequested):
            state = .checking(origin: .manual, baseline: .none, pendingManualCheck: false)
            return .performCheck(origin: .manual)

        case (.checking(.automatic, let baseline, _), .manualCheckRequested):
            state = .checking(origin: .automatic, baseline: baseline, pendingManualCheck: true)
            return .none

        case (.checking(.manual, _, _), .manualCheckRequested),
             (.downloading, .manualCheckRequested):
            return .none

        // Check completed: up to date.
        case (.checking(_, let baseline, let pendingManual), .checkUpToDate):
            if pendingManual {
                state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            }
            if baseline == .stagedReady {
                // Non-degradation: preserve staged ready artifact if present.
                state = .idle(baseline: .stagedReady)
            } else {
                state = .upToDate
            }
            return .none

        // Check completed: newer update found.
        case (.checking(let origin, let baseline, let pendingManual), .checkFoundUpdate(let autoDownloadEnabled)):
            let nextBaseline: AppUpdatePreparedBaseline = (baseline == .stagedReady) ? .stagedReady : .available
            if pendingManual {
                state = .checking(origin: .manual, baseline: nextBaseline, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            }
            if origin == .automatic && autoDownloadEnabled {
                state = .downloading(origin: .automatic, baseline: nextBaseline, stage: .downloading)
                return .performStageDownload(origin: .automatic)
            }
            state = .idle(baseline: nextBaseline)
            return .none

        // Check completed: failed.
        case (.checking(let origin, let baseline, let pendingManual), .checkFailed(let reason)):
            if pendingManual {
                state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            }
            switch origin {
            case .automatic:
                state = .backoff(baseline: baseline, reason: reason)
            case .manual:
                state = .failed(baseline: baseline, reason: reason)
            }
            return .none

        // Manual download & install request.
        case (.idle(.available), .manualInstallRequested),
             (.backoff(.available, _), .manualInstallRequested),
             (.failed(.available, _), .manualInstallRequested):
            state = .downloading(origin: .manual, baseline: .available, stage: .downloading)
            return .performStageDownload(origin: .manual)

        case (.idle(.stagedReady), .manualInstallRequested),
             (.backoff(.stagedReady, _), .manualInstallRequested),
             (.failed(.stagedReady, _), .manualInstallRequested):
            state = .relaunchScheduled
            return .launchRelaunchSwap

        case (_, .manualInstallRequested):
            return .none

        // Monotonic install stage progression.
        case (.downloading(let origin, let baseline, let currentStage), .stageAdvanced(let nextStage)):
            guard nextStage.stepIndex >= currentStage.stepIndex else {
                return .none
            }
            state = .downloading(origin: origin, baseline: baseline, stage: nextStage)
            return .none

        // Download & verification staged cleanly.
        case (.downloading(let origin, _, _), .downloadStagedReady(let relaunchImmediately)):
            if origin == .manual && relaunchImmediately {
                state = .relaunchScheduled
                return .launchRelaunchSwap
            } else {
                state = .idle(baseline: .stagedReady)
                return .none
            }

        // Fallback when running from non-writable /Volumes or dev path (manual only; automatic preserves baseline).
        case (.downloading(let origin, let baseline, _), .downloadOpenedInstaller):
            switch origin {
            case .manual:
                let nextBaseline: AppUpdatePreparedBaseline = (baseline == .stagedReady) ? .stagedReady : .openedInstaller
                state = .idle(baseline: nextBaseline)
            case .automatic:
                // Background automatic downloads must never hijack focus or open Finder.
                state = .idle(baseline: baseline)
            }
            return .none

        // Download / verification failed.
        case (.downloading(let origin, let baseline, _), .downloadFailed(let reason)):
            switch origin {
            case .automatic:
                state = .backoff(baseline: baseline, reason: reason)
            case .manual:
                state = .failed(baseline: baseline, reason: reason)
            }
            return .none

        // Explicit user click on "Restart to Update" when staged artifact is ready.
        case (.idle(.stagedReady), .relaunchStagedRequested),
             (.backoff(.stagedReady, _), .relaunchStagedRequested),
             (.failed(.stagedReady, _), .relaunchStagedRequested):
            state = .relaunchScheduled
            return .launchRelaunchSwap

        case (_, .relaunchStagedRequested):
            return .none

        // Application quitting cleanly (not system shutdown): apply staged update atomically in-place.
        case (.idle(.stagedReady), .appWillTerminate(isPoweringOff: false)),
             (.backoff(.stagedReady, _), .appWillTerminate(isPoweringOff: false)),
             (.failed(.stagedReady, _), .appWillTerminate(isPoweringOff: false)):
            state = .installOnQuitCompleted
            return .performSyncSwapOnQuit

        case (_, .appWillTerminate):
            return .none

        // Backoff timer elapsed.
        case (.backoff(let baseline, _), .backoffElapsed):
            state = .idle(baseline: baseline)
            return .none

        case (_, .backoffElapsed),
             (_, .checkUpToDate),
             (_, .checkFoundUpdate),
             (_, .checkFailed),
             (_, .stageAdvanced),
             (_, .downloadStagedReady),
             (_, .downloadOpenedInstaller),
             (_, .downloadFailed):
            return .none
        }
    }
}
