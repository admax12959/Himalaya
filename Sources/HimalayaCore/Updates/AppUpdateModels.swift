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

/// Explicit finite state machine governing Himalaya's in-app GitHub Release update lifecycle.
///
/// Strictly forbids implicit boolean flags: every legal check, download, verification, staging,
/// relaunch, and fallback transition is modeled by `State` and `Event`.
public struct AppUpdateMachine: Sendable, Equatable, Hashable {
    public enum State: Sendable, Equatable, Hashable {
        case idle
        case checking
        case upToDate(current: AppSemanticVersion, latestTag: String)
        case updateAvailable(GitHubReleaseInfo)
        case installing(release: GitHubReleaseInfo, stage: AppUpdateInstallStage, progress: Double)
        case readyToRelaunch(GitHubReleaseInfo)
        case openedInstaller(GitHubReleaseInfo, installerURL: URL)
        case failed(String)
    }

    public enum Event: Sendable, Equatable, Hashable {
        case beginCheck
        case checkUpToDate(current: AppSemanticVersion, latestTag: String)
        case checkFoundUpdate(GitHubReleaseInfo)
        case checkFailed(String)
        case beginInstall
        case installProgressed(stage: AppUpdateInstallStage, progress: Double)
        case installScheduledRelaunch
        case installOpenedInstaller(installerURL: URL)
        case installFailed(String)
        case reset
    }

    public private(set) var state: State

    public init(initialState: State = .idle) {
        self.state = initialState
    }

    public var isBusy: Bool {
        switch state {
        case .checking, .installing:
            return true
        case .idle, .upToDate, .updateAvailable, .readyToRelaunch, .openedInstaller, .failed:
            return false
        }
    }

    @discardableResult
    public mutating func transition(event: Event) -> State {
        switch (state, event) {
        case (_, .reset):
            state = .idle

        case (.idle, .beginCheck),
             (.upToDate, .beginCheck),
             (.updateAvailable, .beginCheck),
             (.openedInstaller, .beginCheck),
             (.failed, .beginCheck):
            state = .checking

        case (.checking, .checkUpToDate(let current, let latestTag)):
            state = .upToDate(current: current, latestTag: latestTag)

        case (.checking, .checkFoundUpdate(let release)):
            state = .updateAvailable(release)

        case (.checking, .checkFailed(let message)):
            state = .failed(message)

        case (.updateAvailable(let release), .beginInstall):
            state = .installing(release: release, stage: .downloading, progress: 0.0)

        case (.installing(let release, let currentStage, let currentProgress), .installProgressed(let nextStage, let rawProgress)):
            guard nextStage.stepIndex >= currentStage.stepIndex else {
                return state
            }
            let normalized: Double
            if rawProgress.isFinite {
                let clamped = min(max(rawProgress, 0.0), 1.0)
                normalized = (nextStage == currentStage) ? max(currentProgress, clamped) : clamped
            } else {
                normalized = (nextStage == currentStage) ? currentProgress : 0.0
            }
            state = .installing(release: release, stage: nextStage, progress: normalized)

        case (.installing(let release, _, _), .installScheduledRelaunch):
            state = .readyToRelaunch(release)

        case (.installing(let release, _, _), .installOpenedInstaller(let installerURL)):
            state = .openedInstaller(release, installerURL: installerURL)

        case (.installing, .installFailed(let message)):
            state = .failed(message)

        default:
            break
        }
        return state
    }
}
