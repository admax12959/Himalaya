public import Foundation

/// Release maturity stage parsed from SemVer prerelease tags or GitHub release metadata.
/// Ordered strictly by maturity: `nightly < alpha < beta < rc < stable`.
public enum AppReleaseStage: String, Codable, Sendable, Equatable, Hashable, CaseIterable, Comparable {
    case nightly
    case alpha
    case beta
    case rc
    case stable

    public var maturityRank: Int {
        switch self {
        case .nightly: return 0
        case .alpha: return 1
        case .beta: return 2
        case .rc: return 3
        case .stable: return 4
        }
    }

    public var isPrerelease: Bool {
        self != .stable
    }

    public static func < (lhs: AppReleaseStage, rhs: AppReleaseStage) -> Bool {
        lhs.maturityRank < rhs.maturityRank
    }

    /// Resolves effective release stage from a SemVer version combined with GitHub's `prerelease` flag.
    ///
    /// - Any prerelease SemVer suffix preserves its parsed stage (`.nightly`/`.alpha`/`.beta`/`.rc`).
    /// - A suffix-free SemVer version flagged `prerelease: true` on GitHub is treated fail-closed as `.beta`
    ///   so `.stable` rejects it while `.beta`/`.nightly` can still adopt it.
    public static func resolve(version: AppSemanticVersion, isPrerelease: Bool) -> AppReleaseStage {
        let versionStage = version.releaseStage
        if versionStage != .stable {
            return versionStage
        }
        return isPrerelease ? .beta : .stable
    }
}

/// User-selectable update subscription channel (default `.stable`).
public enum AppUpdateChannel: String, Codable, Sendable, Equatable, Hashable, CaseIterable {
    case stable
    case beta
    case nightly

    /// Pure fail-closed eligibility predicate combining SemVer tag metadata and GitHub release flags.
    ///
    /// - `.stable`: requires `!isDraft && !isGitHubPrerelease && version.releaseStage == .stable`.
    /// - `.beta`: requires `!isDraft` and effective stage in `{.beta, .rc, .stable}` (suffix-free releases
    ///   marked `prerelease: true` on GitHub resolve to `.beta`, accepted by `.beta`/`.nightly` only).
    /// - `.nightly`: accepts every non-draft release across all 5 maturity stages.
    public func accepts(
        version: AppSemanticVersion,
        isGitHubPrerelease: Bool,
        isDraft: Bool = false
    ) -> Bool {
        guard !isDraft else { return false }
        switch self {
        case .stable:
            return !isGitHubPrerelease && version.releaseStage == .stable
        case .beta:
            switch AppReleaseStage.resolve(version: version, isPrerelease: isGitHubPrerelease) {
            case .stable, .rc, .beta:
                return true
            case .alpha, .nightly:
                return false
            }
        case .nightly:
            return true
        }
    }

    public func accepts(_ release: GitHubReleaseInfo) -> Bool {
        accepts(
            version: release.version,
            isGitHubPrerelease: release.isPrerelease,
            isDraft: false
        )
    }
}

/// Strict SemVer 2.0.0 version representation for Himalaya app updates.
///
/// Supports optional leading `"v"`/`"V"` prefix, prerelease identifiers (e.g. `"1.2.3-beta.1"`),
/// and optional build metadata (`"+build"` validated and ignored for precedence).
public struct AppSemanticVersion: Comparable, Codable, Sendable, Equatable, Hashable, CustomStringConvertible {
    public static let releaseVersionInfoPlistKey = "HimalayaReleaseVersion"
    public static let releaseChannelInfoPlistKey = "HimalayaReleaseChannel"

    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    /// Resolves the canonical running app version string from a bundle's `Info.plist` dictionary.
    ///
    /// Prefers `HimalayaReleaseVersion` (preserving prerelease tags such as `0.13.0-beta.1` or
    /// `0.13.0-nightly.20261207.1`) and falls back to `CFBundleShortVersionString` when missing,
    /// empty, or malformed. Returns canonical `X.Y.Z[-prerelease]` without a leading `"v"`.
    public static func resolveBundleVersion(infoDictionary: [String: Any]?) -> String? {
        guard let infoDictionary else { return nil }
        for key in [releaseVersionInfoPlistKey, "CFBundleShortVersionString"] {
            if let raw = infoDictionary[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, let parsed = AppSemanticVersion(parsing: trimmed) {
                    return parsed.description
                }
            }
        }
        return nil
    }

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

    public var isPrerelease: Bool {
        prerelease != nil
    }

    /// Release maturity stage derived from the leading prerelease identifier.
    /// Unknown non-empty prerelease identifiers conservatively map to `.alpha` (fail-closed out of `.stable`/`.beta`).
    public var releaseStage: AppReleaseStage {
        guard let prerelease, !prerelease.isEmpty else {
            return .stable
        }
        let firstSegment = prerelease
            .split(separator: ".", omittingEmptySubsequences: false)
            .first
            .map { $0.lowercased() } ?? ""
        switch firstSegment {
        case "nightly", "dev", "canary":
            return .nightly
        case "alpha":
            return .alpha
        case "beta":
            return .beta
        case "rc":
            return .rc
        default:
            return .alpha
        }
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
                if idx == 0 {
                    let lRank = prereleaseLeadingRank(lPart)
                    let rRank = prereleaseLeadingRank(rPart)
                    if lRank != rRank {
                        return lRank < rRank
                    }
                }
                return lPart < rPart
            }
        }

        return leftParts.count < rightParts.count
    }

    /// Standard release-stage maturity rank for the leading non-numeric prerelease identifier.
    /// Combined with ASCII tie-breaking `(rank, identifier)`, this preserves strict total ordering,
    /// irreflexivity, asymmetry, and transitivity while guaranteeing `nightly < alpha < beta < rc < stable`.
    private static func prereleaseLeadingRank(_ segment: Substring) -> Int {
        switch segment.lowercased() {
        case "nightly", "dev", "canary":
            return 0
        case "alpha":
            return 1
        case "beta":
            return 2
        case "rc":
            return 3
        default:
            return 4
        }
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
    public let isPrerelease: Bool

    public var releaseStage: AppReleaseStage {
        AppReleaseStage.resolve(version: version, isPrerelease: isPrerelease)
    }

    public init(
        tagName: String,
        version: AppSemanticVersion,
        title: String,
        notes: String,
        htmlURL: URL,
        dmgAsset: GitHubReleaseAsset,
        sha256Asset: GitHubReleaseAsset? = nil,
        publishedAt: String? = nil,
        isPrerelease: Bool = false
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.dmgAsset = dmgAsset
        self.sha256Asset = sha256Asset
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease || version.isPrerelease
    }

    private enum CodingKeys: String, CodingKey {
        case tagName
        case version
        case title
        case notes
        case htmlURL
        case dmgAsset
        case sha256Asset
        case publishedAt
        case isPrerelease
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedVersion = try c.decode(AppSemanticVersion.self, forKey: .version)
        self.tagName = try c.decode(String.self, forKey: .tagName)
        self.version = decodedVersion
        self.title = try c.decode(String.self, forKey: .title)
        self.notes = try c.decode(String.self, forKey: .notes)
        self.htmlURL = try c.decode(URL.self, forKey: .htmlURL)
        self.dmgAsset = try c.decode(GitHubReleaseAsset.self, forKey: .dmgAsset)
        self.sha256Asset = try c.decodeIfPresent(GitHubReleaseAsset.self, forKey: .sha256Asset)
        self.publishedAt = try c.decodeIfPresent(String.self, forKey: .publishedAt)
        let decodedPrerelease = try c.decodeIfPresent(Bool.self, forKey: .isPrerelease) ?? decodedVersion.isPrerelease
        self.isPrerelease = decodedPrerelease || decodedVersion.isPrerelease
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
    case stagedReadyWithNewerAvailable
    case openedInstaller

    public var isStagedReady: Bool {
        self == .stagedReady || self == .stagedReadyWithNewerAvailable
    }

    public var hasSupersedingUpdate: Bool {
        self == .stagedReadyWithNewerAvailable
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

/// Pure, monotonic progress projection across every update install stage.
///
/// Kept outside the finite control-plane FSM while providing a single source of truth
/// shared by Infra, App views, and tests.
public struct AppUpdateProgressSnapshot: Sendable, Equatable, Hashable {
    public let stage: AppUpdateInstallStage
    public let stageFraction: Double?
    public let receivedBytes: Int64
    public let expectedBytes: Int64?

    public init(
        stage: AppUpdateInstallStage,
        stageFraction: Double? = nil,
        receivedBytes: Int64 = 0,
        expectedBytes: Int64? = nil
    ) {
        self.stage = stage
        if let stageFraction, stageFraction.isFinite {
            self.stageFraction = min(max(stageFraction, 0.0), 1.0)
        } else {
            self.stageFraction = nil
        }
        self.receivedBytes = max(0, receivedBytes)
        if let expectedBytes, expectedBytes > 0 {
            self.expectedBytes = expectedBytes
        } else {
            self.expectedBytes = nil
        }
    }

    public var isIndeterminate: Bool {
        stage == .downloading && stageFraction == nil
    }

    public var overallFraction: Double {
        switch stage {
        case .downloading:
            guard let stageFraction else {
                return 0.02
            }
            return 0.02 + min(max(stageFraction, 0.0), 1.0) * 0.63
        case .verifyingChecksum:
            return 0.70
        case .mountingDMG:
            return 0.78
        case .verifyingSignature:
            return 0.85
        case .stagingApp:
            return 0.92
        case .schedulingSwap:
            return 0.97
        }
    }

    public var displayPercent: Int {
        min(99, max(0, Int(floor(overallFraction * 100.0))))
    }
}

/// Outbound proxy transport selected for update HTTP requests.
public enum AppUpdateProxyTransport: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case socks5
    case httpConnect
}

/// Core-layer projection of a completed external proxy health probe.
public struct AppUpdateProxyProbeReport: Sendable, Equatable, Hashable {
    public let socksReachable: Bool
    public let httpOnlyDetected: Bool
    public let httpsReachable: Bool

    public init(
        socksReachable: Bool,
        httpOnlyDetected: Bool = false,
        httpsReachable: Bool = false
    ) {
        self.socksReachable = socksReachable
        self.httpOnlyDetected = httpOnlyDetected
        self.httpsReachable = httpsReachable
    }
}

/// Pure routing decision for outbound app-update network traffic.
public enum AppUpdateRouteDecision: Sendable, Equatable {
    case systemProxy
    case appProxy(ProxyConfig, transport: AppUpdateProxyTransport)
    case needsExternalProbe(ProxyConfig)
    case blockedFailClosed
}

/// Single-source-of-truth pure route resolver for Himalaya's in-app updater (external proxy only).
public enum AppUpdateRouteResolver {
    public static func resolve(
        policy: AppUpdateProxyPolicy,
        config: ProxyConfig?,
        probeCompletedReport: AppUpdateProxyProbeReport? = nil
    ) -> AppUpdateRouteDecision {
        switch policy {
        case .systemDirect:
            return .systemProxy

        case .appProxyOnly:
            guard let config, config.usesExternalProxy, (try? config.validate()) != nil else {
                return .blockedFailClosed
            }
            guard let report = probeCompletedReport else {
                return .needsExternalProbe(config)
            }
            if report.socksReachable {
                return .appProxy(config, transport: .socks5)
            }
            if config.supportsHTTPProxy && report.httpsReachable && (report.httpOnlyDetected || config.portMode == .split) {
                return .appProxy(config, transport: .httpConnect)
            }
            return .blockedFailClosed

        case .automatic:
            guard let config, config.usesExternalProxy, (try? config.validate()) != nil else {
                return .systemProxy
            }
            guard let report = probeCompletedReport else {
                return .needsExternalProbe(config)
            }
            if report.socksReachable {
                return .appProxy(config, transport: .socks5)
            }
            if config.supportsHTTPProxy && report.httpsReachable && (report.httpOnlyDetected || config.portMode == .split) {
                return .appProxy(config, transport: .httpConnect)
            }
            return .systemProxy
        }
    }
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
/// Unbounded payloads (`GitHubReleaseInfo`, `AppUpdateProgressSnapshot`, error strings, filesystem URLs)
/// are intentionally stored outside the control-plane FSM so `ExhaustiveBFSModelCheckerTests` and
/// `specs/HimalayaMachines.tla` can exhaustively verify every reachable state and edge.
///
/// Key formal invariants:
/// 1. Finite non-recursive domain: all states and events belong to bounded discrete enums.
/// 2. Single-flight exclusion: concurrent check/download requests never emit duplicate work;
///    a manual check during an automatic check coalesces into `pendingManualCheck = true` and is
///    preserved across `.checkUpToDate`, `.checkFoundUpdate`, `.checkFailed`, and `.cancelRequested(automaticOnly: true)`.
/// 3. Staged non-degradation: once `baseline.isStagedReady`, failures, backoff, cancellation, or
///    up-to-date re-checks NEVER lose the staged artifact (only explicit invalidation or swap replaces it).
/// 4. Automatic silence & backoff: `.automatic` failures transition to `.backoff` (never user-facing `.failed`);
///    `.manual` failures NEVER enter `.backoff`; `.autoCheckRequested` in `.backoff` is strictly a no-op.
/// 5. Safe two-phase relaunch & zero double-swap terminal lock: swap scheduling passes through transient
///    `.launchingRelaunchSwap` before locking `.relaunchScheduled` on `.relaunchSwapScriptLaunched`, so
///    pre-launch verification failures roll back to `.failed` instead of locking the updater. Terminal swap
///    states (`.relaunchScheduled`, `.installOnQuitCompleted`) are strictly absorbing (except `.reset`), and
///    system power-off (`isPoweringOff: true`) NEVER triggers `.performSyncSwapOnQuit`.
/// 6. Effect soundness: every non-`.none` effect matches its exact resulting state.
public struct AppUpdateMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle(baseline: AppUpdatePreparedBaseline)
        case upToDate
        case checking(origin: AppUpdateTriggerOrigin, baseline: AppUpdatePreparedBaseline, pendingManualCheck: Bool)
        case downloading(origin: AppUpdateTriggerOrigin, baseline: AppUpdatePreparedBaseline, stage: AppUpdateInstallStage)
        case backoff(baseline: AppUpdatePreparedBaseline, reason: AppUpdateFailureKind)
        case failed(baseline: AppUpdatePreparedBaseline, reason: AppUpdateFailureKind)
        case launchingRelaunchSwap(baseline: AppUpdatePreparedBaseline)
        case relaunchScheduled
        case installOnQuitCompleted

        public var baseline: AppUpdatePreparedBaseline {
            switch self {
            case .idle(let baseline),
                 .checking(_, let baseline, _),
                 .downloading(_, let baseline, _),
                 .backoff(let baseline, _),
                 .failed(let baseline, _),
                 .launchingRelaunchSwap(let baseline):
                return baseline
            case .upToDate, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }
        }

        public var isBusy: Bool {
            switch self {
            case .checking, .downloading, .launchingRelaunchSwap:
                return true
            case .idle, .upToDate, .backoff, .failed, .relaunchScheduled, .installOnQuitCompleted:
                return false
            }
        }

        public var isTerminalSwapLocked: Bool {
            switch self {
            case .relaunchScheduled, .installOnQuitCompleted:
                return true
            case .idle, .upToDate, .checking, .downloading, .backoff, .failed, .launchingRelaunchSwap:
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
        case checkFoundUpdate(autoDownloadEnabled: Bool, supersedesStaged: Bool = false)
        case checkFailed(reason: AppUpdateFailureKind)
        case manualInstallRequested
        case stageAdvanced(AppUpdateInstallStage)
        case downloadStagedReady(relaunchImmediately: Bool)
        case downloadOpenedInstaller
        case downloadSkippedNonWritableTarget
        case downloadFailed(reason: AppUpdateFailureKind)
        case cancelRequested(automaticOnly: Bool)
        case relaunchStagedRequested
        case relaunchSwapScriptLaunched
        case relaunchSwapFailed(reason: AppUpdateFailureKind)
        case appWillTerminate(isPoweringOff: Bool)
        case proxyRouteRecovered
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
        if case .reset = event {
            state = .idle(baseline: .none)
            return .none
        }

        // Terminal swap states are strictly absorbing (zero double-swap invariant).
        if state.isTerminalSwapLocked {
            return .none
        }

        switch event {
        case .reset:
            state = .idle(baseline: .none)
            return .none

        // Hydrate an already verified staged artifact discovered on cold start,
        // including during an in-flight check so cold-start hydration never races with manual checks.
        case .hydrateStagedReady:
            switch state {
            case .idle(.none), .upToDate:
                state = .idle(baseline: .stagedReady)
            case .checking(let origin, .none, let pendingManual):
                state = .checking(origin: origin, baseline: .stagedReady, pendingManualCheck: pendingManual)
            case .idle, .checking, .downloading, .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                break
            }
            return .none

        // Invalidate corrupted/superseded staged artifact (only when idle/backoff/failed).
        case .invalidateStaged:
            switch state {
            case .idle(let baseline) where baseline.isStagedReady:
                state = .idle(baseline: .none)
            case .backoff(let baseline, let reason) where baseline.isStagedReady:
                state = .backoff(baseline: .none, reason: reason)
            case .failed(let baseline, let reason) where baseline.isStagedReady:
                state = .failed(baseline: .none, reason: reason)
            case .idle, .upToDate, .checking, .downloading, .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                break
            }
            return .none

        // Automatic background check: respects backoff & never runs while busy.
        case .autoCheckRequested:
            switch state {
            case .idle(let baseline):
                state = .checking(origin: .automatic, baseline: baseline, pendingManualCheck: false)
                return .performCheck(origin: .automatic)
            case .upToDate:
                state = .checking(origin: .automatic, baseline: .none, pendingManualCheck: false)
                return .performCheck(origin: .automatic)
            case .checking, .downloading, .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }

        // Manual check: escapes backoff/failed; coalesces if an automatic check is already in flight.
        case .manualCheckRequested:
            switch state {
            case .idle(let baseline),
                 .backoff(let baseline, _),
                 .failed(let baseline, _):
                state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            case .upToDate:
                state = .checking(origin: .manual, baseline: .none, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            case .checking(.automatic, let baseline, _):
                state = .checking(origin: .automatic, baseline: baseline, pendingManualCheck: true)
                return .none
            case .checking(.manual, _, _),
                 .downloading,
                 .launchingRelaunchSwap,
                 .relaunchScheduled,
                 .installOnQuitCompleted:
                return .none
            }

        // Explicit cancellation (replaces any external state overwrite).
        case .cancelRequested(let automaticOnly):
            if automaticOnly {
                switch state {
                case .checking(.automatic, let baseline, true):
                    // Promote coalesced manual check instead of dropping the user's request.
                    state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
                    return .performCheck(origin: .manual)
                case .checking(.automatic, let baseline, false),
                     .downloading(.automatic, let baseline, _):
                    state = .idle(baseline: baseline)
                    return .none
                case .idle, .upToDate, .checking(.manual, _, _), .downloading(.manual, _, _),
                     .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                    return .none
                }
            } else {
                switch state {
                case .checking(_, let baseline, _),
                     .downloading(_, let baseline, _):
                    state = .idle(baseline: baseline)
                    return .none
                case .idle, .upToDate, .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                    return .none
                }
            }

        // Check completed: up to date.
        case .checkUpToDate:
            guard case .checking(_, let baseline, let pendingManual) = state else {
                return .none
            }
            if pendingManual {
                state = .checking(origin: .manual, baseline: baseline, pendingManualCheck: false)
                return .performCheck(origin: .manual)
            }
            if baseline.isStagedReady {
                // Non-degradation: preserve staged ready artifact if present.
                state = .idle(baseline: .stagedReady)
            } else {
                state = .upToDate
            }
            return .none

        // Check completed: newer update found.
        case .checkFoundUpdate(let autoDownloadEnabled, let supersedesStaged):
            guard case .checking(let origin, let baseline, let pendingManual) = state else {
                return .none
            }
            let nextBaseline: AppUpdatePreparedBaseline
            if baseline.isStagedReady {
                nextBaseline = supersedesStaged ? .stagedReadyWithNewerAvailable : baseline
            } else {
                nextBaseline = .available
            }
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
        case .checkFailed(let reason):
            guard case .checking(let origin, let baseline, let pendingManual) = state else {
                return .none
            }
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
        case .manualInstallRequested:
            switch state {
            case .idle(let baseline),
                 .backoff(let baseline, _),
                 .failed(let baseline, _):
                switch baseline {
                case .available, .stagedReadyWithNewerAvailable:
                    state = .downloading(origin: .manual, baseline: baseline, stage: .downloading)
                    return .performStageDownload(origin: .manual)
                case .stagedReady:
                    state = .launchingRelaunchSwap(baseline: .stagedReady)
                    return .launchRelaunchSwap
                case .none, .openedInstaller:
                    return .none
                }
            case .upToDate, .checking, .downloading, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }

        // Monotonic install stage progression.
        case .stageAdvanced(let nextStage):
            guard case .downloading(let origin, let baseline, let currentStage) = state else {
                return .none
            }
            guard nextStage.stepIndex >= currentStage.stepIndex else {
                return .none
            }
            state = .downloading(origin: origin, baseline: baseline, stage: nextStage)
            return .none

        // Download & verification staged cleanly.
        case .downloadStagedReady(let relaunchImmediately):
            guard case .downloading(let origin, _, _) = state else {
                return .none
            }
            if origin == .manual && relaunchImmediately {
                state = .launchingRelaunchSwap(baseline: .stagedReady)
                return .launchRelaunchSwap
            } else {
                state = .idle(baseline: .stagedReady)
                return .none
            }

        // Fallback when running from non-writable /Volumes or dev path (manual only; automatic preserves baseline).
        case .downloadOpenedInstaller:
            guard case .downloading(let origin, let baseline, _) = state else {
                return .none
            }
            switch origin {
            case .manual:
                let nextBaseline: AppUpdatePreparedBaseline = baseline.isStagedReady ? baseline : .openedInstaller
                state = .idle(baseline: nextBaseline)
            case .automatic:
                // Background automatic downloads must never hijack focus or open Finder.
                state = .idle(baseline: baseline)
            }
            return .none

        // Background download skipped because running target bundle is not writable in-place.
        case .downloadSkippedNonWritableTarget:
            guard case .downloading(_, let baseline, _) = state else {
                return .none
            }
            state = .idle(baseline: baseline)
            return .none

        // Download / verification failed.
        case .downloadFailed(let reason):
            guard case .downloading(let origin, let baseline, _) = state else {
                return .none
            }
            switch origin {
            case .automatic:
                state = .backoff(baseline: baseline, reason: reason)
            case .manual:
                state = .failed(baseline: baseline, reason: reason)
            }
            return .none

        // Explicit user click on "Restart to Update" when staged artifact is ready.
        case .relaunchStagedRequested:
            switch state {
            case .idle(let baseline),
                 .backoff(let baseline, _),
                 .failed(let baseline, _):
                guard baseline.isStagedReady else { return .none }
                state = .launchingRelaunchSwap(baseline: baseline)
                return .launchRelaunchSwap
            case .upToDate, .checking, .downloading, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }

        // Detached relaunch swap script spawned cleanly -> lock terminal state.
        case .relaunchSwapScriptLaunched:
            guard case .launchingRelaunchSwap = state else {
                return .none
            }
            state = .relaunchScheduled
            return .none

        // Pre-launch swap verification/spawn failed -> return to failed state (never lock permanently).
        case .relaunchSwapFailed(let reason):
            guard case .launchingRelaunchSwap(let baseline) = state else {
                return .none
            }
            state = .failed(baseline: baseline, reason: reason)
            return .none

        // Application quitting cleanly (not system shutdown): apply staged update atomically in-place.
        case .appWillTerminate(let isPoweringOff):
            guard !isPoweringOff else { return .none }
            switch state {
            case .idle(let baseline),
                 .backoff(let baseline, _),
                 .failed(let baseline, _),
                 .launchingRelaunchSwap(let baseline):
                guard baseline.isStagedReady else { return .none }
                state = .installOnQuitCompleted
                return .performSyncSwapOnQuit
            case .upToDate, .checking, .downloading, .relaunchScheduled, .installOnQuitCompleted:
                return .none
            }

        // Proxy route became usable again -> clear fail-closed proxy block.
        case .proxyRouteRecovered:
            switch state {
            case .backoff(let baseline, .proxyBlockedFailClosed),
                 .failed(let baseline, .proxyBlockedFailClosed):
                state = .idle(baseline: baseline)
            case .idle, .upToDate, .checking, .downloading, .backoff, .failed, .launchingRelaunchSwap, .relaunchScheduled, .installOnQuitCompleted:
                break
            }
            return .none

        // Backoff timer elapsed.
        case .backoffElapsed:
            guard case .backoff(let baseline, _) = state else {
                return .none
            }
            state = .idle(baseline: baseline)
            return .none
        }
    }
}

// MARK: - In-App Release Notes Feed Model, Parser & Explicit FSM

/// Single published release entry displayed in the in-app Release Notes viewer.
public struct ReleaseNoteEntry: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let tagName: String
    public let version: AppSemanticVersion
    public let title: String
    public let notes: String
    public let htmlURL: URL
    public let publishedAt: String?
    public let isPrerelease: Bool

    public var id: String { tagName }

    public var releaseStage: AppReleaseStage {
        AppReleaseStage.resolve(version: version, isPrerelease: isPrerelease)
    }

    public init(
        tagName: String,
        version: AppSemanticVersion,
        title: String,
        notes: String,
        htmlURL: URL,
        publishedAt: String? = nil,
        isPrerelease: Bool = false
    ) {
        self.tagName = tagName
        self.version = version
        self.title = title
        self.notes = notes
        self.htmlURL = htmlURL
        self.publishedAt = publishedAt
        self.isPrerelease = isPrerelease || version.isPrerelease
    }

    public init(from release: GitHubReleaseInfo) {
        self.init(
            tagName: release.tagName,
            version: release.version,
            title: release.title,
            notes: release.notes,
            htmlURL: release.htmlURL,
            publishedAt: release.publishedAt,
            isPrerelease: release.isPrerelease || release.version.isPrerelease
        )
    }

    /// Compact ISO date prefix (`YYYY-MM-DD`) extracted without ICU formatters.
    public var publishedDayLabel: String? {
        guard let publishedAt, publishedAt.count >= 10 else { return nil }
        let prefix = String(publishedAt.prefix(10))
        let parts = prefix.split(separator: "-")
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2 else {
            return nil
        }
        return prefix
    }
}

/// Structured line extracted from GitHub Release markdown notes for crisp native display.
public struct ReleaseNoteLine: Sendable, Equatable, Hashable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        case sectionHeading
        case bullet
        case paragraph
    }

    public let id: String
    public let kind: Kind
    public let text: String

    public init(id: String, kind: Kind, text: String) {
        self.id = id
        self.kind = kind
        self.text = text
    }
}

/// Pure, zero-ICU parser that extracts user-facing release highlights from GitHub Release markdown
/// while stripping boilerplate checksum, quarantine-clearance, and metadata-table blocks.
public enum ReleaseNoteSectionParser {
    private static let skippedHeadingKeywords: [String] = [
        "sha-256",
        "checksum",
        "隔离放行",
        "quarantine",
        "验证门禁",
        "verification gate"
    ]

    public static func extractDisplayLines(from rawNotes: String) -> [ReleaseNoteLine] {
        let normalized = rawNotes.replacingOccurrences(of: "\r\n", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var results: [ReleaseNoteLine] = []
        var skippingBoilerplateSection = false
        var insideCodeFence = false
        var index = 0

        for line in rawLines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("```") {
                insideCodeFence.toggle()
                continue
            }
            if insideCodeFence || trimmed.isEmpty || trimmed == "---" || trimmed == "***" {
                continue
            }
            // Skip GitHub markdown metadata tables (`| Item | Value |`)
            if trimmed.hasPrefix("|") && trimmed.hasSuffix("|") {
                continue
            }

            if trimmed.hasPrefix("#") {
                let heading = stripHeadingPrefix(trimmed)
                let lower = heading.lowercased()
                if skippedHeadingKeywords.contains(where: { lower.contains($0) }) {
                    skippingBoilerplateSection = true
                    continue
                }
                skippingBoilerplateSection = false
                // Skip redundant top-level version banner (`## Himalaya v0.11.1`) or wrapper heading (`### 更新内容 / What's New`)
                if lower.hasPrefix("himalaya v") || lower.contains("what's new") || lower.contains("更新内容") {
                    continue
                }
                if !heading.isEmpty {
                    results.append(ReleaseNoteLine(id: "h-\(index)", kind: .sectionHeading, text: cleanInlineMarkdown(heading)))
                    index += 1
                }
                continue
            }

            guard !skippingBoilerplateSection else { continue }
            if trimmed.hasPrefix(">") {
                continue
            }

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                let body = cleanInlineMarkdown(String(trimmed.dropFirst(2)))
                if !body.isEmpty {
                    results.append(ReleaseNoteLine(id: "b-\(index)", kind: .bullet, text: body))
                    index += 1
                }
            } else {
                let body = cleanInlineMarkdown(trimmed)
                if !body.isEmpty {
                    results.append(ReleaseNoteLine(id: "p-\(index)", kind: .paragraph, text: body))
                    index += 1
                }
            }
        }

        return results
    }

    private static func stripHeadingPrefix(_ line: String) -> String {
        var cursor = line[...]
        while cursor.first == "#" {
            cursor = cursor.dropFirst()
        }
        return cursor.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanInlineMarkdown(_ text: String) -> String {
        text
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Explicit total finite state machine for the in-app Release Notes sheet.
/// Guarantees monotonic generation linearizability, user-exposed cancellation liveness,
/// and last-known-good preservation on offline/network failures.
public struct ReleaseNotesFeedMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case loading(generation: UInt64)
        case loaded(generation: UInt64, entries: [ReleaseNoteEntry], fetchedAt: Date)
        case failed(generation: UInt64, message: String, fallbackEntries: [ReleaseNoteEntry])

        public var isLoading: Bool {
            if case .loading = self { return true }
            return false
        }

        public var activeGeneration: UInt64 {
            switch self {
            case .idle:
                return 0
            case .loading(let gen), .loaded(let gen, _, _), .failed(let gen, _, _):
                return gen
            }
        }

        public var entries: [ReleaseNoteEntry] {
            switch self {
            case .loaded(_, let entries, _):
                return entries
            case .failed(_, _, let fallback):
                return fallback
            case .idle, .loading:
                return []
            }
        }

        public var errorMessage: String? {
            if case .failed(_, let message, _) = self {
                return message
            }
            return nil
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case requestLoad
        case loadSucceeded(generation: UInt64, entries: [ReleaseNoteEntry], fetchedAt: Date)
        case loadFailed(generation: UInt64, message: String, fallbackEntries: [ReleaseNoteEntry])
        case cancel(fallbackEntries: [ReleaseNoteEntry], fetchedAt: Date?)
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case fetch(generation: UInt64)
        case cancelFetch
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(initialState: State = .idle, nextGeneration: UInt64 = 1) {
        self.state = initialState
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> Effect {
        switch event {
        case .requestLoad:
            let gen = allocateGeneration()
            state = .loading(generation: gen)
            return .fetch(generation: gen)

        case .loadSucceeded(let generation, let entries, let fetchedAt):
            guard case .loading(let activeGen) = state, activeGen == generation else {
                return .none
            }
            state = .loaded(generation: generation, entries: entries, fetchedAt: fetchedAt)
            return .none

        case .loadFailed(let generation, let message, let fallbackEntries):
            guard case .loading(let activeGen) = state, activeGen == generation else {
                return .none
            }
            state = .failed(generation: generation, message: message, fallbackEntries: fallbackEntries)
            return .none

        case .cancel(let fallbackEntries, let fetchedAt):
            guard case .loading(let activeGen) = state else {
                return .none
            }
            if !fallbackEntries.isEmpty, let fetchedAt {
                state = .loaded(generation: activeGen, entries: fallbackEntries, fetchedAt: fetchedAt)
            } else {
                state = .idle
            }
            return .cancelFetch
        }
    }

    private mutating func allocateGeneration() -> UInt64 {
        let allocated = nextGeneration == 0 ? 1 : nextGeneration
        nextGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }
}
