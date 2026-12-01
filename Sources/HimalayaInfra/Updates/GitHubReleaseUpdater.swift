import CryptoKit
import Darwin
public import Foundation
public import HimalayaCore
import Network
import os

public enum AppUpdateCheckResult: Sendable, Equatable {
    case upToDate(current: AppSemanticVersion, latestTag: String)
    case available(GitHubReleaseInfo)
}

public enum AppUpdateInstallOutcome: Sendable, Equatable {
    case scheduledRelaunch(targetAppURL: URL)
    case openedInstaller(dmgURL: URL)
}

public enum GitHubReleaseUpdaterError: LocalizedError, Sendable, Equatable {
    case invalidVersion(String)
    case invalidRepository(String)
    case invalidReleasePayload(String)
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

    public var errorDescription: String? {
        switch self {
        case .invalidVersion(let raw):
            return "Invalid semantic version: \(raw)"
        case .invalidRepository(let repo):
            return "Invalid GitHub repository identifier: \(repo)"
        case .invalidReleasePayload(let detail):
            return "Invalid GitHub release payload: \(detail)"
        case .networkFailed(let detail):
            return "Update network request failed: \(detail)"
        case .noMatchingAsset(let arch):
            return "No matching macOS DMG asset found for architecture \(arch)"
        case .insecureDownloadURL(let url):
            return "Refused non-HTTPS update download URL: \(url)"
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
/// Enforces HTTPS-only downloads, bounded streaming, SHA-256 verification, read-only DMG mount
/// with guaranteed detach, strict `codesign --verify --deep --strict` with same-origin
/// Bundle/Team identity verification, `ditto` staging with Gatekeeper pre-warm, and
/// rollback-safe atomic app replacement.
public enum GitHubReleaseUpdater {
    public static let defaultRepository = "admax12959/Himalaya"
    public static let maxDownloadBytes: Int64 = 256 * 1024 * 1024
    private static let maxChecksumBytes: Int64 = 1 * 1024 * 1024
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
              let htmlHost = htmlURL.host, !htmlHost.isEmpty
        else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload("Invalid HTTPS html_url")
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
              let host = url.host, !host.isEmpty
        else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(dto.browser_download_url)
        }
        return GitHubReleaseAsset(
            name: dto.name,
            downloadURL: url,
            size: max(0, dto.size)
        )
    }

    // MARK: - Update Check

    /// Queries GitHub Releases `latest` endpoint and compares against `currentVersionString`.
    /// When `proxyConfig` is supplied, routes strictly through the configured SOCKS5 proxy (fail-closed).
    public static func checkForUpdate(
        currentVersionString: String,
        repository: String = defaultRepository,
        proxyConfig: ProxyConfig? = nil
    ) async throws -> AppUpdateCheckResult {
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            throw GitHubReleaseUpdaterError.invalidVersion(currentVersionString)
        }

        let normalizedRepo = try validateRepository(repository)
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepo)/releases/latest") else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }

        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Checking updates for v\(currentVersion) from \(normalizedRepo)\(proxyConfig != nil ? " via proxy" : "")"
        )

        let session = try makeEphemeralSession(
            proxyConfig: proxyConfig,
            requestTimeout: 20,
            resourceTimeout: 30
        )
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: apiURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            AppLogCenter.shared.error(
                category: .app,
                source: logSource,
                "Update check network error: \(error.localizedDescription)"
            )
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let detail = "GitHub API HTTP \(http.statusCode)"
            AppLogCenter.shared.error(category: .app, source: logSource, "Update check failed: \(detail)")
            throw GitHubReleaseUpdaterError.networkFailed(detail)
        }

        let release = try parseLatestRelease(from: data, architecture: currentArchitecture)
        if release.version > currentVersion {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Update available: \(release.tagName) (asset: \(release.dmgAsset.name))"
            )
            return .available(release)
        } else {
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Application is up to date (current v\(currentVersion), latest \(release.tagName))"
            )
            return .upToDate(current: currentVersion, latestTag: release.tagName)
        }
    }

    // MARK: - Download, Verify, Stage & Schedule Atomic Swap

    /// Downloads, verifies (SHA-256 + strict `codesign`), stages, and schedules atomic replacement
    /// (or prepares a verified DMG installer when running from a non-writable / dev bundle path).
    ///
    /// Never terminates the current process; callers decide when to exit after `.scheduledRelaunch`.
    public static func downloadAndInstall(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        proxyConfig: ProxyConfig? = nil,
        onStage: @escaping @Sendable (AppUpdateInstallStage, Double) -> Void
    ) async throws -> AppUpdateInstallOutcome {
        guard release.dmgAsset.downloadURL.scheme?.lowercased() == "https" else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(release.dmgAsset.downloadURL.absoluteString)
        }
        guard let sha256Asset = release.sha256Asset else {
            let detail = "Missing .sha256 checksum asset for \(release.tagName)"
            AppLogCenter.shared.error(category: .app, source: logSource, "Aborted update install: \(detail)")
            throw GitHubReleaseUpdaterError.checksumVerificationFailed(detail)
        }
        guard sha256Asset.downloadURL.scheme?.lowercased() == "https" else {
            throw GitHubReleaseUpdaterError.insecureDownloadURL(sha256Asset.downloadURL.absoluteString)
        }
        if release.dmgAsset.size > maxDownloadBytes {
            throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: maxDownloadBytes)
        }

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory
            .appendingPathComponent("himalaya-update-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        var preserveWorkDir = false
        defer {
            if !preserveWorkDir {
                removeItemIfExists(at: workDir, label: "updater temporary directory")
            }
        }

        let session = try makeEphemeralSession(
            proxyConfig: proxyConfig,
            requestTimeout: 30,
            resourceTimeout: 600
        )
        defer { session.invalidateAndCancel() }

        let safeDMGName = sanitizedFilename(release.dmgAsset.name, fallback: "Himalaya-\(release.tagName).dmg")
        let dmgFileURL = workDir.appendingPathComponent(safeDMGName, isDirectory: false)

        // Stage 1: Stream DMG download with strict size cap and progress reporting
        onStage(.downloading, 0.0)
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Downloading \(release.tagName) (\(safeDMGName))\(proxyConfig != nil ? " via proxy" : "")"
        )
        try await streamDownload(
            from: release.dmgAsset.downloadURL,
            to: dmgFileURL,
            expectedAssetSize: release.dmgAsset.size,
            maxBytes: maxDownloadBytes,
            session: session
        ) { progress in
            onStage(.downloading, progress)
        }
        onStage(.downloading, 1.0)

        // Stage 2: Fail-closed SHA-256 checksum verification
        onStage(.verifyingChecksum, 0.0)
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "Verifying SHA-256 checksum using \(sha256Asset.name)"
        )
        let checksumText = try await downloadTextFile(
            from: sha256Asset.downloadURL,
            maxBytes: maxChecksumBytes,
            session: session
        )
        try verifySHA256(
            fileURL: dmgFileURL,
            checksumFileText: checksumText,
            expectedFilename: release.dmgAsset.name
        )
        AppLogCenter.shared.info(
            category: .app,
            source: logSource,
            "SHA-256 verified for \(safeDMGName)"
        )
        onStage(.verifyingChecksum, 1.0)

        // Stage 3: Mount DMG read-only (-nobrowse -readonly -plist)
        onStage(.mountingDMG, 0.0)
        AppLogCenter.shared.info(category: .app, source: logSource, "Mounting disk image \(safeDMGName)")
        let mountPoint = try await mountDMGReadOnly(at: dmgFileURL)
        onStage(.mountingDMG, 1.0)

        let stagedDir = workDir.appendingPathComponent("staged", isDirectory: true)
        let stagedAppURL = stagedDir.appendingPathComponent("Himalaya.app", isDirectory: true)

        do {
            // Stage 4: Locate Himalaya.app and verify strict code signature + signing identity
            onStage(.verifyingSignature, 0.0)
            let mountedAppURL = try locateAppBundle(in: mountPoint)
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Verifying code signature of \(mountedAppURL.lastPathComponent)"
            )
            try await verifyCodeSignature(of: mountedAppURL, currentBundleURL: currentBundleURL)
            onStage(.verifyingSignature, 1.0)

            // Stage 5: Stage via ditto and strip quarantine attribute
            onStage(.stagingApp, 0.0)
            try fm.createDirectory(at: stagedDir, withIntermediateDirectories: true)
            try await stageAppBundle(from: mountedAppURL, to: stagedAppURL)
            onStage(.stagingApp, 1.0)
        } catch {
            await detachDMG(at: mountPoint)
            throw error
        }

        // Always detach DMG once staging is finished
        await detachDMG(at: mountPoint)

        // Stage 6: Schedule atomic in-place swap or prepare verified DMG installer fallback
        onStage(.schedulingSwap, 0.0)
        let standardizedBundleURL = currentBundleURL.standardizedFileURL
        if canPerformInPlaceSwap(for: standardizedBundleURL) {
            let scriptText = buildSwapScript(
                pid: ProcessInfo.processInfo.processIdentifier,
                targetAppURL: standardizedBundleURL,
                stagedAppURL: stagedAppURL,
                workDirURL: workDir
            )
            let scriptURL = workDir.appendingPathComponent("himalaya-swap.sh", isDirectory: false)
            do {
                try AtomicFileStore.writeAtomically(Data(scriptText.utf8), to: scriptURL, permissions: 0o700)
                try launchDetachedShellScript(at: scriptURL)
            } catch {
                AppLogCenter.shared.error(
                    category: .app,
                    source: logSource,
                    "Failed launching atomic swap script: \(error.localizedDescription)"
                )
                throw GitHubReleaseUpdaterError.swapScriptLaunchFailed(error.localizedDescription)
            }

            // Detached script owns workDir cleanup after relaunching the updated app.
            preserveWorkDir = true
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Scheduled atomic swap for \(standardizedBundleURL.lastPathComponent) (\(release.tagName))"
            )
            onStage(.schedulingSwap, 1.0)
            return .scheduledRelaunch(targetAppURL: standardizedBundleURL)
        } else {
            let installerURL = try preserveVerifiedDMG(
                from: dmgFileURL,
                filename: safeDMGName,
                stagedDir: stagedDir,
                preserveWorkDir: &preserveWorkDir
            )
            AppLogCenter.shared.info(
                category: .app,
                source: logSource,
                "Prepared verified installer DMG at \(installerURL.path)"
            )
            onStage(.schedulingSwap, 1.0)
            return .openedInstaller(dmgURL: installerURL)
        }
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
    ///
    /// - Enforces a non-empty candidate `CFBundleIdentifier`, matching `currentBundleIdentifier` when known.
    /// - When the currently running app has a non-ad-hoc `TeamIdentifier` (non-empty and not `"not set"`),
    ///   strictly requires the candidate's `TeamIdentifier` to match, blocking arbitrary third-party
    ///   valid-signature replacement and downgrade-to-ad-hoc attacks.
    /// - Preserves compatibility for local/CI ad-hoc builds paired with fail-closed `.sha256` verification.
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

    /// Returns `true` when `bundleURL` is a `.app` bundle outside `/Volumes` whose parent directory is writable.
    public static func canPerformInPlaceSwap(for bundleURL: URL) -> Bool {
        let standardized = bundleURL.standardizedFileURL
        guard standardized.pathExtension.lowercased() == "app" else { return false }
        let path = standardized.path
        if path == "/Volumes" || path.hasPrefix("/Volumes/") {
            return false
        }
        let parent = standardized.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: parent.path)
    }

    /// Builds a POSIX `/bin/sh` atomic swap script with rollback and single-quoted shell escaping.
    public static func buildSwapScript(
        pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        workDirURL: URL
    ) -> String {
        let targetPath = targetAppURL.standardizedFileURL.path
        let backupPath = targetPath + ".himalaya-backup"
        let stagedPath = stagedAppURL.standardizedFileURL.path
        let workDirPath = workDirURL.standardizedFileURL.path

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
        /usr/bin/open -n "$APP" >/dev/null 2>&1 || true

        rm -rf "$BACKUP" "$WORKDIR" 2>/dev/null || true
        exit 0
        """
    }

    // MARK: - Private Network & Subprocess Implementation

    private static func validateRepository(_ repository: String) throws -> String {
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

    private final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            if request.url?.scheme?.lowercased() == "https" {
                completionHandler(request)
            } else {
                completionHandler(nil)
            }
        }
    }

    private static func makeEphemeralSession(
        proxyConfig: ProxyConfig?,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.connectionProxyDictionary = [:]

        if let proxyConfig {
            do {
                try proxyConfig.validate()
            } catch {
                throw GitHubReleaseUpdaterError.networkFailed("Invalid proxy configuration: \(error)")
            }
            guard let port = NWEndpoint.Port(rawValue: UInt16(proxyConfig.effectiveSocksPort)) else {
                throw GitHubReleaseUpdaterError.networkFailed(
                    "Invalid SOCKS5 proxy port \(proxyConfig.effectiveSocksPort)"
                )
            }
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(proxyConfig.normalizedHost),
                port: port
            )
            var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            proxy.excludedDomains = []
            proxy.allowFailover = false
            config.proxyConfigurations = [proxy]
        }

        return URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(), delegateQueue: nil)
    }

    private static func streamDownload(
        from url: URL,
        to destinationURL: URL,
        expectedAssetSize: Int64,
        maxBytes: Int64,
        session: URLSession,
        onProgress: @Sendable (Double) -> Void
    ) async throws {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubReleaseUpdaterError.networkFailed("Download HTTP \(http.statusCode)")
        }

        if response.expectedContentLength > maxBytes {
            throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: maxBytes)
        }

        let totalExpected: Int64 = response.expectedContentLength > 0
            ? response.expectedContentLength
            : expectedAssetSize

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        guard fm.createFile(atPath: destinationURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw GitHubReleaseUpdaterError.networkFailed("Failed creating temporary download file")
        }

        let handle = try FileHandle(forWritingTo: destinationURL)
        defer {
            do {
                try handle.close()
            } catch {
                logger.debug("Failed closing download file handle: \(error.localizedDescription, privacy: .public)")
            }
        }

        var buffer = Data()
        buffer.reserveCapacity(streamChunkSize)
        var receivedBytes: Int64 = 0
        var lastReportedProgress: Double = 0.0

        do {
            for try await byte in bytes {
                if receivedBytes >= maxBytes {
                    throw GitHubReleaseUpdaterError.downloadSizeExceeded(limitBytes: maxBytes)
                }
                buffer.append(byte)
                receivedBytes += 1

                if buffer.count >= streamChunkSize {
                    try Task.checkCancellation()
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)

                    if totalExpected > 0 {
                        let progress = min(Double(receivedBytes) / Double(totalExpected), 0.999)
                        if progress - lastReportedProgress >= 0.01 {
                            lastReportedProgress = progress
                            onProgress(progress)
                        }
                    }
                }
            }

            if !buffer.isEmpty {
                try Task.checkCancellation()
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: false)
            }
        } catch let err as GitHubReleaseUpdaterError {
            throw err
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }
    }

    private static func downloadTextFile(
        from url: URL,
        maxBytes: Int64,
        session: URLSession
    ) async throws -> String {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch {
            throw GitHubReleaseUpdaterError.networkFailed("Checksum download failed: \(error.localizedDescription)")
        }

        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw GitHubReleaseUpdaterError.networkFailed("Checksum download HTTP \(http.statusCode)")
        }
        if response.expectedContentLength > maxBytes {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file exceeds size limit")
        }

        var data = Data()
        if response.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(response.expectedContentLength), Int(maxBytes)))
        }
        do {
            for try await byte in bytes {
                if Int64(data.count) >= maxBytes {
                    throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file exceeds size limit")
                }
                data.append(byte)
            }
        } catch let err as GitHubReleaseUpdaterError {
            throw err
        } catch {
            throw GitHubReleaseUpdaterError.networkFailed("Checksum download failed: \(error.localizedDescription)")
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw GitHubReleaseUpdaterError.checksumVerificationFailed("Checksum file is not valid UTF-8")
        }
        return text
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
        // Run in a detached task so cancellation of the caller never leaves a mounted volume behind.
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
        of bundleURL: URL
    ) async -> (bundleIdentifier: String?, teamIdentifier: String?) {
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
            logger.debug(
                "codesign -dvv exited \(result.exitCode) for \(standardizedURL.lastPathComponent, privacy: .public)"
            )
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

        let currentMetadata = await extractSigningMetadata(of: currentBundleURL)
        let candidateMetadata = await extractSigningMetadata(of: appURL)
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
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private static func preserveVerifiedDMG(
        from dmgFileURL: URL,
        filename: String,
        stagedDir: URL,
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

        // Fall back to retaining the verified DMG inside the temporary work directory (dropping staged app).
        removeItemIfExists(at: stagedDir, label: "staged app directory")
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
