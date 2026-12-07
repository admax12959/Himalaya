public import Foundation
public import HimalayaCore
internal import Darwin
internal import os

/// Network routing policy for remote model pricing catalog refreshes.
public enum PricingNetworkPolicy: Sendable, Equatable {
    case useProxy(ProxyConfig, transport: AppProxyTransport = .socks5)
    case systemProxy
    case direct
    case blockedFailClosed
}

/// Honest per-tier attempt status for the 3-tier pricing chain (`models.dev -> LiteLLM -> bundledSnapshot`).
public enum PricingTierAttemptStatus: Sendable, Equatable, Hashable {
    case active, standby, failed(PricingRefreshFailureKind)

    public var failureKind: PricingRefreshFailureKind? {
        if case .failed(let kind) = self { return kind }
        return nil
    }
}

/// Diagnostic snapshot of the 3-tier pricing chain (`models.dev -> LiteLLM -> bundledSnapshot`).
public struct PricingTierAttemptReport: Sendable, Equatable, Hashable {
    public let modelsDev: PricingTierAttemptStatus
    public let liteLLM: PricingTierAttemptStatus
    public let bundledSnapshot: PricingTierAttemptStatus
    public let retainedStaleRemoteCache: Bool

    public init(
        modelsDev: PricingTierAttemptStatus, liteLLM: PricingTierAttemptStatus,
        bundledSnapshot: PricingTierAttemptStatus, retainedStaleRemoteCache: Bool = false
    ) {
        self.modelsDev = modelsDev; self.liteLLM = liteLLM
        self.bundledSnapshot = bundledSnapshot; self.retainedStaleRemoteCache = retainedStaleRemoteCache
    }

    public static let bundledOnly = PricingTierAttemptReport(
        modelsDev: .standby, liteLLM: .standby, bundledSnapshot: .active, retainedStaleRemoteCache: false
    )

    public static func forHydratedCache(source: RemotePricingSource?, isStale: Bool) -> PricingTierAttemptReport {
        guard let source else { return .bundledOnly }
        return PricingTierAttemptReport(
            modelsDev: source == .modelsDev ? .active : .standby,
            liteLLM: source == .liteLLM ? .active : .standby,
            bundledSnapshot: .standby,
            retainedStaleRemoteCache: isStale
        )
    }

    public static func externalFailure(_ kind: PricingRefreshFailureKind, hasRemoteCache: Bool) -> PricingTierAttemptReport {
        PricingTierAttemptReport(
            modelsDev: .failed(kind), liteLLM: .standby,
            bundledSnapshot: hasRemoteCache ? .standby : .active, retainedStaleRemoteCache: hasRemoteCache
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
        catalog: PricingCatalog, source: RemotePricingSource, wasNotModified: Bool,
        refreshedAt: Date, tierReport: PricingTierAttemptReport? = nil
    ) {
        self.catalog = catalog; self.source = source; self.wasNotModified = wasNotModified
        self.refreshedAt = refreshedAt; self.tierReport = tierReport ?? Self.defaultTierReport(for: source)
    }

    public static func defaultTierReport(for source: RemotePricingSource) -> PricingTierAttemptReport {
        PricingTierAttemptReport.forHydratedCache(source: source, isStale: false)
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
        schemaVersion: Int = ModelPricingService.cacheSchemaVersion, catalog: PricingCatalog,
        lastSource: RemotePricingSource, lastSuccessfulRefreshAt: Date, etagsByURL: [String: String]
    ) {
        self.schemaVersion = schemaVersion; self.catalog = catalog; self.lastSource = lastSource
        self.lastSuccessfulRefreshAt = lastSuccessfulRefreshAt; self.etagsByURL = etagsByURL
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
        case .blockedFailClosed: .proxyBlockedFailClosed
        case .networkError: .networkError
        case .httpError: .httpError
        case .responseTooLarge: .responseTooLarge
        case .invalidPayload, .persistenceFailed: .invalidPayload
        case .implausibleCatalog: .implausibleCatalog
        }
    }

    public var message: String {
        switch self {
        case .blockedFailClosed: "Remote pricing refresh blocked by fail-closed proxy policy"
        case .networkError(let detail): "Remote pricing network error: \(detail)"
        case .httpError(let statusCode, let url): "Remote pricing endpoint \(url) returned HTTP \(statusCode)"
        case .responseTooLarge(let limit): "Remote pricing payload exceeded maximum allowed size (\(limit) bytes)"
        case .invalidPayload(let detail): "Remote pricing payload invalid: \(detail)"
        case .implausibleCatalog(let source): "Remote pricing catalog from \(source.rawValue) failed plausibility validation"
        case .persistenceFailed(let detail): "Failed persisting pricing catalog cache: \(detail)"
        }
    }
}

/// Typed failure surface for `ModelPricingService`.
public struct PricingRefreshError: LocalizedError, Sendable, Equatable {
    public typealias Reason = PricingRefreshFailureReason

    public let reason: Reason
    public let primaryReason: Reason?
    public let tierReport: PricingTierAttemptReport

    public init(reason: Reason, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport) {
        self.reason = reason; self.primaryReason = primaryReason; self.tierReport = tierReport
    }

    public var failureKind: PricingRefreshFailureKind { reason.failureKind }
    public var primaryFailureKind: PricingRefreshFailureKind? { primaryReason?.failureKind ?? tierReport.modelsDev.failureKind }
    public var fallbackFailureKind: PricingRefreshFailureKind? { tierReport.liteLLM.failureKind }
    public var errorDescription: String? {
        primaryReason.map { "\(reason.message) (primary models.dev error: \($0.message))" } ?? reason.message
    }

    public static let blockedFailClosed = PricingRefreshError.makeBlockedFailClosed(retainedStaleRemoteCache: false)

    public static func makeBlockedFailClosed(retainedStaleRemoteCache: Bool) -> PricingRefreshError {
        PricingRefreshError(
            reason: .blockedFailClosed, primaryReason: nil,
            tierReport: PricingTierAttemptReport(
                modelsDev: .failed(.proxyBlockedFailClosed), liteLLM: .failed(.proxyBlockedFailClosed),
                bundledSnapshot: retainedStaleRemoteCache ? .standby : .active, retainedStaleRemoteCache: retainedStaleRemoteCache
            )
        )
    }

    private static func make(_ reason: Reason, primaryReason: Reason?, tierReport: PricingTierAttemptReport?) -> PricingRefreshError {
        PricingRefreshError(reason: reason, primaryReason: primaryReason, tierReport: tierReport ?? .externalFailure(reason.failureKind, hasRemoteCache: false))
    }

    public static func networkError(_ detail: String, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.networkError(detail), primaryReason: primaryReason, tierReport: tierReport)
    }
    public static func httpError(statusCode: Int, url: String, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.httpError(statusCode: statusCode, url: url), primaryReason: primaryReason, tierReport: tierReport)
    }
    public static func responseTooLarge(limit: Int64, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.responseTooLarge(limit: limit), primaryReason: primaryReason, tierReport: tierReport)
    }
    public static func invalidPayload(_ detail: String, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.invalidPayload(detail), primaryReason: primaryReason, tierReport: tierReport)
    }
    public static func implausibleCatalog(source: RemotePricingSource, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.implausibleCatalog(source: source), primaryReason: primaryReason, tierReport: tierReport)
    }
    public static func persistenceFailed(_ detail: String, primaryReason: Reason? = nil, tierReport: PricingTierAttemptReport? = nil) -> PricingRefreshError {
        make(.persistenceFailed(detail), primaryReason: primaryReason, tierReport: tierReport)
    }
}

/// Dynamic model pricing service orchestrating Primary (`models.dev`) -> Fallback (`LiteLLM`) -> Bundled Snapshot.
public actor ModelPricingService {
    public typealias Transport = @Sendable (URLRequest, ProxyConfig?, Int64) async throws -> HTTPByteResponse
    public typealias RouteTransport = @Sendable (URLRequest, HTTPProxyRoute, Set<String>, Int64) async throws -> HTTPByteResponse

    public static let cacheSchemaVersion: Int = 1
    public static let defaultPrimaryURL = URL(string: "https://models.dev/api.json")!
    public static let defaultFallbackURL = URL(string: "https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json")!
    public static let defaultAllowedHosts: Set<String> = ["models.dev", "raw.githubusercontent.com"]
    public static let defaultTTL: TimeInterval = 24 * 60 * 60
    public static let defaultBackoffInterval: TimeInterval = 15 * 60
    public static let defaultMaxResponseBytes: Int64 = ProxyAwareHTTPClient.defaultMaxResponseBytes

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ModelPricingService")

    public static let defaultRouteTransport: RouteTransport = { request, route, allowedHosts, maxBytes in
        try await ProxyAwareHTTPClient.fetchBytesLimited(request: request, route: route, allowedHosts: allowedHosts, maxBytes: maxBytes)
    }
    public static let defaultTransport: Transport = { request, proxyConfig, maxBytes in
        try await defaultRouteTransport(request, proxyConfig.map { .appProxy($0, transport: .socks5) } ?? .direct, defaultAllowedHosts, maxBytes)
    }
    public static func defaultCacheDirectory(paths: AppSupportPaths = AppSupportPaths()) -> URL {
        paths.rootURL.appendingPathComponent("usage", isDirectory: true)
    }
    public static func catalogFileURL(in directory: URL) -> URL { directory.appendingPathComponent("pricing-catalog.json", isDirectory: false) }
    public static func metadataFileURL(in directory: URL) -> URL { directory.appendingPathComponent("pricing-meta.json", isDirectory: false) }

    public nonisolated let cacheDirectory: URL?
    public nonisolated let ttl: TimeInterval
    public nonisolated let backoffInterval: TimeInterval
    public nonisolated let primaryURL: URL
    public nonisolated let fallbackURL: URL
    public nonisolated let maxResponseBytes: Int64

    private let routeTransport: RouteTransport
    private let allowedHosts: Set<String>
    private var inMemoryState: PersistedPricingState?
    private var hasAttemptedDiskHydration = false
    private var refreshGeneration: UInt64 = 0

    public init(
        cacheDirectory: URL? = nil, ttl: TimeInterval = ModelPricingService.defaultTTL,
        backoffInterval: TimeInterval = ModelPricingService.defaultBackoffInterval,
        primaryURL: URL = ModelPricingService.defaultPrimaryURL, fallbackURL: URL = ModelPricingService.defaultFallbackURL,
        maxResponseBytes: Int64 = ModelPricingService.defaultMaxResponseBytes,
        transport: Transport? = nil, routeTransport: RouteTransport? = nil
    ) {
        self.cacheDirectory = cacheDirectory; self.ttl = max(0, ttl); self.backoffInterval = max(0, backoffInterval)
        self.primaryURL = primaryURL; self.fallbackURL = fallbackURL; self.maxResponseBytes = max(1, maxResponseBytes)
        var hosts = Self.defaultAllowedHosts
        for url in [primaryURL, fallbackURL] {
            if let h = url.host?.lowercased(), !h.isEmpty { hosts.insert(h) }
        }
        self.allowedHosts = hosts
        if let routeTransport { self.routeTransport = routeTransport }
        else if let transport {
            self.routeTransport = { req, route, _, maxBytes in
                try await transport(req, { if case .appProxy(let c, _) = route { return c }; return nil }(), maxBytes)
            }
        } else { self.routeTransport = Self.defaultRouteTransport }
    }

    public func loadCachedState(now: Date = Date()) -> (catalog: PricingCatalog, source: RemotePricingSource?, isStale: Bool, lastRefreshedAt: Date?) {
        hydrateFromDiskIfNeeded()
        guard let state = inMemoryState else { return (BundledPricingSnapshot.defaultCatalog, nil, true, nil) }
        return (
            state.catalog.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog),
            state.lastSource, now.timeIntervalSince(state.lastSuccessfulRefreshAt) >= ttl, state.lastSuccessfulRefreshAt
        )
    }

    public func persistedStateSnapshot() -> PersistedPricingState? { hydrateFromDiskIfNeeded(); return inMemoryState }

    public func refreshRemote(policy: PricingNetworkPolicy, now: Date = Date()) async throws -> PricingRefreshOutcome {
        let route: HTTPProxyRoute
        switch policy {
        case .blockedFailClosed:
            hydrateFromDiskIfNeeded()
            Self.logger.info("Skipping remote pricing refresh: fail-closed proxy policy active")
            throw PricingRefreshError.makeBlockedFailClosed(retainedStaleRemoteCache: inMemoryState != nil)
        case .direct: route = .direct
        case .systemProxy: route = .systemProxy
        case .useProxy(let config, let transport): route = .appProxy(config, transport: transport)
        }

        try Task.checkCancellation()
        hydrateFromDiskIfNeeded()
        refreshGeneration &+= 1
        let generation = refreshGeneration

        let primaryReason: PricingRefreshFailureReason
        switch try await attemptSource(.modelsDev, url: primaryURL, route: route, now: now, expectedGeneration: generation, primaryFailureKind: nil) {
        case .success(let outcome): return outcome
        case .failure(let reason):
            primaryReason = reason
            Self.logger.warning("Primary pricing feed (models.dev) failed: \(reason.message, privacy: .private); attempting LiteLLM fallback")
        }

        try Task.checkCancellation()
        guard refreshGeneration == generation else {
            let hasCache = (inMemoryState != nil)
            throw PricingRefreshError(
                reason: primaryReason, primaryReason: nil,
                tierReport: PricingTierAttemptReport(
                    modelsDev: .failed(primaryReason.failureKind), liteLLM: .standby,
                    bundledSnapshot: hasCache ? .standby : .active, retainedStaleRemoteCache: hasCache
                )
            )
        }

        let fallbackReason: PricingRefreshFailureReason
        switch try await attemptSource(.liteLLM, url: fallbackURL, route: route, now: now, expectedGeneration: generation, primaryFailureKind: primaryReason.failureKind) {
        case .success(let outcome): return outcome
        case .failure(let reason): fallbackReason = reason
        }

        Self.logger.error("Fallback pricing feed (LiteLLM) also failed: \(fallbackReason.message, privacy: .private)")
        let hasCache = (inMemoryState != nil)
        throw PricingRefreshError(
            reason: fallbackReason, primaryReason: primaryReason,
            tierReport: PricingTierAttemptReport(
                modelsDev: .failed(primaryReason.failureKind), liteLLM: .failed(fallbackReason.failureKind),
                bundledSnapshot: hasCache ? .standby : .active, retainedStaleRemoteCache: hasCache
            )
        )
    }

    // MARK: - Private Fetch, Validation & Split Persistence

    private struct SourceFetchFailure: Error, Sendable { let reason: PricingRefreshFailureReason }
    private struct PricingMetadataRecord: Codable, Equatable, Sendable {
        let schemaVersion: Int, lastSource: RemotePricingSource, lastSuccessfulRefreshAt: Date, etagsByURL: [String: String]
    }

    private enum SourceAttemptOutcome { case success(PricingRefreshOutcome), failure(PricingRefreshFailureReason) }

    private func attemptSource(
        _ source: RemotePricingSource, url: URL, route: HTTPProxyRoute,
        now: Date, expectedGeneration: UInt64, primaryFailureKind: PricingRefreshFailureKind?
    ) async throws -> SourceAttemptOutcome {
        do {
            return .success(try await fetchAndApplySource(
                source: source, url: url, route: route, now: now,
                expectedGeneration: expectedGeneration, primaryFailureKind: primaryFailureKind
            ))
        } catch is CancellationError { throw CancellationError() }
        catch let f as SourceFetchFailure { return .failure(f.reason) }
        catch let e as PricingRefreshError { return .failure(e.reason) }
        catch { return .failure(.networkError(error.localizedDescription)) }
    }

    private func fetchAndApplySource(
        source: RemotePricingSource, url: URL, route: HTTPProxyRoute,
        now: Date, expectedGeneration: UInt64, primaryFailureKind: PricingRefreshFailureKind?
    ) async throws -> PricingRefreshOutcome {
        let previousState = inMemoryState
        let urlKey = url.absoluteString
        let successReport = PricingTierAttemptReport(
            modelsDev: source == .modelsDev ? .active : (primaryFailureKind.map { .failed($0) } ?? .standby),
            liteLLM: source == .liteLLM ? .active : .standby, bundledSnapshot: .standby, retainedStaleRemoteCache: false
        )

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Himalaya/1.0", forHTTPHeaderField: "User-Agent")
        if let previousState, previousState.lastSource == source, let etag = previousState.etagsByURL[urlKey], !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let response: HTTPByteResponse
        do { response = try await routeTransport(request, route, allowedHosts, maxResponseBytes) }
        catch is CancellationError { throw CancellationError() }
        catch let e as HTTPClientError { throw SourceFetchFailure(reason: mapHTTPClientError(e)) }
        catch let e as PricingRefreshError { throw SourceFetchFailure(reason: e.reason) }
        catch { throw SourceFetchFailure(reason: .networkError(error.localizedDescription)) }

        if response.statusCode == 304 {
            guard let previousState, previousState.lastSource == source else {
                throw SourceFetchFailure(reason: .httpError(statusCode: 304, url: urlKey))
            }
            var updatedETags = previousState.etagsByURL
            if let etag = response.etag?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty { updatedETags[urlKey] = etag }
            let updatedState = PersistedPricingState(
                schemaVersion: Self.cacheSchemaVersion, catalog: previousState.catalog,
                lastSource: source, lastSuccessfulRefreshAt: now, etagsByURL: updatedETags
            )
            if refreshGeneration == expectedGeneration {
                try persist(updatedState, includeCatalog: false)
                inMemoryState = updatedState
            }
            return PricingRefreshOutcome(
                catalog: updatedState.catalog.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog),
                source: source, wasNotModified: true, refreshedAt: now, tierReport: successReport
            )
        }

        guard (200..<300).contains(response.statusCode) else {
            throw SourceFetchFailure(reason: .httpError(statusCode: response.statusCode, url: urlKey))
        }

        let parsed: PricingCatalog
        do {
            parsed = source == .modelsDev
                ? try PricingCatalog.parseModelsDevJSON(response.data, generatedAt: now)
                : try PricingCatalog.parseLiteLLMJSON(response.data, generatedAt: now)
        } catch {
            throw SourceFetchFailure(reason: .invalidPayload("Failed parsing \(source.rawValue) JSON: \(error)"))
        }
        guard parsed.isPlausibleRefresh() else { throw SourceFetchFailure(reason: .implausibleCatalog(source: source)) }

        let baselineState = (refreshGeneration == expectedGeneration ? inMemoryState : previousState) ?? previousState
        let mergedRemoteCatalog = baselineState.map { parsed.mergingFallbackPricing(from: $0.catalog) } ?? parsed

        if refreshGeneration == expectedGeneration {
            var updatedETags = baselineState?.etagsByURL ?? [:]
            if let newETag = response.etag?.trimmingCharacters(in: .whitespacesAndNewlines), !newETag.isEmpty {
                updatedETags[urlKey] = newETag
            } else { updatedETags.removeValue(forKey: urlKey) }
            let newState = PersistedPricingState(
                schemaVersion: Self.cacheSchemaVersion, catalog: mergedRemoteCatalog,
                lastSource: source, lastSuccessfulRefreshAt: now, etagsByURL: updatedETags
            )
            try persist(newState, includeCatalog: true)
            inMemoryState = newState
        }

        return PricingRefreshOutcome(
            catalog: mergedRemoteCatalog.mergingFallbackPricing(from: BundledPricingSnapshot.defaultCatalog),
            source: source, wasNotModified: false, refreshedAt: now, tierReport: successReport
        )
    }

    private func mapHTTPClientError(_ error: HTTPClientError) -> PricingRefreshFailureReason {
        switch error {
        case .responseTooLarge(let limit): .responseTooLarge(limit: limit)
        case .invalidHTTPResponse: .invalidPayload("Expected HTTPURLResponse")
        case .invalidProxyConfiguration(let detail): .networkError(detail)
        case .insecureURL(let url): .networkError("Refused non-HTTPS pricing URL: \(url)")
        case .networkFailed(let detail): .networkError(detail)
        }
    }

    // MARK: - Split Atomic Disk Persistence

    private func hydrateFromDiskIfNeeded() {
        guard !hasAttemptedDiskHydration else { return }
        hasAttemptedDiskHydration = true
        guard let directory = cacheDirectory else { return }
        let catalogData: Data, metaData: Data
        do {
            catalogData = try AtomicFileStore.readData(at: Self.catalogFileURL(in: directory))
            metaData = try AtomicFileStore.readData(at: Self.metadataFileURL(in: directory))
        } catch let error as AtomicFileStoreError {
            if case .openFailed(let code, _) = error, code == ENOENT { return }
            Self.logger.warning("Unable to hydrate persisted pricing cache: \(error.localizedDescription, privacy: .private)"); return
        } catch {
            Self.logger.warning("Unable to hydrate persisted pricing cache: \(error.localizedDescription, privacy: .private)"); return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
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
                schemaVersion: meta.schemaVersion, catalog: catalog, lastSource: meta.lastSource,
                lastSuccessfulRefreshAt: meta.lastSuccessfulRefreshAt, etagsByURL: meta.etagsByURL
            )
        } catch {
            Self.logger.warning("Failed decoding persisted pricing cache JSON: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func persist(_ state: PersistedPricingState, includeCatalog: Bool) throws {
        guard let directory = cacheDirectory else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        do {
            if includeCatalog {
                try AtomicFileStore.writeAtomically(try encoder.encode(state.catalog), to: Self.catalogFileURL(in: directory), permissions: 0o600)
            }
            let meta = PricingMetadataRecord(
                schemaVersion: state.schemaVersion, lastSource: state.lastSource,
                lastSuccessfulRefreshAt: state.lastSuccessfulRefreshAt, etagsByURL: state.etagsByURL
            )
            try AtomicFileStore.writeAtomically(try encoder.encode(meta), to: Self.metadataFileURL(in: directory), permissions: 0o600)
        } catch {
            Self.logger.error("Failed persisting pricing state: \(error.localizedDescription, privacy: .private)")
            throw SourceFetchFailure(reason: .persistenceFailed(error.localizedDescription))
        }
    }
}
