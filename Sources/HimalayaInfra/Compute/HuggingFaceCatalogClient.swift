public import Foundation
public import HimalayaCore
import CryptoKit
import os

/// Top-level convenience alias for `HuggingFaceCatalogClient.HFModelSearchResult`.
public typealias HFModelSearchResult = HuggingFaceCatalogClient.HFModelSearchResult

/// Proxy-enforced Hugging Face model catalog client built exclusively on `ProxyAwareHTTPClient`
/// (`allowFailover = false`, `waitsForConnectivity = false`, zero raw `Network.NWParameters` TLS).
///
/// Design invariants:
/// - Never guesses or fabricates VRAM figures: preserves partial real metadata (`weightsGBByQuant` even when
///   `kvCacheGB` is absent, and single-quantization GGUF repositories) while leaving truly missing fields `nil`.
/// - Resolves KV architecture dimensions for real GGUF repositories from inline `gguf` header metadata or
///   `cardData.base_model` / `base_model:*` tags without firing guaranteed-404 `/raw/main/config.json` probes.
/// - Coalesces concurrent lookups via singleflight and caches metadata in a bounded LRU + `ETag` store.
public struct HuggingFaceCatalogClient: Sendable {
    public typealias HTTPTransport = @Sendable (
        URLRequest,
        HTTPProxyRoute,
        Set<String>,
        Int64,
        TimeInterval
    ) async throws -> HTTPByteResponse

    /// Lightweight live search entry returned by `searchGGUFModels`.
    public struct HFModelSearchResult: Equatable, Hashable, Sendable, Identifiable, Codable {
        public var id: String { repoID }
        public let repoID: String
        public let downloads: Int
        public let likes: Int
        public let isGated: Bool

        public init(
            repoID: String,
            downloads: Int = 0,
            likes: Int = 0,
            isGated: Bool = false
        ) {
            self.repoID = repoID
            self.downloads = max(0, downloads)
            self.likes = max(0, likes)
            self.isGated = isGated
        }
    }

    public static let allowedHosts: Set<String> = ["huggingface.co"]
    public static let maxMetadataResponseBytes: Int64 = 4 * 1024 * 1024
    /// Matches `llama-server -c 32768` conservative A100-40GB / L4 window (promoted to `65536` for >=20 GiB models).
    public static let defaultContextLengthTokens: Double = 32_768.0
    public static let largeModelContextLengthTokens: Double = 65_536.0
    /// Matches `llama-server -ctk q8_0 -ctv q8_0` (`ggml` `block_q8_0`: 32 int8 + 2-byte fp16 scale = 34/32 bytes/elem).
    public static let q8_0KVBytesPerElement: Double = 34.0 / 32.0
    /// Above this sibling count, skips `?blobs=true` full git-blob expansion to avoid 4 MiB truncation.
    public static let maxSiblingsForBlobsExpansion: Int = 400

    private static let bytesPerGiB: Double = 1_073_741_824.0
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "HuggingFaceCatalogClient")

    private let httpTransport: HTTPTransport
    private let requestTimeout: TimeInterval
    private let defaultProxyConfigProvider: @Sendable () -> ProxyConfig
    private let cache: CatalogCacheActor

    public init(
        httpTransport: @escaping HTTPTransport = { request, route, allowedHosts, maxBytes, timeout in
            try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: request,
                route: route,
                allowedHosts: allowedHosts,
                maxBytes: maxBytes,
                requestTimeout: timeout,
                resourceTimeout: max(timeout, 15.0)
            )
        },
        requestTimeout: TimeInterval = 10.0,
        maxCacheEntries: Int = 64,
        metadataCacheTTL: TimeInterval = 300.0,
        searchCacheTTL: TimeInterval = 60.0,
        defaultProxyConfigProvider: @escaping @Sendable () -> ProxyConfig = { ProxyConfig(routingMode: .direct) }
    ) {
        self.httpTransport = httpTransport
        self.requestTimeout = max(0.1, requestTimeout)
        self.defaultProxyConfigProvider = defaultProxyConfigProvider
        self.cache = CatalogCacheActor(
            maxEntries: max(4, maxCacheEntries),
            metadataTTL: max(0.0, metadataCacheTTL),
            searchTTL: max(0.0, searchCacheTTL)
        )
    }

    /// Clears all in-memory metadata, ETag, base-config, and live-search caches (for testing or manual refresh).
    public func clearCache() async {
        await cache.clearAll()
    }

    /// Maps Himalaya's active `ProxyConfig` onto a fail-closed `HTTPProxyRoute`.
    /// External proxy modes always construct `.appProxy(config, transport: .socks5)` (which inside
    /// `ProxyAwareHTTPClient` sets `allowFailover = false`, `excludedDomains = []`, and `waitsForConnectivity = false`).
    public static func makeProxyRoute(for proxyConfig: ProxyConfig) -> HTTPProxyRoute {
        switch proxyConfig.routingMode {
        case .direct:
            return .direct
        case .externalProxy:
            return .appProxy(proxyConfig, transport: .socks5)
        }
    }

    /// Strictly validates `owner/repo` syntax without traversal or query injection.
    public static func normalizedRepoID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        for part in parts {
            let segment = String(part)
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains(".."),
                  segment.count <= 128,
                  segment.unicodeScalars.allSatisfy({ s in
                      (s >= "a" && s <= "z")
                          || (s >= "A" && s <= "Z")
                          || (s >= "0" && s <= "9")
                          || s == "-"
                          || s == "_"
                          || s == "."
                  })
            else {
                return nil
            }
        }
        return trimmed
    }

    // MARK: - 1. Model Metadata Lookup (LRU + ETag + Singleflight + Base-Model KV Probe)

    /// Fetches Hugging Face model metadata (`isGated`, concrete quantization weights, and KV cache estimate).
    /// Preserves real partial `weightsGBByQuant` even when `kvCacheGB` is absent, and falls back to anonymous
    /// verification on HTTP 401 so an expired `hfToken` never mislabels a public model as `isGated: true`.
    public func fetchModelMetadata(
        repoID: String,
        proxyConfig: ProxyConfig,
        hfToken: String? = nil
    ) async -> ComputeHFModelMetadata {
        let trimmedInput = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = Self.normalizedRepoID(trimmedInput) else {
            return Self.unknownMetadata(repoID: trimmedInput, isGated: false)
        }

        let sanitizedToken = Self.normalizedToken(hfToken)
        let key = MetadataCacheKey(
            repoID: normalized.lowercased(),
            tokenFingerprint: Self.tokenFingerprint(for: sanitizedToken)
        )

        if let fresh = await cache.freshMetadata(for: key) {
            return Self.rewrappingRepoCase(fresh, requestedRepoID: normalized)
        }

        let transport = self.httpTransport
        let timeout = self.requestTimeout
        let cacheRef = self.cache
        let route = Self.makeProxyRoute(for: proxyConfig)

        let outcome = await cache.coalesceMetadataFetch(for: key) { staleEntry in
            await Self.performMetadataFetch(
                normalizedRepoID: normalized,
                route: route,
                hfToken: sanitizedToken,
                staleEntry: staleEntry,
                httpTransport: transport,
                requestTimeout: timeout,
                cache: cacheRef
            )
        }

        return Self.rewrappingRepoCase(outcome, requestedRepoID: normalized)
    }

    // MARK: - 2. Live GGUF Keyword Search (Short TTL Cache + Singleflight + Proxy-Enforced)

    /// Searches Hugging Face Hub for GGUF repositories ranked by downloads descending:
    /// `/api/models?search=<query>&filter=gguf&sort=downloads&direction=-1&limit=<limit>`.
    public func searchGGUFModels(
        query: String,
        proxyConfig: ProxyConfig? = nil,
        hfToken: String? = nil,
        limit: Int = 8
    ) async throws -> [HFModelSearchResult] {
        try Task.checkCancellation()
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return []
        }

        let clampedLimit = min(max(1, limit), 50)
        let sanitizedToken = Self.normalizedToken(hfToken)
        let effectiveProxy = proxyConfig ?? defaultProxyConfigProvider()
        let route = Self.makeProxyRoute(for: effectiveProxy)

        let cacheKey = SearchCacheKey(
            normalizedQuery: trimmedQuery.lowercased(),
            limit: clampedLimit,
            tokenFingerprint: Self.tokenFingerprint(for: sanitizedToken)
        )

        if let cached = await cache.freshSearchResults(for: cacheKey) {
            return cached
        }

        guard var components = URLComponents(string: "https://huggingface.co/api/models") else {
            throw HTTPClientError.insecureURL("https://huggingface.co/api/models")
        }
        components.queryItems = [
            URLQueryItem(name: "search", value: trimmedQuery),
            URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "sort", value: "downloads"),
            URLQueryItem(name: "direction", value: "-1"),
            URLQueryItem(name: "limit", value: String(clampedLimit))
        ]
        guard let searchURL = components.url else {
            throw HTTPClientError.insecureURL("https://huggingface.co/api/models")
        }

        let transport = self.httpTransport
        let timeout = self.requestTimeout

        let results = try await cache.coalesceSearchFetch(for: cacheKey) {
            try Task.checkCancellation()
            var response = try await transport(
                Self.makeRequest(url: searchURL, hfToken: sanitizedToken),
                route,
                Self.allowedHosts,
                Self.maxMetadataResponseBytes,
                timeout
            )
            // If an expired/invalid token caused 401 on public catalog search, retry anonymously.
            if response.statusCode == 401, sanitizedToken != nil {
                try Task.checkCancellation()
                response = try await transport(
                    Self.makeRequest(url: searchURL, hfToken: nil),
                    route,
                    Self.allowedHosts,
                    Self.maxMetadataResponseBytes,
                    timeout
                )
            }
            try Task.checkCancellation()

            guard (200...299).contains(response.statusCode) else {
                throw HTTPClientError.networkFailed("HF GGUF search failed with HTTP \(response.statusCode)")
            }
            guard let rawArray = try? JSONSerialization.jsonObject(with: response.data) as? [[String: Any]] else {
                throw HTTPClientError.invalidHTTPResponse
            }

            var parsed: [HFModelSearchResult] = []
            var seenLower = Set<String>()
            parsed.reserveCapacity(min(clampedLimit, rawArray.count))

            for item in rawArray {
                let rawRepo = (item["id"] as? String) ?? (item["modelId"] as? String) ?? ""
                guard let validRepo = Self.normalizedRepoID(rawRepo) else {
                    continue
                }
                let lower = validRepo.lowercased()
                guard seenLower.insert(lower).inserted else {
                    continue
                }
                let downloads = max(0, Self.numericInt(item["downloads"]) ?? 0)
                let likes = max(0, Self.numericInt(item["likes"]) ?? 0)
                let isGated = Self.parseGatedFlag(from: item)
                parsed.append(
                    HFModelSearchResult(
                        repoID: validRepo,
                        downloads: downloads,
                        likes: likes,
                        isGated: isGated
                    )
                )
                if parsed.count >= clampedLimit {
                    break
                }
            }
            return parsed
        }

        try Task.checkCancellation()
        return results
    }

    // MARK: - 3. Token Verification (Accurate ProxyAwareHTTPClient Error & HTTP 429 Classification)

    /// Verifies a stored Hugging Face access token via `/api/whoami-v2` strictly over `ProxyAwareHTTPClient`.
    public func verifyToken(
        _ token: String,
        proxyConfig: ProxyConfig
    ) async -> ComputeCheckStatus {
        if Task.isCancelled {
            return .unchecked
        }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failed(.missing)
        }
        guard let url = URL(string: "https://huggingface.co/api/whoami-v2") else {
            return .failed(.unavailable)
        }
        let route = Self.makeProxyRoute(for: proxyConfig)
        let request = Self.makeRequest(url: url, hfToken: trimmed)

        for attempt in 0..<2 {
            if Task.isCancelled {
                return .unchecked
            }
            do {
                let response = try await httpTransport(
                    request,
                    route,
                    Self.allowedHosts,
                    256 * 1024,
                    requestTimeout
                )
                if Task.isCancelled {
                    return .unchecked
                }
                if (200...299).contains(response.statusCode) {
                    return .passed
                }
                if response.statusCode == 401 || response.statusCode == 403 {
                    return .failed(.invalid)
                }
                if response.statusCode == 429 {
                    let retryWait = Self.boundedRateLimitRetryDelay(
                        response: response,
                        requestTimeout: requestTimeout
                    )
                    if attempt == 0, let retryWait {
                        try? await Task.sleep(for: .milliseconds(Int((retryWait * 1000.0).rounded(.up))))
                        if Task.isCancelled {
                            return .unchecked
                        }
                        continue
                    }
                    Self.logger.warning("HF token verification rate-limited (HTTP 429)")
                    return .failed(.unavailable)
                }
                return .failed(.unavailable)
            } catch {
                return Self.classifyVerifyTokenError(error)
            }
        }
        return .failed(.unavailable)
    }

    static func classifyVerifyTokenError(_ error: any Error) -> ComputeCheckStatus {
        if Task.isCancelled || error is CancellationError {
            return .unchecked
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .unchecked
            case .timedOut:
                return .failed(.timeout)
            default:
                return .failed(.offline)
            }
        }
        if let httpError = error as? HTTPClientError {
            switch httpError {
            case .invalidProxyConfiguration, .insecureURL, .invalidHTTPResponse, .responseTooLarge:
                return .failed(.unavailable)
            case .networkFailed(let detail):
                let lower = detail.lowercased()
                if detail.contains("URLError(\(URLError.cancelled.rawValue))") || lower.contains("cancelled") || lower.contains("canceled") {
                    return .unchecked
                }
                if detail.contains("URLError(\(URLError.timedOut.rawValue))")
                    || lower.contains("timed out")
                    || lower.contains("timeout")
                {
                    return .failed(.timeout)
                }
                return .failed(.offline)
            }
        }
        return .failed(.offline)
    }

    private static func boundedRateLimitRetryDelay(
        response: HTTPByteResponse,
        requestTimeout: TimeInterval
    ) -> TimeInterval? {
        let maxBudget = min(2.0, max(0.05, requestTimeout * 0.5))
        if let retryAfter = response.retryAfterSeconds, retryAfter.isFinite {
            guard retryAfter <= maxBudget else { return nil }
            return max(0.02, retryAfter)
        }
        if let resetEpoch = response.rateLimitResetEpoch, resetEpoch.isFinite {
            let delta = resetEpoch - Date().timeIntervalSince1970
            guard delta <= maxBudget else { return nil }
            return max(0.02, delta)
        }
        return min(0.2, maxBudget)
    }

    // MARK: - Core Metadata Fetch Pipeline

    private static func performMetadataFetch(
        normalizedRepoID: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        staleEntry: CachedMetadataEntry?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval,
        cache: CatalogCacheActor
    ) async -> FetchPipelineOutcome {
        guard let modelAPIURL = URL(string: "https://huggingface.co/api/models/\(normalizedRepoID)") else {
            return FetchPipelineOutcome(
                metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false),
                etag: nil,
                shouldCache: false
            )
        }

        var effectiveToken = hfToken
        let initialRequest = makeRequest(
            url: modelAPIURL,
            hfToken: effectiveToken,
            ifNoneMatch: staleEntry?.etag
        )

        var modelResponse: HTTPByteResponse
        do {
            modelResponse = try await httpTransport(
                initialRequest,
                route,
                allowedHosts,
                maxMetadataResponseBytes,
                requestTimeout
            )
        } catch {
            logger.debug("HF model metadata fetch degraded to unknown: \(error.localizedDescription, privacy: .private)")
            return FetchPipelineOutcome(
                metadata: staleEntry?.metadata ?? unknownMetadata(repoID: normalizedRepoID, isGated: false),
                etag: staleEntry?.etag,
                shouldCache: false
            )
        }

        // ETag 304 Not Modified revalidation hit: refresh TTL with zero body/config re-download.
        if modelResponse.statusCode == 304, let staleEntry {
            return FetchPipelineOutcome(
                metadata: staleEntry.metadata,
                etag: modelResponse.etag ?? staleEntry.etag,
                shouldCache: true
            )
        }

        // Invalid/expired HF token on a public model returns HTTP 401: retry anonymously before marking gated!
        if modelResponse.statusCode == 401, effectiveToken != nil {
            effectiveToken = nil
            let anonRequest = makeRequest(url: modelAPIURL, hfToken: nil)
            if let anonResp = try? await httpTransport(
                anonRequest,
                route,
                allowedHosts,
                maxMetadataResponseBytes,
                requestTimeout
            ) {
                modelResponse = anonResp
            }
        }

        if modelResponse.statusCode == 401 || modelResponse.statusCode == 403 {
            let gatedMeta = unknownMetadata(repoID: normalizedRepoID, isGated: true)
            return FetchPipelineOutcome(metadata: gatedMeta, etag: modelResponse.etag, shouldCache: true)
        }

        guard (200...299).contains(modelResponse.statusCode),
              let modelJSON = try? JSONSerialization.jsonObject(with: modelResponse.data) as? [String: Any]
        else {
            return FetchPipelineOutcome(
                metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false),
                etag: nil,
                shouldCache: false
            )
        }

        let isGated = parseGatedFlag(from: modelJSON)
        var weightsByQuant = extractWeightsGBByQuant(from: modelJSON)

        // If `/api/models/<repo>` returned `.gguf` siblings without byte sizes (standard HF Hub non-blobs payload),
        // resolve sizes via bounded `?blobs=true` (small repos) or `/tree/main` (oversized repos > 400 siblings).
        if weightsByQuant == nil, hasGGUFSiblingsWithoutSizes(in: modelJSON) {
            weightsByQuant = await fetchGGUFWeightsAvoidingTruncation(
                repoID: normalizedRepoID,
                siblingCount: (modelJSON["siblings"] as? [[String: Any]])?.count ?? 0,
                route: route,
                hfToken: effectiveToken,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout
            )
        }

        // Choose realistic KV context length matched to ColabCLIRunner's adaptive `llama-server -c` window:
        // Models whose smallest weight >= 20 GiB only fit >= 40 GB GPUs where `CONTEXT_WINDOW = 65536`.
        let minWeightGB = weightsByQuant?.values.min() ?? 0.0
        let targetContext = (minWeightGB >= 20.0) ? largeModelContextLengthTokens : defaultContextLengthTokens

        // Resolve KV cache dimensions in priority order:
        // 1. Inline `config` transformer fields
        // 2. Inline `gguf` header architecture fields
        // 3. `cardData.base_model` / `base_model:*` tag -> `<baseRepo>/raw/main/config.json` (LRU cached)
        // 4. Repo's own `/raw/main/config.json` ONLY when repo tree indicates `config.json` may exist
        var kvCacheGB = estimateKVCacheGB(
            from: modelJSON["config"] as? [String: Any],
            contextTokens: targetContext
        ) ?? estimateKVCacheGBFromGGUFMetadata(
            modelJSON["gguf"] as? [String: Any],
            contextTokens: targetContext
        )

        let baseRepoID = extractBaseModelRepoID(from: modelJSON)
        if kvCacheGB == nil,
           let baseRepoID,
           baseRepoID.lowercased() != normalizedRepoID.lowercased()
        {
            if let baseConfig = await fetchAndCacheConfigJSON(
                repoID: baseRepoID,
                route: route,
                hfToken: effectiveToken,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout,
                cache: cache
            ) {
                kvCacheGB = estimateKVCacheGB(from: baseConfig, contextTokens: targetContext)
            }
        }

        if kvCacheGB == nil,
           shouldProbeOwnConfigJSON(modelJSON: modelJSON, hadBaseModel: baseRepoID != nil)
        {
            if let ownConfig = await fetchAndCacheConfigJSON(
                repoID: normalizedRepoID,
                route: route,
                hfToken: effectiveToken,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout,
                cache: cache
            ) {
                kvCacheGB = estimateKVCacheGB(from: ownConfig, contextTokens: targetContext)
            }
        }

        // P0 invariant: NEVER discard valid `weightsByQuant` when `kvCacheGB == nil`!
        let metadata = ComputeHFModelMetadata(
            repoID: normalizedRepoID,
            isGated: isGated,
            weightsGBByQuant: weightsByQuant,
            kvCacheGB: kvCacheGB
        )
        return FetchPipelineOutcome(
            metadata: metadata,
            etag: modelResponse.etag,
            shouldCache: true
        )
    }

    private static func fetchGGUFWeightsAvoidingTruncation(
        repoID: String,
        siblingCount: Int,
        route: HTTPProxyRoute,
        hfToken: String?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval
    ) async -> [QuantizationPreset: Double]? {
        if siblingCount <= maxSiblingsForBlobsExpansion,
           let blobsURL = URL(string: "https://huggingface.co/api/models/\(repoID)?blobs=true")
        {
            do {
                var resp = try await httpTransport(
                    makeRequest(url: blobsURL, hfToken: hfToken),
                    route,
                    allowedHosts,
                    maxMetadataResponseBytes,
                    requestTimeout
                )
                if resp.statusCode == 401, hfToken != nil {
                    resp = try await httpTransport(
                        makeRequest(url: blobsURL, hfToken: nil),
                        route,
                        allowedHosts,
                        maxMetadataResponseBytes,
                        requestTimeout
                    )
                }
                if (200...299).contains(resp.statusCode),
                   let blobsJSON = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any],
                   let weights = extractWeightsGBByQuant(from: blobsJSON)
                {
                    return weights
                }
            } catch HTTPClientError.responseTooLarge {
                logger.info("HF blobs payload exceeded 4 MiB for \(repoID, privacy: .public); falling back to /tree/main")
            } catch {
                logger.debug("HF blobs fetch failed for \(repoID, privacy: .public): \(error.localizedDescription, privacy: .private)")
            }
        }

        // Oversized repo (>400 siblings) or 4 MiB `?blobs=true` truncation fallback: query top-level `/tree/main`.
        guard let treeURL = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main") else {
            return nil
        }
        do {
            var resp = try await httpTransport(
                makeRequest(url: treeURL, hfToken: hfToken),
                route,
                allowedHosts,
                maxMetadataResponseBytes,
                requestTimeout
            )
            if resp.statusCode == 401, hfToken != nil {
                resp = try await httpTransport(
                    makeRequest(url: treeURL, hfToken: nil),
                    route,
                    allowedHosts,
                    maxMetadataResponseBytes,
                    requestTimeout
                )
            }
            guard (200...299).contains(resp.statusCode),
                  let treeEntries = try? JSONSerialization.jsonObject(with: resp.data) as? [[String: Any]]
            else {
                return nil
            }
            return extractGGUFWeights(from: treeEntries)
        } catch {
            return nil
        }
    }

    private static func fetchAndCacheConfigJSON(
        repoID: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval,
        cache: CatalogCacheActor
    ) async -> [String: Any]? {
        let lowerRepo = repoID.lowercased()
        let generationAtStart = await cache.currentGeneration()
        if let cachedData = await cache.cachedConfigJSONData(for: lowerRepo),
           let parsed = try? JSONSerialization.jsonObject(with: cachedData) as? [String: Any]
        {
            return parsed
        }
        guard let configURL = URL(string: "https://huggingface.co/\(repoID)/raw/main/config.json") else {
            return nil
        }
        do {
            var resp = try await httpTransport(
                makeRequest(url: configURL, hfToken: hfToken),
                route,
                allowedHosts,
                maxMetadataResponseBytes,
                requestTimeout
            )
            if resp.statusCode == 401, hfToken != nil {
                resp = try await httpTransport(
                    makeRequest(url: configURL, hfToken: nil),
                    route,
                    allowedHosts,
                    maxMetadataResponseBytes,
                    requestTimeout
                )
            }
            guard (200...299).contains(resp.statusCode),
                  let parsed = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any]
            else {
                return nil
            }
            await cache.storeConfigJSONData(resp.data, for: lowerRepo, expectedGeneration: generationAtStart)
            return parsed
        } catch {
            return nil
        }
    }

    // MARK: - Strict Metadata Parsers (Zero Guessing)

    private static func unknownMetadata(repoID: String, isGated: Bool) -> ComputeHFModelMetadata {
        ComputeHFModelMetadata(
            repoID: repoID,
            isGated: isGated,
            weightsGBByQuant: nil,
            kvCacheGB: nil
        )
    }

    private static func rewrappingRepoCase(
        _ meta: ComputeHFModelMetadata,
        requestedRepoID: String
    ) -> ComputeHFModelMetadata {
        guard meta.repoID != requestedRepoID else { return meta }
        return ComputeHFModelMetadata(
            repoID: requestedRepoID,
            isGated: meta.isGated,
            weightsGBByQuant: meta.weightsGBByQuant,
            kvCacheGB: meta.kvCacheGB
        )
    }

    private static func normalizedToken(_ hfToken: String?) -> String? {
        guard let trimmed = hfToken?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    private static func tokenFingerprint(for normalizedToken: String?) -> String {
        guard let normalizedToken else { return "anon" }
        let digest = SHA256.hash(data: Data(normalizedToken.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeRequest(
        url: URL,
        hfToken: String?,
        ifNoneMatch: String? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Himalaya/Compute", forHTTPHeaderField: "User-Agent")
        if let etag = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let rawToken = hfToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawToken.isEmpty,
           url.scheme?.lowercased() == "https",
           url.host?.lowercased() == "huggingface.co"
        {
            req.setValue("Bearer \(rawToken)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private static func parseGatedFlag(from json: [String: Any]) -> Bool {
        if let boolFlag = json["gated"] as? Bool {
            return boolFlag
        }
        if let strFlag = json["gated"] as? String {
            let lower = strFlag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !lower.isEmpty && lower != "false" && lower != "none"
        }
        return false
    }

    private static func hasGGUFSiblingsWithoutSizes(in json: [String: Any]) -> Bool {
        guard let siblings = json["siblings"] as? [[String: Any]] else { return false }
        var sawGGUF = false
        for entry in siblings {
            guard let name = (entry["rfilename"] as? String) ?? (entry["path"] as? String),
                  name.lowercased().hasSuffix(".gguf"),
                  !name.lowercased().contains("mmproj")
            else {
                continue
            }
            sawGGUF = true
            if extractSiblingByteSize(entry) != nil {
                return false
            }
        }
        return sawGGUF
    }

    private static func shouldProbeOwnConfigJSON(modelJSON: [String: Any], hadBaseModel: Bool) -> Bool {
        guard let siblings = modelJSON["siblings"] as? [[String: Any]], !siblings.isEmpty else {
            return !hadBaseModel
        }
        var filenames = Set<String>()
        filenames.reserveCapacity(siblings.count)
        for entry in siblings {
            if let name = (entry["rfilename"] as? String) ?? (entry["path"] as? String) {
                filenames.insert(name.lowercased())
            }
        }
        if filenames.contains("config.json") {
            return true
        }
        // Real HF Hub `/api/models/<repo>` trees always contain `README.md` or `.gitattributes`;
        // if neither `config.json` is listed in a complete tree, `/raw/main/config.json` is guaranteed 404.
        let isCompleteGitTreeListing = filenames.contains("readme.md") || filenames.contains(".gitattributes")
        if isCompleteGitTreeListing {
            return false
        }
        return !hadBaseModel
    }

    /// Extracts a normalized base model repository ID from `cardData.base_model`, `base_model`, or `tags`.
    static func extractBaseModelRepoID(from modelJSON: [String: Any]) -> String? {
        if let cardData = modelJSON["cardData"] as? [String: Any],
           let resolved = parseBaseModelField(cardData["base_model"])
        {
            return resolved
        }
        if let resolved = parseBaseModelField(modelJSON["base_model"]) {
            return resolved
        }
        if let tags = modelJSON["tags"] as? [Any] {
            for rawTag in tags {
                guard let tag = rawTag as? String else { continue }
                let prefixes = ["base_model:quantized:", "base_model:finetune:", "base_model:adapter:", "base_model:"]
                for prefix in prefixes where tag.lowercased().hasPrefix(prefix) {
                    let candidate = String(tag.dropFirst(prefix.count))
                    if let valid = normalizedRepoID(candidate) {
                        return valid
                    }
                }
            }
        }
        return nil
    }

    private static func parseBaseModelField(_ value: Any?) -> String? {
        if let single = value as? String {
            return normalizedRepoID(single)
        }
        if let list = value as? [Any] {
            for elem in list {
                if let str = elem as? String, let valid = normalizedRepoID(str) {
                    return valid
                }
            }
        }
        return nil
    }

    /// Extracts concrete per-quantization GiB weights strictly from reported GGUF sibling/tree file sizes
    /// (supporting single-quantization and sharded repositories with shard-stem deduplication)
    /// or explicit `safetensors.total` parameter counts.
    static func extractWeightsGBByQuant(from json: [String: Any]) -> [QuantizationPreset: Double]? {
        if let siblings = json["siblings"] as? [[String: Any]],
           let ggufWeights = extractGGUFWeights(from: siblings)
        {
            return ggufWeights
        }

        if let safetensors = json["safetensors"] as? [String: Any],
           let totalParams = numericDouble(safetensors["total"]),
           totalParams > 0
        {
            // Bits per parameter for standard GGUF quantizations:
            // Q8_0 ~ 8.5 bpp, Q6_K ~ 6.6 bpp, Q4_K_M ~ 4.85 bpp
            let q8 = roundTenth((totalParams * 8.5 / 8.0) / bytesPerGiB)
            let q6 = roundTenth((totalParams * 6.6 / 8.0) / bytesPerGiB)
            let q4 = roundTenth((totalParams * 4.85 / 8.0) / bytesPerGiB)
            guard q8 > 0, q6 > 0, q4 > 0 else { return nil }
            return [
                .q8_0: q8,
                .q6_K: q6,
                .q4_K_M: q4
            ]
        }

        return nil
    }

    /// Deduplicates GGUF variants by shard stem (aligned 1-for-1 with `ColabCLIRunner._pick_gguf_files`)
    /// so repositories containing `Q6_K` + `Q6_K_L`, `imatrix` subfolders, or merged + split shards never
    /// double-count weights, and single-quantization GGUF repositories return their available preset(s).
    static func extractGGUFWeights(from entries: [[String: Any]]) -> [QuantizationPreset: Double]? {
        var ggufFiles: [(path: String, size: Int64)] = []
        for entry in entries {
            if let entryType = entry["type"] as? String, entryType != "file" {
                continue
            }
            guard let filename = (entry["rfilename"] as? String) ?? (entry["path"] as? String),
                  filename.lowercased().hasSuffix(".gguf"),
                  !filename.lowercased().contains("mmproj"),
                  let sizeBytes = extractSiblingByteSize(entry),
                  sizeBytes > 0
            else {
                continue
            }
            ggufFiles.append((filename, sizeBytes))
        }

        guard !ggufFiles.isEmpty else { return nil }

        var result: [QuantizationPreset: Double] = [:]
        for preset in QuantizationPreset.concretePresets {
            let token = preset.rawValue.uppercased()
            let exactMatches = ggufFiles.filter { matchesExactGGUFSuffix($0.path, token: token) }
            let candidates: [(path: String, size: Int64)]
            if !exactMatches.isEmpty {
                candidates = exactMatches
            } else {
                candidates = ggufFiles.filter { matchesQuantToken($0.path.uppercased(), token: token) }
            }
            guard !candidates.isEmpty else { continue }

            var groupsByStem: [String: [(path: String, size: Int64)]] = [:]
            for item in candidates {
                let stem = ggufShardStem(item.path)
                groupsByStem[stem, default: []].append(item)
            }

            guard let bestStem = groupsByStem.keys.min(by: { lhs, rhs in
                let lCount = groupsByStem[lhs]?.count ?? 0
                let rCount = groupsByStem[rhs]?.count ?? 0
                if lCount != rCount { return lCount < rCount }
                if lhs.count != rhs.count { return lhs.count < rhs.count }
                return lhs.lowercased() < rhs.lowercased()
            }), let chosenShards = groupsByStem[bestStem] else {
                continue
            }

            // Deduplicate identical paths if listed twice and sum shards belonging strictly to `bestStem`.
            var seenPaths = Set<String>()
            var totalBytes: Int64 = 0
            for shard in chosenShards {
                if seenPaths.insert(shard.path.lowercased()).inserted {
                    totalBytes += shard.size
                }
            }
            let gib = roundTenth(Double(totalBytes) / bytesPerGiB)
            if gib > 0 {
                result[preset] = gib
            }
        }

        return result.isEmpty ? nil : result
    }

    /// Strips `-00001-of-00003.gguf` shard suffix or `.gguf` extension to form the canonical shard group stem.
    static func ggufShardStem(_ path: String) -> String {
        let lower = path.lowercased()
        guard lower.hasSuffix(".gguf"), path.count > 5 else {
            return path
        }
        let withoutExt = String(path.dropLast(5))
        // Check `-DDDDD-of-DDDDD` (15 ASCII chars) at the end of `withoutExt`.
        if withoutExt.utf8.count > 15 {
            let suffix15 = Array(withoutExt.utf8.suffix(15))
            // Pattern: `-` (0), 5 digits (1..5), `-of-` (6..9), 5 digits (10..14)
            let isShardSuffix = suffix15[0] == 0x2D
                && (1...5).allSatisfy({ suffix15[$0] >= 0x30 && suffix15[$0] <= 0x39 })
                && suffix15[6] == 0x2D
                && (suffix15[7] == 0x6F || suffix15[7] == 0x4F)
                && (suffix15[8] == 0x66 || suffix15[8] == 0x46)
                && suffix15[9] == 0x2D
                && (10...14).allSatisfy({ suffix15[$0] >= 0x30 && suffix15[$0] <= 0x39 })
            if isShardSuffix {
                return String(withoutExt.dropLast(15))
            }
        }
        return withoutExt
    }

    /// Matches `(?:^|[-_./])<TOKEN>(?:-\d{5}-of-\d{5})?\.gguf$` so `Model-Q6_K.gguf` is preferred over `Model-Q6_K_L.gguf`.
    private static func matchesExactGGUFSuffix(_ path: String, token: String) -> Bool {
        let stemUpper = ggufShardStem(path).uppercased()
        guard stemUpper.hasSuffix(token) else { return false }
        if stemUpper.count == token.count {
            return true
        }
        let boundaryIndex = stemUpper.index(stemUpper.endIndex, offsetBy: -token.count - 1)
        let prev = stemUpper[boundaryIndex]
        return prev == "-" || prev == "_" || prev == "." || prev == "/"
    }

    private static func matchesQuantToken(_ upperFilename: String, token: String) -> Bool {
        var searchStart = upperFilename.startIndex
        while let range = upperFilename.range(of: token, range: searchStart..<upperFilename.endIndex) {
            let leadingOK: Bool
            if range.lowerBound == upperFilename.startIndex {
                leadingOK = true
            } else {
                let prev = upperFilename[upperFilename.index(before: range.lowerBound)]
                leadingOK = prev == "-" || prev == "_" || prev == "." || prev == "/"
            }
            let trailingOK: Bool
            if range.upperBound == upperFilename.endIndex {
                trailingOK = true
            } else {
                let next = upperFilename[range.upperBound]
                trailingOK = next == "-" || next == "_" || next == "." || next == "/"
            }
            if leadingOK && trailingOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    private static func extractSiblingByteSize(_ entry: [String: Any]) -> Int64? {
        if let lfs = entry["lfs"] as? [String: Any],
           let lfsSize = numericInt64(lfs["size"]), lfsSize > 0
        {
            return lfsSize
        }
        if let direct = numericInt64(entry["size"]), direct > 0 {
            return direct
        }
        return nil
    }

    /// Computes KV cache GiB strictly from explicit `config.json` transformer dimensions matched to
    /// `llama-server -ctk q8_0 -ctv q8_0`:
    /// `2 (K & V) * num_hidden_layers * (num_key_value_heads * head_dim) * bytesPerElement * contextTokens`.
    /// Returns `nil` if dimensions are absent (never guesses).
    static func estimateKVCacheGB(
        from config: [String: Any]?,
        contextTokens: Double = defaultContextLengthTokens,
        bytesPerElement: Double = q8_0KVBytesPerElement
    ) -> Double? {
        guard let config else { return nil }

        let textConfig = (config["text_config"] as? [String: Any]) ?? config
        guard let layers = numericDouble(textConfig["num_hidden_layers"] ?? textConfig["n_layer"]), layers > 0,
              let hiddenSize = numericDouble(textConfig["hidden_size"] ?? textConfig["n_embd"]), hiddenSize > 0
        else {
            return nil
        }

        let kvWidth: Double
        if let kvHeads = numericDouble(textConfig["num_key_value_heads"] ?? textConfig["n_head_kv"]), kvHeads > 0 {
            if let explicitHeadDim = numericDouble(textConfig["head_dim"]), explicitHeadDim > 0 {
                kvWidth = kvHeads * explicitHeadDim
            } else if let attnHeads = numericDouble(textConfig["num_attention_heads"] ?? textConfig["n_head"]), attnHeads > 0 {
                kvWidth = kvHeads * (hiddenSize / attnHeads)
            } else {
                return nil
            }
        } else if let attnHeads = numericDouble(textConfig["num_attention_heads"] ?? textConfig["n_head"]), attnHeads > 0 {
            if let explicitHeadDim = numericDouble(textConfig["head_dim"]), explicitHeadDim > 0 {
                kvWidth = attnHeads * explicitHeadDim
            } else {
                kvWidth = hiddenSize
            }
        } else {
            return nil
        }

        let effectiveContext: Double
        if let maxPos = numericDouble(
            textConfig["max_position_embeddings"]
                ?? textConfig["n_positions"]
                ?? textConfig["seq_length"]
        ), maxPos > 0 {
            effectiveContext = min(maxPos, contextTokens)
        } else {
            effectiveContext = contextTokens
        }

        return computeKVCacheGiB(
            layers: layers,
            kvWidth: kvWidth,
            effectiveContext: effectiveContext,
            bytesPerElement: bytesPerElement
        )
    }

    /// Extracts KV cache GiB directly from Hugging Face `/api/models` `gguf` header metadata when
    /// GGUF architecture KV dimensions (`<arch>.block_count`, `<arch>.embedding_length`,
    /// `<arch>.attention.head_count[_kv]`, `<arch>.attention.key_length`, `context_length`) are present.
    static func estimateKVCacheGBFromGGUFMetadata(
        _ gguf: [String: Any]?,
        contextTokens: Double = defaultContextLengthTokens,
        bytesPerElement: Double = q8_0KVBytesPerElement
    ) -> Double? {
        guard let gguf else { return nil }
        let arch = (gguf["architecture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        func lookupNumber(_ suffixes: [String]) -> Double? {
            for suffix in suffixes {
                if let arch, !arch.isEmpty, let v = numericDouble(gguf["\(arch).\(suffix)"]) {
                    return v
                }
                if let v = numericDouble(gguf[suffix]) {
                    return v
                }
            }
            if let arch, !arch.isEmpty, let nestedArch = gguf[arch] as? [String: Any] {
                for suffix in suffixes {
                    if let v = numericDouble(nestedArch[suffix]) {
                        return v
                    }
                    if suffix.hasPrefix("attention."),
                       let attn = nestedArch["attention"] as? [String: Any],
                       let v = numericDouble(attn[String(suffix.dropFirst("attention.".count))])
                    {
                        return v
                    }
                }
            }
            return nil
        }

        guard let layers = lookupNumber(["block_count", "num_hidden_layers"]), layers > 0 else {
            return nil
        }
        let hiddenSize = lookupNumber(["embedding_length", "hidden_size"])
        let attnHeads = lookupNumber(["attention.head_count", "num_attention_heads"])
        let kvHeads = lookupNumber(["attention.head_count_kv", "num_key_value_heads"])
        let keyLength = lookupNumber(["attention.key_length", "head_dim"])
        let valueLength = lookupNumber(["attention.value_length"]) ?? keyLength

        let kvWidthTimesTwo: Double
        if let kvH = kvHeads, kvH > 0 {
            if let kDim = keyLength, kDim > 0, let vDim = valueLength, vDim > 0 {
                kvWidthTimesTwo = kvH * (kDim + vDim)
            } else if let hSize = hiddenSize, hSize > 0, let aHeads = attnHeads, aHeads > 0 {
                kvWidthTimesTwo = 2.0 * kvH * (hSize / aHeads)
            } else {
                return nil
            }
        } else if let aHeads = attnHeads, aHeads > 0 {
            if let kDim = keyLength, kDim > 0, let vDim = valueLength, vDim > 0 {
                kvWidthTimesTwo = aHeads * (kDim + vDim)
            } else if let hSize = hiddenSize, hSize > 0 {
                kvWidthTimesTwo = 2.0 * hSize
            } else {
                return nil
            }
        } else {
            return nil
        }

        let effectiveContext: Double
        if let maxCtx = lookupNumber(["context_length", "max_position_embeddings"]), maxCtx > 0 {
            effectiveContext = min(maxCtx, contextTokens)
        } else {
            effectiveContext = contextTokens
        }

        let totalBytes = layers * kvWidthTimesTwo * bytesPerElement * effectiveContext
        guard totalBytes.isFinite, totalBytes > 0 else { return nil }
        let gib = roundTenth(totalBytes / bytesPerGiB)
        return gib > 0 ? gib : nil
    }

    private static func computeKVCacheGiB(
        layers: Double,
        kvWidth: Double,
        effectiveContext: Double,
        bytesPerElement: Double
    ) -> Double? {
        guard layers.isFinite, kvWidth.isFinite, effectiveContext.isFinite, bytesPerElement.isFinite,
              layers > 0, kvWidth > 0, effectiveContext > 0, bytesPerElement > 0
        else {
            return nil
        }
        let totalBytes = 2.0 * layers * kvWidth * bytesPerElement * effectiveContext
        guard totalBytes.isFinite else { return nil }
        let gib = roundTenth(totalBytes / bytesPerGiB)
        return gib > 0 ? gib : nil
    }

    private static func numericDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber {
            let d = number.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = value as? String, let d = Double(str), d.isFinite {
            return d
        }
        return nil
    }

    private static func numericInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber {
            return number.int64Value
        }
        if let str = value as? String {
            return Int64(str)
        }
        return nil
    }

    private static func numericInt(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let str = value as? String {
            return Int(str)
        }
        return nil
    }

    private static func roundTenth(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }
}

// MARK: - Concurrency-Safe LRU + ETag + Singleflight Cache Actor

private struct MetadataCacheKey: Hashable, Sendable {
    let repoID: String
    let tokenFingerprint: String
}

private struct SearchCacheKey: Hashable, Sendable {
    let normalizedQuery: String
    let limit: Int
    let tokenFingerprint: String
}

private struct CachedMetadataEntry: Sendable {
    var metadata: ComputeHFModelMetadata
    var etag: String?
    var expiresAt: ContinuousClock.Instant
}

private struct CachedSearchEntry: Sendable {
    var results: [HuggingFaceCatalogClient.HFModelSearchResult]
    var expiresAt: ContinuousClock.Instant
}

private struct FetchPipelineOutcome: Sendable {
    let metadata: ComputeHFModelMetadata
    let etag: String?
    let shouldCache: Bool
}

private actor CatalogCacheActor {
    private let maxEntries: Int
    private let metadataTTLDuration: Duration
    private let searchTTLDuration: Duration

    private var metadataEntries: [MetadataCacheKey: CachedMetadataEntry] = [:]
    private var metadataLRUOrder: [MetadataCacheKey] = []
    private var inFlightMetadata: [MetadataCacheKey: Task<FetchPipelineOutcome, Never>] = [:]

    private var configJSONByRepo: [String: Data] = [:]
    private var configLRUOrder: [String] = []

    private var searchEntries: [SearchCacheKey: CachedSearchEntry] = [:]
    private var searchLRUOrder: [SearchCacheKey] = []
    private var inFlightSearch: [SearchCacheKey: Task<[HuggingFaceCatalogClient.HFModelSearchResult], any Error>] = [:]
    private var cacheGeneration: UInt64 = 1

    init(maxEntries: Int, metadataTTL: TimeInterval, searchTTL: TimeInterval) {
        self.maxEntries = maxEntries
        self.metadataTTLDuration = .milliseconds(Int((metadataTTL * 1000.0).rounded()))
        self.searchTTLDuration = .milliseconds(Int((searchTTL * 1000.0).rounded()))
    }

    func currentGeneration() -> UInt64 {
        cacheGeneration
    }

    func clearAll() {
        cacheGeneration &+= 1
        metadataEntries.removeAll()
        metadataLRUOrder.removeAll()
        inFlightMetadata.removeAll()
        configJSONByRepo.removeAll()
        configLRUOrder.removeAll()
        searchEntries.removeAll()
        searchLRUOrder.removeAll()
        inFlightSearch.removeAll()
    }

    func freshMetadata(for key: MetadataCacheKey) -> ComputeHFModelMetadata? {
        guard let entry = metadataEntries[key], ContinuousClock.now < entry.expiresAt else {
            return nil
        }
        promoteMetadataLRU(key)
        return entry.metadata
    }

    func coalesceMetadataFetch(
        for key: MetadataCacheKey,
        work: @escaping @Sendable (CachedMetadataEntry?) async -> FetchPipelineOutcome
    ) async -> ComputeHFModelMetadata {
        if let fresh = freshMetadata(for: key) {
            return fresh
        }
        if let existingTask = inFlightMetadata[key] {
            return (await existingTask.value).metadata
        }

        let stale = metadataEntries[key]
        let task = Task {
            await work(stale)
        }
        inFlightMetadata[key] = task
        let outcome = await task.value

        if inFlightMetadata[key] == task {
            inFlightMetadata.removeValue(forKey: key)
            if outcome.shouldCache {
                storeMetadata(outcome.metadata, etag: outcome.etag, for: key)
            }
        }
        return outcome.metadata
    }

    private func storeMetadata(_ metadata: ComputeHFModelMetadata, etag: String?, for key: MetadataCacheKey) {
        metadataEntries[key] = CachedMetadataEntry(
            metadata: metadata,
            etag: etag,
            expiresAt: ContinuousClock.now.advanced(by: metadataTTLDuration)
        )
        promoteMetadataLRU(key)
        while metadataLRUOrder.count > maxEntries {
            let oldest = metadataLRUOrder.removeFirst()
            metadataEntries.removeValue(forKey: oldest)
        }
    }

    private func promoteMetadataLRU(_ key: MetadataCacheKey) {
        if let idx = metadataLRUOrder.firstIndex(of: key) {
            metadataLRUOrder.remove(at: idx)
        }
        metadataLRUOrder.append(key)
    }

    func cachedConfigJSONData(for lowerRepoID: String) -> Data? {
        guard let data = configJSONByRepo[lowerRepoID] else { return nil }
        if let idx = configLRUOrder.firstIndex(of: lowerRepoID) {
            configLRUOrder.remove(at: idx)
        }
        configLRUOrder.append(lowerRepoID)
        return data
    }

    func storeConfigJSONData(_ data: Data, for lowerRepoID: String, expectedGeneration: UInt64) {
        guard expectedGeneration == cacheGeneration else { return }
        configJSONByRepo[lowerRepoID] = data
        if let idx = configLRUOrder.firstIndex(of: lowerRepoID) {
            configLRUOrder.remove(at: idx)
        }
        configLRUOrder.append(lowerRepoID)
        while configLRUOrder.count > maxEntries {
            let oldest = configLRUOrder.removeFirst()
            configJSONByRepo.removeValue(forKey: oldest)
        }
    }

    func freshSearchResults(for key: SearchCacheKey) -> [HuggingFaceCatalogClient.HFModelSearchResult]? {
        guard let entry = searchEntries[key], ContinuousClock.now < entry.expiresAt else {
            return nil
        }
        promoteSearchLRU(key)
        return entry.results
    }

    func coalesceSearchFetch(
        for key: SearchCacheKey,
        work: @escaping @Sendable () async throws -> [HuggingFaceCatalogClient.HFModelSearchResult]
    ) async throws -> [HuggingFaceCatalogClient.HFModelSearchResult] {
        if let fresh = freshSearchResults(for: key) {
            return fresh
        }
        if let existingTask = inFlightSearch[key] {
            return try await existingTask.value
        }

        let task = Task {
            try await work()
        }
        inFlightSearch[key] = task
        do {
            let results = try await task.value
            if inFlightSearch[key] == task {
                inFlightSearch.removeValue(forKey: key)
                storeSearchResults(results, for: key)
            }
            return results
        } catch {
            if inFlightSearch[key] == task {
                inFlightSearch.removeValue(forKey: key)
            }
            throw error
        }
    }

    private func storeSearchResults(
        _ results: [HuggingFaceCatalogClient.HFModelSearchResult],
        for key: SearchCacheKey
    ) {
        searchEntries[key] = CachedSearchEntry(
            results: results,
            expiresAt: ContinuousClock.now.advanced(by: searchTTLDuration)
        )
        promoteSearchLRU(key)
        while searchLRUOrder.count > maxEntries {
            let oldest = searchLRUOrder.removeFirst()
            searchEntries.removeValue(forKey: oldest)
        }
    }

    private func promoteSearchLRU(_ key: SearchCacheKey) {
        if let idx = searchLRUOrder.firstIndex(of: key) {
            searchLRUOrder.remove(at: idx)
        }
        searchLRUOrder.append(key)
    }
}
