import CryptoKit
import Darwin
public import Foundation
public import HimalayaCore
import os
import Security

public enum AppUpdateCheckResult: Sendable, Equatable {
    case upToDate(current: AppSemanticVersion, latestTag: String)
    case available(GitHubReleaseInfo)
}

public enum AppUpdateInstallOutcome: Sendable, Equatable {
    case scheduledRelaunch(targetAppURL: URL)
    case openedInstaller(dmgURL: URL)
}

public enum AppUpdateStageOutcome: Sendable, Equatable {
    case staged(manifest: StagedUpdateManifest, stagedAppURL: URL, stagingRootURL: URL)
    case openedInstaller(dmgURL: URL)
    case skippedNonWritableTarget
}

public enum GitHubReleaseUpdaterError: LocalizedError, Sendable, Equatable {
    case invalidVersion(String)
    case invalidRepository(String)
    case invalidReleasePayload(String)
    case rateLimited(retryAfterSeconds: TimeInterval?)
    case networkFailed(String)
    case noMatchingAsset(architecture: String)
    case insecureDownloadURL(String)
    case downloadSizeExceeded(limitBytes: Int64)
    case checksumVerificationFailed(String)
    case dmgMountFailed(String)
    case appNotFoundInDMG(String)
    case codeSignatureVerificationFailed(String)
    case appStagingFailed(String)
    case swapScriptLaunchFailed(String)

    public var failureKind: AppUpdateFailureKind {
        switch self {
        case .rateLimited:
            return .rateLimited
        case .invalidVersion, .invalidRepository, .invalidReleasePayload,
             .networkFailed, .noMatchingAsset, .insecureDownloadURL, .downloadSizeExceeded:
            return .networkError
        case .checksumVerificationFailed:
            return .checksumFailed
        case .codeSignatureVerificationFailed:
            return .signatureFailed
        case .dmgMountFailed, .appNotFoundInDMG, .appStagingFailed, .swapScriptLaunchFailed:
            return .installFailed
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidVersion(let raw):
            return "Invalid semantic version: \(raw)"
        case .invalidRepository(let repo):
            return "Invalid GitHub repository identifier: \(repo)"
        case .invalidReleasePayload(let detail):
            return "Invalid GitHub release payload: \(detail)"
        case .rateLimited(let retryAfter):
            if let retryAfter, retryAfter > 0 {
                return "GitHub API rate limit exceeded; retry after \(Int(retryAfter.rounded(.up)))s"
            }
            return "GitHub API rate limit exceeded"
        case .networkFailed(let detail):
            return "Update network request failed: \(detail)"
        case .noMatchingAsset(let arch):
            return "No matching macOS DMG asset found for architecture \(arch)"
        case .insecureDownloadURL(let url):
            return "Refused non-HTTPS or untrusted update download URL: \(url)"
        case .downloadSizeExceeded(let limit):
            return "Update archive exceeded maximum allowed size (\(limit) bytes)"
        case .checksumVerificationFailed(let detail):
            return "SHA-256 integrity verification failed: \(detail)"
        case .dmgMountFailed(let detail):
            return "Failed to mount update disk image: \(detail)"
        case .appNotFoundInDMG(let detail):
            return "Failed to locate Himalaya.app inside disk image: \(detail)"
        case .codeSignatureVerificationFailed(let detail):
            return "Code signature verification failed: \(detail)"
        case .appStagingFailed(let detail):
            return "Failed to stage verified app bundle: \(detail)"
        case .swapScriptLaunchFailed(let detail):
            return "Failed to launch atomic swap helper: \(detail)"
        }
    }
}

/// Fail-closed GitHub Release self-updater for Himalaya.
///
/// Enforces HTTPS-only allowlisted GitHub hosts, chunked streaming downloads with strict size caps,
/// single-pass SHA-256 verification, read-only DMG mounts with guaranteed detach, strict
/// `codesign --verify --deep --strict` + BundleID/TeamID origin parity, critical-file SHA-256
/// integrity manifests against TOCTOU tampering, same-volume atomic swap on quit, and rollback-safe
/// atomic relaunch replacement.
public enum GitHubReleaseUpdater {
    public static let defaultRepository = "admax12959/Himalaya"
    public static let releasesListPerPage: Int = 30
    public static let maxDownloadBytes: Int64 = 256 * 1024 * 1024
    public static let maxAPIResponseBytes: Int64 = 2 * 1024 * 1024
    public static let maxChecksumBytes: Int64 = 1 * 1024 * 1024
    /// Strict worst-case wall-clock timeout budget for synchronous quit-time code signature
    /// verification (`verifyCodeSignatureSync` / `applyStagedUpdateSyncOnQuit`).
    /// Strictly bounded `<= 3.0s` so `@MainActor` termination never stalls on serial subprocess timeouts.
    public static let syncCodeSignatureVerificationTimeoutSeconds: TimeInterval = 2.5
    public static let allowedGitHubHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
        "github-releases.githubusercontent.com",
        "codeload.github.com"
    ]

    private static let streamChunkSize = 64 * 1024
    private static let logSource = "GitHubReleaseUpdater"
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "GitHubReleaseUpdater")
    /// Process-wide Zero-Double-Swap mutex keyed by `targetAppURL.standardizedFileURL.path`.
    /// Prevents concurrent or duplicate atomic replacement between relaunch swap and sync-on-quit swap
    /// for the same application bundle while keeping isolated temporary bundle tests independent.
    private static let activeSwapTargetPaths = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    private static func tryClaimSwapTarget(path: String) -> Bool {
        activeSwapTargetPaths.withLock { paths in
            paths.insert(path).inserted
        }
    }

    private static func releaseSwapTarget(path: String) {
        activeSwapTargetPaths.withLock { paths in
            _ = paths.remove(path)
        }
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    // MARK: - Release Parsing (Pure & Testable)

    private struct GitHubReleaseAssetDTO: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int64
    }

    private struct GitHubReleaseDTO: Decodable {
        let tag_name: String
        let name: String?
        let body: String?
        let html_url: String
        let published_at: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [GitHubReleaseAssetDTO]
    }

    internal enum LatestReleaseStableValidationResult: Sendable {
        case eligible(GitHubReleaseInfo)
        case ineligiblePrereleaseOrDraft
    }

    /// Parses a single GitHub Releases API JSON payload and selects the best matching DMG and `.sha256` asset
    /// for `architecture` (`arm64` / `x86_64`). Rejects draft payloads fail-closed.
    public static func parseLatestRelease(
        from jsonData: Data,
        architecture: String = currentArchitecture
    ) throws -> GitHubReleaseInfo {
        let dto: GitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        guard dto.draft != true else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload("Refused draft GitHub release")
        }

        let normalizedArch = architecture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return try parseReleaseDTO(dto, normalizedArch: normalizedArch)
    }

    /// Validates a single `/releases/latest` payload specifically for `.stable` channel eligibility.
    ///
    /// Returns `.ineligiblePrereleaseOrDraft` (triggering fail-closed fallback to `/releases?per_page=30`)
    /// whenever the payload is marked `draft: true`, `prerelease: true`, or carries a SemVer prerelease suffix.
    internal static func parseLatestReleaseCheckedForStable(
        from jsonData: Data,
        architecture: String = currentArchitecture
    ) throws -> LatestReleaseStableValidationResult {
        let dto: GitHubReleaseDTO
        do {
            dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        if dto.draft == true {
            return .ineligiblePrereleaseOrDraft
        }

        guard let version = AppSemanticVersion(parsing: dto.tag_name) else {
            throw GitHubReleaseUpdaterError.invalidVersion(dto.tag_name)
        }

        guard AppUpdateChannel.stable.accepts(
            version: version,
            isGitHubPrerelease: dto.prerelease == true,
            isDraft: false
        ) else {
            return .ineligiblePrereleaseOrDraft
        }

        let normalizedArch = architecture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let release = try parseReleaseDTO(dto, normalizedArch: normalizedArch)
        guard AppUpdateChannel.stable.accepts(release) else {
            return .ineligiblePrereleaseOrDraft
        }
        return .eligible(release)
    }

    /// Parses a GitHub `/repos/{owner}/{repo}/releases?per_page=30` JSON array, filters to non-draft
    /// releases accepted by `channel` with a valid trusted HTTPS DMG asset for `architecture`, and
    /// returns the single release with the highest `AppSemanticVersion` (immune to out-of-order GitHub
    /// publication timestamps such as a `v0.12.1` hotfix published after `v0.13.0-beta.1`).
    public static func parseBestRelease(
        fromReleasesListJSON jsonData: Data,
        channel: AppUpdateChannel,
        architecture: String = currentArchitecture
    ) throws -> GitHubReleaseInfo? {
        let dtos: [GitHubReleaseDTO]
        do {
            dtos = try JSONDecoder().decode([GitHubReleaseDTO].self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        let normalizedArch = architecture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var best: GitHubReleaseInfo?

        for dto in dtos {
            if dto.draft == true { continue }
            guard let version = AppSemanticVersion(parsing: dto.tag_name) else { continue }
            guard channel.accepts(
                version: version,
                isGitHubPrerelease: dto.prerelease == true,
                isDraft: false
            ) else {
                continue
            }
            guard let candidate = try? parseReleaseDTO(dto, normalizedArch: normalizedArch),
                  channel.accepts(candidate)
            else {
                continue
            }

            if let existing = best {
                if candidate.version > existing.version
                    || (candidate.version == existing.version && candidate.tagName > existing.tagName)
                {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }

        return best
    }

    private static func parseReleaseDTO(
        _ dto: GitHubReleaseDTO,
        normalizedArch: String
    ) throws -> GitHubReleaseInfo {
        guard let version = AppSemanticVersion(parsing: dto.tag_name) else {
            throw GitHubReleaseUpdaterError.invalidVersion(dto.tag_name)
        }

        guard let htmlURL = URL(string: dto.html_url),
              htmlURL.scheme?.lowercased() == "https",
              let htmlHost = htmlURL.host?.lowercased(),
              allowedGitHubHosts.contains(htmlHost)
        else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload("Invalid HTTPS GitHub html_url")
        }

        let dmgCandidates = dto.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }

        guard let selectedDMGDTO = selectBestDMGAsset(from: dmgCandidates, architecture: normalizedArch) else {
            throw GitHubReleaseUpdaterError.noMatchingAsset(architecture: normalizedArch)
        }

        let dmgAsset = try validatedAsset(from: selectedDMGDTO)

        let sha256Asset: GitHubReleaseAsset?
        if let matchedChecksumDTO = selectMatchingChecksumAsset(
            from: dto.assets,
            forDMGName: selectedDMGDTO.name
        ) {
            sha256Asset = try validatedAsset(from: matchedChecksumDTO)
        } else {
            sha256Asset = nil
        }

        let trimmedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmedTitle.isEmpty ? dto.tag_name : trimmedTitle
        let isPrerelease = (dto.prerelease == true) || version.isPrerelease

        return GitHubReleaseInfo(
            tagName: dto.tag_name,
            version: version,
            title: title,
            notes: dto.body ?? "",
            htmlURL: htmlURL,
            dmgAsset: dmgAsset,
            sha256Asset: sha256Asset,
            publishedAt: dto.published_at,
            isPrerelease: isPrerelease
        )
    }

    private static func selectBestDMGAsset(
        from dmgAssets: [GitHubReleaseAssetDTO],
        architecture: String
    ) -> GitHubReleaseAssetDTO? {
        guard !dmgAssets.isEmpty else { return nil }

        let exactSuffix = "macos-\(architecture).dmg"
        if let exact = dmgAssets.first(where: { $0.name.lowercased().hasSuffix(exactSuffix) }) {
            return exact
        }

        let archTokens = architectureAliases(for: architecture)
        if let archMatched = dmgAssets.first(where: { asset in
            let lower = asset.name.lowercased()
            return archTokens.contains { token in
                lower.hasSuffix("-\(token).dmg")
                    || lower.hasSuffix("_\(token).dmg")
                    || lower.contains("-\(token)-")
                    || lower.contains("_\(token)_")
            }
        }) {
            return archMatched
        }

        if let universal = dmgAssets.first(where: { asset in
            let lower = asset.name.lowercased()
            return lower.hasSuffix("universal.dmg")
                || lower.contains("-universal")
                || lower.contains("_universal")
        }) {
            return universal
        }

        // Generic fallback DMG (exclude assets explicitly tagged for a different CPU architecture)
        let incompatibleTokens = incompatibleArchitectureTokens(for: architecture)
        return dmgAssets.first { asset in
            let lower = asset.name.lowercased()
            return !incompatibleTokens.contains { token in
                lower.contains("-\(token)") || lower.contains("_\(token)") || lower.hasSuffix("\(token).dmg")
            }
        }
    }

    private static func architectureAliases(for architecture: String) -> [String] {
        switch architecture {
        case "arm64", "aarch64":
            return ["arm64", "aarch64"]
        case "x86_64", "amd64":
            return ["x86_64", "amd64", "x64"]
        default:
            return [architecture]
        }
    }

    private static func incompatibleArchitectureTokens(for architecture: String) -> [String] {
        switch architecture {
        case "arm64", "aarch64":
            return ["x86_64", "amd64", "x64", "intel"]
        case "x86_64", "amd64":
            return ["arm64", "aarch64"]
        default:
            return []
        }
    }

    private static func selectMatchingChecksumAsset(
        from assets: [GitHubReleaseAssetDTO],
        forDMGName dmgName: String
    ) -> GitHubReleaseAssetDTO? {
        let lowerDMG = dmgName.lowercased()

        // 1. Exact `<dmg>.sha256` or `<dmg>.sha256sum`
        if let exact = assets.first(where: {
            let lower = $0.name.lowercased()
            return lower == "\(lowerDMG).sha256" || lower == "\(lowerDMG).sha256sum"
        }) {
            return exact
        }

        // 2. Stem match `<stem>.sha256` or `<stem>.sha256sum`
        if lowerDMG.hasSuffix(".dmg") {
            let stem = String(lowerDMG.dropLast(4))
            if let stemMatch = assets.first(where: {
                let lower = $0.name.lowercased()
                return lower == "\(stem).sha256" || lower == "\(stem).sha256sum"
            }) {
                return stemMatch
            }
        }

        // 3. Combined release checksum manifests (e.g. SHA256SUMS, checksums.txt)
        return assets.first { asset in
            let lower = asset.name.lowercased()
            return lower == "sha256sums"
                || lower == "sha256sums.txt"
                || lower == "checksums.sha256"
                || lower == "checksums.txt"
        }
    }

    private static func validatedAsset(from dto: GitHubReleaseAssetDTO) throws -> GitHubReleaseAsset {
        guard let url = URL(string: dto.browser_download_url),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedGitHubHosts.contains(host)
        else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(dto.browser_download_url)
        }
        return GitHubReleaseAsset(
            name: dto.name,
            downloadURL: url,
            size: max(0, dto.size)
        )
    }

    public static func validateRepository(_ repository: String) throws -> String {
        let trimmed = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }
        for part in parts {
            guard !part.isEmpty, part != ".", part != ".." else {
                throw GitHubReleaseUpdaterError.invalidRepository(repository)
            }
            let valid = part.unicodeScalars.allSatisfy { scalar in
                (scalar >= "0" && scalar <= "9")
                    || (scalar >= "A" && scalar <= "Z")
                    || (scalar >= "a" && scalar <= "z")
                    || scalar == "." || scalar == "_" || scalar == "-"
            }
            guard valid else {
                throw GitHubReleaseUpdaterError.invalidRepository(repository)
            }
        }
        return trimmed
    }

    // MARK: - Direct Update Check (Backward-Compatible Convenience)

    internal static func latestReleaseAPIURL(normalizedRepository: String, originalRepository: String) throws -> URL {
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepository)/releases/latest") else {
            throw GitHubReleaseUpdaterError.invalidRepository(originalRepository)
        }
        return apiURL
    }

    internal static func releasesListAPIURL(
        normalizedRepository: String,
        originalRepository: String,
        perPage: Int = releasesListPerPage
    ) throws -> URL {
        let clampedLimit = max(1, min(100, perPage))
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepository)/releases?per_page=\(clampedLimit)") else {
            throw GitHubReleaseUpdaterError.invalidRepository(originalRepository)
        }
        return apiURL
    }

    internal static func makeGitHubAPIRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }

    public static func checkForUpdate(
        currentVersionString: String,
        repository: String = defaultRepository,
        proxyConfig: ProxyConfig? = nil,
        channel: AppUpdateChannel = .stable
    ) async throws -> AppUpdateCheckResult {
        let route: HTTPProxyRoute = proxyConfig.map { .appProxy($0, transport: .socks5) } ?? .direct
        return try await checkForUpdate(
            currentVersionString: currentVersionString,
            repository: repository,
            route: route,
            channel: channel
        )
    }

    public static func checkForUpdate(
        currentVersionString: String,
        repository: String = defaultRepository,
        route: HTTPProxyRoute,
        channel: AppUpdateChannel = .stable
    ) async throws -> AppUpdateCheckResult {
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            throw GitHubReleaseUpdaterError.invalidVersion(currentVersionString)
        }

        let normalizedRepo = try validateRepository(repository)

        if channel == .stable {
            let apiURL = try latestReleaseAPIURL(normalizedRepository: normalizedRepo, originalRepository: repository)
            let request = makeGitHubAPIRequest(url: apiURL)

            let response: HTTPByteResponse
            do {
                response = try await ProxyAwareHTTPClient.fetchBytesLimited(
                    request: request,
                    route: route,
                    allowedHosts: allowedGitHubHosts,
                    maxBytes: maxAPIResponseBytes,
                    requestTimeout: 20,
                    resourceTimeout: 30
                )
            } catch let error as HTTPClientError {
                throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
            }

            if response.statusCode == 403 || response.statusCode == 429 {
                let retrySeconds = computeRetryAfterSeconds(from: response, now: Date())
                throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retrySeconds)
            }

            if response.statusCode == 404 {
                return try await checkForUpdateFromReleasesList(
                    currentVersion: currentVersion,
                    normalizedRepo: normalizedRepo,
                    originalRepository: repository,
                    route: route,
                    channel: .stable
                )
            }

            guard (200...299).contains(response.statusCode) else {
                throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
            }

            switch try parseLatestReleaseCheckedForStable(from: response.data, architecture: currentArchitecture) {
            case .eligible(let release):
                return compare(release: release, against: currentVersion)
            case .ineligiblePrereleaseOrDraft:
                AppLogCenter.shared.warning(
                    category: .app,
                    source: logSource,
                    "/releases/latest returned a draft or prerelease payload for stable channel; falling back to /releases list"
                )
                return try await checkForUpdateFromReleasesList(
                    currentVersion: currentVersion,
                    normalizedRepo: normalizedRepo,
                    originalRepository: repository,
                    route: route,
                    channel: .stable
                )
            }
        }

        return try await checkForUpdateFromReleasesList(
            currentVersion: currentVersion,
            normalizedRepo: normalizedRepo,
            originalRepository: repository,
            route: route,
            channel: channel
        )
    }

    private static func checkForUpdateFromReleasesList(
        currentVersion: AppSemanticVersion,
        normalizedRepo: String,
        originalRepository: String,
        route: HTTPProxyRoute,
        channel: AppUpdateChannel
    ) async throws -> AppUpdateCheckResult {
        let listURL = try releasesListAPIURL(
            normalizedRepository: normalizedRepo,
            originalRepository: originalRepository,
            perPage: releasesListPerPage
        )
        let request = makeGitHubAPIRequest(url: listURL)

        let response: HTTPByteResponse
        do {
            response = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: request,
                route: route,
                allowedHosts: allowedGitHubHosts,
                maxBytes: maxAPIResponseBytes * 2,
                requestTimeout: 20,
                resourceTimeout: 30
            )
        } catch let error as HTTPClientError {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        if response.statusCode == 403 || response.statusCode == 429 {
            let retrySeconds = computeRetryAfterSeconds(from: response, now: Date())
            throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retrySeconds)
        }

        guard (200...299).contains(response.statusCode) else {
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        guard let bestRelease = try parseBestRelease(
            fromReleasesListJSON: response.data,
            channel: channel,
            architecture: currentArchitecture
        ) else {
            return .upToDate(current: currentVersion, latestTag: currentVersion.tagString)
        }
        return compare(release: bestRelease, against: currentVersion)
    }

    private static func compare(
        release: GitHubReleaseInfo,
        against currentVersion: AppSemanticVersion
    ) -> AppUpdateCheckResult {
        if release.version > currentVersion {
            return .available(release)
        } else {
            return .upToDate(current: currentVersion, latestTag: release.tagName)
        }
    }

    // MARK: - Release Notes History (Pure Parser + Network Fetch)

    /// Parses a GitHub `/releases` JSON array into sorted, non-draft `ReleaseNoteEntry` items.
    /// Rejects untrusted non-HTTPS / non-GitHub `html_url` values and malformed SemVer tags fail-closed.
    public static func parseReleaseNotesList(from jsonData: Data) throws -> [ReleaseNoteEntry] {
        let dtos: [GitHubReleaseDTO]
        do {
            dtos = try JSONDecoder().decode([GitHubReleaseDTO].self, from: jsonData)
        } catch {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(error.localizedDescription)
        }

        var entries: [ReleaseNoteEntry] = []
        entries.reserveCapacity(dtos.count)
        for dto in dtos {
            if dto.draft == true { continue }
            guard let version = AppSemanticVersion(parsing: dto.tag_name) else { continue }
            guard let htmlURL = URL(string: dto.html_url),
                  htmlURL.scheme?.lowercased() == "https",
                  let host = htmlURL.host?.lowercased(),
                  allowedGitHubHosts.contains(host)
            else {
                continue
            }
            let trimmedTitle = dto.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = trimmedTitle.isEmpty ? dto.tag_name : trimmedTitle
            entries.append(
                ReleaseNoteEntry(
                    tagName: dto.tag_name,
                    version: version,
                    title: title,
                    notes: dto.body ?? "",
                    htmlURL: htmlURL,
                    publishedAt: dto.published_at,
                    isPrerelease: (dto.prerelease == true) || (version.prerelease != nil)
                )
            )
        }

        return entries.sorted { lhs, rhs in
            if lhs.version != rhs.version {
                return lhs.version > rhs.version
            }
            return lhs.tagName > rhs.tagName
        }
    }

    public static func fetchReleaseNotes(
        repository: String = defaultRepository,
        route: HTTPProxyRoute,
        limit: Int = 12
    ) async throws -> [ReleaseNoteEntry] {
        let normalizedRepo = try validateRepository(repository)
        let clampedLimit = max(1, min(30, limit))
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepo)/releases?per_page=\(clampedLimit)") else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }

        var request = URLRequest(url: apiURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let response: HTTPByteResponse
        do {
            response = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: request,
                route: route,
                allowedHosts: allowedGitHubHosts,
                maxBytes: maxAPIResponseBytes * 2,
                requestTimeout: 20,
                resourceTimeout: 30
            )
        } catch let error as HTTPClientError {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        if response.statusCode == 403 || response.statusCode == 429 {
            let retrySeconds = computeRetryAfterSeconds(from: response, now: Date())
            throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retrySeconds)
        }

        guard (200...299).contains(response.statusCode) else {
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        return try parseReleaseNotesList(from: response.data)
    }

    public static func computeRetryAfterSeconds(from response: HTTPByteResponse, now: Date) -> TimeInterval? {
        if let retryAfter = response.retryAfterSeconds, retryAfter > 0 {
            return min(retryAfter, 24 * 60 * 60)
        }
        if let resetEpoch = response.rateLimitResetEpoch {
            let delta = resetEpoch - now.timeIntervalSince1970
            if delta > 0 {
                return min(delta, 24 * 60 * 60)
            }
        }
        return nil
    }

    // MARK: - Download, Verify & Stage (Split Pipeline)

    /// Downloads, verifies (single-pass SHA-256 + strict `codesign` + BundleID/TeamID parity),
    /// and stages a verified `Himalaya.app` bundle + full-bundle SHA-256 manifest under `stagingRootURL`.
    ///
    /// Never launches a swap script or terminates the process.
    public static func stageUpdate(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        stagingRootURL: URL,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        onStage: @escaping @Sendable (AppUpdateInstallStage, Double) -> Void
    ) async throws -> AppUpdateStageOutcome {
        try await stageUpdateCore(
            release: release,
            currentBundleURL: currentBundleURL,
            stagingRootURL: stagingRootURL,
            route: route,
            origin: origin,
            onStageFraction: { stage, fraction in
                if let fraction {
                    onStage(stage, fraction)
                }
            },
            onProgress: { _, _ in }
        )
    }

    /// Downloads, verifies, and stages an update while emitting structured `HTTPFileDownloadProgress`
    /// snapshots (supporting both determinate and unknown-length chunked downloads).
    public static func stageUpdate(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        stagingRootURL: URL,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        onProgress: @escaping @Sendable (AppUpdateInstallStage, HTTPFileDownloadProgress?) -> Void
    ) async throws -> AppUpdateStageOutcome {
        try await stageUpdateCore(
            release: release,
            currentBundleURL: currentBundleURL,
            stagingRootURL: stagingRootURL,
            route: route,
            origin: origin,
            onStageFraction: { _, _ in },
            onProgress: onProgress
        )
    }

    internal static func stageUpdateCore(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        stagingRootURL: URL,
        workDirName: String? = nil,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        onStageFraction: @escaping @Sendable (AppUpdateInstallStage, Double?) -> Void,
        onProgress: @escaping @Sendable (AppUpdateInstallStage, HTTPFileDownloadProgress?) -> Void
    ) async throws -> AppUpdateStageOutcome {
        guard isAllowedGitHubAssetURL(release.dmgAsset.downloadURL) else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(release.dmgAsset.downloadURL.absoluteString)
        }
        guard let sha256Asset = release.sha256Asset else {
            let detail = "Missing .sha256 checksum asset for \(release.tagName)"
            AppLogCenter.shared.error(category: .app, source: logSource, "Aborted update stage: \(detail)")
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(detail)
        }
        guard isAllowedGitHubAssetURL(sha256Asset.downloadURL) else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(sha256Asset.downloadURL.absoluteString)
        }
        if release.dmgAsset.size > maxDownloadBytes {
            throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: maxDownloadBytes)
        }

        let standardizedBundleURL = currentBundleURL.standardizedFileURL
        let canSwapInPlace = canPerformInPlaceSwap(for: standardizedBundleURL)
        if origin == .automatic && !canSwapInPlace {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Skipped automatic background download for \(release.tagName): bundle path is not in-place swappable"
            )
            return .skippedNonWritableTarget
        }

        let fm = FileManager.default
        try AtomicFileStore.rejectIfSymlink(at: stagingRootURL)
        try fm.createDirectory(
            at: stagingRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: stagingRootURL)

        let resolvedWorkDirName: String
        if let workDirName,
           workDirName.hasPrefix("work-"),
           !workDirName.contains("/"),
           !workDirName.contains("..") {
            resolvedWorkDirName = workDirName
        } else {
            resolvedWorkDirName = "work-\(UUID().uuidString)"
        }
        let workDir = stagingRootURL.appendingPathComponent(resolvedWorkDirName, isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var preserveWorkDir = false
        defer {
            if !preserveWorkDir {
                removeItemIfExists(at: workDir, label: "updater temporary work directory")
            }
        }

        let session: URLSession
        do {
            session = try ProxyAwareHTTPClient.makeEphemeralSession(
                route: route,
                allowedHosts: allowedGitHubHosts,
                requestTimeout: 30,
                resourceTimeout: 600
            )
        } catch let error as HTTPClientError {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }
        defer { session.finishTasksAndInvalidate() }

        let safeDMGName = sanitizedFilename(release.dmgAsset.name, fallback: "Himalaya-\(release.tagName).dmg")
        let dmgFileURL = workDir.appendingPathComponent(safeDMGName, isDirectory: false)

        // Stage 1: Chunked streaming DMG download with single-pass SHA-256 computation
        let initialExpectedBytes: Int64? = release.dmgAsset.size > 0 ? release.dmgAsset.size : nil
        onStageFraction(.downloading, 0.0)
        onProgress(
            .downloading,
            HTTPFileDownloadProgress(
                receivedBytes: 0,
                expectedBytes: initialExpectedBytes,
                fraction: initialExpectedBytes != nil ? 0.0 : nil
            )
        )
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Downloading \(release.tagName) (\(safeDMGName), sizeBytes=\(release.dmgAsset.size)) via \(routeDescription(route))"
        )
        var dmgRequest = URLRequest(url: release.dmgAsset.downloadURL)
        dmgRequest.httpMethod = "GET"
        dmgRequest.timeoutInterval = 30
        dmgRequest.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")

        let downloadResult: HTTPFileDownloadResult
        do {
            downloadResult = try await ProxyAwareHTTPClient.downloadFileLimited(
                request: dmgRequest,
                to: dmgFileURL,
                using: session,
                allowedHosts: allowedGitHubHosts,
                expectedAssetSize: release.dmgAsset.size,
                maxBytes: maxDownloadBytes,
                onTransferProgress: { transferProgress in
                    onStageFraction(.downloading, transferProgress.fraction)
                    onProgress(.downloading, transferProgress)
                }
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPClientError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "DMG download failed for \(safeDMGName): \(error.localizedDescription)"
            )
            switch error {
            case .responseTooLarge(let limit):
                throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: limit)
            case .insecureURL(let url):
                throw GitHubReleaseUpdaterError.insecureDownloadURL(url)
            default:
                throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
            }
        }
        onStageFraction(.downloading, 1.0)
        onProgress(
            .downloading,
            HTTPFileDownloadProgress(
                receivedBytes: downloadResult.bytesWritten,
                expectedBytes: downloadResult.bytesWritten > 0 ? downloadResult.bytesWritten : initialExpectedBytes,
                fraction: 1.0
            )
        )

        // Stage 2: Fail-closed SHA-256 checksum verification (reusing single-pass digest)
        onStageFraction(.verifyingChecksum, 0.0)
        onProgress(.verifyingChecksum, nil)
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Verifying SHA-256 checksum using \(sha256Asset.name)"
        )
        var checksumRequest = URLRequest(url: sha256Asset.downloadURL)
        checksumRequest.httpMethod = "GET"
        checksumRequest.timeoutInterval = 20
        checksumRequest.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")

        let checksumResponse: HTTPByteResponse
        do {
            checksumResponse = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: checksumRequest,
                using: session,
                allowedHosts: allowedGitHubHosts,
                maxBytes: maxChecksumBytes
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPClientError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "SHA-256 checksum fetch failed for \(sha256Asset.name): \(error.localizedDescription)"
            )
            switch error {
            case .responseTooLarge:
                throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file exceeds size limit")
            case .insecureURL(let url):
                throw GitHubReleaseUpdaterError.insecureDownloadURL(url)
            default:
                throw GitHubReleaseUpdaterError.networkFailed("Checksum download failed: \(error.localizedDescription)")
            }
        }
        guard (200...299).contains(checksumResponse.statusCode) else {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "SHA-256 checksum download returned HTTP \(checksumResponse.statusCode) for \(sha256Asset.name)"
            )
            throw GitHubReleaseUpdaterError.networkFailed("Checksum download HTTP \(checksumResponse.statusCode)")
        }
        guard let checksumText = String(data: checksumResponse.data, encoding: .utf8) else {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "SHA-256 checksum verification failed for \(safeDMGName): checksum file is not valid UTF-8"
            )
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file is not valid UTF-8")
        }
        guard verifySHA256Digest(
            actualHex: downloadResult.sha256Hex,
            checksumFileText: checksumText,
            expectedFilename: release.dmgAsset.name
        ) else {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "SHA-256 checksum verification failed for \(safeDMGName): digest mismatch"
            )
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Digest mismatch for \(release.dmgAsset.name)")
        }
        AppLogCenter.shared.info(category: .app, source: logSource, "SHA-256 verified for \(safeDMGName) (\(downloadResult.bytesWritten) bytes)")
        onStageFraction(.verifyingChecksum, 1.0)

        // Stage 3: Mount DMG read-only (-nobrowse -readonly -plist) with cancellation-safe detach
        onStageFraction(.mountingDMG, 0.0)
        onProgress(.mountingDMG, nil)
        AppLogCenter.shared.info(category: .app, source: logSource, "Mounting disk image \(safeDMGName)")
        let mountPoint = try await mountDMGReadOnly(at: dmgFileURL)
        AppLogCenter.shared.info(category: .app, source: logSource, "Mounted disk image \(safeDMGName)")
        onStageFraction(.mountingDMG, 1.0)

        let stagedBundleInWorkDir = workDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        var mountDetached = false
        do {
            // Stage 4: Locate Himalaya.app and verify strict code signature + signing identity
            onStageFraction(.verifyingSignature, 0.0)
            onProgress(.verifyingSignature, nil)
            let mountedAppURL = try locateAppBundle(in: mountPoint)
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Verifying code signature of \(mountedAppURL.lastPathComponent)"
            )
            try await verifyCodeSignature(of: mountedAppURL, currentBundleURL: standardizedBundleURL)
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Code signature verified for \(mountedAppURL.lastPathComponent)"
            )
            onStageFraction(.verifyingSignature, 1.0)

            // Non-writable / dev / /Volumes fallback (manual trigger only; automatic returned earlier).
            // Checked BEFORE ditto to avoid a pointless full-bundle copy on the installer-DMG path.
            if !canSwapInPlace {
                await detachDMG(at: mountPoint)
                mountDetached = true
                let installerURL = try preserveVerifiedDMG(
                    from: dmgFileURL,
                    filename: safeDMGName,
                    stagedAppURL: nil,
                    preserveWorkDir: &preserveWorkDir
                )
                AppLogCenter.shared.info(
                    category: .app,
                    source: logSource,
                    "Prepared verified installer DMG at \(installerURL.path)"
                )
                return .openedInstaller(dmgURL: installerURL)
            }

            // Stage 5: Stage via ditto and strip quarantine attribute
            onStageFraction(.stagingApp, 0.0)
            onProgress(.stagingApp, nil)
            try await stageAppBundle(from: mountedAppURL, to: stagedBundleInWorkDir)
        } catch {
            if !mountDetached {
                await detachDMG(at: mountPoint)
            }
            throw error
        }

        if !mountDetached {
            await detachDMG(at: mountPoint)
        }

        // Compute full-bundle SHA-256 manifest to defeat TOCTOU tampering between staging and apply.
        let criticalHashes = try computeBundleIntegrityManifest(at: stagedBundleInWorkDir)

        // Stage into a versioned directory (`bundles/<safeTag>-<UUID>/Himalaya.app`) before atomically
        // swapping `staged-manifest.json`, eliminating bundle/manifest tear windows.
        let bundlesRootURL = stagingRootURL.appendingPathComponent("bundles", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: bundlesRootURL)
        try fm.createDirectory(
            at: bundlesRootURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: bundlesRootURL)

        let safeTag = sanitizedPathComponent(release.tagName, fallback: "release")
        let versionDirName = "\(safeTag)-\(UUID().uuidString)"
        let versionDirURL = bundlesRootURL.appendingPathComponent(versionDirName, isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: versionDirURL)
        try fm.createDirectory(
            at: versionDirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let finalAppURL = versionDirURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        let stagedRelativePath = "bundles/\(versionDirName)/Himalaya.app"
        let manifestURL = stagingRootURL.appendingPathComponent("staged-manifest.json", isDirectory: false)
        try AtomicFileStore.rejectIfSymlink(at: finalAppURL)
        try AtomicFileStore.rejectIfSymlink(at: manifestURL)

        let manifest = StagedUpdateManifest(
            release: release,
            dmgSHA256: downloadResult.sha256Hex,
            stagedAppRelativePath: stagedRelativePath,
            criticalFileHashes: criticalHashes
        )

        do {
            try fm.moveItem(at: stagedBundleInWorkDir, to: finalAppURL)
            try AtomicFileStore.writeJSON(manifest, to: manifestURL, permissions: 0o600)
        } catch {
            removeItemIfExists(at: versionDirURL, label: "aborted versioned staged bundle")
            throw error
        }

        pruneSupersededStagedBundles(
            in: stagingRootURL,
            bundlesRootURL: bundlesRootURL,
            activeVersionDirName: versionDirName
        )

        // Report staging completion strictly AFTER detach, full integrity hashing, and atomic manifest commit.
        onStageFraction(.stagingApp, 1.0)

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Staged verified update \(release.tagName) with \(criticalHashes.count) hashed bundle entries"
        )
        return .staged(manifest: manifest, stagedAppURL: finalAppURL, stagingRootURL: stagingRootURL)
    }

    /// Backward-compatible one-shot download + install convenience wrapper.
    public static func downloadAndInstall(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        proxyConfig: ProxyConfig? = nil,
        onStage: @escaping @Sendable (AppUpdateInstallStage, Double) -> Void
    ) async throws -> AppUpdateInstallOutcome {
        let route: HTTPProxyRoute = proxyConfig.map { .appProxy($0, transport: .socks5) } ?? .direct
        let tempStaging = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-update-\(UUID().uuidString)", isDirectory: true)
        let outcome = try await stageUpdate(
            release: release,
            currentBundleURL: currentBundleURL,
            stagingRootURL: tempStaging,
            route: route,
            origin: .manual,
            onStage: onStage
        )
        switch outcome {
        case .openedInstaller(let dmgURL):
            return .openedInstaller(dmgURL: dmgURL)
        case .skippedNonWritableTarget:
            throw GitHubReleaseUpdaterError.appStagingFailed("Current application bundle is not writable")
        case .staged(let manifest, let stagedAppURL, let stagingRootURL):
            onStage(.schedulingSwap, 0.0)
            let target = try await scheduleStagedRelaunchSwap(
                manifest: manifest,
                stagedAppURL: stagedAppURL,
                stagingRootURL: stagingRootURL,
                currentBundleURL: currentBundleURL
            )
            onStage(.schedulingSwap, 1.0)
            return .scheduledRelaunch(targetAppURL: target)
        }
    }

    // MARK: - Final Pre-Swap Verification & Atomic Swap (Relaunch / Sync-On-Quit)

    /// Re-verifies the staged bundle immediately before replacing the live app:
    /// checks symlink absence, verifies every critical-file SHA-256 against the persisted manifest
    /// (defeating Ad-Hoc re-sign TOCTOU), and runs `codesign --verify --deep --strict` + signing identity parity.
    public static func verifyStagedBundleBeforeApply(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        currentBundleURL: URL
    ) async throws {
        try AtomicFileStore.rejectIfSymlink(at: stagedAppURL)
        try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: stagedAppURL)
        try await verifyCodeSignature(of: stagedAppURL, currentBundleURL: currentBundleURL)
    }

    /// Performs a synchronous, microsecond-level same-volume atomic swap during clean app exit
    /// (`applicationWillTerminate`, when the system is NOT shutting down).
    ///
    /// Enforces staging-root containment, optional strict version monotonicity, full-bundle SHA-256
    /// integrity verification, and bounded-budget (`<= 3.0s`) in-process `Security.framework` strict
    /// code signature verification + signing-origin parity before atomically replacing `currentBundleURL`.
    /// Returns `true` if replacement completed atomically, or `false` if skipped or rejected.
    @discardableResult
    public static func applyStagedUpdateSyncOnQuit(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL,
        currentVersionString: String? = nil,
        channel: AppUpdateChannel? = nil
    ) -> Bool {
        let targetAppURL = currentBundleURL.standardizedFileURL
        let standardizedStagedURL = stagedAppURL.standardizedFileURL
        let standardizedStagingRoot = stagingRootURL.standardizedFileURL

        guard canPerformInPlaceSwap(for: targetAppURL) else {
            return false
        }
        if let channel, !channel.accepts(manifest.release) {
            AppLogCenter.shared.warning(
                category: .app,
                source: logSource,
                "Refused sync-on-quit swap: staged release \(manifest.release.tagName) is ineligible for channel '\(channel.rawValue)'"
            )
            return false
        }
        guard standardizedStagedURL.path.hasPrefix(standardizedStagingRoot.path + "/") else {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Refused sync-on-quit swap: staged bundle path escapes staging root"
            )
            return false
        }
        if let currentVersionString {
            guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
                AppLogCenter.shared.error(
                    category: .app,
                    source: logSource,
                    "Refused sync-on-quit swap: invalid current version '\(currentVersionString)'"
                )
                return false
            }
            guard manifest.release.version > currentVersion else {
                AppLogCenter.shared.info(
                    category: .app,
                    source: logSource,
                    "Skipped sync-on-quit swap: staged version \(manifest.release.version) is not newer than v\(currentVersion)"
                )
                return false
            }
        }
        guard isSameVolume(standardizedStagedURL, targetAppURL.deletingLastPathComponent()) else {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Skipped sync-on-quit swap: staged bundle and target app reside on different volumes"
            )
            return false
        }

        let swapLockKey = targetAppURL.path
        guard tryClaimSwapTarget(path: swapLockKey) else {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Skipped sync-on-quit swap: an atomic update swap is already in progress or completed for \(targetAppURL.lastPathComponent)"
            )
            return false
        }

        var swapCommitted = false
        defer {
            if !swapCommitted {
                releaseSwapTarget(path: swapLockKey)
            }
        }

        do {
            try AtomicFileStore.rejectIfSymlink(at: standardizedStagingRoot)
            try AtomicFileStore.rejectIfSymlink(at: standardizedStagedURL)
            try AtomicFileStore.rejectIfSymlink(at: targetAppURL)
            try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: standardizedStagedURL)
            try verifyCodeSignatureSync(of: standardizedStagedURL, currentBundleURL: targetAppURL)

            let fm = FileManager.default
            _ = try fm.replaceItemAt(
                targetAppURL,
                withItemAt: standardizedStagedURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
            swapCommitted = true
            if Darwin.utimes(targetAppURL.path, nil) != 0 {
                logger.debug("utimes failed after sync-on-quit swap (errno \(errno))")
            }
            removeItemIfExists(at: standardizedStagingRoot, label: "consumed update staging directory")
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Applied staged update \(manifest.release.tagName) atomically on quit"
            )
            return true
        } catch {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Sync-on-quit update swap failed (original app untouched): \(error.localizedDescription)"
            )
            return false
        }
    }

    /// Re-verifies the staged bundle, guarantees same-volume staging, and launches a detached
    /// (`POSIX_SPAWN_SETSID`) rollback-safe atomic swap + relaunch script.
    public static func scheduleStagedRelaunchSwap(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL,
        swapScriptsDirectoryURL: URL? = nil,
        logFileURL: URL? = nil,
        errorMarkerURL: URL? = nil
    ) async throws -> URL {
        let targetAppURL = currentBundleURL.standardizedFileURL
        let standardizedStagedURL = stagedAppURL.standardizedFileURL
        let standardizedStagingRoot = stagingRootURL.standardizedFileURL

        guard canPerformInPlaceSwap(for: targetAppURL) else {
            throw GitHubReleaseUpdaterError.appStagingFailed("Target application bundle is not writable for in-place swap")
        }
        guard standardizedStagedURL.path.hasPrefix(standardizedStagingRoot.path + "/") else {
            throw GitHubReleaseUpdaterError.appStagingFailed("Staged application bundle escapes staging root directory")
        }

        try AtomicFileStore.rejectIfSymlink(at: standardizedStagingRoot)
        try AtomicFileStore.rejectIfSymlink(at: targetAppURL)
        let backupURL = URL(fileURLWithPath: targetAppURL.path + ".himalaya-backup", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: backupURL)
        try await verifyStagedBundleBeforeApply(
            manifest: manifest,
            stagedAppURL: standardizedStagedURL,
            currentBundleURL: targetAppURL
        )

        // Ensure the final `mv "$STAGED" "$APP"` operates strictly within the same APFS volume
        // so it executes as an atomic rename instead of a cross-volume copy.
        let fm = FileManager.default
        let swapStagedAppURL: URL
        let scriptWorkDirForCleanup: URL?
        var crossVolumeTempDir: URL?
        var swapLaunched = false
        defer {
            if !swapLaunched, let crossVolumeTempDir {
                removeItemIfExists(at: crossVolumeTempDir, label: "aborted cross-volume swap directory")
            }
        }

        if isSameVolume(standardizedStagedURL, targetAppURL.deletingLastPathComponent()) {
            // Same-volume: never ask the swap script to delete `stagingRootURL` so it cannot race
            // with the relaunched app's cold-start `hydrateAndCleanup`.
            swapStagedAppURL = standardizedStagedURL
            scriptWorkDirForCleanup = nil
        } else {
            let sameVolDir = targetAppURL
                .deletingLastPathComponent()
                .appendingPathComponent(".himalaya-swap-\(UUID().uuidString)", isDirectory: true)
            try AtomicFileStore.rejectIfSymlink(at: sameVolDir)
            try fm.createDirectory(at: sameVolDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            crossVolumeTempDir = sameVolDir
            let sameVolApp = sameVolDir.appendingPathComponent("Himalaya.app", isDirectory: true)
            try await stageAppBundle(from: standardizedStagedURL, to: sameVolApp)
            try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: sameVolApp)
            swapStagedAppURL = sameVolApp
            scriptWorkDirForCleanup = sameVolDir
        }

        let scriptURL: URL
        if let swapScriptsDirectoryURL {
            let standardizedScriptsDir = swapScriptsDirectoryURL.standardizedFileURL
            try AtomicFileStore.rejectIfSymlink(at: standardizedScriptsDir)
            try fm.createDirectory(
                at: standardizedScriptsDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try AtomicFileStore.rejectIfSymlink(at: standardizedScriptsDir)
            scriptURL = standardizedScriptsDir.appendingPathComponent("swap-\(UUID().uuidString).sh", isDirectory: false)
        } else if let crossVolumeTempDir {
            scriptURL = crossVolumeTempDir.appendingPathComponent("swap-\(UUID().uuidString).sh", isDirectory: false)
        } else {
            scriptURL = fm.temporaryDirectory.appendingPathComponent("himalaya-swap-\(UUID().uuidString).sh", isDirectory: false)
        }

        if let errorMarkerURL {
            try AtomicFileStore.rejectIfSymlink(at: errorMarkerURL)
            removeItemIfExists(at: errorMarkerURL, label: "previous swap error marker")
        }

        let scriptText = buildSwapScript(
            pid: ProcessInfo.processInfo.processIdentifier,
            targetAppURL: targetAppURL,
            stagedAppURL: swapStagedAppURL,
            workDirURL: scriptWorkDirForCleanup,
            relaunch: true,
            logFileURL: logFileURL,
            errorMarkerURL: errorMarkerURL,
            scriptSelfURL: scriptURL
        )
        do {
            try AtomicFileStore.writeAtomically(Data(scriptText.utf8), to: scriptURL, permissions: 0o700)
        } catch {
            removeItemIfExists(at: scriptURL, label: "failed swap script")
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Failed writing atomic swap script: \(error.localizedDescription)"
            )
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
        }

        do {
            try Task.checkCancellation()
        } catch {
            removeItemIfExists(at: scriptURL, label: "cancelled swap script")
            throw error
        }

        let swapLockKey = targetAppURL.path
        guard tryClaimSwapTarget(path: swapLockKey) else {
            removeItemIfExists(at: scriptURL, label: "blocked duplicate swap script")
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                "An atomic update swap is already in progress or completed for this application bundle"
            )
        }

        do {
            try launchDetachedShellScript(at: scriptURL, logFileURL: logFileURL)
            swapLaunched = true
        } catch {
            releaseSwapTarget(path: swapLockKey)
            removeItemIfExists(at: scriptURL, label: "failed swap script")
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Failed launching atomic swap script: \(error.localizedDescription)"
            )
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
        }

        if crossVolumeTempDir != nil {
            removeItemIfExists(at: standardizedStagingRoot, label: "consumed cross-volume staging directory")
        }

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Scheduled atomic relaunch swap for \(targetAppURL.lastPathComponent) (version=\(manifest.release.tagName), target=\(targetAppURL.path), script=\(scriptURL.path))"
        )
        return targetAppURL
    }

    // MARK: - Integrity Verification Helpers (Public & Testable)

    /// Computes lowercase hex SHA-256 digest of a regular file using TOCTOU-hardened
    /// `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` + `fstat(S_IFREG)` chunked streaming.
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let standardized = fileURL.standardizedFileURL
        do {
            try AtomicFileStore.rejectIfSymlink(at: standardized)
        } catch {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link during hashing: \(error.localizedDescription)"
            )
        }

        let fd = Darwin.open(standardized.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Refused symbolic link while opening file for hashing: \(standardized.lastPathComponent)"
                )
            }
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to open file for hashing (errno \(err)): \(standardized.lastPathComponent)"
            )
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to stat file during hashing (errno \(errno)): \(standardized.lastPathComponent)"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused non-regular file during hashing: \(standardized.lastPathComponent)"
            )
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: streamChunkSize)
        while true {
            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Unable to read file during hashing (errno \(errno)): \(standardized.lastPathComponent)"
                )
            }
            if bytesRead == 0 {
                break
            }
            buffer.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
                }
            }
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a deterministic SHA-256 manifest covering the entire `Contents/` directory tree
    /// (every regular file except `.DS_Store`, plus validated internal relative symlinks strictly
    /// inside `Contents/Frameworks/*.framework/`).
    ///
    /// Fails closed on any FIFO/socket/device node, escaping or unexpected symbolic link, or
    /// missing `Contents/Info.plist` / `Contents/MacOS` executable.
    public static func computeBundleIntegrityManifest(at appURL: URL) throws -> [String: String] {
        let standardizedApp = appURL.standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: standardizedApp)

        let fm = FileManager.default
        let contentsURL = standardizedApp.appendingPathComponent("Contents", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: contentsURL)
        guard isNonSymlinkDirectory(at: contentsURL) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents directory")
        }

        let rootPrefix = standardizedApp.path + "/"
        var hashes: [String: String] = [:]
        var dirStack: [URL] = [contentsURL]

        while let currentDir = dirStack.popLast() {
            let children: [URL]
            do {
                // Do NOT pass `.skipsHiddenFiles` so hidden dotfiles/executables/symlinks cannot bypass auditing.
                children = try fm.contentsOfDirectory(
                    at: currentDir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
            } catch {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Unable to enumerate staged bundle directory \(currentDir.lastPathComponent): \(error.localizedDescription)"
                )
            }

            for child in children.sorted(by: { $0.path < $1.path }) {
                let standardizedChild = child.standardizedFileURL
                guard standardizedChild.path.hasPrefix(rootPrefix) else {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged file path escaped bundle root")
                }
                let relPath = String(standardizedChild.path.dropFirst(rootPrefix.count))

                var st = stat()
                guard Darwin.lstat(standardizedChild.path, &st) == 0 else {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                        "Unable to lstat staged bundle entry \(relPath) (errno \(errno))"
                    )
                }

                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    dirStack.append(standardizedChild)

                case S_IFREG:
                    if standardizedChild.lastPathComponent == ".DS_Store" {
                        continue
                    }
                    hashes[relPath] = try sha256Hex(ofFileAt: standardizedChild)

                case S_IFLNK:
                    let symlinkHash = try validateAndHashFrameworkSymlink(
                        at: standardizedChild,
                        relativePath: relPath,
                        bundleRoot: standardizedApp
                    )
                    hashes[relPath] = symlinkHash

                default:
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                        "Refused special non-regular file inside staged bundle: \(relPath)"
                    )
                }
            }
        }

        guard let infoHash = hashes["Contents/Info.plist"], !infoHash.hasPrefix("symlink:") else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Missing required bundle file: Contents/Info.plist")
        }

        let macOSDir = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        guard isNonSymlinkDirectory(at: macOSDir) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents/MacOS")
        }
        let hasMacOSBinary = hashes.contains { key, value in
            key.hasPrefix("Contents/MacOS/") && !value.hasPrefix("symlink:")
        }
        guard hasMacOSBinary else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle contains no executable in Contents/MacOS")
        }

        return hashes
    }

    /// Recomputes and verifies the full-bundle SHA-256 manifest of a staged bundle fail-closed.
    /// Detects modified bytes, tampered framework symlinks, and newly injected files anywhere under `Contents/`.
    public static func verifyBundleIntegrityManifest(
        _ expectedHashes: [String: String],
        at appURL: URL
    ) throws {
        guard !expectedHashes.isEmpty else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Empty staged integrity manifest")
        }
        let actualHashes = try computeBundleIntegrityManifest(at: appURL)
        guard actualHashes == expectedHashes else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Staged app bundle integrity manifest mismatch (possible local tampering)"
            )
        }
    }

    /// Validates that a symbolic link is strictly inside `Contents/Frameworks/*.framework/` and
    /// uses a relative target resolving strictly within its enclosing `.framework` directory.
    /// Returns a domain-separated `"symlink:<sha256>"` digest binding the link target into the manifest.
    private static func validateAndHashFrameworkSymlink(
        at symlinkURL: URL,
        relativePath: String,
        bundleRoot: URL
    ) throws -> String {
        let frameworksPrefix = "Contents/Frameworks/"
        guard relativePath.hasPrefix(frameworksPrefix) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused unexpected symbolic link inside staged bundle: \(relativePath)"
            )
        }

        let subPath = String(relativePath.dropFirst(frameworksPrefix.count))
        let components = subPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        // Must have at least `<Name>.framework/<entry>` — a `.framework` itself or top-level dylib symlink is refused.
        guard components.count >= 2 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link outside framework directory: \(relativePath)"
            )
        }

        // Locate the innermost enclosing `.framework` ancestor component (before the symlink itself).
        var enclosingFrameworkIndex: Int?
        for idx in 0..<(components.count - 1) {
            if components[idx].lowercased().hasSuffix(".framework") {
                enclosingFrameworkIndex = idx
            }
        }
        guard let frameworkIdx = enclosingFrameworkIndex else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused symbolic link not enclosed by a .framework bundle: \(relativePath)"
            )
        }

        let frameworkRelComponents = components[0...frameworkIdx].joined(separator: "/")
        let frameworkRootURL = bundleRoot
            .appendingPathComponent(frameworksPrefix + frameworkRelComponents, isDirectory: true)
            .standardizedFileURL
        let frameworkRootPrefix = frameworkRootURL.path + "/"

        var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let linkLen = Darwin.readlink(symlinkURL.path, &linkBuf, linkBuf.count - 1)
        guard linkLen > 0 else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to read symbolic link target at \(relativePath) (errno \(errno))"
            )
        }
        let linkBytes = linkBuf.prefix(linkLen).map { UInt8(bitPattern: $0) }
        guard let linkTarget = String(bytes: linkBytes, encoding: .utf8),
              !linkTarget.isEmpty
        else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Invalid UTF-8 symbolic link target at \(relativePath)"
            )
        }

        // Only relative targets are permitted inside framework bundles.
        guard !linkTarget.hasPrefix("/") else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused absolute symbolic link inside framework: \(relativePath) -> \(linkTarget)"
            )
        }

        // Lexical containment check relative to symlink's parent directory.
        let lexicalResolved = URL(
            fileURLWithPath: linkTarget,
            relativeTo: symlinkURL.deletingLastPathComponent()
        ).standardizedFileURL
        guard lexicalResolved.path.hasPrefix(frameworkRootPrefix) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused escaping framework symbolic link: \(relativePath) -> \(linkTarget)"
            )
        }

        // Real-path containment check to defeat multi-hop symlink escapes.
        let frameworkRealRoot = frameworkRootURL.resolvingSymlinksInPath().path + "/"
        let realResolved = symlinkURL.resolvingSymlinksInPath().path
        guard realResolved.hasPrefix(frameworkRealRoot) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Refused framework symbolic link resolving outside framework boundary: \(relativePath)"
            )
        }

        let targetDigest = SHA256.hash(data: Data("symlink:\(linkTarget)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "symlink:\(targetDigest)"
    }

    /// Verifies a file's SHA-256 digest against a `.sha256` / `.sha256sum` file text.
    /// Throws `GitHubReleaseUpdaterError.checksumVerificationFailed` on any mismatch or malformed input.
    public static func verifySHA256(
        fileURL: URL,
        checksumFileText: String,
        expectedFilename: String
    ) throws {
        let actualHex = try sha256Hex(ofFileAt: fileURL)
        guard verifySHA256Digest(
            actualHex: actualHex,
            checksumFileText: checksumFileText,
            expectedFilename: expectedFilename
        ) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Digest mismatch for \(expectedFilename)"
            )
        }
    }

    /// Pure digest verification helper supporting `<hex>  <filename>`, `<hex> *<filename>`,
    /// `<hex>  ./path/<filename>`, and single-line `<hex>` formats.
    public static func verifySHA256Digest(
        actualHex: String,
        checksumFileText: String,
        expectedFilename: String
    ) -> Bool {
        let normalizedActual = actualHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidSHA256Hex(normalizedActual) else { return false }

        let lines = checksumFileText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }

        guard !lines.isEmpty else { return false }

        if lines.count == 1 {
            let tokens = lines[0].split(whereSeparator: { $0.isWhitespace })
            if tokens.count == 1 {
                let candidate = String(tokens[0]).lowercased()
                return isValidSHA256Hex(candidate) && candidate == normalizedActual
            }
        }

        let expectedBase = URL(fileURLWithPath: expectedFilename).lastPathComponent
        for line in lines {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard parts.count == 2 else { continue }
            let hash = String(parts[0]).lowercased()
            guard isValidSHA256Hex(hash) else { continue }

            var filename = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if filename.hasPrefix("*") {
                filename.removeFirst()
            }
            if filename.hasPrefix("./") {
                filename.removeFirst(2)
            }
            let basename = URL(fileURLWithPath: filename).lastPathComponent
            if filename == expectedFilename || basename == expectedBase {
                return hash == normalizedActual
            }
        }

        return false
    }

    /// Validates that a candidate update bundle matches the running app's signing origin.
    public static func validateUpdateSigningIdentity(
        currentBundleIdentifier: String?,
        candidateBundleIdentifier: String?,
        currentTeamIdentifier: String?,
        candidateTeamIdentifier: String?,
        currentSigningAuthority: String? = nil,
        candidateSigningAuthority: String? = nil,
        currentIsAdHoc: Bool? = nil,
        candidateIsAdHoc: Bool? = nil
    ) throws {
        guard let normalizedCandidateBundleID = normalizedIdentifier(candidateBundleIdentifier) else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Candidate app bundle is missing CFBundleIdentifier"
            )
        }

        if let normalizedCurrentBundleID = normalizedIdentifier(currentBundleIdentifier),
           normalizedCandidateBundleID != normalizedCurrentBundleID
        {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Bundle identifier mismatch: expected \(normalizedCurrentBundleID), got \(normalizedCandidateBundleID)"
            )
        }

        if let expectedTeam = normalizedTeamIdentifier(currentTeamIdentifier) {
            guard let actualTeam = normalizedTeamIdentifier(candidateTeamIdentifier),
                  actualTeam == expectedTeam
            else {
                let actualDescription = normalizedTeamIdentifier(candidateTeamIdentifier) ?? "not set"
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Team identifier mismatch: expected \(expectedTeam), got \(actualDescription)"
                )
            }
            if candidateIsAdHoc == true {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing mode mismatch: cannot downgrade Team-signed app to ad-hoc signature"
                )
            }
            return
        }

        // When the running app is certificate-signed without a TeamIdentifier (e.g., custom/local CA
        // or Apple Software Signing), refuse downgrade to ad-hoc and require matching Authority.
        if let expectedAuthority = normalizedIdentifier(currentSigningAuthority) {
            if candidateIsAdHoc == true {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing mode mismatch: cannot downgrade certificate-signed app (\(expectedAuthority)) to ad-hoc signature"
                )
            }
            guard let actualAuthority = normalizedIdentifier(candidateSigningAuthority),
                  actualAuthority == expectedAuthority
            else {
                let actualDescription = normalizedIdentifier(candidateSigningAuthority) ?? "none"
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Signing authority mismatch: expected \(expectedAuthority), got \(actualDescription)"
                )
            }
            return
        }

        if currentIsAdHoc == false && candidateIsAdHoc == true {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Signing mode mismatch: cannot downgrade non-ad-hoc signed app to ad-hoc signature"
            )
        }
    }

    /// Parses the first mounted volume path from `hdiutil attach -plist` stdout.
    public static func parseMountPoint(fromHdiutilPlist stdout: String) -> URL? {
        let xmlSlice: String
        if let range = stdout.range(of: "<?xml") {
            xmlSlice = String(stdout[range.lowerBound...])
        } else if let range = stdout.range(of: "<plist") {
            xmlSlice = String(stdout[range.lowerBound...])
        } else {
            xmlSlice = stdout
        }

        guard let data = xmlSlice.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data,
                  options: [],
                  format: nil
              ) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else {
            return nil
        }

        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String, !mountPoint.isEmpty {
                return URL(fileURLWithPath: mountPoint, isDirectory: true)
            }
        }
        return nil
    }

    /// Returns `true` when `bundleURL` is a writable, symlink-free `.app` bundle outside `/Volumes`,
    /// macOS AppTranslocation, `.build`, and `DerivedData`.
    public static func canPerformInPlaceSwap(for bundleURL: URL) -> Bool {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else { return false }
        let path = standardized.path
        if path == "/Volumes" || path.hasPrefix("/Volumes/") {
            return false
        }
        if path.contains("/AppTranslocation/") || path.contains("/.build/") || path.contains("/DerivedData/") {
            return false
        }
        guard (try? AtomicFileStore.rejectIfSymlink(at: standardized)) != nil else {
            return false
        }
        let fm = FileManager.default
        let parent = standardized.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path) else {
            return false
        }
        if fm.fileExists(atPath: path) {
            var st = stat()
            guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                return false
            }
            guard fm.isWritableFile(atPath: path) else {
                return false
            }
        }
        return true
    }

    /// Returns `true` when both URLs reside on the exact same filesystem volume (ensuring atomic rename).
    public static func isSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        guard let lhsID = try? lhs.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier,
              let rhsID = try? rhs.standardizedFileURL.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
        else {
            return false
        }
        return lhsID.isEqual(rhsID)
    }

    /// Builds a POSIX `/bin/sh` anti-strand atomic swap script with timestamped logging, 30s PID wait
    /// (preserving staged artifacts on timeout), symlink/staged/backup assertions, automatic rollback +
    /// old-app relaunch on any post-exit or launch failure, and single-quoted shell escaping.
    public static func buildSwapScript(
        pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        workDirURL: URL? = nil,
        relaunch: Bool = true,
        logFileURL: URL? = nil,
        errorMarkerURL: URL? = nil,
        scriptSelfURL: URL? = nil
    ) -> String {
        let targetPath = targetAppURL.standardizedFileURL.path
        let backupPath = targetPath + ".himalaya-backup"
        let stagedPath = stagedAppURL.standardizedFileURL.path
        let workDirPath = workDirURL?.standardizedFileURL.path ?? ""
        let logFilePath = logFileURL?.standardizedFileURL.path ?? ""
        let errorMarkerPath = errorMarkerURL?.standardizedFileURL.path ?? ""
        let scriptSelfPath = scriptSelfURL?.standardizedFileURL.path ?? ""

        let launchAndVerifyBlock: String
        if relaunch {
            launchAndVerifyBlock = """
                if ! /usr/bin/open -n "$APP"; then
                    log_msg "Relaunch of updated app failed; rolling back to previous version"
                    if [ -d "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
                        FAILED_NEW="${APP}.himalaya-failed-$$"
                        /bin/rm -rf "$FAILED_NEW" 2>/dev/null || true
                        mv "$APP" "$FAILED_NEW" 2>/dev/null || /bin/rm -rf "$APP" 2>/dev/null || true
                        if mv "$BACKUP" "$APP"; then
                            /usr/bin/touch "$APP" 2>/dev/null || true
                            /bin/rm -rf "$FAILED_NEW" 2>/dev/null || true
                        else
                            log_msg "CRITICAL: rollback restore from backup failed"
                        fi
                    fi
                    recover_and_fail "Updated app failed to launch; rolled back to previous version"
                fi
                log_msg "Updated app launched successfully; waiting 2s before cleanup"
                /bin/sleep 2
            """
        } else {
            launchAndVerifyBlock = ""
        }

        let recoveryRelaunchBlock: String
        if relaunch {
            recoveryRelaunchBlock = """
                if [ -d "$APP" ] && [ ! -L "$APP" ]; then
                    log_msg "Relaunching previous app so user is not stranded"
                    /usr/bin/open -n "$APP" || true
                fi
            """
        } else {
            recoveryRelaunchBlock = ""
        }

        return """
        #!/bin/sh
        set -u

        PID=\(pid)
        APP=\(shellSingleQuote(targetPath))
        BACKUP=\(shellSingleQuote(backupPath))
        STAGED=\(shellSingleQuote(stagedPath))
        WORKDIR=\(shellSingleQuote(workDirPath))
        LOGFILE=\(shellSingleQuote(logFilePath))
        ERRORFILE=\(shellSingleQuote(errorMarkerPath))
        SCRIPT_SELF=\(shellSingleQuote(scriptSelfPath))

        log_msg() {
            TS=$(/bin/date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo 'unknown-time')
            MSG="[$TS] [himalaya-swap] $1"
            if [ -n "$LOGFILE" ]; then
                if [ ! -L "$LOGFILE" ]; then
                    printf '%s\\n' "$MSG" >> "$LOGFILE" 2>/dev/null || true
                fi
            else
                printf '%s\\n' "$MSG" >&2
            fi
        }

        write_error_marker() {
            if [ -n "$ERRORFILE" ] && [ ! -L "$ERRORFILE" ]; then
                printf '%s\\n' "$1" > "$ERRORFILE" 2>/dev/null || true
                /bin/chmod 600 "$ERRORFILE" 2>/dev/null || true
            fi
        }

        cleanup_self_script() {
            if [ -n "$SCRIPT_SELF" ] && [ ! -L "$SCRIPT_SELF" ]; then
                /bin/rm -f "$SCRIPT_SELF" 2>/dev/null || true
            fi
        }

        run_swap() {
            log_msg "Starting atomic swap for PID=$PID target=$APP"

            WAIT_COUNT=0
            while kill -0 "$PID" 2>/dev/null; do
                if [ "$WAIT_COUNT" -ge 300 ]; then
                    break
                fi
                /bin/sleep 0.1
                WAIT_COUNT=$((WAIT_COUNT + 1))
            done

            if kill -0 "$PID" 2>/dev/null; then
                log_msg "Timed out after 30s waiting for PID=$PID to exit; preserving staged update and aborting"
                cleanup_self_script
                exit 1
            fi

            if [ -L "$APP" ] || [ -L "$STAGED" ] || [ -L "$BACKUP" ]; then
                recover_and_fail "Refused symbolic link at target, staged, or backup app path"
            fi

            if [ ! -d "$STAGED" ] || [ -L "$STAGED" ]; then
                recover_and_fail "Staged app bundle is missing or invalid before swap"
            fi

            if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
                /bin/rm -rf "$BACKUP" 2>/dev/null || true
            fi
            if [ -e "$BACKUP" ] || [ -L "$BACKUP" ]; then
                recover_and_fail "Failed clearing existing backup path before swap"
            fi

            if [ -e "$APP" ]; then
                if ! mv "$APP" "$BACKUP"; then
                    recover_and_fail "Failed moving current app to backup path"
                fi
            fi

            if ! mv "$STAGED" "$APP"; then
                if [ -e "$BACKUP" ]; then
                    /bin/rm -rf "$APP" 2>/dev/null || true
                    mv "$BACKUP" "$APP" 2>/dev/null || true
                    /usr/bin/touch "$APP" 2>/dev/null || true
                fi
                recover_and_fail "Failed moving staged app into target location; restored previous version"
            fi

            /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
            /usr/bin/touch "$APP" 2>/dev/null || true
        \(launchAndVerifyBlock)
            /bin/rm -rf "$BACKUP" 2>/dev/null || true
            if [ -n "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
                /bin/rm -rf "$WORKDIR" 2>/dev/null || true
            fi
            cleanup_self_script
            log_msg "Atomic swap completed successfully"
            exit 0
        }

        recover_and_fail() {
            REASON="$1"
            log_msg "ERROR: $REASON"
            if [ ! -d "$APP" ] && [ -d "$BACKUP" ] && [ ! -L "$BACKUP" ]; then
                mv "$BACKUP" "$APP" 2>/dev/null || true
                /usr/bin/touch "$APP" 2>/dev/null || true
            fi
            write_error_marker "$REASON"
        \(recoveryRelaunchBlock)
            if [ -n "$WORKDIR" ] && [ ! -L "$WORKDIR" ]; then
                /bin/rm -rf "$WORKDIR" 2>/dev/null || true
            fi
            cleanup_self_script
            exit 1
        }

        run_swap
        """
    }

    // MARK: - Private Subprocess & File Helpers

    private static func isAllowedGitHubAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased()
        else {
            return false
        }
        return allowedGitHubHosts.contains(host)
    }

    private static func routeDescription(_ route: HTTPProxyRoute) -> String {
        switch route {
        case .direct:
            return "direct"
        case .systemProxy:
            return "system-proxy"
        case .appProxy(let config, let transport):
            let port = transport == .httpConnect ? config.effectiveHttpsPort : config.effectiveSocksPort
            return "app-proxy(\(transport.rawValue) \(config.normalizedHost):\(port))"
        }
    }

    private static func mountDMGReadOnly(at dmgURL: URL) async throws -> URL {
        try Task.checkCancellation()
        let dmgPath = dmgURL.path
        // Run `hdiutil attach` detached from parent task cancellation so a late cancellation cannot
        // leave a mounted volume orphaned; immediately detach if cancelled upon return.
        let result = await Task.detached(priority: .userInitiated) {
            await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgPath],
                timeout: .seconds(60)
            )
        }.value

        if result.exitCode == 0, let mountPoint = parseMountPoint(fromHdiutilPlist: result.stdout) {
            if Task.isCancelled {
                await detachDMG(at: mountPoint)
                throw CancellationError()
            }
            return mountPoint
        }

        if Task.isCancelled {
            throw CancellationError()
        }

        guard result.exitCode == 0 else {
            let detail = result.timedOut ? "hdiutil attach timed out" : (result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            AppLogCenter.shared.error(category: .app, source: logSource, "DMG mount failed: \(detail)")
            throw GitHubReleaseUpdaterError.dmgMountFailed(detail)
        }
        throw GitHubReleaseUpdaterError.dmgMountFailed("Could not parse mount point from hdiutil plist")
    }

    private static func detachDMG(at mountPoint: URL) async {
        let path = mountPoint.path
        let output = await Task.detached(priority: .utility) {
            await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
                arguments: ["detach", "-force", path],
                timeout: .seconds(30)
            )
        }.value

        if output.exitCode != 0 {
            logger.warning("hdiutil detach failed for \(path, privacy: .private): \(output.stderr, privacy: .private)")
        }
    }

    private static func locateAppBundle(in mountPoint: URL) throws -> URL {
        let preferred = mountPoint.appendingPathComponent("Himalaya.app", isDirectory: true)
        if isNonSymlinkDirectory(at: preferred) {
            return preferred
        }

        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: mountPoint,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            )
        } catch {
            throw GitHubReleaseUpdaterError.appNotFoundInDMG(error.localizedDescription)
        }

        if let app = contents.first(where: {
            $0.pathExtension.lowercased() == "app" && isNonSymlinkDirectory(at: $0)
        }) {
            return app
        }

        throw GitHubReleaseUpdaterError.appNotFoundInDMG("No valid Himalaya.app bundle in mounted volume")
    }

    private static func isNonSymlinkDirectory(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private struct SigningIdentityMetadata: Sendable, Equatable {
        let bundleIdentifier: String?
        let teamIdentifier: String?
        let signingAuthority: String?
        let isAdHoc: Bool

        static let empty = SigningIdentityMetadata(
            bundleIdentifier: nil,
            teamIdentifier: nil,
            signingAuthority: nil,
            isAdHoc: false
        )
    }

    private static func extractLeafAuthorityName(from certificates: [SecCertificate]) -> String? {
        guard let leaf = certificates.first else { return nil }
        var commonNameCF: CFString?
        if SecCertificateCopyCommonName(leaf, &commonNameCF) == errSecSuccess,
           let name = normalizedIdentifier(commonNameCF as String?)
        {
            return name
        }
        if let summary = SecCertificateCopySubjectSummary(leaf) as String?,
           let normalized = normalizedIdentifier(summary)
        {
            return normalized
        }
        return nil
    }

    private static func extractSigningMetadata(
        from staticCode: SecStaticCode,
        standardizedURL: URL?,
        failClosedOnInspectFailure: Bool
    ) throws -> SigningIdentityMetadata {
        let label = standardizedURL?.lastPathComponent ?? "current process"
        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess,
              let info = infoCF as? [String: Any]
        else {
            let detail = "SecCodeCopySigningInformation failed (OSStatus \(infoStatus)) for \(label)"
            if failClosedOnInspectFailure {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
            }
            logger.debug("\(detail, privacy: .public)")
            return .empty
        }

        let sealedIdentifier = normalizedIdentifier(info[kSecCodeInfoIdentifier as String] as? String)
        let teamIdentifier = normalizedTeamIdentifier(info[kSecCodeInfoTeamIdentifier as String] as? String)
        let rawFlags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        let isAdHoc = (rawFlags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        let isLinkerSigned = (rawFlags & SecCodeSignatureFlags.linkerSigned.rawValue) != 0
        let certificates = info[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? []
        let signingAuthority = extractLeafAuthorityName(from: certificates)

        guard let standardizedURL else {
            return SigningIdentityMetadata(
                bundleIdentifier: sealedIdentifier,
                teamIdentifier: teamIdentifier,
                signingAuthority: signingAuthority,
                isAdHoc: isAdHoc
            )
        }

        let plistBundleIdentifier = try readBundleIdentifierFromInfoPlist(of: standardizedURL)

        if standardizedURL.pathExtension.lowercased() == "app" {
            if isLinkerSigned {
                let detail = "App bundle only carries a linker-generated signature (not bundle-signed): \(label)"
                if failClosedOnInspectFailure {
                    throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
                }
                logger.debug("\(detail, privacy: .public)")
                return .empty
            }
            guard let sealedIdentifier else {
                if failClosedOnInspectFailure {
                    throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                        "Missing sealed Identifier in code signature metadata for \(label)"
                    )
                }
                return SigningIdentityMetadata(
                    bundleIdentifier: plistBundleIdentifier,
                    teamIdentifier: teamIdentifier,
                    signingAuthority: signingAuthority,
                    isAdHoc: isAdHoc
                )
            }
            guard let plistBundleIdentifier else {
                if failClosedOnInspectFailure {
                    throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                        "Missing CFBundleIdentifier in Info.plist for \(label)"
                    )
                }
                return SigningIdentityMetadata(
                    bundleIdentifier: sealedIdentifier,
                    teamIdentifier: teamIdentifier,
                    signingAuthority: signingAuthority,
                    isAdHoc: isAdHoc
                )
            }
            guard sealedIdentifier == plistBundleIdentifier else {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                    "Sealed codesign Identifier (\(sealedIdentifier)) does not match Info.plist CFBundleIdentifier (\(plistBundleIdentifier))"
                )
            }
            return SigningIdentityMetadata(
                bundleIdentifier: sealedIdentifier,
                teamIdentifier: teamIdentifier,
                signingAuthority: signingAuthority,
                isAdHoc: isAdHoc
            )
        }

        if sealedIdentifier == nil && failClosedOnInspectFailure {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Code object is not signed: \(label)"
            )
        }
        if let sealedIdentifier, let plistBundleIdentifier, sealedIdentifier != plistBundleIdentifier {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Sealed codesign Identifier (\(sealedIdentifier)) does not match Info.plist CFBundleIdentifier (\(plistBundleIdentifier))"
            )
        }
        return SigningIdentityMetadata(
            bundleIdentifier: sealedIdentifier ?? plistBundleIdentifier,
            teamIdentifier: teamIdentifier,
            signingAuthority: signingAuthority,
            isAdHoc: isAdHoc
        )
    }

    private static func extractCurrentProcessSigningMetadata() -> SigningIdentityMetadata? {
        var selfCode: SecCode?
        let copyStatus = SecCodeCopySelf(SecCSFlags(), &selfCode)
        guard copyStatus == errSecSuccess, let selfCode else {
            return nil
        }

        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(selfCode, SecCSFlags(), &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return nil
        }

        guard let metadata = try? extractSigningMetadata(
            from: staticCode,
            standardizedURL: nil,
            failClosedOnInspectFailure: false
        ),
              metadata.bundleIdentifier != nil
        else {
            return nil
        }
        return metadata
    }

    private static func readBundleIdentifierFromInfoPlist(of bundleURL: URL) throws -> String? {
        let infoPlistURL = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Info.plist", isDirectory: false)
        guard FileManager.default.fileExists(atPath: infoPlistURL.path) else {
            return nil
        }
        let data: Data
        do {
            data = try AtomicFileStore.readData(at: infoPlistURL)
        } catch {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Unable to read Info.plist for \(bundleURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
        let parsedPlist: Any
        do {
            parsedPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Malformed Info.plist for \(bundleURL.lastPathComponent): \(error.localizedDescription)"
            )
        }
        guard let plist = parsedPlist as? [String: Any] else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Malformed Info.plist root dictionary for \(bundleURL.lastPathComponent)"
            )
        }
        return normalizedIdentifier(plist["CFBundleIdentifier"] as? String)
    }

    private static func resolveMissingBundleSigningMetadata(
        standardizedURL: URL,
        failClosedOnInspectFailure: Bool
    ) throws -> SigningIdentityMetadata {
        if standardizedURL == Bundle.main.bundleURL.standardizedFileURL,
           let selfMetadata = extractCurrentProcessSigningMetadata()
        {
            return selfMetadata
        }
        if failClosedOnInspectFailure {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "Bundle not found for signing inspection: \(standardizedURL.lastPathComponent)"
            )
        }
        return .empty
    }

    private static func extractSigningMetadataInProcess(
        of bundleURL: URL,
        failClosedOnInspectFailure: Bool
    ) throws -> SigningIdentityMetadata {
        let standardizedURL = bundleURL.standardizedFileURL
        guard FileManager.default.fileExists(atPath: standardizedURL.path) else {
            return try resolveMissingBundleSigningMetadata(
                standardizedURL: standardizedURL,
                failClosedOnInspectFailure: failClosedOnInspectFailure
            )
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(
            standardizedURL as CFURL,
            SecCSFlags(),
            &staticCode
        )
        guard createStatus == errSecSuccess, let staticCode else {
            let detail = "SecStaticCodeCreateWithPath failed (OSStatus \(createStatus)) for \(standardizedURL.lastPathComponent)"
            if failClosedOnInspectFailure {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
            }
            logger.debug("\(detail, privacy: .public)")
            return .empty
        }

        return try extractSigningMetadata(
            from: staticCode,
            standardizedURL: standardizedURL,
            failClosedOnInspectFailure: failClosedOnInspectFailure
        )
    }

    private static func createAndValidateStaticCodeInProcess(
        at appURL: URL,
        noNetworkAccess: Bool
    ) throws -> SecStaticCode {
        let standardizedURL = appURL.standardizedFileURL
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(
            standardizedURL as CFURL,
            SecCSFlags(),
            &staticCode
        )
        guard createStatus == errSecSuccess, let staticCode else {
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(
                "SecStaticCodeCreateWithPath failed (OSStatus \(createStatus)) for \(standardizedURL.lastPathComponent)"
            )
        }

        var rawFlags: UInt32 = kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate
        if noNetworkAccess {
            rawFlags |= SecCSFlags.noNetworkAccess.rawValue
        }
        var cfError: Unmanaged<CFError>?
        let validStatus = SecStaticCodeCheckValidityWithErrors(
            staticCode,
            SecCSFlags(rawValue: rawFlags),
            nil,
            &cfError
        )
        guard validStatus == errSecSuccess else {
            let detail: String
            if let error = cfError?.takeRetainedValue() {
                detail = "SecStaticCodeCheckValidity failed (OSStatus \(validStatus)): \(error.localizedDescription)"
            } else {
                detail = "SecStaticCodeCheckValidity failed (OSStatus \(validStatus))"
            }
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
        }

        return staticCode
    }

    private static func normalizedIdentifier(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private static func normalizedTeamIdentifier(_ raw: String?) -> String? {
        guard let trimmed = normalizedIdentifier(raw),
              trimmed.lowercased() != "not set"
        else {
            return nil
        }
        return trimmed
    }

    private static func verifyCodeSignature(
        of appURL: URL,
        currentBundleURL: URL
    ) async throws {
        let result = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", appURL.path],
            timeout: .seconds(60)
        )
        guard result.exitCode == 0 else {
            let detail = result.timedOut ? "codesign verify timed out" : (result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            AppLogCenter.shared.error(category: .app, source: logSource, "Code signature verification failed: \(detail)")
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
        }

        let standardizedCurrentURL = currentBundleURL.standardizedFileURL
        let standardizedCandidateURL = appURL.standardizedFileURL
        let (currentMetadata, candidateMetadata) = try await Task.detached(priority: .userInitiated) {
            let current = try extractSigningMetadataInProcess(
                of: standardizedCurrentURL,
                failClosedOnInspectFailure: true
            )
            let candidate = try extractSigningMetadataInProcess(
                of: standardizedCandidateURL,
                failClosedOnInspectFailure: true
            )
            return (current, candidate)
        }.value

        do {
            try validateUpdateSigningIdentity(
                currentBundleIdentifier: currentMetadata.bundleIdentifier,
                candidateBundleIdentifier: candidateMetadata.bundleIdentifier,
                currentTeamIdentifier: currentMetadata.teamIdentifier,
                candidateTeamIdentifier: candidateMetadata.teamIdentifier,
                currentSigningAuthority: currentMetadata.signingAuthority,
                candidateSigningAuthority: candidateMetadata.signingAuthority,
                currentIsAdHoc: currentMetadata.isAdHoc,
                candidateIsAdHoc: candidateMetadata.isAdHoc
            )
        } catch let error as GitHubReleaseUpdaterError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Update signing identity verification failed: \(error.localizedDescription)"
            )
            throw error
        }
    }

    /// Synchronously validates `appURL`'s strict deep code signature and signing-origin parity
    /// against `currentBundleURL` in-process using macOS `Security.framework` (zero subprocess
    /// spawns), enforcing a hard wall-clock ceiling of `syncCodeSignatureVerificationTimeoutSeconds`
    /// (`<= 3.0s`) and failing closed on timeout or any integrity/identity mismatch.
    public static func verifyCodeSignatureSync(
        of appURL: URL,
        currentBundleURL: URL
    ) throws {
        let boundedTimeout = syncCodeSignatureVerificationTimeoutSeconds
        let standardizedAppURL = appURL.standardizedFileURL
        let standardizedCurrentURL = currentBundleURL.standardizedFileURL

        let resultBox = OSAllocatedUnfairLock<Result<Void, any Error>?>(initialState: nil)
        let doneSemaphore = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome: Result<Void, any Error>
            do {
                let candidateStaticCode = try createAndValidateStaticCodeInProcess(
                    at: standardizedAppURL,
                    noNetworkAccess: true
                )
                let currentMetadata = try extractSigningMetadataInProcess(
                    of: standardizedCurrentURL,
                    failClosedOnInspectFailure: true
                )
                let candidateMetadata = try extractSigningMetadata(
                    from: candidateStaticCode,
                    standardizedURL: standardizedAppURL,
                    failClosedOnInspectFailure: true
                )
                try validateUpdateSigningIdentity(
                    currentBundleIdentifier: currentMetadata.bundleIdentifier,
                    candidateBundleIdentifier: candidateMetadata.bundleIdentifier,
                    currentTeamIdentifier: currentMetadata.teamIdentifier,
                    candidateTeamIdentifier: candidateMetadata.teamIdentifier,
                    currentSigningAuthority: currentMetadata.signingAuthority,
                    candidateSigningAuthority: candidateMetadata.signingAuthority,
                    currentIsAdHoc: currentMetadata.isAdHoc,
                    candidateIsAdHoc: candidateMetadata.isAdHoc
                )
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            resultBox.withLock { $0 = outcome }
            doneSemaphore.signal()
        }

        let waitResult = doneSemaphore.wait(timeout: .now() + boundedTimeout)
        guard waitResult == .success, let outcome = resultBox.withLock({ $0 }) else {
            let detail = String(
                format: "Sync code signature verification timed out after %.1fs",
                boundedTimeout
            )
            AppLogCenter.shared.error(category: .app, source: logSource, detail)
            throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
        }

        do {
            try outcome.get()
        } catch let error as GitHubReleaseUpdaterError {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Sync code signature verification failed: \(error.localizedDescription)"
            )
            throw error
        }
    }

    private static func stageAppBundle(from sourceAppURL: URL, to stagedAppURL: URL) async throws {
        let dittoResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/ditto"),
            arguments: [sourceAppURL.path, stagedAppURL.path],
            timeout: .seconds(120)
        )
        guard dittoResult.exitCode == 0 else {
            let detail = dittoResult.timedOut ? "ditto timed out" : (dittoResult.stderr.isEmpty ? "exit \(dittoResult.exitCode)" : dittoResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            AppLogCenter.shared.error(category: .app, source: logSource, "App staging failed: \(detail)")
            throw GitHubReleaseUpdaterError.appStagingFailed(detail)
        }

        let xattrResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xattr"),
            arguments: ["-dr", "com.apple.quarantine", stagedAppURL.path],
            timeout: .seconds(30)
        )
        if xattrResult.exitCode != 0 {
            logger.debug("xattr quarantine clear exited \(xattrResult.exitCode): \(xattrResult.stderr, privacy: .public)")
        }

        let gktoolPath = "/usr/bin/gktool"
        if FileManager.default.isExecutableFile(atPath: gktoolPath) {
            let gktoolResult = await AsyncProcessRunner.run(
                executable: URL(fileURLWithPath: gktoolPath),
                arguments: ["scan", stagedAppURL.path],
                timeout: .seconds(15)
            )
            if gktoolResult.exitCode == 0 {
                logger.debug("gktool scan pre-warmed Gatekeeper for \(stagedAppURL.lastPathComponent, privacy: .public)")
            } else {
                let detail = gktoolResult.timedOut
                    ? "timed out"
                    : gktoolResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                logger.debug("gktool scan exited \(gktoolResult.exitCode): \(detail, privacy: .public)")
            }
        }
    }

    private static func launchDetachedShellScript(
        at scriptURL: URL,
        logFileURL: URL? = nil
    ) throws {
        let fm = FileManager.default
        let resolvedLogPath: String
        if let logFileURL {
            let standardizedLogURL = logFileURL.standardizedFileURL
            try AtomicFileStore.rejectIfSymlink(at: standardizedLogURL)
            let logDir = standardizedLogURL.deletingLastPathComponent()
            try fm.createDirectory(
                at: logDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try AtomicFileStore.rejectIfSymlink(at: logDir)
            try AtomicFileStore.rejectIfSymlink(at: standardizedLogURL)

            // Pre-create/truncate with strict 0600 permissions before spawning so umask cannot weaken it.
            let preFD = Darwin.open(
                standardizedLogURL.path,
                O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW,
                0o600
            )
            guard preFD >= 0 else {
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                    "Failed preparing swap log file (errno \(errno))"
                )
            }
            let chmodStatus = Darwin.fchmod(preFD, 0o600)
            let chmodErrno = errno
            _ = Darwin.close(preFD)
            guard chmodStatus == 0 else {
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                    "Failed setting permissions on swap log file (errno \(chmodErrno))"
                )
            }
            resolvedLogPath = standardizedLogURL.path
        } else {
            resolvedLogPath = "/dev/null"
        }

        var attr: posix_spawnattr_t?
        let attrInitStatus = posix_spawnattr_init(&attr)
        guard attrInitStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawnattr_init failed (\(attrInitStatus))")
        }
        defer { _ = posix_spawnattr_destroy(&attr) }

        let flagsStatus = posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        guard flagsStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                "posix_spawnattr_setflags(SETSID|CLOEXEC_DEFAULT) failed (\(flagsStatus))"
            )
        }

        var fileActions: posix_spawn_file_actions_t?
        let actionsInitStatus = posix_spawn_file_actions_init(&fileActions)
        guard actionsInitStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawn_file_actions_init failed (\(actionsInitStatus))")
        }
        defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

        let stdinStatus = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        guard stdinStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawn stdin redirect failed (\(stdinStatus))")
        }

        let logOpenFlags: Int32 = (logFileURL != nil)
            ? (O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW)
            : O_WRONLY
        let logMode: mode_t = (logFileURL != nil) ? 0o600 : 0
        let stdoutStatus = posix_spawn_file_actions_addopen(
            &fileActions,
            STDOUT_FILENO,
            resolvedLogPath,
            logOpenFlags,
            logMode
        )
        guard stdoutStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawn stdout redirect failed (\(stdoutStatus))")
        }

        let stderrStatus = posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        guard stderrStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed("posix_spawn stderr redirect failed (\(stderrStatus))")
        }

        // Minimal clean environment to prevent DYLD_* or caller PATH injection.
        let shellArg = strdup("/bin/sh")
        let scriptArg = strdup(scriptURL.path)
        let pathEnv = strdup("PATH=/usr/bin:/bin")
        var argv: [UnsafeMutablePointer<CChar>?] = [shellArg, scriptArg, nil]
        var envp: [UnsafeMutablePointer<CChar>?] = [pathEnv, nil]
        defer {
            for ptr in argv where ptr != nil { free(ptr) }
            for ptr in envp where ptr != nil { free(ptr) }
        }
        guard shellArg != nil, scriptArg != nil, pathEnv != nil else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                "Failed allocating posix_spawn argument/environment strings (strdup returned nil)"
            )
        }

        var childPID: pid_t = 0
        let spawnStatus = Darwin.posix_spawn(
            &childPID,
            "/bin/sh",
            &fileActions,
            &attr,
            &argv,
            &envp
        )
        guard spawnStatus == 0 else {
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(
                "posix_spawn failed with errno \(spawnStatus)"
            )
        }
    }

    private static func preserveVerifiedDMG(
        from dmgFileURL: URL,
        filename: String,
        stagedAppURL: URL?,
        preserveWorkDir: inout Bool
    ) throws -> URL {
        let fm = FileManager.default
        let downloadsDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        if fm.isWritableFile(atPath: downloadsDir.path) {
            let destination = downloadsDir.appendingPathComponent(filename, isDirectory: false)
            do {
                try AtomicFileStore.rejectIfSymlink(at: destination)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: dmgFileURL, to: destination)
                return destination
            } catch {
                logger.warning("Could not move verified DMG to Downloads: \(error.localizedDescription, privacy: .private)")
            }
        }

        if let stagedAppURL {
            removeItemIfExists(at: stagedAppURL, label: "staged app directory")
        }
        preserveWorkDir = true
        return dmgFileURL
    }

    private static func pruneSupersededStagedBundles(
        in stagingRootURL: URL,
        bundlesRootURL: URL,
        activeVersionDirName: String
    ) {
        let fm = FileManager.default
        if fm.fileExists(atPath: bundlesRootURL.path) {
            do {
                let entries = try fm.contentsOfDirectory(
                    at: bundlesRootURL,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for entry in entries where entry.lastPathComponent != activeVersionDirName {
                    removeItemIfExists(at: entry, label: "superseded staged bundle directory")
                }
            } catch {
                logger.warning(
                    "Failed enumerating staged bundles for cleanup: \(error.localizedDescription, privacy: .private)"
                )
            }
        }

        // Remove legacy unversioned `stagingRootURL/Himalaya.app` if migrating from an older staging layout.
        let legacyAppURL = stagingRootURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        removeItemIfExists(at: legacyAppURL, label: "legacy staged app bundle")
    }

    private static func sanitizedPathComponent(_ raw: String, fallback: String) -> String {
        let mapped = raw.unicodeScalars.map { scalar -> Character in
            if (scalar >= "0" && scalar <= "9")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || scalar == "." || scalar == "_" || scalar == "-"
            {
                return Character(scalar)
            }
            return "_"
        }
        let candidate = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !candidate.isEmpty, candidate != ".", candidate != ".." else {
            return fallback
        }
        return candidate
    }

    private static func isValidSHA256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9")
                || (scalar >= "a" && scalar <= "f")
                || (scalar >= "A" && scalar <= "F")
        }
    }

    private static func sanitizedFilename(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, base != ".", base != ".." else {
            return fallback
        }
        return base
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func removeItemIfExists(at url: URL, label: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            logger.warning("Failed removing \(label, privacy: .public) at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
        }
    }
}
