public import Foundation
public import HimalayaCore
internal import Darwin
internal import os

/// Network routing policy for remote model pricing catalog refreshes.
public enum PricingNetworkPolicy: Sendable, Equatable {
    /// Route through the specified fail-closed external proxy configuration.
    case useProxy(ProxyConfig, transport: AppProxyTransport = .socks5)
    /// Route via macOS system proxy / transparent gateway (falls back to system network when unset).
    case systemProxy
    /// Connect directly via HTTPS without consulting proxy settings (explicit opt-in / tests).
    case direct
    /// Fail-closed policy (when proxy routing is strictly required and unavailable):
    /// MUST NOT issue any network request; immediately throws `PricingRefreshError.blockedFailClosed`.
    case blockedFailClosed
}

/// Honest per-tier attempt status for the 3-tier pricing chain (`models.dev -> LiteLLM -> bundledSnapshot`).
///
/// Uses strictly existing `PricingRefreshFailureKind` values without fabricating fine-grained network labels.
public enum PricingTierAttemptStatus: Sendable, Equatable, Hashable {
    case active
    case standby
    case failed(PricingRefreshFailureKind)

    public var failureKind: PricingRefreshFailureKind? {
        if case .failed(let kind) = self {
            return kind
        }
        return nil
    }
}

/// Diagnostic snapshot of the 3-tier pricing chain (`models.dev -> LiteLLM -> bundledSnapshot`).
///
/// Honors `PricingCatalogMachine`'s non-degradation invariant without modifying its 45-state machine:
/// - When remote refresh fails AND a verified remote cache already exists, `retainedStaleRemoteCache` is `true`
///   and `bundledSnapshot` remains `.standby` (cached remote catalog stays active; bundled floor does not take over).
/// - Only when no remote cache exists does `bundledSnapshot` become `.active` (`retainedStaleRemoteCache == false`).
public struct PricingTierAttemptReport: Sendable, Equatable, Hashable {
    public let modelsDev: PricingTierAttemptStatus
    public let liteLLM: PricingTierAttemptStatus
    public let bundledSnapshot: PricingTierAttemptStatus
    public let retainedStaleRemoteCache: Bool

    public init(
        modelsDev: PricingTierAttemptStatus,
        liteLLM: PricingTierAttemptStatus,
        bundledSnapshot: PricingTierAttemptStatus,
        retainedStaleRemoteCache: Bool = false
    ) {
        self.modelsDev = modelsDev
        self.liteLLM = liteLLM
        self.bundledSnapshot = bundledSnapshot
        self.retainedStaleRemoteCache = retainedStaleRemoteCache
    }

    /// Cold baseline before any remote cache is hydrated or fetched: bundled offline snapshot takes over.
    public static let bundledOnly = PricingTierAttemptReport(
        modelsDev: .standby,
        liteLLM: .standby,
        bundledSnapshot: .active,
        retainedStaleRemoteCache: false
    )

    /// Reconstructs the 3-tier status from hydrated disk cache state (`ModelPricingService.loadCachedState`).
    public static func forHydratedCache(
        source: RemotePricingSource?,
        isStale: Bool
    ) -> PricingTierAttemptReport {
        guard let source else {
            return .bundledOnly
        }
        switch source {
        case .modelsDev:
            return PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: isStale
            )
        case .liteLLM:
            return PricingTierAttemptReport(
                modelsDev: .standby,
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: isStale
            )
        }
    }

    /// Constructs an honest failure report when an outer wrapper (e.g. task timeout) aborts before
    /// `ModelPricingService.refreshRemote` returns, preserving the non-degradation invariant.
    public static func externalFailure(
        _ kind: PricingRefreshFailureKind,
        hasRemoteCache: Bool
    ) -> PricingTierAttemptReport {
        PricingTierAttemptReport(
            modelsDev: .failed(kind),
            liteLLM: .standby,
            bundledSnapshot: hasRemoteCache ? .standby : .active,
            retainedStaleRemoteCache: hasRemoteCache
        )
    }
}

/// Successful result of a remote pricing catalog refresh attempt.
public struct PricingRefreshOutcome: Sendable, Equatable {
    public let catalog: PricingCatalog
    public let source: RemotePricingSource
    public let wasNotModified: Bool
    public let refreshedAt: Date
    public let tierReport: PricingTierAttemptReport

    public init(
        catalog: PricingCatalog,
        source: RemotePricingSource,
        wasNotModified: Bool,
        refreshedAt: Date,
        tierReport: PricingTierAttemptReport? = nil
    ) {
        self.catalog = catalog
        self.source = source
        self.wasNotModified = wasNotModified
        self.refreshedAt = refreshedAt
        self.tierReport = tierReport ?? Self.defaultTierReport(for: source)
    }

    public static func defaultTierReport(for source: RemotePricingSource) -> PricingTierAttemptReport {
        switch source {
        case .modelsDev:
            return PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        case .liteLLM:
            return PricingTierAttemptReport(
                modelsDev: .standby,
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        }
    }
}

/// Complete persisted remote pricing state combining compact catalog and per-URL refresh metadata.
public struct PersistedPricingState: Sendable, Equatable, Codable {
    public let schemaVersion: Int
    public let catalog: PricingCatalog
    public let lastSource: RemotePricingSource
    public let lastSuccessfulRefreshAt: Date
    public let etagsByURL: [String: String]

    public init(
        schemaVersion: Int = ModelPricingService.cacheSchemaVersion,
        catalog: PricingCatalog,
        lastSource: RemotePricingSource,
        lastSuccessfulRefreshAt: Date,
        etagsByURL: [String: String]
    ) {
        self.schemaVersion = schemaVersion
        self.catalog = catalog
        self.lastSource = lastSource
        self.lastSuccessfulRefreshAt = lastSuccessfulRefreshAt
        self.etagsByURL = etagsByURL
    }
}

/// Concrete single-tier failure detail mapped cleanly to `PricingRefreshFailureKind`.
public enum PricingRefreshFailureReason: Sendable, Equatable, Hashable {
    case blockedFailClosed
    case networkError(String)
    case httpError(statusCode: Int, url: String)
    case responseTooLarge(limit: Int64)
    case invalidPayload(String)
    case implausibleCatalog(source: RemotePricingSource)
    case persistenceFailed(String)

    public var failureKind: PricingRefreshFailureKind {
        switch self {
        case .blockedFailClosed:
            return .proxyBlockedFailClosed
        case .networkError:
            return .networkError
        case .httpError:
            return .httpError
        case .responseTooLarge:
            return .responseTooLarge
        case .invalidPayload, .persistenceFailed:
            return .invalidPayload
        case .implausibleCatalog:
            return .implausibleCatalog
        }
    }

    public var message: String {
        switch self {
        case .blockedFailClosed:
            return "Remote pricing refresh blocked by fail-closed proxy policy"
        case .networkError(let detail):
            return "Remote pricing network error: \(detail)"
        case .httpError(let statusCode, let url):
            return "Remote pricing endpoint \(url) returned HTTP \(statusCode)"
        case .responseTooLarge(let limit):
            return "Remote pricing payload exceeded maximum allowed size (\(limit) bytes)"
        case .invalidPayload(let detail):
            return "Remote pricing payload invalid: \(detail)"
        case .implausibleCatalog(let source):
            return "Remote pricing catalog from \(source.rawValue) failed plausibility validation"
        case .persistenceFailed(let detail):
            return "Failed persisting pricing catalog cache: \(detail)"
        }
    }
}

/// Typed failure surface for `ModelPricingService`, mapped cleanly to `PricingRefreshFailureKind`
/// while preserving both `primaryReason` (`models.dev`) and `reason` (`LiteLLM` / terminal) plus `tierReport`.
public struct PricingRefreshError: LocalizedError, Sendable, Equatable {
    public typealias Reason = PricingRefreshFailureReason

    public let reason: Reason
    public let primaryReason: Reason?
    public let tierReport: PricingTierAttemptReport

    public init(
        reason: Reason,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport
    ) {
        self.reason = reason
        self.primaryReason = primaryReason
        self.tierReport = tierReport
    }

    public var failureKind: PricingRefreshFailureKind {
        reason.failureKind
    }

    public var primaryFailureKind: PricingRefreshFailureKind? {
        primaryReason?.failureKind ?? tierReport.modelsDev.failureKind
    }

    public var fallbackFailureKind: PricingRefreshFailureKind? {
        tierReport.liteLLM.failureKind
    }

    public var errorDescription: String? {
        if let primaryReason {
            return "\(reason.message) (primary models.dev error: \(primaryReason.message))"
        }
        return reason.message
    }

    public static let blockedFailClosed = PricingRefreshError.makeBlockedFailClosed(retainedStaleRemoteCache: false)

    public static func makeBlockedFailClosed(retainedStaleRemoteCache: Bool) -> PricingRefreshError {
        PricingRefreshError(
            reason: .blockedFailClosed,
            primaryReason: nil,
            tierReport: PricingTierAttemptReport(
                modelsDev: .failed(.proxyBlockedFailClosed),
                liteLLM: .failed(.proxyBlockedFailClosed),
                bundledSnapshot: retainedStaleRemoteCache ? .standby : .active,
                retainedStaleRemoteCache: retainedStaleRemoteCache
            )
        )
    }

    public static func networkError(
        _ detail: String,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .networkError,
            hasRemoteCache: false
        )
        return PricingRefreshError(reason: .networkError(detail), primaryReason: primaryReason, tierReport: resolvedReport)
    }

    public static func httpError(
        statusCode: Int,
        url: String,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .httpError,
            hasRemoteCache: false
        )
        return PricingRefreshError(
            reason: .httpError(statusCode: statusCode, url: url),
            primaryReason: primaryReason,
            tierReport: resolvedReport
        )
    }

    public static func responseTooLarge(
        limit: Int64,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .responseTooLarge,
            hasRemoteCache: false
        )
        return PricingRefreshError(
            reason: .responseTooLarge(limit: limit),
            primaryReason: primaryReason,
            tierReport: resolvedReport
        )
    }

    public static func invalidPayload(
        _ detail: String,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .invalidPayload,
            hasRemoteCache: false
        )
        return PricingRefreshError(
            reason: .invalidPayload(detail),
            primaryReason: primaryReason,
            tierReport: resolvedReport
        )
    }

    public static func implausibleCatalog(
        source: RemotePricingSource,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .implausibleCatalog,
            hasRemoteCache: false
        )
        return PricingRefreshError(
            reason: .implausibleCatalog(source: source),
            primaryReason: primaryReason,
            tierReport: resolvedReport
        )
    }

    public static func persistenceFailed(
        _ detail: String,
        primaryReason: Reason? = nil,
        tierReport: PricingTierAttemptReport? = nil
    ) -> PricingRefreshError {
        let resolvedReport = tierReport ?? PricingTierAttemptReport.externalFailure(
            .invalidPayload,
            hasRemoteCache: false
        )
        return PricingRefreshError(
            reason: .persistenceFailed(detail),
            primaryReason: primaryReason,
            tierReport: resolvedReport
        )
    }
}

/// Dynamic model pricing service orchestrating Primary (`models.dev`) -> Fallback (`LiteLLM`) ->
/// Bundled Offline Snapshot (`BundledPricingSnapshot.defaultCatalog`).
///
/// Guarantees:
/// - Strict fail-closed proxy compliance (`PricingNetworkPolicy.blockedFailClosed` issues zero network requests).
/// - Per-URL `ETag` isolation so `models.dev` and `LiteLLM` never collide.
/// - Split persistence (`pricing-catalog.json` + `pricing-meta.json`): HTTP `304 Not Modified` updates
///   ONLY `pricing-meta.json` without rewriting `pricing-catalog.json`.
/// - Anti-shrinkage protection: validates `isPlausibleRefresh()` and merges previous remote cache
///   via `mergingFallbackPricing(from:)` BEFORE atomically persisting compact JSON (`< 40 KB`) and ETags.
/// - Always merges `BundledPricingSnapshot.defaultCatalog` as floor so bundled models and effective-date
///   rate schedules never vanish.
public actor ModelPricingService {
    public typealias Transport = @Sendable (URLRequest, ProxyConfig?, Int64) async throws -> HTTPByteResponse
    public typealias RouteTransport = @Sendable (URLRequest, HTTPProxyRoute, Set<String>, Int64) async throws -> HTTPByteResponse

    public static let cacheSchemaVersion: Int = 1
    public static let defaultPrimaryURL = URL(string: "https://models.dev/api.json")!
    public static let defaultFallbackURL = URL(
        string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"
    )!
    public static let defaultAllowedHosts: Set<String> = [
        "models.dev",
        "raw.githubusercontent.com"
    ]
    public static let defaultTTL: TimeInterval = 24 * 60 * 60
    public static let defaultBackoffInterval: TimeInterval = 15 * 60
    public static let defaultMaxResponseBytes: Int64 = ProxyAwareHTTPClient.defaultMaxResponseBytes

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ModelPricingService")

    public static let defaultRouteTransport: RouteTransport = { request, route, allowedHosts, maxBytes in
        try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes
        )
    }

    public static let defaultTransport: Transport = { request, proxyConfig, maxBytes in
        let route: HTTPProxyRoute = proxyConfig.map { .appProxy($0, transport: .socks5) } ?? .direct
        return try await defaultRouteTransport(request, route, defaultAllowedHosts, maxBytes)
    }

    public static func defaultCacheDirectory(paths: AppSupportPaths = AppSupportPaths()) -> URL {
        paths.rootURL.appendingPathComponent("usage", isDirectory: true)
    }

    public static func catalogFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("pricing-catalog.json", isDirectory: false)
    }

    public static func metadataFileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("pricing-meta.json", isDirectory: false)
    }

    public nonisolated let cacheDirectory: URL?
    public nonisolated let ttl: TimeInterval
    public nonisolated let backoffInterval: TimeInterval
    public nonisolated let primaryURL: URL
    public nonisolated let fallbackURL: URL
    public nonisolated let maxResponseBytes: Int64

    private let routeTransport: RouteTransport
    private let allowedHosts: Set<String>
    private var inMemoryState: PersistedPricingState?
    private var hasAttemptedDiskHydration: Bool = false
    private var refreshGeneration: UInt64 = 0

    public init(
        cacheDirectory: URL? = nil,
        ttl: TimeInterval = ModelPricingService.defaultTTL,
        backoffInterval: TimeInterval = ModelPricingService.defaultBackoffInterval,
        primaryURL: URL = ModelPricingService.defaultPrimaryURL,
        fallbackURL: URL = ModelPricingService.defaultFallbackURL,
        maxResponseBytes: Int64 = ModelPricingService.defaultMaxResponseBytes,
        transport: Transport? = nil,
        routeTransport: RouteTransport? = nil
    ) {
        self.cacheDirectory = cacheDirectory
        self.ttl = max(0, ttl)
        self.backoffInterval = max(0, backoffInterval)
        self.primaryURL = primaryURL
        self.fallbackURL = fallbackURL
        self.maxResponseBytes = max(1, maxResponseBytes)
        var hosts = Self.defaultAllowedHosts
        if let primaryHost = primaryURL.host?.lowercased(), !primaryHost.isEmpty {
            hosts.insert(primaryHost)
        }
        if let fallbackHost = fallbackURL.host?.lowercased(), !fallbackHost.isEmpty {
            hosts.insert(fallbackHost)
        }
        self.allowedHosts = hosts
        if let routeTransport {
            self.routeTransport = routeTransport
        } else if let transport {
            self.routeTransport = { request, route, _, maxBytes in
                let legacyConfig: ProxyConfig? = switch route {
                case .appProxy(let cfg, _):
                    cfg
                case .systemProxy, .direct:
                    nil
                }
                return try await transport(request, legacyConfig, maxBytes)
            }
        } else {
            self.routeTransport = Self.defaultRouteTransport
        }
    }

    /// Loads the active cached pricing state (hydrating from disk once if available), always merging
    /// `BundledPricingSnapshot.defaultCatalog` as the guaranteed offline floor.
    public func loadCachedState(
        now: Date = Date()
    ) -> (
        catalog: PricingCatalog,
        source: RemotePricingSource?,
        isStale: Bool,
        lastRefreshedAt: Date?
    ) {
        hydrateFromDiskIfNeeded()

        guard let state = inMemoryState else {
            return (
                catalog: BundledPricingSnapshot.defaultCatalog,
                source: nil,
                isStale: true,
                lastRefreshedAt: nil
            )
        }

        let effectiveCatalog = state.catalog.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog)
        let elapsed = now.timeIntervalSince(state.lastSuccessfulRefreshAt)
        let isStale = elapsed >= ttl
        return (
            catalog: effectiveCatalog,
            source: state.lastSource,
            isStale: isStale,
            lastRefreshedAt: state.lastSuccessfulRefreshAt
        )
    }

    /// Returns a snapshot of the raw persisted remote pricing state (excluding bundled-only floor), if present.
    public func persistedStateSnapshot() -> PersistedPricingState? {
        hydrateFromDiskIfNeeded()
        return inMemoryState
    }

    /// Refreshes remote pricing starting with Primary (`models.dev`) and automatically falling back
    /// to Fallback (`LiteLLM`) on primary failure.
    ///
    /// Preserves the previous verified remote cache intact whenever validation fails or both feeds fail.
    public func refreshRemote(
        policy: PricingNetworkPolicy,
        now: Date = Date()
    ) async throws -> PricingRefreshOutcome {
        let route: HTTPProxyRoute
        switch policy {
        case .blockedFailClosed:
            hydrateFromDiskIfNeeded()
            Self.logger.info("Skipping remote pricing refresh: fail-closed proxy policy active")
            throw PricingRefreshError.makeBlockedFailClosed(retainedStaleRemoteCache: inMemoryState != nil)
        case .direct:
            route = .direct
        case .systemProxy:
            route = .systemProxy
        case .useProxy(let config, let transport):
            route = .appProxy(config, transport: transport)
        }

        try Task.checkCancellation()
        hydrateFromDiskIfNeeded()
        refreshGeneration &+= 1
        let generation = refreshGeneration

        // 1. Primary feed: models.dev
        let primaryReason: PricingRefreshFailureReason
        do {
            return try await fetchAndApplySource(
                source: .modelsDev,
                url: primaryURL,
                route: route,
                now: now,
                expectedGeneration: generation,
                primaryFailureKind: nil
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as SourceFetchFailure {
            primaryReason = failure.reason
            Self.logger.warning(
                "Primary pricing feed (models.dev) failed: \(failure.reason.message, privacy: .private); attempting LiteLLM fallback"
            )
        } catch let error as PricingRefreshError {
            primaryReason = error.reason
            Self.logger.warning(
                "Primary pricing feed (models.dev) failed: \(error.reason.message, privacy: .private); attempting LiteLLM fallback"
            )
        } catch {
            primaryReason = .networkError(error.localizedDescription)
            Self.logger.warning(
                "Primary pricing feed (models.dev) failed unexpectedly: \(error.localizedDescription, privacy: .private); attempting LiteLLM fallback"
            )
        }

        try Task.checkCancellation()
        guard refreshGeneration == generation else {
            let hasRemoteCache = (inMemoryState != nil)
            throw PricingRefreshError(
                reason: primaryReason,
                primaryReason: nil,
                tierReport: PricingTierAttemptReport(
                    modelsDev: .failed(primaryReason.failureKind),
                    liteLLM: .standby,
                    bundledSnapshot: hasRemoteCache ? .standby : .active,
                    retainedStaleRemoteCache: hasRemoteCache
                )
            )
        }

        // 2. Fallback feed: LiteLLM
        let fallbackReason: PricingRefreshFailureReason
        do {
            return try await fetchAndApplySource(
                source: .liteLLM,
                url: fallbackURL,
                route: route,
                now: now,
                expectedGeneration: generation,
                primaryFailureKind: primaryReason.failureKind
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as SourceFetchFailure {
            fallbackReason = failure.reason
        } catch let fallbackError as PricingRefreshError {
            fallbackReason = fallbackError.reason
        } catch {
            fallbackReason = .networkError(error.localizedDescription)
        }

        Self.logger.error(
            "Fallback pricing feed (LiteLLM) also failed: \(fallbackReason.message, privacy: .private) (primary error: \(primaryReason.message, privacy: .private))"
        )
        let hasRemoteCache = (inMemoryState != nil)
        throw PricingRefreshError(
            reason: fallbackReason,
            primaryReason: primaryReason,
            tierReport: PricingTierAttemptReport(
                modelsDev: .failed(primaryReason.failureKind),
                liteLLM: .failed(fallbackReason.failureKind),
                bundledSnapshot: hasRemoteCache ? .standby : .active,
                retainedStaleRemoteCache: hasRemoteCache
            )
        )
    }

    // MARK: - Private Fetch, Validation & Split Persistence

    private struct SourceFetchFailure: Error, Sendable {
        let reason: PricingRefreshFailureReason
    }

    private struct PricingMetadataRecord: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let lastSource: RemotePricingSource
        let lastSuccessfulRefreshAt: Date
        let etagsByURL: [String: String]
    }

    private func fetchAndApplySource(
        source: RemotePricingSource,
        url: URL,
        route: HTTPProxyRoute,
        now: Date,
        expectedGeneration: UInt64,
        primaryFailureKind: PricingRefreshFailureKind?
    ) async throws -> PricingRefreshOutcome {
        let previousState = inMemoryState
        let urlKey = url.absoluteString
        let successTierReport: PricingTierAttemptReport = switch source {
        case .modelsDev:
            PricingTierAttemptReport(
                modelsDev: .active,
                liteLLM: .standby,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        case .liteLLM:
            PricingTierAttemptReport(
                modelsDev: primaryFailureKind.map { .failed($0) } ?? .standby,
                liteLLM: .active,
                bundledSnapshot: .standby,
                retainedStaleRemoteCache: false
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya/1.0", forHTTPHeaderField: "User-Agent")

        // Only send `If-None-Match` when a valid cached remote catalog exists, was last populated
        // by THIS same source, and has an ETag for THIS URL.
        // Guarding `previousState.lastSource == source` guarantees that recovering from fallback
        // (`.liteLLM`) back to primary (`.modelsDev`) omits `If-None-Match` so a full `200 OK`
        // rebuilds the authoritative primary catalog instead of accepting `304` over LiteLLM rates.
        if let previousState,
           previousState.lastSource == source,
           let storedETag = previousState.etagsByURL[urlKey],
           !storedETag.isEmpty {
            request.setValue(storedETag, forHTTPHeaderField: "If-None-Match")
        }

        let response: HTTPByteResponse
        do {
            response = try await routeTransport(request, route, allowedHosts, maxResponseBytes)
        } catch is CancellationError {
            throw CancellationError()
        } catch let clientError as HTTPClientError {
            throw SourceFetchFailure(reason: mapHTTPClientError(clientError))
        } catch let pricingError as PricingRefreshError {
            throw SourceFetchFailure(reason: pricingError.reason)
        } catch {
            throw SourceFetchFailure(reason: .networkError(error.localizedDescription))
        }

        // Case A: 304 Not Modified — update ONLY metadata timestamp (`pricing-meta.json`),
        // NEVER rewrite `pricing-catalog.json`, NEVER fabricate a remote cache from bundled-only,
        // and NEVER accept `304` when the cached catalog came from a different source.
        if response.statusCode == 304 {
            guard let previousState, previousState.lastSource == source else {
                throw SourceFetchFailure(reason: .httpError(statusCode: 304, url: urlKey))
            }

            var updatedETags = previousState.etagsByURL
            if let returnedETag = response.etag?.trimmingCharacters(in: .whitespacesAndNewlines),
               !returnedETag.isEmpty {
                updatedETags[urlKey] = returnedETag
            }

            let updatedState = PersistedPricingState(
                schemaVersion: Self.cacheSchemaVersion,
                catalog: previousState.catalog,
                lastSource: source,
                lastSuccessfulRefreshAt: now,
                etagsByURL: updatedETags
            )

            if refreshGeneration == expectedGeneration {
                try persistMetadataOnly(from: updatedState)
                inMemoryState = updatedState
            }

            let effectiveCatalog = updatedState.catalog.mergingFallbackPricing(
                from: BundledPricingSnapshot.defaultCatalog
            )
            return PricingRefreshOutcome(
                catalog: effectiveCatalog,
                source: source,
                wasNotModified: true,
                refreshedAt: now,
                tierReport: successTierReport
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            throw SourceFetchFailure(reason: .httpError(statusCode: response.statusCode, url: urlKey))
        }

        // Case B: 2xx payload — parse, validate plausibility, merge previous catalog, persist atomically.
        let parsed: PricingCatalog
        do {
            switch source {
            case .modelsDev:
                parsed = try PricingCatalog.parseModelsDevJSON(response.data, generatedAt: now)
            case .liteLLM:
                parsed = try PricingCatalog.parseLiteLLMJSON(response.data, generatedAt: now)
            }
        } catch let parseError as PricingCatalogParseError {
            throw SourceFetchFailure(reason: .invalidPayload("Failed parsing \(source.rawValue) JSON: \(parseError)"))
        } catch {
            throw SourceFetchFailure(
                reason: .invalidPayload("Failed parsing \(source.rawValue) JSON: \(error.localizedDescription)")
            )
        }

        guard parsed.isPlausibleRefresh() else {
            throw SourceFetchFailure(reason: .implausibleCatalog(source: source))
        }

        // Merge with previous verified remote catalog so retired/omitted upstream models survive.
        let baselineState = (refreshGeneration == expectedGeneration ? inMemoryState : previousState) ?? previousState
        let mergedRemoteCatalog: PricingCatalog
        if let previousCatalog = baselineState?.catalog {
            mergedRemoteCatalog = parsed.mergingFallbackPricing(from: previousCatalog)
        } else {
            mergedRemoteCatalog = parsed
        }

        if refreshGeneration == expectedGeneration {
            var updatedETags = baselineState?.etagsByURL ?? [:]
            if let newETag = response.etag?.trimmingCharacters(in: .whitespacesAndNewlines), !newETag.isEmpty {
                updatedETags[urlKey] = newETag
            } else {
                updatedETags.removeValue(forKey: urlKey)
            }

            let newState = PersistedPricingState(
                schemaVersion: Self.cacheSchemaVersion,
                catalog: mergedRemoteCatalog,
                lastSource: source,
                lastSuccessfulRefreshAt: now,
                etagsByURL: updatedETags
            )

            // Atomically persist catalog first, then metadata + per-URL ETag ONLY after validation succeeds
            // and only if this refresh generation is still current.
            try persistFullState(newState)
            inMemoryState = newState
        }

        let effectiveCatalog = mergedRemoteCatalog.mergingFallbackPricing(
            from: BundledPricingSnapshot.defaultCatalog
        )
        return PricingRefreshOutcome(
            catalog: effectiveCatalog,
            source: source,
            wasNotModified: false,
            refreshedAt: now,
            tierReport: successTierReport
        )
    }

    private func mapHTTPClientError(_ error: HTTPClientError) -> PricingRefreshFailureReason {
        switch error {
        case .responseTooLarge(let limit):
            return .responseTooLarge(limit: limit)
        case .invalidHTTPResponse:
            return .invalidPayload("Expected HTTPURLResponse")
        case .invalidProxyConfiguration(let detail):
            return .networkError(detail)
        case .insecureURL(let url):
            return .networkError("Refused non-HTTPS pricing URL: \(url)")
        case .networkFailed(let detail):
            return .networkError(detail)
        }
    }

    // MARK: - Split Atomic Disk Persistence (`pricing-catalog.json` + `pricing-meta.json`)

    private func hydrateFromDiskIfNeeded() {
        guard !hasAttemptedDiskHydration else { return }
        hasAttemptedDiskHydration = true

        guard let directory = cacheDirectory else {
            return
        }

        let catalogURL = Self.catalogFileURL(in: directory)
        let metaURL = Self.metadataFileURL(in: directory)

        let catalogData: Data
        let metaData: Data
        do {
            catalogData = try AtomicFileStore.readData(at: catalogURL)
            metaData = try AtomicFileStore.readData(at: metaURL)
        } catch let error as AtomicFileStoreError {
            if case .openFailed(let code, _) = error, code == ENOENT {
                return
            }
            Self.logger.warning(
                "Unable to hydrate persisted pricing cache from \(directory.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return
        } catch {
            Self.logger.warning(
                "Unable to hydrate persisted pricing cache from \(directory.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
            )
            return
        }

        let decoder = Self.makeJSONDecoder()
        do {
            let catalog = try decoder.decode(PricingCatalog.self, from: catalogData)
            let meta = try decoder.decode(PricingMetadataRecord.self, from: metaData)
            guard meta.schemaVersion == Self.cacheSchemaVersion,
                  catalog.schemaVersion == PricingCatalog.currentSchemaVersion,
                  catalog.isPlausibleRefresh() else {
                Self.logger.warning("Persisted pricing cache failed schema or plausibility check; ignoring disk cache")
                return
            }
            inMemoryState = PersistedPricingState(
                schemaVersion: meta.schemaVersion,
                catalog: catalog,
                lastSource: meta.lastSource,
                lastSuccessfulRefreshAt: meta.lastSuccessfulRefreshAt,
                etagsByURL: meta.etagsByURL
            )
        } catch {
            Self.logger.warning(
                "Failed decoding persisted pricing cache JSON: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    private func persistFullState(_ state: PersistedPricingState) throws {
        guard let directory = cacheDirectory else { return }

        let encoder = Self.makeCompactJSONEncoder()
        let catalogData: Data
        let metaData: Data
        do {
            catalogData = try encoder.encode(state.catalog)
            let metaRecord = PricingMetadataRecord(
                schemaVersion: state.schemaVersion,
                lastSource: state.lastSource,
                lastSuccessfulRefreshAt: state.lastSuccessfulRefreshAt,
                etagsByURL: state.etagsByURL
            )
            metaData = try encoder.encode(metaRecord)
        } catch {
            Self.logger.error("Failed encoding pricing state: \(error.localizedDescription, privacy: .private)")
            throw SourceFetchFailure(reason: .persistenceFailed(error.localizedDescription))
        }

        let catalogURL = Self.catalogFileURL(in: directory)
        let metaURL = Self.metadataFileURL(in: directory)
        do {
            try AtomicFileStore.writeAtomically(catalogData, to: catalogURL, permissions: 0o600)
            try AtomicFileStore.writeAtomically(metaData, to: metaURL, permissions: 0o600)
        } catch {
            Self.logger.error("Failed atomically writing pricing cache: \(error.localizedDescription, privacy: .private)")
            throw SourceFetchFailure(reason: .persistenceFailed(error.localizedDescription))
        }
    }

    private func persistMetadataOnly(from state: PersistedPricingState) throws {
        guard let directory = cacheDirectory else { return }

        let encoder = Self.makeCompactJSONEncoder()
        let metaData: Data
        do {
            let metaRecord = PricingMetadataRecord(
                schemaVersion: state.schemaVersion,
                lastSource: state.lastSource,
                lastSuccessfulRefreshAt: state.lastSuccessfulRefreshAt,
                etagsByURL: state.etagsByURL
            )
            metaData = try encoder.encode(metaRecord)
        } catch {
            Self.logger.error("Failed encoding pricing metadata: \(error.localizedDescription, privacy: .private)")
            throw SourceFetchFailure(reason: .persistenceFailed(error.localizedDescription))
        }

        let metaURL = Self.metadataFileURL(in: directory)
        do {
            try AtomicFileStore.writeAtomically(metaData, to: metaURL, permissions: 0o600)
        } catch {
            Self.logger.error("Failed atomically writing pricing metadata: \(error.localizedDescription, privacy: .private)")
            throw SourceFetchFailure(reason: .persistenceFailed(error.localizedDescription))
        }
    }

    private static func makeCompactJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
