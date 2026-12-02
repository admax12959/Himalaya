import CryptoKit
import Darwin
public import Foundation
public import HimalayaCore
import os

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
    public static let maxDownloadBytes: Int64 = 256 * 1024 * 1024
    public static let maxAPIResponseBytes: Int64 = 2 * 1024 * 1024
    public static let maxChecksumBytes: Int64 = 1 * 1024 * 1024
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
        let assets: [GitHubReleaseAssetDTO]
    }

    /// Parses a GitHub Releases API JSON payload and selects the best matching DMG and `.sha256` asset
    /// for `architecture` (`arm64` / `x86_64`).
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

        let normalizedArch = architecture.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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

        return GitHubReleaseInfo(
            tagName: dto.tag_name,
            version: version,
            title: title,
            notes: dto.body ?? "",
            htmlURL: htmlURL,
            dmgAsset: dmgAsset,
            sha256Asset: sha256Asset,
            publishedAt: dto.published_at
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

    public static func checkForUpdate(
        currentVersionString: String,
        repository: String = defaultRepository,
        proxyConfig: ProxyConfig? = nil
    ) async throws -> AppUpdateCheckResult {
        let route: HTTPProxyRoute = proxyConfig.map { .appProxy($0, transport: .socks5) } ?? .direct
        return try await checkForUpdate(
            currentVersionString: currentVersionString,
            repository: repository,
            route: route
        )
    }

    public static func checkForUpdate(
        currentVersionString: String,
        repository: String = defaultRepository,
        route: HTTPProxyRoute
    ) async throws -> AppUpdateCheckResult {
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            throw GitHubReleaseUpdaterError.invalidVersion(currentVersionString)
        }

        let normalizedRepo = try validateRepository(repository)
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepo)/releases/latest") else {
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

        guard (200...299).contains(response.statusCode) else {
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        let release = try parseLatestRelease(from: response.data, architecture: currentArchitecture)
        if release.version > currentVersion {
            return .available(release)
        } else {
            return .upToDate(current: currentVersion, latestTag: release.tagName)
        }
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
    /// and stages a verified `Himalaya.app` bundle + critical-file SHA-256 manifest under `stagingRootURL`.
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

        let workDir = stagingRootURL.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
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
        onStage(.downloading, 0.0)
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Downloading \(release.tagName) (\(safeDMGName)) via \(routeDescription(route))"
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
                maxBytes: maxDownloadBytes
            ) { progress in
                onStage(.downloading, progress)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPClientError {
            switch error {
            case .responseTooLarge(let limit):
                throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: limit)
            case .insecureURL(let url):
                throw GitHubReleaseUpdaterError.insecureDownloadURL(url)
            default:
                throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
            }
        }
        onStage(.downloading, 1.0)

        // Stage 2: Fail-closed SHA-256 checksum verification (reusing single-pass digest)
        onStage(.verifyingChecksum, 0.0)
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
            throw GitHubReleaseUpdaterError.networkFailed("Checksum download HTTP \(checksumResponse.statusCode)")
        }
        guard let checksumText = String(data: checksumResponse.data, encoding: .utf8) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file is not valid UTF-8")
        }
        guard verifySHA256Digest(
            actualHex: downloadResult.sha256Hex,
            checksumFileText: checksumText,
            expectedFilename: release.dmgAsset.name
        ) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Digest mismatch for \(release.dmgAsset.name)")
        }
        AppLogCenter.shared.info(category: .app, source: logSource, "SHA-256 verified for \(safeDMGName)")
        onStage(.verifyingChecksum, 1.0)

        // Stage 3: Mount DMG read-only (-nobrowse -readonly -plist)
        onStage(.mountingDMG, 0.0)
        AppLogCenter.shared.info(category: .app, source: logSource, "Mounting disk image \(safeDMGName)")
        let mountPoint = try await mountDMGReadOnly(at: dmgFileURL)
        onStage(.mountingDMG, 1.0)

        let stagedBundleInWorkDir = workDir.appendingPathComponent("Himalaya.app", isDirectory: true)
        do {
            // Stage 4: Locate Himalaya.app and verify strict code signature + signing identity
            onStage(.verifyingSignature, 0.0)
            let mountedAppURL = try locateAppBundle(in: mountPoint)
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Verifying code signature of \(mountedAppURL.lastPathComponent)"
            )
            try await verifyCodeSignature(of: mountedAppURL, currentBundleURL: standardizedBundleURL)
            onStage(.verifyingSignature, 1.0)

            // Stage 5: Stage via ditto and strip quarantine attribute
            onStage(.stagingApp, 0.0)
            try await stageAppBundle(from: mountedAppURL, to: stagedBundleInWorkDir)
            onStage(.stagingApp, 1.0)
        } catch {
            await detachDMG(at: mountPoint)
            throw error
        }

        await detachDMG(at: mountPoint)

        // Non-writable / dev / /Volumes fallback (manual trigger only; automatic returned earlier)
        if !canSwapInPlace {
            let installerURL = try preserveVerifiedDMG(
                from: dmgFileURL,
                filename: safeDMGName,
                stagedAppURL: stagedBundleInWorkDir,
                preserveWorkDir: &preserveWorkDir
            )
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Prepared verified installer DMG at \(installerURL.path)"
            )
            return .openedInstaller(dmgURL: installerURL)
        }

        // Compute critical-file SHA-256 manifest to defeat TOCTOU tampering between staging and apply.
        let criticalHashes = try computeBundleIntegrityManifest(at: stagedBundleInWorkDir)
        let manifest = StagedUpdateManifest(
            release: release,
            dmgSHA256: downloadResult.sha256Hex,
            stagedAppRelativePath: "Himalaya.app",
            criticalFileHashes: criticalHashes
        )

        // Atomically promote verified app bundle into `stagingRootURL/Himalaya.app` and persist manifest.
        let finalAppURL = stagingRootURL.appendingPathComponent("Himalaya.app", isDirectory: true)
        let manifestURL = stagingRootURL.appendingPathComponent("staged-manifest.json", isDirectory: false)
        try AtomicFileStore.rejectIfSymlink(at: finalAppURL)
        try AtomicFileStore.rejectIfSymlink(at: manifestURL)

        if fm.fileExists(atPath: finalAppURL.path) {
            _ = try fm.replaceItemAt(
                finalAppURL,
                withItemAt: stagedBundleInWorkDir,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
        } else {
            try fm.moveItem(at: stagedBundleInWorkDir, to: finalAppURL)
        }
        try AtomicFileStore.writeJSON(manifest, to: manifestURL, permissions: 0o600)

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Staged verified update \(release.tagName) with \(criticalHashes.count) hashed critical files"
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
    /// Zero background shell scripts, zero race with immediate relaunch, zero power-off bricking.
    /// Returns `true` if replacement completed atomically, or `false` if skipped (e.g. cross-volume or non-writable).
    @discardableResult
    public static func applyStagedUpdateSyncOnQuit(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL
    ) -> Bool {
        let targetAppURL = currentBundleURL.standardizedFileURL
        guard canPerformInPlaceSwap(for: targetAppURL) else {
            return false
        }
        guard isSameVolume(stagedAppURL, targetAppURL.deletingLastPathComponent()) else {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Skipped sync-on-quit swap: staged bundle and target app reside on different volumes"
            )
            return false
        }

        do {
            try AtomicFileStore.rejectIfSymlink(at: stagedAppURL)
            try AtomicFileStore.rejectIfSymlink(at: targetAppURL)
            try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: stagedAppURL)

            let fm = FileManager.default
            _ = try fm.replaceItemAt(
                targetAppURL,
                withItemAt: stagedAppURL,
                backupItemName: nil,
                options: [.usingNewMetadataOnly]
            )
            removeItemIfExists(at: stagingRootURL, label: "consumed update staging directory")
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
    /// rollback-safe atomic swap + relaunch script.
    public static func scheduleStagedRelaunchSwap(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        stagingRootURL: URL,
        currentBundleURL: URL
    ) async throws -> URL {
        let targetAppURL = currentBundleURL.standardizedFileURL
        guard canPerformInPlaceSwap(for: targetAppURL) else {
            throw GitHubReleaseUpdaterError.appStagingFailed("Target application bundle is not writable for in-place swap")
        }

        try AtomicFileStore.rejectIfSymlink(at: targetAppURL)
        let backupURL = URL(fileURLWithPath: targetAppURL.path + ".himalaya-backup", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: backupURL)
        try await verifyStagedBundleBeforeApply(
            manifest: manifest,
            stagedAppURL: stagedAppURL,
            currentBundleURL: targetAppURL
        )

        // Ensure the final `mv "$STAGED" "$APP"` operates strictly within the same APFS volume
        // so it executes as an atomic rename instead of a cross-volume copy.
        let fm = FileManager.default
        let swapWorkDir: URL
        let swapStagedAppURL: URL
        var crossVolumeTempDir: URL?
        var swapLaunched = false
        defer {
            if !swapLaunched, let crossVolumeTempDir {
                removeItemIfExists(at: crossVolumeTempDir, label: "aborted cross-volume swap directory")
            }
        }

        if isSameVolume(stagedAppURL, targetAppURL.deletingLastPathComponent()) {
            swapWorkDir = stagingRootURL
            swapStagedAppURL = stagedAppURL
        } else {
            let sameVolDir = targetAppURL
                .deletingLastPathComponent()
                .appendingPathComponent(".himalaya-swap-\(UUID().uuidString)", isDirectory: true)
            try AtomicFileStore.rejectIfSymlink(at: sameVolDir)
            try fm.createDirectory(at: sameVolDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            crossVolumeTempDir = sameVolDir
            let sameVolApp = sameVolDir.appendingPathComponent("Himalaya.app", isDirectory: true)
            try await stageAppBundle(from: stagedAppURL, to: sameVolApp)
            try verifyBundleIntegrityManifest(manifest.criticalFileHashes, at: sameVolApp)
            swapWorkDir = sameVolDir
            swapStagedAppURL = sameVolApp
        }

        let scriptText = buildSwapScript(
            pid: ProcessInfo.processInfo.processIdentifier,
            targetAppURL: targetAppURL,
            stagedAppURL: swapStagedAppURL,
            workDirURL: swapWorkDir,
            relaunch: true
        )
        let scriptURL = swapWorkDir.appendingPathComponent("himalaya-swap.sh", isDirectory: false)
        do {
            try AtomicFileStore.writeAtomically(Data(scriptText.utf8), to: scriptURL, permissions: 0o700)
            try launchDetachedShellScript(at: scriptURL)
            swapLaunched = true
        } catch {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Failed launching atomic swap script: \(error.localizedDescription)"
            )
            throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
        }

        if crossVolumeTempDir != nil {
            removeItemIfExists(at: stagingRootURL, label: "consumed cross-volume staging directory")
        }

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Scheduled atomic relaunch swap for \(targetAppURL.lastPathComponent) (\(manifest.release.tagName))"
        )
        return targetAppURL
    }

    // MARK: - Integrity Verification Helpers (Public & Testable)

    /// Computes lowercase hex SHA-256 digest of a file using bounded chunked streaming.
    public static func sha256Hex(ofFileAt fileURL: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                "Unable to open file for hashing: \(error.localizedDescription)"
            )
        }
        defer {
            do {
                try handle.close()
            } catch {
                logger.debug("Failed closing hash file handle: \(error.localizedDescription, privacy: .public)")
            }
        }

        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: streamChunkSize)
            } catch {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Unable to read file during hashing: \(error.localizedDescription)"
                )
            }
            guard let data = chunk, !data.isEmpty else { break }
            hasher.update(data: data)
        }

        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a deterministic SHA-256 manifest covering `Info.plist`, `_CodeSignature/CodeResources`,
    /// all binaries in `Contents/MacOS`, and executable/dylib files in `Contents/Resources` & `Contents/Frameworks`.
    public static func computeBundleIntegrityManifest(at appURL: URL) throws -> [String: String] {
        let standardizedApp = appURL.standardizedFileURL
        try AtomicFileStore.rejectIfSymlink(at: standardizedApp)

        let fm = FileManager.default
        let contentsURL = standardizedApp.appendingPathComponent("Contents", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: contentsURL)
        guard isNonSymlinkDirectory(at: contentsURL) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents directory")
        }

        var hashes: [String: String] = [:]

        func hashSingleFile(relativePath: String, required: Bool) throws {
            let url = standardizedApp.appendingPathComponent(relativePath, isDirectory: false)
            try AtomicFileStore.rejectIfSymlink(at: url)
            if fm.fileExists(atPath: url.path) {
                hashes[relativePath] = try sha256Hex(ofFileAt: url)
            } else if required {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed("Missing required bundle file: \(relativePath)")
            }
        }

        try hashSingleFile(relativePath: "Contents/Info.plist", required: true)
        try hashSingleFile(relativePath: "Contents/_CodeSignature/CodeResources", required: false)

        let macOSDir = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: macOSDir)
        guard isNonSymlinkDirectory(at: macOSDir) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle is missing Contents/MacOS")
        }
        let macOSFiles = try collectRegularFiles(under: macOSDir, relativeTo: standardizedApp)
        guard !macOSFiles.isEmpty else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged app bundle contains no executable in Contents/MacOS")
        }
        for (relPath, fileURL) in macOSFiles {
            hashes[relPath] = try sha256Hex(ofFileAt: fileURL)
        }

        let frameworksDir = contentsURL.appendingPathComponent("Frameworks", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: frameworksDir)
        if isNonSymlinkDirectory(at: frameworksDir) {
            for (relPath, fileURL) in try collectRegularFiles(under: frameworksDir, relativeTo: standardizedApp) {
                hashes[relPath] = try sha256Hex(ofFileAt: fileURL)
            }
        }

        let resourcesDir = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        try AtomicFileStore.rejectIfSymlink(at: resourcesDir)
        if isNonSymlinkDirectory(at: resourcesDir) {
            for (relPath, fileURL) in try collectRegularFiles(under: resourcesDir, relativeTo: standardizedApp) {
                let ext = fileURL.pathExtension.lowercased()
                if ext == "dylib" || ext == "sh" || ext == "so" || fm.isExecutableFile(atPath: fileURL.path) {
                    hashes[relPath] = try sha256Hex(ofFileAt: fileURL)
                }
            }
        }

        return hashes
    }

    /// Recomputes and verifies the critical-file SHA-256 manifest of a staged bundle fail-closed.
    /// Detects both modified bytes AND newly injected executables/dylibs.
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

    private static func collectRegularFiles(
        under directoryURL: URL,
        relativeTo bundleRoot: URL
    ) throws -> [(String, URL)] {
        let fm = FileManager.default
        let rootPrefix = bundleRoot.standardizedFileURL.path + "/"
        var results: [(String, URL)] = []

        // Do NOT pass `.skipsHiddenFiles` so hidden dotfiles/executables/symlinks cannot bypass integrity hashing.
        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return []
        }

        while let item = enumerator.nextObject() as? URL {
            let standardized = item.standardizedFileURL
            let values = try standardized.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true {
                throw GitHubReleaseUpdaterError.checksumVerificationFailed(
                    "Refused unexpected symbolic link inside staged bundle: \(standardized.lastPathComponent)"
                )
            }
            if values.isRegularFile == true {
                if standardized.lastPathComponent == ".DS_Store" {
                    continue
                }
                guard standardized.path.hasPrefix(rootPrefix) else {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed("Staged file path escaped bundle root")
                }
                let relPath = String(standardized.path.dropFirst(rootPrefix.count))
                results.append((relPath, standardized))
            }
        }
        return results.sorted { $0.0 < $1.0 }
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
        candidateTeamIdentifier: String?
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

    /// Returns `true` when `bundleURL` is a writable `.app` bundle outside `/Volumes`,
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

    /// Builds a POSIX `/bin/sh` atomic swap script with symlink guards, rollback, and single-quoted escaping.
    public static func buildSwapScript(
        pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        workDirURL: URL,
        relaunch: Bool = true
    ) -> String {
        let targetPath = targetAppURL.standardizedFileURL.path
        let backupPath = targetPath + ".himalaya-backup"
        let stagedPath = stagedAppURL.standardizedFileURL.path
        let workDirPath = workDirURL.standardizedFileURL.path

        let relaunchBlock = relaunch
            ? "/usr/bin/open -n \"$APP\" >/dev/null 2>&1 || true\n"
            : ""

        return """
        #!/bin/sh
        set -u

        PID=\(pid)
        APP=\(shellSingleQuote(targetPath))
        BACKUP=\(shellSingleQuote(backupPath))
        STAGED=\(shellSingleQuote(stagedPath))
        WORKDIR=\(shellSingleQuote(workDirPath))

        WAIT_COUNT=0
        while kill -0 "$PID" 2>/dev/null; do
            if [ "$WAIT_COUNT" -ge 150 ]; then
                break
            fi
            sleep 0.1
            WAIT_COUNT=$((WAIT_COUNT + 1))
        done

        if kill -0 "$PID" 2>/dev/null; then
            rm -rf "$WORKDIR" 2>/dev/null || true
            exit 1
        fi

        if [ -L "$APP" ] || [ -L "$STAGED" ] || [ -L "$BACKUP" ]; then
            rm -rf "$WORKDIR" 2>/dev/null || true
            exit 1
        fi

        if [ -e "$BACKUP" ]; then
            rm -rf "$BACKUP" 2>/dev/null || true
        fi

        if [ -e "$APP" ]; then
            if ! mv "$APP" "$BACKUP"; then
                rm -rf "$WORKDIR" 2>/dev/null || true
                exit 1
            fi
        fi

        if ! mv "$STAGED" "$APP"; then
            if [ -e "$BACKUP" ]; then
                rm -rf "$APP" 2>/dev/null || true
                mv "$BACKUP" "$APP" 2>/dev/null || true
            fi
            rm -rf "$WORKDIR" 2>/dev/null || true
            exit 1
        fi

        /usr/bin/xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
        /usr/bin/touch "$APP" 2>/dev/null || true
        \(relaunchBlock)
        rm -rf "$BACKUP" "$WORKDIR" 2>/dev/null || true
        exit 0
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
        let result = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/hdiutil"),
            arguments: ["attach", "-nobrowse", "-readonly", "-plist", dmgURL.path],
            timeout: .seconds(60)
        )
        guard result.exitCode == 0 else {
            let detail = result.timedOut ? "hdiutil attach timed out" : (result.stderr.isEmpty ? "exit \(result.exitCode)" : result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            AppLogCenter.shared.error(category: .app, source: logSource, "DMG mount failed: \(detail)")
            throw GitHubReleaseUpdaterError.dmgMountFailed(detail)
        }
        guard let mountPoint = parseMountPoint(fromHdiutilPlist: result.stdout) else {
            throw GitHubReleaseUpdaterError.dmgMountFailed("Could not parse mount point from hdiutil plist")
        }
        return mountPoint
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
            logger.warning("hdiutil detach failed for \(path, privacy: .public): \(output.stderr, privacy: .public)")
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

    private static func extractSigningMetadata(
        of bundleURL: URL,
        failClosedOnInspectFailure: Bool
    ) async throws -> (bundleIdentifier: String?, teamIdentifier: String?) {
        let standardizedURL = bundleURL.standardizedFileURL
        let bundleIdentifier = normalizedIdentifier(Bundle(url: standardizedURL)?.bundleIdentifier)

        guard FileManager.default.fileExists(atPath: standardizedURL.path) else {
            return (bundleIdentifier, nil)
        }

        let result = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["-dvv", standardizedURL.path],
            timeout: .seconds(15)
        )
        guard result.exitCode == 0 else {
            let detail = result.timedOut
                ? "codesign -dvv timed out for \(standardizedURL.lastPathComponent)"
                : "codesign -dvv exited \(result.exitCode) for \(standardizedURL.lastPathComponent)"
            if failClosedOnInspectFailure && standardizedURL.pathExtension.lowercased() == "app" {
                throw GitHubReleaseUpdaterError.codeSignatureVerificationFailed(detail)
            }
            logger.debug("\(detail, privacy: .public)")
            return (bundleIdentifier, nil)
        }

        let combinedOutput = result.stderr + "\n" + result.stdout
        let teamIdentifier = parseTeamIdentifier(fromCodesignOutput: combinedOutput)
        return (bundleIdentifier, teamIdentifier)
    }

    private static func parseTeamIdentifier(fromCodesignOutput output: String) -> String? {
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("TeamIdentifier=") {
                let rawValue = String(trimmed.dropFirst("TeamIdentifier=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return rawValue.isEmpty ? nil : rawValue
            }
        }
        return nil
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

        let currentMetadata = try await extractSigningMetadata(
            of: currentBundleURL,
            failClosedOnInspectFailure: true
        )
        let candidateMetadata = try await extractSigningMetadata(
            of: appURL,
            failClosedOnInspectFailure: true
        )
        do {
            try validateUpdateSigningIdentity(
                currentBundleIdentifier: currentMetadata.bundleIdentifier,
                candidateBundleIdentifier: candidateMetadata.bundleIdentifier,
                currentTeamIdentifier: currentMetadata.teamIdentifier,
                candidateTeamIdentifier: candidateMetadata.teamIdentifier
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

    private static func launchDetachedShellScript(at scriptURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path]
        // Minimal clean environment to prevent DYLD_* or caller PATH injection.
        proc.environment = ["PATH": "/usr/bin:/bin"]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private static func preserveVerifiedDMG(
        from dmgFileURL: URL,
        filename: String,
        stagedAppURL: URL,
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
                logger.warning("Could not move verified DMG to Downloads: \(error.localizedDescription, privacy: .public)")
            }
        }

        removeItemIfExists(at: stagedAppURL, label: "staged app directory")
        preserveWorkDir = true
        return dmgFileURL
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
            logger.warning("Failed removing \(label, privacy: .public) at \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
