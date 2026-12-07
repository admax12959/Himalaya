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

    internal static let streamChunkSize = 64 * 1024
    internal static let logSource = "GitHubReleaseUpdater"
    internal static let logger = Logger(subsystem: "dev.himalaya.infra", category: "GitHubReleaseUpdater")

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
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
                if let fraction { onStage(stage, fraction) }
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
        try ensurePrivateDirectory(at: stagingRootURL)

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
        try ensurePrivateDirectory(at: workDir)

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
            "Downloading \(release.tagName) (\(safeDMGName)) via \(routeDescription(route))"
        )
        let dmgRequest = makeUpdaterRequest(url: release.dmgAsset.downloadURL, timeout: 30)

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
        let checksumRequest = makeUpdaterRequest(url: sha256Asset.downloadURL, timeout: 20)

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
        onStageFraction(.verifyingChecksum, 1.0)

        // Stage 3: Mount DMG read-only (-nobrowse -readonly -plist) with cancellation-safe detach
        onStageFraction(.mountingDMG, 0.0)
        onProgress(.mountingDMG, nil)
        AppLogCenter.shared.info(category: .app, source: logSource, "Mounting disk image \(safeDMGName)")
        let mountPoint = try await mountDMGReadOnly(at: dmgFileURL)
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
            onStageFraction(.verifyingSignature, 1.0)

            // Non-writable / dev / /Volumes fallback (manual trigger only; automatic returned earlier).
            // Checked BEFORE ditto to avoid a pointless full-bundle copy on the installer-DMG path.
            if !canSwapInPlace {
                await detachDMG(at: mountPoint)
                mountDetached = true
                let installerURL = try preserveVerifiedDMG(
                    from: dmgFileURL,
                    filename: safeDMGName,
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
        try ensurePrivateDirectory(at: bundlesRootURL)

        let safeTag = sanitizedPathComponent(release.tagName, fallback: "release")
        let versionDirName = "\(safeTag)-\(UUID().uuidString)"
        let versionDirURL = bundlesRootURL.appendingPathComponent(versionDirName, isDirectory: true)
        try ensurePrivateDirectory(at: versionDirURL)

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

    // MARK: - Shared Internal Helpers (HTTP, Subprocess, URL & File Safety)

    internal static func makeUpdaterRequest(url: URL, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")
        return request
    }

    internal static func isAllowedGitHubAssetURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased()
        else {
            return false
        }
        return allowedGitHubHosts.contains(host)
    }

    internal static func validatedGitHubHTTPSURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), isAllowedGitHubAssetURL(url) else { return nil }
        return url
    }

    internal static func isSafePathScalar(_ scalar: Unicode.Scalar) -> Bool {
        (scalar >= "0" && scalar <= "9")
            || (scalar >= "A" && scalar <= "Z")
            || (scalar >= "a" && scalar <= "z")
            || scalar == "." || scalar == "_" || scalar == "-"
    }

    internal static func ensurePrivateDirectory(at url: URL) throws {
        try AtomicFileStore.rejectIfSymlink(at: url)
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try AtomicFileStore.rejectIfSymlink(at: url)
    }

    internal static func formatSubprocessFailure(_ result: SubprocessOutput, command: String) -> String {
        if result.timedOut {
            return "\(command) timed out"
        }
        let trimmed = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "exit \(result.exitCode)" : trimmed
    }

    internal static func isNonSymlinkDirectory(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    internal static func stageAppBundle(from sourceAppURL: URL, to stagedAppURL: URL) async throws {
        let dittoResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/ditto"),
            arguments: [sourceAppURL.path, stagedAppURL.path],
            timeout: .seconds(120)
        )
        guard dittoResult.exitCode == 0 else {
            let detail = formatSubprocessFailure(dittoResult, command: "ditto")
            AppLogCenter.shared.error(category: .app, source: logSource, "App staging failed: \(detail)")
            throw GitHubReleaseUpdaterError.appStagingFailed(detail)
        }

        let xattrResult = await AsyncProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/xattr"),
            arguments: ["-dr", "com.apple.quarantine", stagedAppURL.path],
            timeout: .seconds(30)
        )
        if xattrResult.exitCode != 0 {
            let detail = formatSubprocessFailure(xattrResult, command: "xattr")
            logger.debug("xattr quarantine clear exited \(xattrResult.exitCode): \(detail, privacy: .public)")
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
                let detail = formatSubprocessFailure(gktoolResult, command: "gktool scan")
                logger.debug("gktool scan exited \(gktoolResult.exitCode): \(detail, privacy: .public)")
            }
        }
    }

    internal static func removeItemIfExists(at url: URL, label: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            try fm.removeItem(at: url)
        } catch {
            logger.warning("Failed removing \(label, privacy: .public) at \(url.path, privacy: .private): \(error.localizedDescription, privacy: .private)")
        }
    }

    // MARK: - Private DMG & Staging Helpers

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
        if Task.isCancelled { throw CancellationError() }

        guard result.exitCode == 0 else {
            let detail = formatSubprocessFailure(result, command: "hdiutil attach")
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
            let detail = formatSubprocessFailure(output, command: "hdiutil detach")
            logger.warning("hdiutil detach failed for \(path, privacy: .private): \(detail, privacy: .private)")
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

    private static func preserveVerifiedDMG(
        from dmgFileURL: URL,
        filename: String,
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
                let entries = try fm.contentsOfDirectory(at: bundlesRootURL, includingPropertiesForKeys: nil, options: [])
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
        removeItemIfExists(
            at: stagingRootURL.appendingPathComponent("Himalaya.app", isDirectory: true),
            label: "legacy staged app bundle"
        )
    }

    private static func sanitizedPathComponent(_ raw: String, fallback: String) -> String {
        let mapped = raw.unicodeScalars.map { isSafePathScalar($0) ? Character($0) : "_" }
        let candidate = String(mapped).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return (!candidate.isEmpty && candidate != "." && candidate != "..") ? candidate : fallback
    }

    private static func sanitizedFilename(_ raw: String, fallback: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (!base.isEmpty && base != "." && base != "..") ? base : fallback
    }
}
