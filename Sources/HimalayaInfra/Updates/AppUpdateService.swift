public import Foundation
public import HimalayaCore
import os

/// Persisted GitHub Release ETag + check-throttle metadata (`updates/release-cache.json`).
public struct PersistedUpdateCheckCache: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let repository: String
    public let architecture: String
    public let etag: String?
    public let cachedRelease: GitHubReleaseInfo?
    public let lastCheckedAt: Date
    public let backoffUntil: Date?

    public init(
        schemaVersion: Int = PersistedUpdateCheckCache.currentSchemaVersion,
        repository: String,
        architecture: String,
        etag: String?,
        cachedRelease: GitHubReleaseInfo?,
        lastCheckedAt: Date,
        backoffUntil: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.repository = repository
        self.architecture = architecture
        self.etag = etag
        self.cachedRelease = cachedRelease
        self.lastCheckedAt = lastCheckedAt
        self.backoffUntil = backoffUntil
    }
}

/// Snapshot returned on cold-start hydration of persisted update cache & staged bundles.
public struct HydratedUpdateState: Sendable, Equatable {
    public let stagedManifest: StagedUpdateManifest?
    public let stagedAppURL: URL?
    public let cachedAvailableRelease: GitHubReleaseInfo?
    public let lastCheckedAt: Date?
    public let backoffUntil: Date?
    public let lastSwapError: String?

    public init(
        stagedManifest: StagedUpdateManifest?,
        stagedAppURL: URL?,
        cachedAvailableRelease: GitHubReleaseInfo? = nil,
        lastCheckedAt: Date?,
        backoffUntil: Date?,
        lastSwapError: String? = nil
    ) {
        self.stagedManifest = stagedManifest
        self.stagedAppURL = stagedAppURL
        self.cachedAvailableRelease = cachedAvailableRelease
        self.lastCheckedAt = lastCheckedAt
        self.backoffUntil = backoffUntil
        self.lastSwapError = lastSwapError
    }
}

/// Preflight route resolution result returned by `AppUpdateRouteCoordinator.resolve(...)`.
public enum AppUpdateRoutePreflightOutcome: Sendable, Equatable {
    /// Concrete outbound route to use for GitHub update traffic, plus an optional diagnostic note
    /// when `.automatic` fell back to `.systemProxy` after probing an unavailable configured proxy.
    case route(HTTPProxyRoute, fallbackNote: String? = nil)
    /// Fail-closed block under `.appProxyOnly` when no valid/reachable external proxy is available.
    case blockedFailClosed
}

/// Live proxy-preflight route coordinator shared by `AppUpdateViewModel` and automated runtime tests.
///
/// Always performs a fresh local proxy probe whenever the active policy can use Himalaya's configured
/// external proxy (`.automatic` or `.appProxyOnly`), discarding stale probe results if the proxy
/// configuration mutates in-flight.
public enum AppUpdateRouteCoordinator {
    public static func resolve(
        policyProvider: @Sendable () async -> AppUpdateProxyPolicy,
        configProvider: @Sendable () async -> ProxyConfig?,
        probe: @Sendable (ProxyConfig, Int) async -> ProxyHealthReport = { config, timeoutMs in
            await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
        },
        timeoutMs: Int = 1500,
        maxProbeAttempts: Int = 3
    ) async -> AppUpdateRoutePreflightOutcome {
        let attempts = max(1, maxProbeAttempts)
        for attempt in 0..<attempts {
            let policy = await policyProvider()
            if policy == .systemDirect {
                return .route(.systemProxy, fallbackNote: nil)
            }

            guard let config = await configProvider(), config.usesExternalProxy, (try? config.validate()) != nil else {
                let latestPolicy = await policyProvider()
                return latestPolicy == .appProxyOnly ? .blockedFailClosed : .route(.systemProxy, fallbackNote: nil)
            }

            let probed = await probe(config, timeoutMs)

            if Task.isCancelled {
                let currentPolicy = await policyProvider()
                return currentPolicy == .appProxyOnly ? .blockedFailClosed : .route(.systemProxy, fallbackNote: nil)
            }

            // Do not apply a stale probe result from an older config if the user edited proxy config in-flight.
            let latestConfig = await configProvider()
            if latestConfig != config {
                if attempt + 1 < attempts {
                    continue
                }
                let fallbackPolicy = await policyProvider()
                return fallbackPolicy == .appProxyOnly ? .blockedFailClosed : .route(.systemProxy, fallbackNote: nil)
            }

            let currentPolicy = await policyProvider()
            let projected = AppUpdateProxyProbeReport(
                socksReachable: probed.socksReachable,
                httpOnlyDetected: probed.httpOnlyDetected,
                httpsReachable: probed.httpsReachable
            )
            let decision = AppUpdateRouteResolver.resolve(
                policy: currentPolicy,
                config: config,
                probeCompletedReport: projected
            )
            switch decision {
            case .systemProxy:
                let fallbackNote: String? = (currentPolicy == .automatic)
                    ? Self.formatFallbackNote(config: config, report: probed)
                    : nil
                return .route(.systemProxy, fallbackNote: fallbackNote)
            case .appProxy(let resolvedConfig, let transport):
                let mapped: AppProxyTransport = (transport == .socks5) ? .socks5 : .httpConnect
                return .route(.appProxy(resolvedConfig, transport: mapped), fallbackNote: nil)
            case .blockedFailClosed:
                return .blockedFailClosed
            case .needsExternalProbe:
                return currentPolicy == .appProxyOnly ? .blockedFailClosed : .route(.systemProxy, fallbackNote: nil)
            }
        }

        let policy = await policyProvider()
        return policy == .appProxyOnly ? .blockedFailClosed : .route(.systemProxy, fallbackNote: nil)
    }

    private static func formatFallbackNote(config: ProxyConfig, report: ProxyHealthReport) -> String {
        let endpoint = "\(config.formattedHostForURL):\(config.effectiveSocksPort)"
        let reason = report.errorSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let reason, !reason.isEmpty {
            return "Configured proxy \(endpoint) unavailable (\(reason)); falling back to system network"
        }
        return "Configured proxy \(endpoint) unavailable; falling back to system network"
    }
}

/// Actor managing persisted ETag caching, rate-limit backoff, cold-start stale staging cleanup,
/// and integrity-checked staging/apply operations for Himalaya updates.
public actor AppUpdateService {
    public typealias CheckTransport = @Sendable (URLRequest, HTTPProxyRoute, Int64) async throws -> HTTPByteResponse
    public typealias StageExecutor = @Sendable (
        GitHubReleaseInfo,
        URL,
        URL,
        String,
        HTTPProxyRoute,
        AppUpdateTriggerOrigin,
        @escaping @Sendable (AppUpdateInstallStage, Double?) -> Void,
        @escaping @Sendable (AppUpdateInstallStage, HTTPFileDownloadProgress?) -> Void
    ) async throws -> AppUpdateStageOutcome

    public static let defaultCheckInterval: TimeInterval = 24 * 60 * 60
    public static let defaultBackoffInterval: TimeInterval = 30 * 60
    private static let swapScriptExpirationInterval: TimeInterval = 5 * 60

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AppUpdateService")
    private static let logSource = "AppUpdateService"

    public static let defaultCheckTransport: CheckTransport = { request, route, maxBytes in
        try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: GitHubReleaseUpdater.allowedGitHubHosts,
            maxBytes: maxBytes,
            requestTimeout: 20,
            resourceTimeout: 30
        )
    }

    public static let defaultStageExecutor: StageExecutor = {
        release,
        currentBundleURL,
        stagingRootURL,
        workDirName,
        route,
        origin,
        onStageFraction,
        onProgress in
        try await GitHubReleaseUpdater.stageUpdateCore(
            release: release,
            currentBundleURL: currentBundleURL,
            stagingRootURL: stagingRootURL,
            workDirName: workDirName,
            route: route,
            origin: origin,
            onStageFraction: onStageFraction,
            onProgress: onProgress
        )
    }

    public nonisolated let paths: AppSupportPaths
    public nonisolated let repository: String
    public nonisolated let architecture: String
    public nonisolated let checkInterval: TimeInterval
    public nonisolated let defaultBackoffInterval: TimeInterval

    private let checkTransport: CheckTransport
    private let stageExecutor: StageExecutor
    private var inMemoryCache: PersistedUpdateCheckCache?
    private var hasHydratedCache: Bool = false
    private var checkGeneration: UInt64 = 0
    private var activeWorkDirNames: Set<String> = []

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        repository: String = GitHubReleaseUpdater.defaultRepository,
        architecture: String = GitHubReleaseUpdater.currentArchitecture,
        checkInterval: TimeInterval = AppUpdateService.defaultCheckInterval,
        defaultBackoffInterval: TimeInterval = AppUpdateService.defaultBackoffInterval,
        checkTransport: @escaping CheckTransport = AppUpdateService.defaultCheckTransport,
        stageExecutor: @escaping StageExecutor = AppUpdateService.defaultStageExecutor
    ) {
        self.paths = paths
        self.repository = repository
        self.architecture = architecture
        self.checkInterval = max(0, checkInterval)
        self.defaultBackoffInterval = max(0, defaultBackoffInterval)
        self.checkTransport = checkTransport
        self.stageExecutor = stageExecutor
    }

    /// Hydrates persisted check metadata, consumes any previous swap error marker, sweeps orphaned
    /// work directories / expired swap scripts, and verifies any staged update bundle on disk.
    /// Automatically purges stale (`stagedVersion <= currentVersion`), unparseable-version, orphaned,
    /// or integrity-damaged staged bundles.
    public func hydrateAndCleanup(
        currentVersionString: String,
        currentBundleURL: URL? = nil,
        now: Date = Date()
    ) -> HydratedUpdateState {
        hydrateCacheIfNeeded()
        sweepOrphanedWorkDirectories()
        sweepExpiredSwapScripts(now: now)
        let lastSwapError = consumeLastSwapError()

        let currentVersion = AppSemanticVersion(parsing: currentVersionString)
        let manifestURL = paths.updateStagedManifestURL
        var validManifest: StagedUpdateManifest?
        var validStagedAppURL: URL?

        if currentVersion == nil {
            Self.logger.warning(
                "Invalid current app version '\(currentVersionString, privacy: .public)'; purging staged update directory fail-closed"
            )
            AppLogCenter.shared.warning(
                category: .app,
                source: Self.logSource,
                "Invalid current app version '\(currentVersionString)'; purging staged update directory fail-closed"
            )
            clearStagingDirectory()
        } else if let currentBundleURL, !GitHubReleaseUpdater.canPerformInPlaceSwap(for: currentBundleURL) {
            Self.logger.debug(
                "Skipping staged update hydration for non-swappable bundle path: \(currentBundleURL.path, privacy: .private)"
            )
        } else if let currentVersion {
            let fm = FileManager.default
            if fm.fileExists(atPath: manifestURL.path) {
                do {
                    let manifest = try AtomicFileStore.readJSON(StagedUpdateManifest.self, from: manifestURL)
                    let stagedAppURL = paths.updateStagingDirectoryURL
                        .appendingPathComponent(manifest.stagedAppRelativePath, isDirectory: true)
                        .standardizedFileURL

                    if manifest.release.version <= currentVersion {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: Self.logSource,
                            "Purging obsolete staged update \(manifest.release.tagName) (running v\(currentVersion))"
                        )
                        clearStagingDirectory()
                    } else if manifest.schemaVersion == StagedUpdateManifest.currentSchemaVersion,
                              stagedAppURL.path.hasPrefix(paths.updateStagingDirectoryURL.standardizedFileURL.path + "/") {
                        try GitHubReleaseUpdater.verifyBundleIntegrityManifest(
                            manifest.criticalFileHashes,
                            at: stagedAppURL
                        )
                        validManifest = manifest
                        validStagedAppURL = stagedAppURL
                    } else {
                        clearStagingDirectory()
                    }
                } catch {
                    Self.logger.warning("Clearing invalid/corrupted staged update: \(error.localizedDescription, privacy: .private)")
                    clearStagingDirectory()
                }
            } else {
                cleanupResidualStagingWithoutManifest()
            }
        }

        let validCachedAvailableRelease: GitHubReleaseInfo? = {
            guard let currentVersion,
                  let normalizedRepo = try? GitHubReleaseUpdater.validateRepository(repository),
                  let cache = matchingCache(repository: normalizedRepo),
                  let cachedRelease = cache.cachedRelease,
                  cachedRelease.version > currentVersion
            else {
                return nil
            }
            return cachedRelease
        }()

        let activeBackoffUntil: Date? = {
            if let until = inMemoryCache?.backoffUntil, until > now {
                return until
            }
            return nil
        }()

        return HydratedUpdateState(
            stagedManifest: validManifest,
            stagedAppURL: validStagedAppURL,
            cachedAvailableRelease: validCachedAvailableRelease,
            lastCheckedAt: inMemoryCache?.lastCheckedAt,
            backoffUntil: activeBackoffUntil,
            lastSwapError: lastSwapError
        )
    }

    /// Returns whether an automatic background check is due under the 24h throttle & backoff window.
    public func isAutomaticCheckDue(now: Date = Date()) -> Bool {
        hydrateCacheIfNeeded()
        guard let cache = inMemoryCache else {
            return true
        }
        if let backoffUntil = cache.backoffUntil, backoffUntil > now {
            return false
        }
        return now.timeIntervalSince(cache.lastCheckedAt) >= checkInterval
    }

    /// Persists a backoff window after a download or staging failure so automatic retries respect cooldown.
    public func recordDownloadFailureBackoff(
        backoffSeconds: TimeInterval? = nil,
        now: Date = Date()
    ) {
        hydrateCacheIfNeeded()
        let normalizedRepo: String
        do {
            normalizedRepo = try GitHubReleaseUpdater.validateRepository(repository)
        } catch {
            Self.logger.warning(
                "Invalid repository '\(self.repository, privacy: .public)' during backoff recording: \(error.localizedDescription, privacy: .private)"
            )
            normalizedRepo = repository.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let previousCache = matchingCache(repository: normalizedRepo)
        let interval = max(0, backoffSeconds ?? defaultBackoffInterval)
        recordFailureBackoff(
            repository: normalizedRepo,
            previousCache: previousCache,
            backoffSeconds: interval,
            now: now
        )
    }

    /// Returns `true` when no active backoff window is blocking automatic checks/downloads at `now`.
    public func isBackoffElapsed(now: Date = Date()) -> Bool {
        hydrateCacheIfNeeded()
        guard let backoffUntil = inMemoryCache?.backoffUntil else {
            return true
        }
        return now >= backoffUntil
    }

    /// Explicitly clears any persisted backoff window (e.g. when proxy health recovers or network policy changes).
    public func clearBackoff(now: Date = Date()) {
        hydrateCacheIfNeeded()
        // Invalidate any in-flight checkForUpdate so an older failing request cannot reinstate stale backoff.
        checkGeneration &+= 1
        guard let cache = inMemoryCache, cache.backoffUntil != nil else {
            return
        }
        let updated = PersistedUpdateCheckCache(
            schemaVersion: cache.schemaVersion,
            repository: cache.repository,
            architecture: cache.architecture,
            etag: cache.etag,
            cachedRelease: cache.cachedRelease,
            lastCheckedAt: cache.lastCheckedAt,
            backoffUntil: nil
        )
        persistCache(updated)
    }

    /// Queries GitHub Releases `latest` endpoint with conditional `If-None-Match` (`ETag`) caching.
    ///
    /// - `304 Not Modified` consumes zero GitHub API rate-limit quota and reuses the verified cached release.
    /// - `403`/`429` records `Retry-After` / `X-RateLimit-Reset` backoff to protect shared proxy IPs.
    public func checkForUpdate(
        currentVersionString: String,
        route: HTTPProxyRoute,
        now: Date = Date()
    ) async throws -> AppUpdateCheckResult {
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            throw GitHubReleaseUpdaterError.invalidVersion(currentVersionString)
        }

        let normalizedRepo = try GitHubReleaseUpdater.validateRepository(repository)
        guard let apiURL = URL(string: "https://api.github.com/repos/\(normalizedRepo)/releases/latest") else {
            throw GitHubReleaseUpdaterError.invalidRepository(repository)
        }

        hydrateCacheIfNeeded()
        let previousCache = matchingCache(repository: normalizedRepo)
        checkGeneration &+= 1
        let generation = checkGeneration

        var request = URLRequest(url: apiURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya-Updater", forHTTPHeaderField: "User-Agent")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")

        // Only attach `If-None-Match` when a matching parsed release is cached (guarantees 304 honesty).
        if let previousCache,
           previousCache.cachedRelease != nil,
           let etag = previousCache.etag,
           !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let response: HTTPByteResponse
        do {
            response = try await checkTransport(request, route, GitHubReleaseUpdater.maxAPIResponseBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPClientError {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    previousCache: matchingCache(repository: normalizedRepo) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        } catch {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    previousCache: matchingCache(repository: normalizedRepo) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }

        // Case A: 304 Not Modified (zero GitHub API rate-limit consumption)
        if response.statusCode == 304 {
            guard let previousCache, let cachedRelease = previousCache.cachedRelease else {
                throw GitHubReleaseUpdaterError.networkFailed("Unexpected HTTP 304 without cached release")
            }

            if checkGeneration == generation {
                let updatedCache = PersistedUpdateCheckCache(
                    repository: normalizedRepo,
                    architecture: architecture,
                    etag: response.etag ?? previousCache.etag,
                    cachedRelease: cachedRelease,
                    lastCheckedAt: now,
                    backoffUntil: nil
                )
                persistCache(updatedCache)
            }
            return compare(release: cachedRelease, against: currentVersion)
        }

        // Case B: 403 / 429 Rate Limit Exceeded
        if response.statusCode == 403 || response.statusCode == 429 {
            let retryAfter = GitHubReleaseUpdater.computeRetryAfterSeconds(from: response, now: now)
            let backoffSeconds = max(retryAfter ?? defaultBackoffInterval, 60)
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    previousCache: matchingCache(repository: normalizedRepo) ?? previousCache,
                    backoffSeconds: backoffSeconds,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retryAfter)
        }

        guard (200...299).contains(response.statusCode) else {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    previousCache: matchingCache(repository: normalizedRepo) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        // Case C: 2xx fresh payload — parse & validate BEFORE committing ETag/cache.
        let release: GitHubReleaseInfo
        do {
            release = try GitHubReleaseUpdater.parseLatestRelease(
                from: response.data,
                architecture: architecture
            )
        } catch {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    previousCache: matchingCache(repository: normalizedRepo) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw error
        }
        if checkGeneration == generation {
            let updatedCache = PersistedUpdateCheckCache(
                repository: normalizedRepo,
                architecture: architecture,
                etag: response.etag,
                cachedRelease: release,
                lastCheckedAt: now,
                backoffUntil: nil
            )
            persistCache(updatedCache)
        }
        return compare(release: release, against: currentVersion)
    }

    public func stageUpdate(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        onStage: @escaping @Sendable (AppUpdateInstallStage, Double) -> Void
    ) async throws -> AppUpdateStageOutcome {
        let workDirName = "work-\(UUID().uuidString)"
        activeWorkDirNames.insert(workDirName)
        defer { activeWorkDirNames.remove(workDirName) }
        return try await stageExecutor(
            release,
            currentBundleURL,
            paths.updateStagingDirectoryURL,
            workDirName,
            route,
            origin,
            { stage, fraction in
                if let fraction {
                    onStage(stage, fraction)
                }
            },
            { _, _ in }
        )
    }

    public func stageUpdate(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        onProgress: @escaping @Sendable (AppUpdateInstallStage, HTTPFileDownloadProgress?) -> Void
    ) async throws -> AppUpdateStageOutcome {
        let workDirName = "work-\(UUID().uuidString)"
        activeWorkDirNames.insert(workDirName)
        defer { activeWorkDirNames.remove(workDirName) }
        return try await stageExecutor(
            release,
            currentBundleURL,
            paths.updateStagingDirectoryURL,
            workDirName,
            route,
            origin,
            { _, _ in },
            onProgress
        )
    }

    public func scheduleRelaunchSwap(
        manifest: StagedUpdateManifest,
        stagedAppURL: URL,
        currentBundleURL: URL
    ) async throws -> URL {
        try await GitHubReleaseUpdater.scheduleStagedRelaunchSwap(
            manifest: manifest,
            stagedAppURL: stagedAppURL,
            stagingRootURL: paths.updateStagingDirectoryURL,
            currentBundleURL: currentBundleURL,
            swapScriptsDirectoryURL: paths.updateSwapScriptsDirectoryURL,
            logFileURL: paths.updateLastSwapLogURL,
            errorMarkerURL: paths.updateLastSwapErrorURL
        )
    }

    public func clearStagingDirectory() {
        let fm = FileManager.default
        let stagingDir = paths.updateStagingDirectoryURL
        guard fm.fileExists(atPath: stagingDir.path) else { return }
        if !activeWorkDirNames.isEmpty {
            do {
                let entries = try fm.contentsOfDirectory(
                    at: stagingDir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
                for entry in entries where !activeWorkDirNames.contains(entry.lastPathComponent) {
                    try fm.removeItem(at: entry)
                }
            } catch {
                Self.logger.warning(
                    "Failed clearing non-active staging entries: \(error.localizedDescription, privacy: .private)"
                )
            }
            return
        }
        do {
            try fm.removeItem(at: stagingDir)
        } catch {
            Self.logger.warning("Failed clearing staging directory: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Removes orphaned `work-*` directories left behind if an earlier download/mount crashed mid-flight.
    private func sweepOrphanedWorkDirectories() {
        let fm = FileManager.default
        let stagingDir = paths.updateStagingDirectoryURL
        guard fm.fileExists(atPath: stagingDir.path) else {
            return
        }
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: stagingDir,
                includingPropertiesForKeys: nil,
                options: []
            )
        } catch {
            Self.logger.warning(
                "Failed enumerating update staging directory for orphaned work dirs: \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        for entry in entries where entry.lastPathComponent.hasPrefix("work-") {
            if activeWorkDirNames.contains(entry.lastPathComponent) {
                continue
            }
            do {
                try fm.removeItem(at: entry)
            } catch {
                Self.logger.warning(
                    "Failed sweeping orphaned update work dir \(entry.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    /// Sweeps leftover staged bundle payloads when `staged-manifest.json` is absent.
    private func cleanupResidualStagingWithoutManifest() {
        let fm = FileManager.default
        let stagingDir = paths.updateStagingDirectoryURL
        guard fm.fileExists(atPath: stagingDir.path) else {
            return
        }
        do {
            let entries = try fm.contentsOfDirectory(
                at: stagingDir,
                includingPropertiesForKeys: nil,
                options: []
            )
            let nonActiveEntries = entries.filter { !activeWorkDirNames.contains($0.lastPathComponent) }
            if !nonActiveEntries.isEmpty {
                Self.logger.warning(
                    "Clearing residual update staging entries without staged-manifest.json (count=\(nonActiveEntries.count))"
                )
                clearStagingDirectory()
            }
        } catch {
            Self.logger.warning(
                "Failed inspecting staging directory for residual files: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    /// Sweeps swap helper scripts older than 5 minutes under `updates/swap-scripts/`.
    private func sweepExpiredSwapScripts(now: Date) {
        let fm = FileManager.default
        let scriptsDir = paths.updateSwapScriptsDirectoryURL
        guard fm.fileExists(atPath: scriptsDir.path) else {
            return
        }
        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(
                at: scriptsDir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
            )
        } catch {
            Self.logger.warning(
                "Failed enumerating update swap-scripts directory: \(error.localizedDescription, privacy: .private)"
            )
            return
        }
        for entry in entries {
            do {
                let values = try entry.resourceValues(forKeys: [.contentModificationDateKey])
                if let modifiedAt = values.contentModificationDate,
                   now.timeIntervalSince(modifiedAt) > Self.swapScriptExpirationInterval
                {
                    try fm.removeItem(at: entry)
                }
            } catch {
                Self.logger.warning(
                    "Failed sweeping expired swap script \(entry.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)"
                )
            }
        }
    }

    /// Reads and consumes `updates/last-swap-error.txt` written by a rolled-back swap helper.
    private func consumeLastSwapError() -> String? {
        let fm = FileManager.default
        let errorURL = paths.updateLastSwapErrorURL
        guard fm.fileExists(atPath: errorURL.path) else {
            return nil
        }

        var message: String?
        do {
            let data = try AtomicFileStore.readData(at: errorURL)
            if let raw = String(data: data, encoding: .utf8) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    message = trimmed
                }
            }
        } catch {
            Self.logger.warning(
                "Failed reading last swap error marker: \(error.localizedDescription, privacy: .private)"
            )
        }

        do {
            try fm.removeItem(at: errorURL)
        } catch {
            Self.logger.warning(
                "Failed removing consumed swap error marker: \(error.localizedDescription, privacy: .private)"
            )
        }
        return message
    }

    // MARK: - Helpers

    private func compare(
        release: GitHubReleaseInfo,
        against currentVersion: AppSemanticVersion
    ) -> AppUpdateCheckResult {
        if release.version > currentVersion {
            return .available(release)
        }
        return .upToDate(current: currentVersion, latestTag: release.tagName)
    }

    private func matchingCache(repository: String) -> PersistedUpdateCheckCache? {
        guard let cache = inMemoryCache,
              cache.schemaVersion == PersistedUpdateCheckCache.currentSchemaVersion,
              cache.repository == repository,
              cache.architecture == architecture
        else {
            return nil
        }
        return cache
    }

    private func hydrateCacheIfNeeded() {
        guard !hasHydratedCache else { return }
        hasHydratedCache = true

        let url = paths.updateCacheURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let decoded = try AtomicFileStore.readJSON(PersistedUpdateCheckCache.self, from: url)
            if decoded.schemaVersion == PersistedUpdateCheckCache.currentSchemaVersion {
                inMemoryCache = decoded
            }
        } catch {
            Self.logger.warning("Failed decoding update cache JSON: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func recordFailureBackoff(
        repository: String,
        previousCache: PersistedUpdateCheckCache?,
        backoffSeconds: TimeInterval,
        now: Date
    ) {
        let updated = PersistedUpdateCheckCache(
            repository: repository,
            architecture: architecture,
            etag: previousCache?.etag,
            cachedRelease: previousCache?.cachedRelease,
            lastCheckedAt: previousCache?.lastCheckedAt ?? .distantPast,
            backoffUntil: now.addingTimeInterval(backoffSeconds)
        )
        persistCache(updated)
    }

    private func persistCache(_ cache: PersistedUpdateCheckCache) {
        inMemoryCache = cache
        do {
            try AtomicFileStore.writeJSON(cache, to: paths.updateCacheURL, permissions: 0o600)
        } catch {
            Self.logger.warning("Failed persisting update cache JSON: \(error.localizedDescription, privacy: .private)")
        }
    }
}
