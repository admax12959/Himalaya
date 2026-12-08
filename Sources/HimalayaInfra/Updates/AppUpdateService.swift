public import Foundation
public import HimalayaCore
import os

extension AppSupportPaths {
    /// Persisted update channel selection file (`updates/channel-preference.json`).
    public var updateChannelPreferenceURL: URL {
        updatesDirectoryURL.appendingPathComponent("channel-preference.json", isDirectory: false)
    }
}

/// Persisted user update channel preference (`updates/channel-preference.json`).
public struct PersistedUpdateChannelPreference: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let channel: AppUpdateChannel
    public let updatedAt: Date

    public init(
        schemaVersion: Int = PersistedUpdateChannelPreference.currentSchemaVersion,
        channel: AppUpdateChannel,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.channel = channel
        self.updatedAt = updatedAt
    }
}

/// Fail-closed, FIFO-serialized store for the user's selected `AppUpdateChannel`
/// (`updates/channel-preference.json`, `0o600` atomic writes).
public final class AppUpdateChannelStore: Sendable {
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "AppUpdateChannelStore")

    public let paths: AppSupportPaths
    private let persistenceQueue: FIFOPersistenceQueue
    private let stateLock: OSAllocatedUnfairLock<AppUpdateChannel>

    public init(
        paths: AppSupportPaths = AppSupportPaths(),
        persistenceQueue: FIFOPersistenceQueue = FIFOPersistenceQueue(label: "dev.himalaya.updates.channel.fifo")
    ) {
        self.paths = paths
        self.persistenceQueue = persistenceQueue
        self.stateLock = OSAllocatedUnfairLock(
            initialState: Self.loadFromDisk(at: paths.updateChannelPreferenceURL)
        )
    }

    /// Current committed update channel (non-blocking in-memory snapshot).
    public var currentChannel: AppUpdateChannel {
        stateLock.withLock { $0 }
    }

    /// Loads `updates/channel-preference.json` fail-closed: returns `.stable` when missing,
    /// corrupted, symlinked, schema-mismatched, or carrying an unknown channel value.
    public static func loadFromDisk(at url: URL) -> AppUpdateChannel {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .stable
        }
        do {
            let decoded = try AtomicFileStore.readJSON(PersistedUpdateChannelPreference.self, from: url)
            guard decoded.schemaVersion == PersistedUpdateChannelPreference.currentSchemaVersion else {
                Self.logger.warning(
                    "Unsupported update channel preference schema \(decoded.schemaVersion); falling back to .stable"
                )
                return .stable
            }
            return decoded.channel
        } catch {
            Self.logger.warning(
                "Failed decoding update channel preference; falling back to .stable: \(error.localizedDescription, privacy: .private)"
            )
            return .stable
        }
    }

    /// Reloads the channel preference from disk and updates the in-memory snapshot.
    @discardableResult
    public func reload() -> AppUpdateChannel {
        let loaded = Self.loadFromDisk(at: paths.updateChannelPreferenceURL)
        stateLock.withLock { $0 = loaded }
        return loaded
    }

    /// Pessimistically persists `channel` via `FIFOPersistenceQueue` + `AtomicFileStore` (`0o600`).
    /// Updates `currentChannel` strictly in FIFO order after atomic disk write succeeds; leaves the
    /// previous committed value untouched on disk error or task cancellation.
    public func save(_ channel: AppUpdateChannel, now: Date = Date()) async throws {
        try Task.checkCancellation()
        let url = paths.updateChannelPreferenceURL
        let payload = PersistedUpdateChannelPreference(channel: channel, updatedAt: now)
        let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let lock = stateLock

        let result: Result<Void, any Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                persistenceQueue.enqueue {
                    if cancelled.withLock({ $0 }) {
                        continuation.resume(returning: .failure(CancellationError()))
                        return
                    }
                    do {
                        try AtomicFileStore.writeJSON(payload, to: url, permissions: 0o600)
                        lock.withLock { $0 = channel }
                        continuation.resume(returning: .success(()))
                    } catch {
                        Self.logger.warning(
                            "Failed persisting update channel preference '\(channel.rawValue, privacy: .public)': \(error.localizedDescription, privacy: .private)"
                        )
                        continuation.resume(returning: .failure(error))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }

        try result.get()
    }

    /// Waits for all previously enqueued FIFO persistence operations to complete.
    public func flush() async {
        await persistenceQueue.flush()
    }
}

/// Persisted GitHub Release ETag + check-throttle metadata (`updates/release-cache.json`).
public struct PersistedUpdateCheckCache: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let repository: String
    public let architecture: String
    public let channel: AppUpdateChannel
    public let etag: String?
    public let cachedRelease: GitHubReleaseInfo?
    public let lastCheckedAt: Date
    public let backoffUntil: Date?

    public init(
        schemaVersion: Int = PersistedUpdateCheckCache.currentSchemaVersion,
        repository: String,
        architecture: String,
        channel: AppUpdateChannel = .stable,
        etag: String?,
        cachedRelease: GitHubReleaseInfo?,
        lastCheckedAt: Date,
        backoffUntil: Date? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.repository = repository
        self.architecture = architecture
        self.channel = channel
        self.etag = etag
        self.cachedRelease = cachedRelease
        self.lastCheckedAt = lastCheckedAt
        self.backoffUntil = backoffUntil
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case repository
        case architecture
        case channel
        case etag
        case cachedRelease
        case lastCheckedAt
        case backoffUntil
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        self.repository = try c.decode(String.self, forKey: .repository)
        self.architecture = try c.decode(String.self, forKey: .architecture)
        if c.contains(.channel) {
            self.channel = try c.decode(AppUpdateChannel.self, forKey: .channel)
        } else {
            self.channel = .stable
        }
        self.etag = try c.decodeIfPresent(String.self, forKey: .etag)
        self.cachedRelease = try c.decodeIfPresent(GitHubReleaseInfo.self, forKey: .cachedRelease)
        self.lastCheckedAt = try c.decode(Date.self, forKey: .lastCheckedAt)
        self.backoffUntil = try c.decodeIfPresent(Date.self, forKey: .backoffUntil)
    }
}

/// Snapshot returned on cold-start hydration of persisted update cache & staged bundles.
public struct HydratedUpdateState: Sendable, Equatable {
    public let channel: AppUpdateChannel
    public let stagedManifest: StagedUpdateManifest?
    public let stagedAppURL: URL?
    public let cachedAvailableRelease: GitHubReleaseInfo?
    public let lastCheckedAt: Date?
    public let backoffUntil: Date?
    public let lastSwapError: String?
    public let lastSwapLogDiagnostic: String?

    public init(
        channel: AppUpdateChannel = .stable,
        stagedManifest: StagedUpdateManifest?,
        stagedAppURL: URL?,
        cachedAvailableRelease: GitHubReleaseInfo? = nil,
        lastCheckedAt: Date?,
        backoffUntil: Date?,
        lastSwapError: String? = nil,
        lastSwapLogDiagnostic: String? = nil
    ) {
        self.channel = channel
        self.stagedManifest = stagedManifest
        self.stagedAppURL = stagedAppURL
        self.cachedAvailableRelease = cachedAvailableRelease
        self.lastCheckedAt = lastCheckedAt
        self.backoffUntil = backoffUntil
        self.lastSwapError = lastSwapError
        self.lastSwapLogDiagnostic = lastSwapLogDiagnostic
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
    public nonisolated let channelStore: AppUpdateChannelStore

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
        channelStore: AppUpdateChannelStore? = nil,
        checkTransport: @escaping CheckTransport = AppUpdateService.defaultCheckTransport,
        stageExecutor: @escaping StageExecutor = AppUpdateService.defaultStageExecutor
    ) {
        self.paths = paths
        self.repository = repository
        self.architecture = architecture
        self.checkInterval = max(0, checkInterval)
        self.defaultBackoffInterval = max(0, defaultBackoffInterval)
        self.channelStore = channelStore ?? AppUpdateChannelStore(paths: paths)
        self.checkTransport = checkTransport
        self.stageExecutor = stageExecutor
    }

    /// Hydrates persisted check metadata, consumes any previous swap error marker, sweeps orphaned
    /// work directories / expired swap scripts, and verifies any staged update bundle on disk.
    /// Automatically purges stale (`stagedVersion <= currentVersion`), channel-ineligible,
    /// unparseable-version, orphaned, or integrity-damaged staged bundles.
    public func hydrateAndCleanup(
        currentVersionString: String,
        currentBundleURL: URL? = nil,
        channel: AppUpdateChannel = .stable,
        now: Date = Date()
    ) -> HydratedUpdateState {
        hydrateCacheIfNeeded()
        sweepOrphanedWorkDirectories()
        sweepExpiredSwapScripts(now: now)
        let lastSwapError = consumeLastSwapError()
        let lastSwapLogDiagnostic = inspectRecentSwapLogDiagnostic(now: now)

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
                    } else if !channel.accepts(manifest.release) {
                        AppLogCenter.shared.info(
                            category: .app,
                            source: Self.logSource,
                            "Purging staged update \(manifest.release.tagName) ineligible for channel '\(channel.rawValue)'"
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

        let normalizedRepo = try? GitHubReleaseUpdater.validateRepository(repository)
        let matchedCache = normalizedRepo.flatMap { matchingCache(repository: $0, channel: channel) }

        let validCachedAvailableRelease: GitHubReleaseInfo? = {
            guard let currentVersion,
                  let cache = matchedCache,
                  let cachedRelease = cache.cachedRelease,
                  channel.accepts(cachedRelease),
                  cachedRelease.version > currentVersion
            else {
                return nil
            }
            return cachedRelease
        }()

        let activeBackoffUntil: Date? = {
            if let until = matchedCache?.backoffUntil, until > now {
                return until
            }
            return nil
        }()

        return HydratedUpdateState(
            channel: channel,
            stagedManifest: validManifest,
            stagedAppURL: validStagedAppURL,
            cachedAvailableRelease: validCachedAvailableRelease,
            lastCheckedAt: matchedCache?.lastCheckedAt,
            backoffUntil: activeBackoffUntil,
            lastSwapError: lastSwapError,
            lastSwapLogDiagnostic: lastSwapLogDiagnostic
        )
    }

    /// Discards any on-disk staged update whose release is ineligible for `channel` (or corrupted),
    /// ensuring switching from `.nightly`/`.beta` back to `.stable` never leaves a prerelease staged
    /// for silent swap-on-quit. Returns `true` if a staged bundle was removed.
    @discardableResult
    public func discardIneligibleStagedUpdate(for channel: AppUpdateChannel) -> Bool {
        let fm = FileManager.default
        let manifestURL = paths.updateStagedManifestURL
        guard fm.fileExists(atPath: manifestURL.path) else {
            return false
        }
        do {
            let manifest = try AtomicFileStore.readJSON(StagedUpdateManifest.self, from: manifestURL)
            guard !channel.accepts(manifest.release) else {
                return false
            }
            AppLogCenter.shared.info(
                category: .app,
                source: Self.logSource,
                "Discarding staged update \(manifest.release.tagName) ineligible for channel '\(channel.rawValue)'"
            )
            clearStagingDirectory()
            return true
        } catch {
            Self.logger.warning(
                "Discarding unreadable staged manifest while switching to channel '\(channel.rawValue, privacy: .public)': \(error.localizedDescription, privacy: .private)"
            )
            clearStagingDirectory()
            return true
        }
    }

    /// Pessimistically persists `newChannel` to `updates/channel-preference.json`, invalidates any
    /// in-flight update check generation, and discards any staged bundle ineligible for `newChannel`.
    /// Returns `true` if an ineligible staged bundle was discarded.
    @discardableResult
    public func switchChannel(
        to newChannel: AppUpdateChannel,
        now: Date = Date()
    ) async throws -> Bool {
        try await channelStore.save(newChannel, now: now)
        checkGeneration &+= 1
        return discardIneligibleStagedUpdate(for: newChannel)
    }

    /// Returns whether an automatic background check is due for `channel` under the throttle & backoff window.
    public func isAutomaticCheckDue(
        channel: AppUpdateChannel = .stable,
        now: Date = Date()
    ) -> Bool {
        hydrateCacheIfNeeded()
        guard let normalizedRepo = try? GitHubReleaseUpdater.validateRepository(repository),
              let cache = matchingCache(repository: normalizedRepo, channel: channel)
        else {
            return true
        }
        if let backoffUntil = cache.backoffUntil, backoffUntil > now {
            return false
        }
        return now.timeIntervalSince(cache.lastCheckedAt) >= checkInterval
    }

    /// Persists a backoff window after a download or staging failure so automatic retries respect cooldown.
    public func recordDownloadFailureBackoff(
        channel: AppUpdateChannel = .stable,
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
        let previousCache = matchingCache(repository: normalizedRepo, channel: channel)
        let interval = max(0, backoffSeconds ?? defaultBackoffInterval)
        recordFailureBackoff(
            repository: normalizedRepo,
            channel: channel,
            previousCache: previousCache,
            backoffSeconds: interval,
            now: now
        )
    }

    /// Returns `true` when no active backoff window is blocking automatic checks/downloads at `now`.
    public func isBackoffElapsed(
        channel: AppUpdateChannel? = nil,
        now: Date = Date()
    ) -> Bool {
        hydrateCacheIfNeeded()
        let relevantCache: PersistedUpdateCheckCache?
        if let channel {
            guard let normalizedRepo = try? GitHubReleaseUpdater.validateRepository(repository) else {
                return true
            }
            relevantCache = matchingCache(repository: normalizedRepo, channel: channel)
        } else {
            relevantCache = inMemoryCache
        }
        guard let backoffUntil = relevantCache?.backoffUntil else {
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
            channel: cache.channel,
            etag: cache.etag,
            cachedRelease: cache.cachedRelease,
            lastCheckedAt: cache.lastCheckedAt,
            backoffUntil: nil
        )
        persistCache(updated)
    }

    /// Queries GitHub Releases for `channel` with channel-isolated conditional `If-None-Match` (`ETag`) caching.
    ///
    /// - `.stable` queries `/releases/latest` and strictly validates `!draft && !prerelease && !version.isPrerelease`,
    ///   falling back fail-closed to `/releases?per_page=30` if an ineligible entry or HTTP 404 is returned.
    /// - `.beta` and `.nightly` query `/releases?per_page=30` and choose the highest compliant `AppSemanticVersion`.
    /// - Switching `channel` immediately invalidates cache reuse (zero cross-channel ETag or release leakage).
    /// - `304 Not Modified` consumes zero GitHub API rate-limit quota and reuses the verified channel-matched release.
    /// - `403`/`429` records `Retry-After` / `X-RateLimit-Reset` backoff to protect shared proxy IPs.
    public func checkForUpdate(
        currentVersionString: String,
        route: HTTPProxyRoute,
        channel: AppUpdateChannel = .stable,
        now: Date = Date()
    ) async throws -> AppUpdateCheckResult {
        guard let currentVersion = AppSemanticVersion(parsing: currentVersionString) else {
            throw GitHubReleaseUpdaterError.invalidVersion(currentVersionString)
        }

        let normalizedRepo = try GitHubReleaseUpdater.validateRepository(repository)

        hydrateCacheIfNeeded()
        let previousCache = matchingCache(repository: normalizedRepo, channel: channel)
        checkGeneration &+= 1
        let generation = checkGeneration

        if channel == .stable {
            let apiURL = try GitHubReleaseUpdater.latestReleaseAPIURL(
                normalizedRepository: normalizedRepo,
                originalRepository: repository
            )
            var request = GitHubReleaseUpdater.makeGitHubAPIRequest(url: apiURL)

            // Only attach `If-None-Match` when a channel-matched, eligible parsed release is cached.
            if let previousCache,
               let cachedRelease = previousCache.cachedRelease,
               AppUpdateChannel.stable.accepts(cachedRelease),
               let etag = previousCache.etag,
               !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            let response = try await executeCheckRequest(
                request: request,
                route: route,
                maxBytes: GitHubReleaseUpdater.maxAPIResponseBytes,
                normalizedRepo: normalizedRepo,
                channel: .stable,
                previousCache: previousCache,
                generation: generation,
                now: now
            )

            // Case A: 304 Not Modified (zero GitHub API rate-limit consumption)
            if response.statusCode == 304 {
                guard let previousCache,
                      let cachedRelease = previousCache.cachedRelease,
                      AppUpdateChannel.stable.accepts(cachedRelease)
                else {
                    throw GitHubReleaseUpdaterError.networkFailed("Unexpected HTTP 304 without cached release")
                }

                if checkGeneration == generation {
                    let updatedCache = PersistedUpdateCheckCache(
                        repository: normalizedRepo,
                        architecture: architecture,
                        channel: .stable,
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
                        channel: .stable,
                        previousCache: matchingCache(repository: normalizedRepo, channel: .stable) ?? previousCache,
                        backoffSeconds: backoffSeconds,
                        now: now
                    )
                }
                AppLogCenter.shared.warning(
                    category: .app,
                    source: Self.logSource,
                    "GitHub Releases API rate limited (HTTP \(response.statusCode), channel=stable, backoffSeconds=\(Int(backoffSeconds)))"
                )
                throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retryAfter)
            }

            // Case C: 404 on /releases/latest (e.g. repo currently only has prereleases) -> fail-closed list fallback.
            if response.statusCode == 404 {
                AppLogCenter.shared.info(
                    category: .app,
                    source: Self.logSource,
                    "/releases/latest returned HTTP 404 for stable channel; falling back to /releases list"
                )
                return try await checkForUpdateFromReleasesList(
                    currentVersion: currentVersion,
                    normalizedRepo: normalizedRepo,
                    route: route,
                    channel: .stable,
                    previousCache: nil,
                    allowConditionalETag: false,
                    storeETag: false,
                    generation: generation,
                    now: now
                )
            }

            guard (200...299).contains(response.statusCode) else {
                if checkGeneration == generation {
                    recordFailureBackoff(
                        repository: normalizedRepo,
                        channel: .stable,
                        previousCache: matchingCache(repository: normalizedRepo, channel: .stable) ?? previousCache,
                        backoffSeconds: defaultBackoffInterval,
                        now: now
                    )
                }
                AppLogCenter.shared.warning(
                    category: .app,
                    source: Self.logSource,
                    "GitHub Releases API returned HTTP \(response.statusCode) for channel=stable"
                )
                throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
            }

            // Case D: 2xx fresh payload — validate strict stable eligibility BEFORE committing ETag/cache.
            let validation: GitHubReleaseUpdater.LatestReleaseStableValidationResult
            do {
                validation = try GitHubReleaseUpdater.parseLatestReleaseCheckedForStable(
                    from: response.data,
                    architecture: architecture
                )
            } catch {
                if checkGeneration == generation {
                    recordFailureBackoff(
                        repository: normalizedRepo,
                        channel: .stable,
                        previousCache: matchingCache(repository: normalizedRepo, channel: .stable) ?? previousCache,
                        backoffSeconds: defaultBackoffInterval,
                        now: now
                    )
                }
                throw error
            }

            switch validation {
            case .eligible(let release):
                if checkGeneration == generation {
                    let updatedCache = PersistedUpdateCheckCache(
                        repository: normalizedRepo,
                        architecture: architecture,
                        channel: .stable,
                        etag: response.etag,
                        cachedRelease: release,
                        lastCheckedAt: now,
                        backoffUntil: nil
                    )
                    persistCache(updatedCache)
                }
                return compare(release: release, against: currentVersion)

            case .ineligiblePrereleaseOrDraft:
                AppLogCenter.shared.warning(
                    category: .app,
                    source: Self.logSource,
                    "/releases/latest returned a draft or prerelease payload for stable channel; falling back to /releases list"
                )
                return try await checkForUpdateFromReleasesList(
                    currentVersion: currentVersion,
                    normalizedRepo: normalizedRepo,
                    route: route,
                    channel: .stable,
                    previousCache: nil,
                    allowConditionalETag: false,
                    storeETag: false,
                    generation: generation,
                    now: now
                )
            }
        }

        // `.beta` / `.nightly`: query `/releases?per_page=30` with channel-isolated ETag caching.
        return try await checkForUpdateFromReleasesList(
            currentVersion: currentVersion,
            normalizedRepo: normalizedRepo,
            route: route,
            channel: channel,
            previousCache: previousCache,
            allowConditionalETag: true,
            storeETag: true,
            generation: generation,
            now: now
        )
    }

    private func executeCheckRequest(
        request: URLRequest,
        route: HTTPProxyRoute,
        maxBytes: Int64,
        normalizedRepo: String,
        channel: AppUpdateChannel,
        previousCache: PersistedUpdateCheckCache?,
        generation: UInt64,
        now: Date
    ) async throws -> HTTPByteResponse {
        do {
            return try await checkTransport(request, route, maxBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as HTTPClientError {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    channel: channel,
                    previousCache: matchingCache(repository: normalizedRepo, channel: channel) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        } catch {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    channel: channel,
                    previousCache: matchingCache(repository: normalizedRepo, channel: channel) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw GitHubReleaseUpdaterError.networkFailed(error.localizedDescription)
        }
    }

    private func checkForUpdateFromReleasesList(
        currentVersion: AppSemanticVersion,
        normalizedRepo: String,
        route: HTTPProxyRoute,
        channel: AppUpdateChannel,
        previousCache: PersistedUpdateCheckCache?,
        allowConditionalETag: Bool,
        storeETag: Bool,
        generation: UInt64,
        now: Date
    ) async throws -> AppUpdateCheckResult {
        let listURL = try GitHubReleaseUpdater.releasesListAPIURL(
            normalizedRepository: normalizedRepo,
            originalRepository: repository,
            perPage: GitHubReleaseUpdater.releasesListPerPage
        )
        var request = GitHubReleaseUpdater.makeGitHubAPIRequest(url: listURL)

        if allowConditionalETag,
           let previousCache,
           let cachedRelease = previousCache.cachedRelease,
           channel.accepts(cachedRelease),
           let etag = previousCache.etag,
           !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let response = try await executeCheckRequest(
            request: request,
            route: route,
            maxBytes: GitHubReleaseUpdater.maxAPIResponseBytes * 2,
            normalizedRepo: normalizedRepo,
            channel: channel,
            previousCache: previousCache,
            generation: generation,
            now: now
        )

        if response.statusCode == 304 {
            guard allowConditionalETag,
                  let previousCache,
                  let cachedRelease = previousCache.cachedRelease,
                  channel.accepts(cachedRelease)
            else {
                throw GitHubReleaseUpdaterError.networkFailed("Unexpected HTTP 304 without cached release")
            }

            if checkGeneration == generation {
                let updatedCache = PersistedUpdateCheckCache(
                    repository: normalizedRepo,
                    architecture: architecture,
                    channel: channel,
                    etag: storeETag ? (response.etag ?? previousCache.etag) : nil,
                    cachedRelease: cachedRelease,
                    lastCheckedAt: now,
                    backoffUntil: nil
                )
                persistCache(updatedCache)
            }
            return compare(release: cachedRelease, against: currentVersion)
        }

        if response.statusCode == 403 || response.statusCode == 429 {
            let retryAfter = GitHubReleaseUpdater.computeRetryAfterSeconds(from: response, now: now)
            let backoffSeconds = max(retryAfter ?? defaultBackoffInterval, 60)
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    channel: channel,
                    previousCache: matchingCache(repository: normalizedRepo, channel: channel) ?? previousCache,
                    backoffSeconds: backoffSeconds,
                    now: now
                )
            }
            AppLogCenter.shared.warning(
                category: .app,
                source: Self.logSource,
                "GitHub Releases list API rate limited (HTTP \(response.statusCode), channel=\(channel.rawValue), backoffSeconds=\(Int(backoffSeconds)))"
            )
            throw GitHubReleaseUpdaterError.rateLimited(retryAfterSeconds: retryAfter)
        }

        guard (200...299).contains(response.statusCode) else {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    channel: channel,
                    previousCache: matchingCache(repository: normalizedRepo, channel: channel) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            AppLogCenter.shared.warning(
                category: .app,
                source: Self.logSource,
                "GitHub Releases list API returned HTTP \(response.statusCode) for channel=\(channel.rawValue)"
            )
            throw GitHubReleaseUpdaterError.networkFailed("GitHub API HTTP \(response.statusCode)")
        }

        let bestRelease: GitHubReleaseInfo?
        do {
            bestRelease = try GitHubReleaseUpdater.parseBestRelease(
                fromReleasesListJSON: response.data,
                channel: channel,
                architecture: architecture
            )
        } catch {
            if checkGeneration == generation {
                recordFailureBackoff(
                    repository: normalizedRepo,
                    channel: channel,
                    previousCache: matchingCache(repository: normalizedRepo, channel: channel) ?? previousCache,
                    backoffSeconds: defaultBackoffInterval,
                    now: now
                )
            }
            throw error
        }

        guard let bestRelease else {
            if checkGeneration == generation {
                let emptyCache = PersistedUpdateCheckCache(
                    repository: normalizedRepo,
                    architecture: architecture,
                    channel: channel,
                    etag: nil,
                    cachedRelease: nil,
                    lastCheckedAt: now,
                    backoffUntil: nil
                )
                persistCache(emptyCache)
            }
            AppLogCenter.shared.info(
                category: .app,
                source: Self.logSource,
                "No eligible releases found for channel '\(channel.rawValue)' (arch=\(architecture)); treating v\(currentVersion) as up to date"
            )
            return .upToDate(current: currentVersion, latestTag: currentVersion.tagString)
        }

        if checkGeneration == generation {
            let updatedCache = PersistedUpdateCheckCache(
                repository: normalizedRepo,
                architecture: architecture,
                channel: channel,
                etag: storeETag ? response.etag : nil,
                cachedRelease: bestRelease,
                lastCheckedAt: now,
                backoffUntil: nil
            )
            persistCache(updatedCache)
        }
        return compare(release: bestRelease, against: currentVersion)
    }

    public func stageUpdate(
        release: GitHubReleaseInfo,
        currentBundleURL: URL,
        route: HTTPProxyRoute,
        origin: AppUpdateTriggerOrigin,
        channel: AppUpdateChannel = .stable,
        onStage: @escaping @Sendable (AppUpdateInstallStage, Double) -> Void
    ) async throws -> AppUpdateStageOutcome {
        guard channel.accepts(release) else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(
                "Release \(release.tagName) is not eligible for update channel '\(channel.rawValue)'"
            )
        }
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
        channel: AppUpdateChannel = .stable,
        onProgress: @escaping @Sendable (AppUpdateInstallStage, HTTPFileDownloadProgress?) -> Void
    ) async throws -> AppUpdateStageOutcome {
        guard channel.accepts(release) else {
            throw GitHubReleaseUpdaterError.invalidReleasePayload(
                "Release \(release.tagName) is not eligible for update channel '\(channel.rawValue)'"
            )
        }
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

    /// Inspects `updates/last-swap.log` on cold start for a recent (<= 24h) timeout, rollback, or
    /// failure in the most recent swap run, returning a concise single-line summary for `AppLogCenter`.
    private func inspectRecentSwapLogDiagnostic(now: Date) -> String? {
        let fm = FileManager.default
        let logURL = paths.updateLastSwapLogURL
        guard fm.fileExists(atPath: logURL.path) else {
            return nil
        }
        guard let values = try? logURL.resourceValues(forKeys: [.contentModificationDateKey]),
              let modifiedAt = values.contentModificationDate,
              now.timeIntervalSince(modifiedAt) <= 24 * 60 * 60
        else {
            return nil
        }
        guard let data = try? AtomicFileStore.readData(at: logURL),
              let raw = String(data: data, encoding: .utf8)
        else {
            return nil
        }

        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }

        let sessionLines: ArraySlice<String>
        if let lastStartIdx = lines.lastIndex(where: { $0.contains("Starting atomic swap") }) {
            sessionLines = lines[lastStartIdx...]
        } else {
            sessionLines = lines.suffix(12)
        }

        let succeeded = sessionLines.contains { line in
            line.contains("Updated app launched successfully") || line.contains("Atomic swap completed")
        }
        if succeeded {
            return nil
        }

        let failureTokens = [
            "Timed out after",
            "ERROR:",
            "CRITICAL:",
            "failed",
            "Failed",
            "rolling back",
            "Refused symbolic link",
            "missing or invalid",
            "aborting"
        ]
        let matchingFailures = sessionLines.filter { line in
            failureTokens.contains { line.contains($0) }
        }
        guard !matchingFailures.isEmpty else {
            return nil
        }

        let joined = matchingFailures.suffix(3).joined(separator: " | ")
        let maxChars = 420
        if joined.count > maxChars {
            return String(joined.prefix(maxChars)) + "…"
        }
        return joined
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

    private func matchingCache(
        repository: String,
        channel: AppUpdateChannel
    ) -> PersistedUpdateCheckCache? {
        guard let cache = inMemoryCache,
              cache.schemaVersion == PersistedUpdateCheckCache.currentSchemaVersion,
              cache.repository == repository,
              cache.architecture == architecture,
              cache.channel == channel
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
        channel: AppUpdateChannel,
        previousCache: PersistedUpdateCheckCache?,
        backoffSeconds: TimeInterval,
        now: Date
    ) {
        let updated = PersistedUpdateCheckCache(
            repository: repository,
            architecture: architecture,
            channel: channel,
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
