public import Foundation
public import HimalayaCore
import CryptoKit
import os

public typealias HFModelSearchResult = HuggingFaceCatalogClient.HFModelSearchResult

public struct HuggingFaceCatalogClient: Sendable {
    public typealias HTTPTransport = @Sendable (URLRequest, HTTPProxyRoute, Set<String>, Int64, TimeInterval) async throws -> HTTPByteResponse

    public struct HFModelSearchResult: Equatable, Hashable, Sendable, Identifiable, Codable {
        public var id: String { repoID }
        public let repoID: String
        public let downloads: Int
        public let likes: Int
        public let isGated: Bool
        public let pipelineTag: String?
        public let trendingScore: Double?
        public let architecture: String?
        public let contextLength: Int?
        public let tags: [String]
        public let lastModified: String?

        public init(
            repoID: String,
            downloads: Int = 0,
            likes: Int = 0,
            isGated: Bool = false,
            pipelineTag: String? = nil,
            trendingScore: Double? = nil,
            architecture: String? = nil,
            contextLength: Int? = nil,
            tags: [String] = [],
            lastModified: String? = nil
        ) {
            self.repoID = repoID
            self.downloads = max(0, downloads)
            self.likes = max(0, likes)
            self.isGated = isGated
            self.pipelineTag = pipelineTag?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.trendingScore = trendingScore.flatMap { $0.isFinite ? $0 : nil }
            self.architecture = architecture?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            self.contextLength = contextLength.flatMap { $0 > 0 ? $0 : nil }
            var seen = Set<String>()
            self.tags = tags.compactMap { raw in
                guard let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                      seen.insert(t.lowercased()).inserted else { return nil }
                return t
            }
            self.lastModified = lastModified?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
    }

    public static let trustedQuantAuthors: [String] = ["unsloth", "bartowski", "Qwen", "ISTA-DASLab", "ggml-org"]
    private static let trustedQuantBrowseAuthors: [String] = ["unsloth", "bartowski", "Qwen"]
    public static let maxBrowseLimit: Int = 24

    public static let allowedHosts: Set<String> = ["huggingface.co"]
    public static let maxMetadataResponseBytes: Int64 = 4 * 1024 * 1024
    public static let defaultContextLengthTokens: Double = 32_768.0
    public static let largeModelContextLengthTokens: Double = 65_536.0
    public static let q8_0KVBytesPerElement: Double = 34.0 / 32.0
    public static let minimumKVCacheGiB: Double = 0.1
    public static let maxSiblingsForBlobsExpansion: Int = 400

    /// Shared external-proxy-aware transport: raw SOCKS5h (`ATYP=0x03`, up to 3 same-host redirects)
    /// when `route` is `.appProxy(..., transport: .socks5)`, and `ProxyAwareHTTPClient` for `.httpConnect` / `.direct` / `.systemProxy`.
    public static let defaultHTTPTransport: HTTPTransport = NetworkDiagnosticsService.defaultHTTPTransport

    private static let bytesPerGiB: Double = 1_073_741_824.0
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "HuggingFaceCatalogClient")

    private let httpTransport: HTTPTransport
    private let requestTimeout: TimeInterval
    private let defaultProxyConfigProvider: @Sendable () -> ProxyConfig
    private let cache: CatalogCacheActor

    public init(
        httpTransport: @escaping HTTPTransport = HuggingFaceCatalogClient.defaultHTTPTransport,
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

    public func clearCache() async { await cache.clearAll() }

    public static func makeProxyRoute(for proxyConfig: ProxyConfig) -> HTTPProxyRoute {
        proxyConfig.routingMode == .direct ? .direct : .appProxy(proxyConfig, transport: .socks5)
    }

    public static func normalizedRepoID(_ raw: String) -> String? {
        CanonicalHFRepoID.normalize(raw)
    }

    // MARK: - 1. Model Metadata Lookup

    public func fetchModelMetadata(repoID: String, proxyConfig: ProxyConfig, hfToken: String? = nil) async -> ComputeHFModelMetadata {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let canonical = CanonicalHFRepoID(trimmed) else { return Self.unknownMetadata(repoID: trimmed, isGated: false) }
        let normalized = canonical.value
        let token = Self.normalizedToken(hfToken)
        let route = Self.makeProxyRoute(for: proxyConfig)
        let key = MetadataCacheKey(repoID: canonical.normalizedKey, tokenFingerprint: Self.tokenFingerprint(for: token), route: route)
        if let fresh = await cache.freshMetadata(for: key) { return Self.rewrappingRepoCase(fresh, requestedRepoID: normalized) }
        let transport = httpTransport, timeout = requestTimeout, cacheRef = cache
        let outcome = await cache.coalesceMetadataFetch(for: key) { stale in
            await Self.performMetadataFetch(
                normalizedRepoID: normalized,
                route: route,
                hfToken: token,
                staleEntry: stale,
                httpTransport: transport,
                requestTimeout: timeout,
                cache: cacheRef
            )
        }
        return Self.rewrappingRepoCase(outcome, requestedRepoID: normalized)
    }

    // MARK: - 2. Live GGUF Keyword Search

    public func searchGGUFModels(query: String, proxyConfig: ProxyConfig? = nil, hfToken: String? = nil, limit: Int = 8) async throws -> [HFModelSearchResult] {
        try Task.checkCancellation()
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        let lim = min(max(1, limit), 50)
        let token = Self.normalizedToken(hfToken)
        let route = Self.makeProxyRoute(for: proxyConfig ?? defaultProxyConfigProvider())
        let key = SearchCacheKey(normalizedQuery: q.lowercased(), limit: lim, tokenFingerprint: Self.tokenFingerprint(for: token), route: route)
        if let cached = await cache.freshSearchResults(for: key) { return cached }

        guard var comps = URLComponents(string: "https://huggingface.co/api/models") else { throw HTTPClientError.insecureURL("https://huggingface.co/api/models") }
        comps.queryItems = [
            URLQueryItem(name: "search", value: q), URLQueryItem(name: "filter", value: "gguf"),
            URLQueryItem(name: "sort", value: "downloads"), URLQueryItem(name: "direction", value: "-1"), URLQueryItem(name: "limit", value: String(lim))
        ]
        guard let searchURL = comps.url else { throw HTTPClientError.insecureURL("https://huggingface.co/api/models") }
        let transport = httpTransport, timeout = requestTimeout
        let results = try await cache.coalesceSearchFetch(for: key) {
            try Task.checkCancellation()
            let (resp, _) = try await Self.performWithAnonAuthRetry(url: searchURL, hfToken: token, route: route, httpTransport: transport, requestTimeout: timeout)
            try Task.checkCancellation()
            guard (200...299).contains(resp.statusCode) else { throw HTTPClientError.networkFailed("HF GGUF search failed with HTTP \(resp.statusCode)") }
            guard let raw = try? JSONSerialization.jsonObject(with: resp.data) as? [[String: Any]] else { throw HTTPClientError.invalidHTTPResponse }
            var parsed: [HFModelSearchResult] = [], seen = Set<String>()
            parsed.reserveCapacity(min(lim, raw.count))
            for item in raw {
                guard let repo = Self.normalizedRepoID((item["id"] as? String) ?? (item["modelId"] as? String) ?? ""), seen.insert(repo.lowercased()).inserted else { continue }
                parsed.append(HFModelSearchResult(repoID: repo, downloads: max(0, Self.numericInt(item["downloads"]) ?? 0), likes: max(0, Self.numericInt(item["likes"]) ?? 0), isGated: Self.parseGatedFlag(from: item)))
                if parsed.count >= lim { break }
            }
            return parsed
        }
        try Task.checkCancellation()
        return results
    }

    // MARK: - 2b. Categorized & Sorted Model Discovery (`browseModels`)

    public func browseModels(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort = .trending,
        query: String = "",
        proxyConfig: ProxyConfig? = nil,
        hfToken: String? = nil,
        limit: Int = 24
    ) async throws -> [HFModelSearchResult] {
        try Task.checkCancellation()
        guard recipe != .notebook, !category.isLocalOnly else { return [] }
        let lim = min(max(1, limit), Self.maxBrowseLimit)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = Self.normalizedToken(hfToken)
        let route = Self.makeProxyRoute(for: proxyConfig ?? defaultProxyConfigProvider())
        let key = BrowseCacheKey(
            recipe: recipe,
            category: category,
            sort: sort,
            normalizedQuery: q.lowercased(),
            limit: lim,
            tokenFingerprint: Self.tokenFingerprint(for: token),
            route: route
        )
        if let cached = await cache.freshBrowseResults(for: key) { return cached }

        let urls = try Self.makeBrowseURLs(recipe: recipe, category: category, sort: sort, query: q, limit: lim)
        let transport = httpTransport, timeout = requestTimeout
        let results = try await cache.coalesceBrowseFetch(for: key) {
            try Task.checkCancellation()
            if urls.count == 1, let onlyURL = urls.first {
                let items = try await Self.fetchBrowsePage(
                    url: onlyURL,
                    hfToken: token,
                    route: route,
                    httpTransport: transport,
                    requestTimeout: timeout,
                    limit: lim
                )
                try Task.checkCancellation()
                return BrowseFetchOutcome(results: items, shouldCache: true)
            }

            // Parallel multi-author aggregation (e.g. `trustedQuants`): merge, deduplicate, sort, and clamp to `lim`.
            // If any sub-request fails (e.g. partial HTTP 429), return what succeeded for this call WITHOUT poisoning the TTL cache.
            let perPageLimit = min(lim, 16)
            var mergedByKey: [String: HFModelSearchResult] = [:]
            var firstError: (any Error)?
            var succeededAny = false
            var sawSubRequestFailure = false
            try await withThrowingTaskGroup(of: Result<[HFModelSearchResult], any Error>.self) { group in
                for url in urls {
                    group.addTask {
                        do {
                            let page = try await Self.fetchBrowsePage(
                                url: url,
                                hfToken: token,
                                route: route,
                                httpTransport: transport,
                                requestTimeout: timeout,
                                limit: perPageLimit
                            )
                            return .success(page)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return .failure(error)
                        }
                    }
                }
                for try await outcome in group {
                    try Task.checkCancellation()
                    switch outcome {
                    case .success(let page):
                        succeededAny = true
                        for item in page {
                            let k = item.repoID.lowercased()
                            if mergedByKey[k] == nil {
                                mergedByKey[k] = item
                            }
                        }
                    case .failure(let err):
                        sawSubRequestFailure = true
                        if firstError == nil { firstError = err }
                    }
                }
            }
            try Task.checkCancellation()
            if !succeededAny, let firstError {
                throw firstError
            }
            let sorted = Self.sortBrowseResults(Array(mergedByKey.values), by: sort)
            return BrowseFetchOutcome(results: Array(sorted.prefix(lim)), shouldCache: !sawSubRequestFailure)
        }
        try Task.checkCancellation()
        return results
    }

    private static let browseExpandFields: [String] = [
        "gguf", "pipeline_tag", "downloads", "likes", "trendingScore", "gated", "lastModified", "tags"
    ]

    private static func makeBrowseURLs(
        recipe: ComputeRecipe,
        category: HFModelCatalogCategory,
        sort: HFModelCatalogSort,
        query: String,
        limit: Int
    ) throws -> [URL] {
        func buildURL(author: String?, filter: String, pipelineTag: String?, search: String?, pageLimit: Int) throws -> URL {
            guard var comps = URLComponents(string: "https://huggingface.co/api/models") else {
                throw HTTPClientError.insecureURL("https://huggingface.co/api/models")
            }
            var items: [URLQueryItem] = []
            if let author, !author.isEmpty {
                items.append(URLQueryItem(name: "author", value: author))
            }
            items.append(URLQueryItem(name: "filter", value: filter))
            if let pipelineTag, !pipelineTag.isEmpty {
                items.append(URLQueryItem(name: "pipeline_tag", value: pipelineTag))
            }
            if let search, !search.isEmpty {
                items.append(URLQueryItem(name: "search", value: search))
            }
            items.append(URLQueryItem(name: "sort", value: sort.hfAPIParamValue))
            items.append(URLQueryItem(name: "direction", value: "-1"))
            items.append(URLQueryItem(name: "limit", value: String(min(max(1, pageLimit), maxBrowseLimit))))
            for field in browseExpandFields {
                items.append(URLQueryItem(name: "expand[]", value: field))
            }
            comps.queryItems = items
            guard let url = comps.url else {
                throw HTTPClientError.insecureURL("https://huggingface.co/api/models")
            }
            return url
        }

        let explicitSearch = query.isEmpty ? nil : query
        switch recipe {
        case .llm:
            switch category {
            case .trending, .myModels, .flux, .sdxl:
                return [try buildURL(author: nil, filter: "gguf", pipelineTag: nil, search: explicitSearch, pageLimit: limit)]
            case .vision:
                return [try buildURL(author: nil, filter: "gguf", pipelineTag: "image-text-to-text", search: explicitSearch, pageLimit: limit)]
            case .coding:
                return [try buildURL(author: nil, filter: "gguf", pipelineTag: nil, search: explicitSearch ?? "coder", pageLimit: limit)]
            case .reasoning:
                return [try buildURL(author: nil, filter: "gguf", pipelineTag: nil, search: explicitSearch ?? "thinking", pageLimit: limit)]
            case .trustedQuants:
                let perAuthorLimit = min(limit, 16)
                return try trustedQuantBrowseAuthors.map { author in
                    try buildURL(author: author, filter: "gguf", pipelineTag: nil, search: explicitSearch, pageLimit: perAuthorLimit)
                }
            }
        case .comfyui:
            switch category {
            case .flux:
                return [try buildURL(author: nil, filter: "safetensors", pipelineTag: "text-to-image", search: explicitSearch ?? "flux", pageLimit: limit)]
            case .sdxl:
                return [try buildURL(author: nil, filter: "safetensors", pipelineTag: "text-to-image", search: explicitSearch ?? "sdxl", pageLimit: limit)]
            case .trending, .myModels, .reasoning, .coding, .vision, .trustedQuants:
                return [try buildURL(author: nil, filter: "safetensors", pipelineTag: "text-to-image", search: explicitSearch, pageLimit: limit)]
            }
        case .notebook:
            return []
        }
    }

    private static func fetchBrowsePage(
        url: URL,
        hfToken: String?,
        route: HTTPProxyRoute,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval,
        limit: Int
    ) async throws -> [HFModelSearchResult] {
        try Task.checkCancellation()
        let (resp, _) = try await performWithAnonAuthRetry(
            url: url,
            hfToken: hfToken,
            route: route,
            httpTransport: httpTransport,
            requestTimeout: requestTimeout
        )
        try Task.checkCancellation()
        if resp.statusCode == 429 {
            throw HTTPClientError.networkFailed("HF catalog browse rate-limited with HTTP 429")
        }
        guard (200...299).contains(resp.statusCode) else {
            throw HTTPClientError.networkFailed("HF catalog browse failed with HTTP \(resp.statusCode)")
        }
        guard let raw = try? JSONSerialization.jsonObject(with: resp.data) as? [[String: Any]] else {
            throw HTTPClientError.invalidHTTPResponse
        }
        var parsed: [HFModelSearchResult] = []
        var seen = Set<String>()
        parsed.reserveCapacity(min(limit, raw.count))
        for item in raw {
            guard let model = parseCatalogSearchResult(from: item),
                  seen.insert(model.repoID.lowercased()).inserted else { continue }
            parsed.append(model)
            if parsed.count >= limit { break }
        }
        return parsed
    }

    private static func parseCatalogSearchResult(from item: [String: Any]) -> HFModelSearchResult? {
        guard let repo = normalizedRepoID((item["id"] as? String) ?? (item["modelId"] as? String) ?? "") else { return nil }
        let downloads = max(0, numericInt(item["downloads"]) ?? 0)
        let likes = max(0, numericInt(item["likes"]) ?? 0)
        let isGated = parseGatedFlag(from: item)
        let pipelineTag = (item["pipeline_tag"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let trendingScore = numericDouble(item["trendingScore"])
        let lastModified = (item["lastModified"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let tags: [String] = (item["tags"] as? [Any])?.compactMap {
            ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        } ?? []
        // Strictly extract only non-VRAM descriptive metadata from `gguf` (never use `gguf.total` as VRAM).
        let gguf = item["gguf"] as? [String: Any]
        let architecture = (gguf?["architecture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let contextLength = extractListGGUFContextLength(from: gguf, architecture: architecture)

        return HFModelSearchResult(
            repoID: repo,
            downloads: downloads,
            likes: likes,
            isGated: isGated,
            pipelineTag: pipelineTag,
            trendingScore: trendingScore,
            architecture: architecture,
            contextLength: contextLength,
            tags: tags,
            lastModified: lastModified
        )
    }

    private static func extractListGGUFContextLength(from gguf: [String: Any]?, architecture: String?) -> Int? {
        guard let gguf else { return nil }
        if let v = numericInt(gguf["context_length"]), v > 0 { return v }
        if let arch = architecture {
            if let v = numericInt(gguf["\(arch).context_length"]), v > 0 { return v }
            if let nested = gguf[arch] as? [String: Any], let v = numericInt(nested["context_length"]), v > 0 { return v }
        }
        return nil
    }

    private static func sortBrowseResults(_ items: [HFModelSearchResult], by sort: HFModelCatalogSort) -> [HFModelSearchResult] {
        items.sorted { lhs, rhs in
            switch sort {
            case .trending:
                let lt = lhs.trendingScore ?? -Double.greatestFiniteMagnitude
                let rt = rhs.trendingScore ?? -Double.greatestFiniteMagnitude
                if lt != rt { return lt > rt }
                if lhs.downloads != rhs.downloads { return lhs.downloads > rhs.downloads }
            case .downloads:
                if lhs.downloads != rhs.downloads { return lhs.downloads > rhs.downloads }
                if lhs.likes != rhs.likes { return lhs.likes > rhs.likes }
            case .likes:
                if lhs.likes != rhs.likes { return lhs.likes > rhs.likes }
                if lhs.downloads != rhs.downloads { return lhs.downloads > rhs.downloads }
            case .recent:
                let lm = lhs.lastModified ?? ""
                let rm = rhs.lastModified ?? ""
                if lm != rm { return lm > rm }
                if lhs.downloads != rhs.downloads { return lhs.downloads > rhs.downloads }
            }
            return lhs.repoID.lowercased() < rhs.repoID.lowercased()
        }
    }

    // MARK: - 3. Token Verification

    public func verifyToken(_ token: String, proxyConfig: ProxyConfig) async -> ComputeCheckStatus {
        if Task.isCancelled { return .unchecked }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed(.missing) }
        guard let url = URL(string: "https://huggingface.co/api/whoami-v2") else { return .failed(.unavailable) }
        let route = Self.makeProxyRoute(for: proxyConfig), req = Self.makeRequest(url: url, hfToken: trimmed)
        for attempt in 0..<2 {
            if Task.isCancelled { return .unchecked }
            do {
                let resp = try await httpTransport(req, route, Self.allowedHosts, 256 * 1024, requestTimeout)
                if Task.isCancelled { return .unchecked }
                if (200...299).contains(resp.statusCode) { return .passed }
                if resp.statusCode == 401 || resp.statusCode == 403 { return .failed(.invalid) }
                if resp.statusCode == 429 {
                    if attempt == 0, let wait = Self.boundedRateLimitRetryDelay(response: resp, requestTimeout: requestTimeout) {
                        try? await Task.sleep(for: .milliseconds(Int((wait * 1000.0).rounded(.up))))
                        if Task.isCancelled { return .unchecked }
                        continue
                    }
                    Self.logger.warning("HF token verification rate-limited (HTTP 429)")
                    return .failed(.unavailable)
                }
                return .failed(.unavailable)
            } catch { return Self.classifyVerifyTokenError(error) }
        }
        return .failed(.unavailable)
    }

    static func classifyVerifyTokenError(_ error: any Error) -> ComputeCheckStatus {
        if Task.isCancelled || error is CancellationError { return .unchecked }
        if let e = error as? URLError { return e.code == .cancelled ? .unchecked : (e.code == .timedOut ? .failed(.timeout) : .failed(.offline)) }
        if let e = error as? HTTPClientError {
            switch e {
            case .invalidProxyConfiguration, .insecureURL, .invalidHTTPResponse, .responseTooLarge: return .failed(.unavailable)
            case .networkFailed(let d):
                let lo = d.lowercased()
                if d.contains("URLError(\(URLError.cancelled.rawValue))") || lo.contains("cancelled") || lo.contains("canceled") { return .unchecked }
                if d.contains("URLError(\(URLError.timedOut.rawValue))") || lo.contains("timed out") || lo.contains("timeout") { return .failed(.timeout) }
                return .failed(.offline)
            }
        }
        return .failed(.offline)
    }

    private static func boundedRateLimitRetryDelay(response: HTTPByteResponse, requestTimeout: TimeInterval) -> TimeInterval? {
        let cap = min(2.0, max(0.05, requestTimeout * 0.5))
        if let ra = response.retryAfterSeconds, ra.isFinite { return ra <= cap ? max(0.02, ra) : nil }
        if let rst = response.rateLimitResetEpoch, rst.isFinite {
            let d = rst - Date().timeIntervalSince1970
            return d <= cap ? max(0.02, d) : nil
        }
        return min(0.2, cap)
    }

    // MARK: - Core Metadata Fetch Pipeline

    fileprivate static func hasValidWeights(_ weights: [QuantizationPreset: Double]?) -> Bool {
        guard let weights, !weights.isEmpty else { return false }
        return weights.values.contains { $0.isFinite && $0 > 0 }
    }

    private static func performWithAnonAuthRetry(
        url: URL,
        hfToken: String?,
        ifNoneMatch: String? = nil,
        route: HTTPProxyRoute,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval
    ) async throws -> (response: HTTPByteResponse, effectiveToken: String?) {
        var resp = try await httpTransport(
            makeRequest(url: url, hfToken: hfToken, ifNoneMatch: ifNoneMatch),
            route,
            allowedHosts,
            maxMetadataResponseBytes,
            requestTimeout
        )
        var tok = hfToken
        if (resp.statusCode == 401 || resp.statusCode == 403), tok != nil {
            tok = nil
            try Task.checkCancellation()
            if let anon = try? await httpTransport(
                makeRequest(url: url, hfToken: nil),
                route,
                allowedHosts,
                maxMetadataResponseBytes,
                requestTimeout
            ) {
                resp = anon
            }
        }
        return (resp, tok)
    }

    private struct PrimaryFetchResult {
        let json: [String: Any]?
        let etag: String?
        let effectiveToken: String?
        let forceTreeFallback: Bool
        let earlyOutcome: FetchPipelineOutcome?
    }

    private static func fetchPrimaryModelJSON(
        normalizedRepoID: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        validStale: CachedMetadataEntry?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval
    ) async -> PrimaryFetchResult {
        guard let blobsURL = URL(string: "https://huggingface.co/api/models/\(normalizedRepoID)?blobs=true") else {
            return PrimaryFetchResult(json: nil, etag: nil, effectiveToken: hfToken, forceTreeFallback: false, earlyOutcome: FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false))
        }
        let revalidationEtag = validStale?.etag
        do {
            let (resp, effTok) = try await performWithAnonAuthRetry(
                url: blobsURL,
                hfToken: hfToken,
                ifNoneMatch: revalidationEtag,
                route: route,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout
            )
            if resp.statusCode == 304 {
                if let validStale, hasValidWeights(validStale.metadata.weightsGBByQuant) {
                    return PrimaryFetchResult(
                        json: nil, etag: resp.etag ?? validStale.etag, effectiveToken: effTok, forceTreeFallback: false,
                        earlyOutcome: FetchPipelineOutcome(metadata: validStale.metadata, etag: resp.etag ?? validStale.etag, shouldCache: true)
                    )
                }
                return PrimaryFetchResult(
                    json: nil, etag: nil, effectiveToken: effTok, forceTreeFallback: false,
                    earlyOutcome: FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
                )
            }
            if resp.statusCode == 401 || resp.statusCode == 403 {
                return PrimaryFetchResult(
                    json: nil, etag: nil, effectiveToken: effTok, forceTreeFallback: false,
                    earlyOutcome: FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: true), etag: nil, shouldCache: false)
                )
            }
            guard (200...299).contains(resp.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any]
            else {
                return PrimaryFetchResult(
                    json: nil, etag: nil, effectiveToken: effTok, forceTreeFallback: false,
                    earlyOutcome: FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
                )
            }
            return PrimaryFetchResult(json: json, etag: resp.etag, effectiveToken: effTok, forceTreeFallback: false, earlyOutcome: nil)
        } catch HTTPClientError.responseTooLarge {
            logger.info("HF ?blobs=true payload exceeded 4 MiB for \(normalizedRepoID, privacy: .public); degrading to compact metadata + /tree")
            // Fallback 1: compact /api/models/{repo} (gives sha, gated, cardData.base_model, config, gguf, safetensors)
            if let compactURL = URL(string: "https://huggingface.co/api/models/\(normalizedRepoID)") {
                do {
                    let (compactResp, compactTok) = try await performWithAnonAuthRetry(
                        url: compactURL,
                        hfToken: hfToken,
                        route: route,
                        httpTransport: httpTransport,
                        requestTimeout: requestTimeout
                    )
                    if compactResp.statusCode == 401 || compactResp.statusCode == 403 {
                        return PrimaryFetchResult(
                            json: nil, etag: nil, effectiveToken: compactTok, forceTreeFallback: false,
                            earlyOutcome: FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: true), etag: nil, shouldCache: false)
                        )
                    }
                    if (200...299).contains(compactResp.statusCode),
                       let compactJSON = try? JSONSerialization.jsonObject(with: compactResp.data) as? [String: Any]
                    {
                        return PrimaryFetchResult(json: compactJSON, etag: compactResp.etag, effectiveToken: compactTok, forceTreeFallback: true, earlyOutcome: nil)
                    }
                } catch HTTPClientError.responseTooLarge {
                    logger.info("HF compact payload also exceeded 4 MiB for \(normalizedRepoID, privacy: .public); falling back directly to /tree/main")
                } catch {
                    logger.debug("HF compact fallback failed for \(normalizedRepoID, privacy: .public): \(error.localizedDescription, privacy: .private)")
                    return PrimaryFetchResult(
                        json: nil, etag: nil, effectiveToken: hfToken, forceTreeFallback: false,
                        earlyOutcome: FetchPipelineOutcome(metadata: validStale?.metadata ?? unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
                    )
                }
            }
            return PrimaryFetchResult(json: nil, etag: nil, effectiveToken: hfToken, forceTreeFallback: true, earlyOutcome: nil)
        } catch {
            logger.debug("HF model metadata fetch degraded to unknown: \(error.localizedDescription, privacy: .private)")
            return PrimaryFetchResult(
                json: nil, etag: nil, effectiveToken: hfToken, forceTreeFallback: false,
                earlyOutcome: FetchPipelineOutcome(metadata: validStale?.metadata ?? unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
            )
        }
    }

    private struct TreeFetchOutcome: Sendable {
        let weights: [QuantizationPreset: Double]?
        let autoWeightCandidatesGB: [Double]?
        let mmprojWeightGB: Double?
        let hasGGUFFiles: Bool?
        let transientFailure: Bool
    }

    private enum ConfigFetchOutcome: Sendable {
        case resolved(KVDimensions, QuantizationInfo?)
        case absent(QuantizationInfo?)
        case transientFailure
    }

    private static func performMetadataFetch(
        normalizedRepoID: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        staleEntry: CachedMetadataEntry?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval,
        cache: CatalogCacheActor
    ) async -> FetchPipelineOutcome {
        let validStale: CachedMetadataEntry? = staleEntry.flatMap { hasValidWeights($0.metadata.weightsGBByQuant) ? $0 : nil }
        let primary = await fetchPrimaryModelJSON(
            normalizedRepoID: normalizedRepoID,
            route: route,
            hfToken: hfToken,
            validStale: validStale,
            httpTransport: httpTransport,
            requestTimeout: requestTimeout
        )
        if let early = primary.earlyOutcome { return early }

        let json = primary.json
        let effTok = primary.effectiveToken
        let isGated = json.map(parseGatedFlag(from:)) ?? false
        let revision = json.flatMap(extractRevision(from:)) ?? "main"

        let inlineConfig = json?["config"] as? [String: Any]
        let inlineQuantInfo = extractQuantizationInfo(from: inlineConfig)
        let inlineHasGGUF = json.flatMap(detectGGUFPresence(in:))
        let inlineWeights = json.flatMap { extractWeightsGBByQuant(from: $0, quantizationInfo: inlineQuantInfo, allowTotalFallback: false) }
        let inlineSiblings = json?["siblings"] as? [[String: Any]]
        let inlineAutoCandidates = inlineSiblings.flatMap(extractAutoGGUFWeightCandidatesGB(from:))
        let inlineMMProjGB = inlineSiblings.flatMap(extractMMProjWeightGB(from:))
        let needTreeWeights = (inlineWeights == nil) && (primary.forceTreeFallback || (json.map(hasWeightSiblingsWithoutSizes(in:)) ?? false))

        let inlineDims = extractKVDimensions(from: inlineConfig) ?? extractKVDimensionsFromGGUFMetadata(json?["gguf"] as? [String: Any])
        let baseRepo = json.flatMap(extractBaseModelRepoID(from:))
        let baseConfigRepo: String? = (inlineDims == nil && baseRepo != nil && baseRepo!.lowercased() != normalizedRepoID.lowercased()) ? baseRepo : nil
        let canProbeOwn = (inlineDims == nil) && (json.map { shouldProbeOwnConfigJSON(modelJSON: $0, hadBaseModel: baseRepo != nil) } ?? false)

        async let treeTask: TreeFetchOutcome? = needTreeWeights
            ? fetchTreeWeights(repoID: normalizedRepoID, revision: revision, route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout)
            : nil
        async let configTask: ConfigFetchOutcome = {
            if let inlineDims {
                return .resolved(inlineDims, inlineQuantInfo)
            }
            var sawTransientFailure = false
            var discoveredQuant = inlineQuantInfo
            if let b = baseConfigRepo {
                switch await fetchAndCacheConfigMetadata(repoID: b, revision: "main", route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout, cache: cache) {
                case .resolved(let d, let q):
                    return .resolved(d, discoveredQuant ?? q)
                case .absent(let q):
                    discoveredQuant = discoveredQuant ?? q
                case .transientFailure:
                    sawTransientFailure = true
                }
            }
            if canProbeOwn {
                switch await fetchAndCacheConfigMetadata(repoID: normalizedRepoID, revision: revision, route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout, cache: cache) {
                case .resolved(let d, let q):
                    return .resolved(d, q ?? discoveredQuant)
                case .absent(let q):
                    discoveredQuant = q ?? discoveredQuant
                case .transientFailure:
                    sawTransientFailure = true
                }
            }
            return sawTransientFailure ? .transientFailure : .absent(discoveredQuant)
        }()

        let treeOutcome = await treeTask
        let configOutcome = await configTask

        let dims: KVDimensions?
        let resolvedQuantInfo: QuantizationInfo?
        let kvTransientFailure: Bool
        switch configOutcome {
        case .resolved(let d, let q):
            dims = d; resolvedQuantInfo = q ?? inlineQuantInfo; kvTransientFailure = false
        case .absent(let q):
            dims = nil; resolvedQuantInfo = q ?? inlineQuantInfo; kvTransientFailure = false
        case .transientFailure:
            dims = nil; resolvedQuantInfo = inlineQuantInfo; kvTransientFailure = true
        }

        let weightsTransientFailure = treeOutcome?.transientFailure ?? false
        var weightsByQuant: [QuantizationPreset: Double]? = inlineWeights ?? treeOutcome?.weights
        if weightsByQuant == nil, let json {
            // Final fallback: safetensors.total informed by quantization_config (never 4.85/8 on AWQ/GPTQ)
            weightsByQuant = extractWeightsGBByQuant(from: json, quantizationInfo: resolvedQuantInfo, allowTotalFallback: true)
        }
        let resolvedHasGGUF: Bool? = treeOutcome?.hasGGUFFiles ?? inlineHasGGUF
        let resolvedAutoCandidates: [Double]? = inlineAutoCandidates ?? treeOutcome?.autoWeightCandidatesGB
        let resolvedMMProjGB: Double? = inlineMMProjGB ?? treeOutcome?.mmprojWeightGB

        let minWeightGB = resolvedAutoCandidates?.min() ?? weightsByQuant?.values.min() ?? 0.0
        let ctx = minWeightGB >= 20.0 ? largeModelContextLengthTokens : defaultContextLengthTokens
        let kvCacheGB = dims.flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: ctx, bytesPerElement: q8_0KVBytesPerElement) }
        let kvBytesPerToken: Double? = dims.flatMap { d in
            let v = d.layers * d.kvElementsPerLayerPerToken * q8_0KVBytesPerElement
            return (v.isFinite && v > 0) ? v : nil
        }
        let maxContextTokens: Int? = dims?.maxContext.flatMap { c in
            (c.isFinite && c > 0 && c < Double(Int.max)) ? Int(c.rounded()) : nil
        }

        let metadata = ComputeHFModelMetadata(
            repoID: normalizedRepoID,
            isGated: isGated,
            weightsGBByQuant: weightsByQuant,
            kvCacheGB: kvCacheGB,
            hasGGUFFiles: resolvedHasGGUF,
            kvBytesPerToken: kvBytesPerToken,
            maxContextTokens: maxContextTokens,
            autoWeightCandidatesGB: resolvedAutoCandidates,
            mmprojWeightGB: resolvedMMProjGB
        )
        let shouldCache = hasValidWeights(weightsByQuant) && !weightsTransientFailure && !kvTransientFailure
        return FetchPipelineOutcome(metadata: metadata, etag: shouldCache ? primary.etag : nil, shouldCache: shouldCache)
    }

    private static func fetchTreeWeights(
        repoID: String,
        revision: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval
    ) async -> TreeFetchOutcome {
        guard let treeURL = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/\(revision)?recursive=true") else {
            return TreeFetchOutcome(weights: nil, autoWeightCandidatesGB: nil, mmprojWeightGB: nil, hasGGUFFiles: nil, transientFailure: false)
        }
        do {
            let (resp, _) = try await performWithAnonAuthRetry(
                url: treeURL,
                hfToken: hfToken,
                route: route,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout
            )
            if resp.statusCode == 429 || resp.statusCode >= 500 {
                return TreeFetchOutcome(weights: nil, autoWeightCandidatesGB: nil, mmprojWeightGB: nil, hasGGUFFiles: nil, transientFailure: true)
            }
            guard (200...299).contains(resp.statusCode),
                  let entries = try? JSONSerialization.jsonObject(with: resp.data) as? [[String: Any]]
            else {
                return TreeFetchOutcome(weights: nil, autoWeightCandidatesGB: nil, mmprojWeightGB: nil, hasGGUFFiles: nil, transientFailure: false)
            }
            let hasGGUF = detectGGUFPresence(inEntries: entries)
            let mmprojGB = extractMMProjWeightGB(from: entries)
            if let ggufWeights = extractGGUFWeights(from: entries) {
                let autoCandidates = extractAutoGGUFWeightCandidatesGB(from: entries)
                return TreeFetchOutcome(
                    weights: ggufWeights,
                    autoWeightCandidatesGB: autoCandidates,
                    mmprojWeightGB: mmprojGB,
                    hasGGUFFiles: true,
                    transientFailure: false
                )
            }
            if let ckptWeights = extractNonGGUFCheckpointWeights(from: entries) {
                return TreeFetchOutcome(weights: ckptWeights, autoWeightCandidatesGB: nil, mmprojWeightGB: nil, hasGGUFFiles: hasGGUF ?? false, transientFailure: false)
            }
            return TreeFetchOutcome(weights: nil, autoWeightCandidatesGB: nil, mmprojWeightGB: mmprojGB, hasGGUFFiles: hasGGUF, transientFailure: false)
        } catch {
            logger.debug("HF /tree/\(revision, privacy: .public) fetch failed for \(repoID, privacy: .public): \(error.localizedDescription, privacy: .private)")
            return TreeFetchOutcome(weights: nil, autoWeightCandidatesGB: nil, mmprojWeightGB: nil, hasGGUFFiles: nil, transientFailure: true)
        }
    }

    private static func fetchAndCacheConfigMetadata(
        repoID: String,
        revision: String,
        route: HTTPProxyRoute,
        hfToken: String?,
        httpTransport: HTTPTransport,
        requestTimeout: TimeInterval,
        cache: CatalogCacheActor
    ) async -> ConfigFetchOutcome {
        let key = KVDimsCacheKey(repoID: repoID.lowercased(), route: route)
        let gen = await cache.currentGeneration()
        if let hit = await cache.cachedKVDimensions(for: key) {
            return .resolved(hit, nil)
        }
        guard let url = URL(string: "https://huggingface.co/\(repoID)/raw/\(revision)/config.json") else {
            return .absent(nil)
        }
        do {
            let (resp, _) = try await performWithAnonAuthRetry(
                url: url,
                hfToken: hfToken,
                route: route,
                httpTransport: httpTransport,
                requestTimeout: requestTimeout
            )
            if resp.statusCode == 429 || resp.statusCode >= 500 {
                return .transientFailure
            }
            guard (200...299).contains(resp.statusCode) else {
                return .absent(nil)
            }
            guard let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
                return .absent(nil)
            }
            let qInfo = extractQuantizationInfo(from: json)
            guard let dims = extractKVDimensions(from: json) else {
                return .absent(qInfo)
            }
            await cache.storeKVDimensions(dims, for: key, expectedGeneration: gen)
            return .resolved(dims, qInfo)
        } catch {
            logger.debug("HF config.json fetch failed for \(repoID, privacy: .public): \(error.localizedDescription, privacy: .private)")
            return .transientFailure
        }
    }

    // MARK: - Strict Metadata Parsers

    private static func unknownMetadata(repoID: String, isGated: Bool) -> ComputeHFModelMetadata {
        ComputeHFModelMetadata(repoID: repoID, isGated: isGated, weightsGBByQuant: nil, kvCacheGB: nil)
    }

    private static func rewrappingRepoCase(_ m: ComputeHFModelMetadata, requestedRepoID: String) -> ComputeHFModelMetadata {
        m.repoID == requestedRepoID ? m : ComputeHFModelMetadata(
            repoID: requestedRepoID,
            isGated: m.isGated,
            weightsGBByQuant: m.weightsGBByQuant,
            kvCacheGB: m.kvCacheGB,
            hasGGUFFiles: m.hasGGUFFiles,
            kvBytesPerToken: m.kvBytesPerToken,
            maxContextTokens: m.maxContextTokens,
            autoWeightCandidatesGB: m.autoWeightCandidatesGB,
            mmprojWeightGB: m.mmprojWeightGB
        )
    }

    private static func normalizedToken(_ t: String?) -> String? {
        t?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    private static func tokenFingerprint(for token: String?) -> String {
        guard let token else { return "anon" }
        return SHA256.hash(data: Data(token.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeRequest(url: URL, hfToken: String?, ifNoneMatch: String? = nil) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Himalaya/Compute", forHTTPHeaderField: "User-Agent")
        if let etag = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty {
            req.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let tok = hfToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty,
           url.scheme?.lowercased() == "https", url.host?.lowercased() == "huggingface.co"
        {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private static func parseGatedFlag(from json: [String: Any]) -> Bool {
        if let b = json["gated"] as? Bool { return b }
        if let s = json["gated"] as? String {
            let lo = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !lo.isEmpty && lo != "false" && lo != "none"
        }
        return false
    }

    private static func extractRevision(from json: [String: Any]) -> String? {
        guard let sha = (json["sha"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sha.isEmpty, sha.count <= 128,
              sha.unicodeScalars.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "." || $0 == "_" || $0 == "-" })
        else { return nil }
        return sha
    }

    private static func isNumberedAuxPrefix(_ token: String, prefix: String, allowBare: Bool) -> Bool {
        guard token.hasPrefix(prefix) else { return false }
        let suffix = token.dropFirst(prefix.count)
        if suffix.isEmpty { return allowBare }
        return suffix.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func hasDirectionOrVectorAuxCombo(_ tokens: Set<String>) -> Bool {
        let hasDir = tokens.contains("direction") || tokens.contains("directions")
        let hasVec = tokens.contains("vector") || tokens.contains("vectors")
        if tokens.contains("refusal") && (hasDir || hasVec) { return true }
        if tokens.contains("control") && hasVec { return true }
        if (tokens.contains("abliterated") || tokens.contains("abliteration")) && (hasDir || hasVec) { return true }
        return false
    }

    static func isAuxiliaryGGUFPath(_ path: String) -> Bool {
        let lo = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        if lo.contains("mmproj") { return true }
        let parts = lo.split(separator: "/").map(String.init)
        let auxDirs: Set<String> = [
            "mtp", "draft", "eagle", "dflash", "dspark", "speculative", "medusa",
            "lora", "adapter", "adapters", "projector", "mmproj", "vocab", "tokenizer",
            "refusal", "refusal-direction", "refusal-directions", "refusal_direction", "refusal_directions",
            "control-vector", "control-vectors", "control_vector", "control_vectors",
            "eagle-head", "eagle_head"
        ]
        for dirSeg in parts.dropLast() {
            if auxDirs.contains(dirSeg) { return true }
            if dirSeg.contains("eagle-head") || dirSeg.contains("eagle_head")
                || dirSeg.contains("refusal-direction") || dirSeg.contains("refusal_direction")
                || dirSeg.contains("control-vector") || dirSeg.contains("control_vector") {
                return true
            }
            let dirTokens = Set(dirSeg.split { $0 == "-" || $0 == "_" || $0 == "." }.map(String.init))
            if dirTokens.contains(where: {
                isNumberedAuxPrefix($0, prefix: "dflash", allowBare: true)
                    || isNumberedAuxPrefix($0, prefix: "dspark", allowBare: true)
                    || isNumberedAuxPrefix($0, prefix: "eagle", allowBare: false)
                    || isNumberedAuxPrefix($0, prefix: "medusa", allowBare: true)
            }) {
                return true
            }
            if hasDirectionOrVectorAuxCombo(dirTokens) { return true }
        }
        let base = parts.last ?? lo
        if base == "imatrix.gguf" || base.hasSuffix(".imatrix.gguf") { return true }
        let stem = base.hasSuffix(".gguf") ? String(base.dropLast(5)) : base
        if stem == "refusal"
            || stem.hasPrefix("mmproj")
            || stem.hasPrefix("ggml-vocab")
            || stem.hasPrefix("vocab-")
            || stem.hasPrefix("vocab_")
            || stem.hasPrefix("tokenizer-")
            || stem.hasPrefix("tokenizer_") {
            return true
        }
        if stem.contains("eagle-head") || stem.contains("eagle_head")
            || stem.contains("refusal-direction") || stem.contains("refusal_direction")
            || stem.contains("control-vector") || stem.contains("control_vector") {
            return true
        }
        let tokenSet = Set(stem.split { $0 == "-" || $0 == "_" || $0 == "." }.map(String.init))
        let auxTokens: Set<String> = [
            "mmproj", "mtp", "draft", "speculative",
            "lora", "adapter", "adapters", "projector", "vocab", "tokenizer"
        ]
        if !tokenSet.isDisjoint(with: auxTokens) { return true }
        if tokenSet.contains(where: {
            isNumberedAuxPrefix($0, prefix: "dflash", allowBare: true)
                || isNumberedAuxPrefix($0, prefix: "dspark", allowBare: true)
                || isNumberedAuxPrefix($0, prefix: "eagle", allowBare: false)
                || isNumberedAuxPrefix($0, prefix: "medusa", allowBare: true)
        }) {
            return true
        }
        if hasDirectionOrVectorAuxCombo(tokenSet) { return true }
        return false
    }

    private static func isAuxiliaryCheckpointPath(_ path: String) -> Bool {
        let lo = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        let parts = lo.split(separator: "/").map(String.init)
        let auxDirs: Set<String> = ["onnx", "flax", "tf", "openvino", "coreml", "safety_checker", "feature_extractor"]
        if parts.dropLast().contains(where: { auxDirs.contains($0) }) { return true }
        let base = parts.last ?? lo
        let nonWeightBinNames: Set<String> = [
            "training_args.bin", "optimizer.bin", "scheduler.bin", "rng_state.bin",
            "tokenizer.bin", "vocab.bin", "added_tokens.bin", "merges.bin"
        ]
        if nonWeightBinNames.contains(base) { return true }
        if base.hasPrefix("optimizer.") || base.hasPrefix("scheduler.") || base.hasPrefix("training_args.") { return true }
        return false
    }

    private static func detectGGUFPresence(in json: [String: Any]) -> Bool? {
        if let siblings = json["siblings"] as? [[String: Any]], !siblings.isEmpty {
            if let detected = detectGGUFPresence(inEntries: siblings) { return detected }
        }
        if json["gguf"] is [String: Any] { return true }
        if json["safetensors"] is [String: Any] { return false }
        return nil
    }

    private static func detectGGUFPresence(inEntries entries: [[String: Any]]) -> Bool? {
        var sawFile = false
        for e in entries {
            if let t = e["type"] as? String, t != "file" { continue }
            guard let name = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            sawFile = true
            let lo = name.lowercased()
            if lo.hasSuffix(".gguf"), !isAuxiliaryGGUFPath(lo) {
                return true
            }
        }
        return sawFile ? false : nil
    }

    private static func hasWeightSiblingsWithoutSizes(in json: [String: Any]) -> Bool {
        guard let siblings = json["siblings"] as? [[String: Any]] else { return false }
        var sawUnsizedWeight = false
        for e in siblings {
            guard let n = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            let lo = n.lowercased()
            let isGGUF = lo.hasSuffix(".gguf") && !isAuxiliaryGGUFPath(lo)
            let isCheckpoint = (lo.hasSuffix(".safetensors") || lo.hasSuffix(".ckpt") || lo.hasSuffix(".bin")) && !isAuxiliaryCheckpointPath(lo)
            guard isGGUF || isCheckpoint else { continue }
            if extractSiblingByteSize(e) != nil { return false }
            sawUnsizedWeight = true
        }
        return sawUnsizedWeight
    }

    private static func shouldProbeOwnConfigJSON(modelJSON: [String: Any], hadBaseModel: Bool) -> Bool {
        guard let siblings = modelJSON["siblings"] as? [[String: Any]], !siblings.isEmpty else { return !hadBaseModel }
        let names = Set(siblings.compactMap { (($0["rfilename"] as? String) ?? ($0["path"] as? String))?.lowercased() })
        if names.contains("config.json") { return true }
        return (names.contains("readme.md") || names.contains(".gitattributes")) ? false : !hadBaseModel
    }

    static func extractBaseModelRepoID(from modelJSON: [String: Any]) -> String? {
        if let card = modelJSON["cardData"] as? [String: Any], let r = parseBaseModelField(card["base_model"]) { return r }
        if let r = parseBaseModelField(modelJSON["base_model"]) { return r }
        if let tags = modelJSON["tags"] as? [Any] {
            let prefixes = ["base_model:quantized:", "base_model:finetune:", "base_model:adapter:", "base_model:"]
            for raw in tags {
                guard let tag = raw as? String else { continue }
                let lo = tag.lowercased()
                for p in prefixes where lo.hasPrefix(p) { if let v = normalizedRepoID(String(tag.dropFirst(p.count))) { return v } }
            }
        }
        return nil
    }

    private static func parseBaseModelField(_ value: Any?) -> String? {
        if let s = value as? String { return normalizedRepoID(s) }
        if let arr = value as? [Any] { return arr.compactMap { ($0 as? String).flatMap(normalizedRepoID) }.first }
        return nil
    }

    // MARK: - Weight Extraction (GGUF + Safetensors Exact Dtype + Checkpoint Shards)

    fileprivate struct QuantizationInfo: Sendable, Equatable {
        let method: String?
        let bits: Int?
    }

    private static func extractQuantizationInfo(from config: [String: Any]?) -> QuantizationInfo? {
        guard let config else { return nil }
        let textConfig = unwrapPrimaryTextConfig(from: config)
        let qcfg = (config["quantization_config"] as? [String: Any])
            ?? (textConfig["quantization_config"] as? [String: Any])
        guard let qcfg else { return nil }
        let method = (qcfg["quant_method"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
        var bits = numericInt(qcfg["bits"] ?? qcfg["w_bit"])
        if bits == nil {
            if (qcfg["load_in_4bit"] as? Bool) == true { bits = 4 }
            else if (qcfg["load_in_8bit"] as? Bool) == true { bits = 8 }
        }
        if method == nil && bits == nil { return nil }
        return QuantizationInfo(method: method, bits: bits)
    }

    static func safetensorsDtypeByteWidth(_ rawDtype: String) -> Double? {
        let d = rawDtype.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        switch d {
        case "F64", "I64", "U64", "FLOAT64", "INT64", "UINT64":
            return 8.0
        case "F32", "I32", "U32", "FLOAT32", "INT32", "UINT32":
            return 4.0
        case "F16", "BF16", "I16", "U16", "FLOAT16", "BFLOAT16", "INT16", "UINT16":
            return 2.0
        case "I8", "U8", "INT8", "UINT8", "BOOL", "FP8", "F8_E4M3", "F8_E5M2", "F8_E4M3FN", "F8_E5M2FNUZ":
            return 1.0
        case "I4", "U4", "F4", "FP4", "NF4", "INT4", "UINT4":
            return 0.5
        default:
            if d.hasPrefix("F8_") || d.hasPrefix("FLOAT8") { return 1.0 }
            if d.hasPrefix("F4_") || d.hasPrefix("FLOAT4") { return 0.5 }
            return nil
        }
    }

    static func extractWeightsGBByQuant(from json: [String: Any]) -> [QuantizationPreset: Double]? {
        let qInfo = extractQuantizationInfo(from: json["config"] as? [String: Any])
        return extractWeightsGBByQuant(from: json, quantizationInfo: qInfo, allowTotalFallback: true)
    }

    private static func extractWeightsGBByQuant(
        from json: [String: Any],
        quantizationInfo: QuantizationInfo?,
        allowTotalFallback: Bool
    ) -> [QuantizationPreset: Double]? {
        // 1. GGUF weights take strict precedence when GGUF files exist.
        if let siblings = json["siblings"] as? [[String: Any]], let w = extractGGUFWeights(from: siblings) {
            return w
        }
        // 2. Non-GGUF priority 1: exact dtype byte-width sum from `safetensors.parameters`
        //    (accurately computes AWQ/GPTQ packed I32 * 4 bytes, FP8 * 1 byte, BF16/F16 * 2 bytes, I4/U4 * 0.5 bytes).
        if let st = json["safetensors"] as? [String: Any],
           let params = st["parameters"] as? [String: Any],
           let exactBytes = computeSafetensorsParametersBytes(params)
        {
            let gib = max(0.1, roundTenth(exactBytes / bytesPerGiB))
            return [.q8_0: gib, .q6_K: gib, .q4_K_M: gib]
        }
        // 3. Non-GGUF priority 2: shard-stem summation over `.safetensors` / `.ckpt` / `.bin` siblings.
        if let siblings = json["siblings"] as? [[String: Any]], let w = extractNonGGUFCheckpointWeights(from: siblings) {
            return w
        }
        // 4. Final fallback: `safetensors.total` informed by `config.json` `quantization_config`.
        if allowTotalFallback,
           let st = json["safetensors"] as? [String: Any],
           let totalElements = numericDouble(st["total"]),
           totalElements > 0
        {
            let bytesPerElement: Double
            if let q = quantizationInfo {
                let m = q.method ?? ""
                if m.contains("awq") || m.contains("gptq") || m.contains("marlin") || m.contains("exl") {
                    // AWQ/GPTQ pack 4-bit weights into int32 elements; `safetensors.total` counts packed int32 elements (~4 bytes each).
                    bytesPerElement = 4.0
                } else if m.contains("fp8") || m.contains("fbgemm") || m.contains("bitsandbytes") || q.bits == 8 {
                    bytesPerElement = 1.0
                } else {
                    bytesPerElement = 2.0
                }
            } else {
                bytesPerElement = 2.0
            }
            let gib = max(0.1, roundTenth((totalElements * bytesPerElement) / bytesPerGiB))
            return [.q8_0: gib, .q6_K: gib, .q4_K_M: gib]
        }
        return nil
    }

    private static func computeSafetensorsParametersBytes(_ parameters: [String: Any]) -> Double? {
        var totalBytes: Double = 0
        var matchedAny = false
        for (dtype, rawCount) in parameters {
            guard let count = numericDouble(rawCount), count > 0,
                  let byteWidth = safetensorsDtypeByteWidth(dtype)
            else { continue }
            let contribution = count * byteWidth
            guard contribution.isFinite, contribution > 0 else { continue }
            totalBytes += contribution
            matchedAny = true
        }
        guard matchedAny, totalBytes.isFinite, totalBytes > 0 else { return nil }
        return totalBytes
    }

    private struct PreparedWeightFile {
        let pathLower: String
        let pathUpper: String
        let stem: String
        let stemUpper: String
        let size: Int64
        let splitIndex: Int?
        let splitTotal: Int?
    }

    /// Ordered quantization family aliases mapped to each concrete preset tier.
    /// Priority 1 is always the exact preset token so canonical files (`Q8_0`, `Q6_K`, `Q4_K_M`) win over aliases.
    private static let ggufAliasTiersByPreset: [QuantizationPreset: [[String]]] = [
        .q8_0: [
            ["Q8_0"],
            ["UD-Q8_K_XL", "Q8_K_XL", "Q8_K", "Q8_1", "IQ8_0"],
            ["BF16", "F16", "FP16", "F32", "FP32"]
        ],
        .q6_K: [
            ["Q6_K"],
            ["UD-Q6_K_XL", "Q6_K_XL", "Q6_K_L", "Q6_K_S", "Q6_0"],
            ["UD-Q5_K_XL", "Q5_K_XL", "Q5_K_M", "Q5_K_L", "Q5_K_S", "Q5_K", "Q5_0", "Q5_1", "IQ5_M", "IQ5_S", "IQ5_XS"]
        ],
        .q4_K_M: [
            ["Q4_K_M"],
            [
                "UD-Q4_K_XL", "Q4_K_XL", "UD-Q4_K_M", "Q4_K_L", "Q4_K_S", "Q4_K",
                "MXFP4_MOE", "MXFP4", "IQ4_NL", "IQ4_XS", "UD-IQ4_NL", "UD-IQ4_XS",
                "Q4_0", "Q4_1", "Q4_0_4_4", "Q4_0_4_8", "Q4_0_8_8"
            ],
            [
                "UD-Q3_K_XL", "Q3_K_XL", "Q3_K_L", "Q3_K_M", "Q3_K_S", "IQ3_M", "IQ3_S", "IQ3_XS", "IQ3_XXS",
                "UD-Q2_K_XL", "Q2_K_XL", "Q2_K_L", "Q2_K", "IQ2_M", "IQ2_S", "IQ2_XS", "IQ2_XXS",
                "UD-IQ1_M", "UD-IQ1_S", "IQ1_M", "IQ1_S", "TQ2_0", "TQ1_0"
            ]
        ]
    ]

    /// Extracts non-auxiliary GGUF files, drops incomplete multi-shard split groups (`-NNNNN-of-MMMMM.gguf`
    /// missing any shard in `1...total`), and applies the cross-stem relative size guardrail.
    /// Aligned with Python `_pick_gguf_files` so preflight VRAM estimation never treats a partial upload as runnable.
    private static func prepareCompleteGGUFWeightFiles(from entries: [[String: Any]]) -> [PreparedWeightFile] {
        var rawFiles: [PreparedWeightFile] = []; rawFiles.reserveCapacity(entries.count)
        for e in entries {
            if let t = e["type"] as? String, t != "file" { continue }
            guard let name = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            let lo = name.lowercased()
            guard lo.hasSuffix(".gguf"), !isAuxiliaryGGUFPath(lo), let sz = extractSiblingByteSize(e), sz > 0 else { continue }
            let split = ggufSplitInfo(name)
            let stem = split?.stem ?? ggufShardStem(name)
            rawFiles.append(PreparedWeightFile(
                pathLower: lo,
                pathUpper: name.uppercased(),
                stem: stem,
                stemUpper: stem.uppercased(),
                size: sz,
                splitIndex: split?.index,
                splitTotal: split?.total
            ))
        }
        guard !rawFiles.isEmpty else { return [] }

        // Split-GGUF completeness guardrail: unsplit files pass through; split files must form a complete `1...total` set.
        var unsplitFiles: [PreparedWeightFile] = []
        var splitGroups: [String: (total: Int, byIndex: [Int: PreparedWeightFile])] = [:]
        var splitGroupOrder: [String] = []
        for f in rawFiles {
            guard let idx = f.splitIndex, let tot = f.splitTotal else {
                unsplitFiles.append(f)
                continue
            }
            guard tot >= 1, idx >= 1, idx <= tot else { continue }
            let key = "\(f.stem.lowercased())|\(tot)"
            if splitGroups[key] == nil {
                splitGroupOrder.append(key)
                splitGroups[key] = (total: tot, byIndex: [idx: f])
            } else if splitGroups[key]?.byIndex[idx] == nil {
                splitGroups[key]?.byIndex[idx] = f
            }
        }
        var files = unsplitFiles
        for key in splitGroupOrder {
            guard let grp = splitGroups[key], grp.byIndex.count == grp.total else { continue }
            for i in 1...grp.total {
                if let shard = grp.byIndex[i] { files.append(shard) }
            }
        }
        guard !files.isEmpty else { return [] }

        // Cross-stem relative size guardrail (aligned with Python `_pick_gguf_files`):
        // if max main-model stem >= 1 GiB, drop anomalous tiny stems (< 5% of max stem AND < 512 MiB).
        var stemSeenPaths: [String: Set<String>] = [:]
        var stemTotals: [String: Int64] = [:]
        for f in files {
            if stemSeenPaths[f.stem, default: []].insert(f.pathLower).inserted {
                stemTotals[f.stem, default: 0] += f.size
            }
        }
        let maxStemBytes = stemTotals.values.max() ?? 0
        if maxStemBytes >= 1_073_741_824 {
            let minRelative = Double(maxStemBytes) * 0.05
            let filtered = files.filter { file in
                let total = stemTotals[file.stem] ?? 0
                return !(Double(total) < minRelative && total < 536_870_912)
            }
            if !filtered.isEmpty {
                files = filtered
            }
        }
        return files
    }

    static func extractGGUFWeights(from entries: [[String: Any]]) -> [QuantizationPreset: Double]? {
        let files = prepareCompleteGGUFWeightFiles(from: entries)
        guard !files.isEmpty else { return nil }

        var result: [QuantizationPreset: Double] = [:]
        for preset in QuantizationPreset.concretePresets {
            let tiers = ggufAliasTiersByPreset[preset] ?? [[preset.rawValue.uppercased()]]
            if let total = matchBestGGUFBytes(in: files, tiers: tiers) {
                let gib = max(0.1, roundTenth(Double(total) / bytesPerGiB))
                result[preset] = gib
            }
        }

        // Fallback: if valid non-auxiliary GGUF files exist but carry an unrecognized custom quant label,
        // group by shard stem with the 25% main-model guardrail instead of discarding known weights.
        if result.isEmpty, let fallbackTotal = pickBestMainStemBytes(from: files) {
            let gib = max(0.1, roundTenth(Double(fallbackTotal) / bytesPerGiB))
            result[.q4_K_M] = gib
        }
        return result.isEmpty ? nil : result
    }

    /// Exact quality priority order aligned with Python `_pick_gguf_files` `auto_quant_priority`.
    private static let autoGGUFQuantPriority: [String] = [
        "Q8_0", "UD-Q8_K_XL", "Q6_K", "UD-Q6_K_XL",
        "Q5_K_M", "UD-Q5_K_XL", "Q5_K_S",
        "Q4_K_M", "UD-Q4_K_XL", "Q4_K_S",
        "MXFP4_MOE", "MXFP4", "IQ4_NL", "IQ4_XS", "UD-IQ4_XS", "Q4_0",
        "Q3_K_L", "Q3_K_M", "UD-Q3_K_XL", "Q3_K_S",
        "IQ3_M", "IQ3_S", "IQ3_XS", "IQ3_XXS",
        "Q2_K", "UD-Q2_K_XL", "IQ2_M", "IQ2_S", "IQ2_XS", "IQ2_XXS",
        "IQ1_M", "IQ1_S"
    ]

    /// Extracts ordered auto-mode candidate main-model weights (GiB) across all quant tiers & multi-stem variants,
    /// mirroring Python `_pick_gguf_files` so `.auto` selects the highest-quality fitting stem (e.g. Maya-XS 73.4 GiB on G4).
    static func extractAutoGGUFWeightCandidatesGB(from entries: [[String: Any]]) -> [Double]? {
        let files = prepareCompleteGGUFWeightFiles(from: entries)
        guard !files.isEmpty else { return nil }

        var orderedGiB: [Double] = []
        var emittedStems = Set<String>()
        var emittedGiB = Set<Double>()

        func emitViableStems(from poolFiles: [PreparedWeightFile], applyQuarterFloor: Bool) {
            guard !poolFiles.isEmpty else { return }
            var byStem: [String: [PreparedWeightFile]] = [:]
            for c in poolFiles { byStem[c.stem, default: []].append(c) }
            var totalByStem: [String: Int64] = [:]
            for (stemKey, shards) in byStem {
                var seen = Set<String>(), sum: Int64 = 0
                for s in shards where seen.insert(s.pathLower).inserted { sum += s.size }
                if sum > 0 { totalByStem[stemKey] = sum }
            }
            let maxTotal = totalByStem.values.max() ?? 0
            let viableKeys: [String]
            if applyQuarterFloor && maxTotal > 0 {
                let kept = totalByStem.keys.filter { Double(totalByStem[$0] ?? 0) >= Double(maxTotal) * 0.25 }
                viableKeys = kept.isEmpty ? Array(totalByStem.keys) : kept
            } else {
                viableKeys = Array(totalByStem.keys)
            }
            // Within the same quant tier, sort largest viable stem first so `.auto` picks the highest-quality fitting variant.
            let sortedKeys = viableKeys.sorted { a, b in
                let ta = totalByStem[a] ?? 0, tb = totalByStem[b] ?? 0
                if ta != tb { return ta > tb }
                return a.lowercased() < b.lowercased()
            }
            for stemKey in sortedKeys {
                guard emittedStems.insert(stemKey).inserted, let bytes = totalByStem[stemKey], bytes > 0 else { continue }
                let gib = max(0.1, roundTenth(Double(bytes) / bytesPerGiB))
                if emittedGiB.insert(gib).inserted {
                    orderedGiB.append(gib)
                }
            }
        }

        for tok in autoGGUFQuantPriority {
            let exact = files.filter { matchesExactGGUFSuffix($0.stemUpper, token: tok) }
            let cands = exact.isEmpty ? files.filter { matchesQuantToken($0.pathUpper, token: tok) } : exact
            emitViableStems(from: cands, applyQuarterFloor: true)
        }

        // Preserve any remaining non-auxiliary stems with custom/unrecognized quant names (descending by weight).
        let remaining = files.filter { !emittedStems.contains($0.stem) }
        emitViableStems(from: remaining, applyQuarterFloor: false)

        return orderedGiB.isEmpty ? nil : orderedGiB
    }

    /// Selects the single primary vision `mmproj` projector GGUF weight (GiB), aligned with Python `_pick_mmproj_file`.
    static func extractMMProjWeightGB(from entries: [[String: Any]]) -> Double? {
        var rows: [(pathLower: String, size: Int64)] = []
        for e in entries {
            if let t = e["type"] as? String, t != "file" { continue }
            guard let name = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            let lo = name.lowercased().replacingOccurrences(of: "\\", with: "/")
            guard lo.hasSuffix(".gguf") else { continue }
            let parts = lo.split(separator: "/").map(String.init)
            let base = parts.last ?? lo
            let isMMProj = base.contains("mmproj") || parts.dropLast().contains("mmproj")
            guard isMMProj, let sz = extractSiblingByteSize(e), sz > 0 else { continue }
            rows.append((lo, sz))
        }
        guard !rows.isEmpty else { return nil }
        func rank(_ item: (pathLower: String, size: Int64)) -> (Int, Int, String) {
            let up = item.pathLower.uppercased()
            let tier: Int = if matchesQuantToken(up, token: "F16") { 0 }
                else if matchesQuantToken(up, token: "BF16") { 1 }
                else if matchesQuantToken(up, token: "F32") { 2 }
                else if matchesQuantToken(up, token: "Q8_0") { 3 }
                else { 4 }
            return (tier, item.pathLower.count, item.pathLower)
        }
        guard let best = rows.min(by: { rank($0) < rank($1) }) else { return nil }
        return max(0.1, roundTenth(Double(best.size) / bytesPerGiB))
    }

    private static func matchBestGGUFBytes(in files: [PreparedWeightFile], tiers: [[String]]) -> Int64? {
        for tierTokens in tiers {
            for tok in tierTokens {
                let exact = files.filter { matchesExactGGUFSuffix($0.stemUpper, token: tok) }
                let cands = exact.isEmpty ? files.filter { matchesQuantToken($0.pathUpper, token: tok) } : exact
                if !cands.isEmpty, let total = pickBestMainStemBytes(from: cands) {
                    return total
                }
            }
        }
        return nil
    }

    private static func pickBestMainStemBytes(from cands: [PreparedWeightFile]) -> Int64? {
        guard !cands.isEmpty else { return nil }
        var byStem: [String: [PreparedWeightFile]] = [:]
        for c in cands { byStem[c.stem, default: []].append(c) }
        var totalByStem: [String: Int64] = [:]
        for (stemKey, shards) in byStem {
            var seen = Set<String>(), sum: Int64 = 0
            for s in shards where seen.insert(s.pathLower).inserted { sum += s.size }
            totalByStem[stemKey] = sum
        }
        let maxTotal = totalByStem.values.max() ?? 0
        let viableStems = maxTotal > 0 ? byStem.keys.filter { Double(totalByStem[$0] ?? 0) >= Double(maxTotal) * 0.25 } : Array(byStem.keys)
        let pool = viableStems.isEmpty ? Array(byStem.keys) : viableStems
        guard let best = pool.min(by: { a, b in
            let ac = byStem[a]?.count ?? 0, bc = byStem[b]?.count ?? 0
            return ac != bc ? ac < bc : (a.count != b.count ? a.count < b.count : a.lowercased() < b.lowercased())
        }) else { return nil }
        return totalByStem[best]
    }

    static func extractNonGGUFCheckpointWeights(from entries: [[String: Any]]) -> [QuantizationPreset: Double]? {
        let formatPriority = [".safetensors", ".ckpt", ".bin"]
        for ext in formatPriority {
            var files: [PreparedWeightFile] = []
            for e in entries {
                if let t = e["type"] as? String, t != "file" { continue }
                guard let name = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
                let lo = name.lowercased()
                guard lo.hasSuffix(ext), !isAuxiliaryCheckpointPath(lo), let sz = extractSiblingByteSize(e), sz > 0 else { continue }
                let stem = checkpointShardStem(name, extensionSuffix: ext)
                files.append(PreparedWeightFile(pathLower: lo, pathUpper: name.uppercased(), stem: stem, stemUpper: stem.uppercased(), size: sz, splitIndex: nil, splitTotal: nil))
            }
            guard !files.isEmpty else { continue }
            if let total = pickBestMainStemBytes(from: files), total > 0 {
                let gib = max(0.1, roundTenth(Double(total) / bytesPerGiB))
                return [.q8_0: gib, .q6_K: gib, .q4_K_M: gib]
            }
        }
        return nil
    }

    static func ggufSplitInfo(_ path: String) -> (stem: String, index: Int, total: Int)? {
        guard path.lowercased().hasSuffix(".gguf"), path.count > 5 else { return nil }
        let noExt = String(path.dropLast(5))
        guard noExt.utf8.count > 15 else { return nil }
        let s = Array(noExt.utf8.suffix(15))
        guard s[0] == 0x2D,
              (1...5).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 }),
              s[6] == 0x2D,
              (s[7] == 0x6F || s[7] == 0x4F),
              (s[8] == 0x66 || s[8] == 0x46),
              s[9] == 0x2D,
              (10...14).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 })
        else { return nil }
        let idx = (1...5).reduce(0) { $0 * 10 + Int(s[$1] - 0x30) }
        let tot = (10...14).reduce(0) { $0 * 10 + Int(s[$1] - 0x30) }
        return (String(noExt.dropLast(15)), idx, tot)
    }

    static func ggufShardStem(_ path: String) -> String {
        checkpointShardStem(path, extensionSuffix: ".gguf")
    }

    static func checkpointShardStem(_ path: String, extensionSuffix ext: String) -> String {
        guard path.lowercased().hasSuffix(ext), path.count > ext.count else { return path }
        let noExt = String(path.dropLast(ext.count))
        if noExt.utf8.count > 15 {
            let s = Array(noExt.utf8.suffix(15))
            if s[0] == 0x2D && (1...5).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 })
                && s[6] == 0x2D && (s[7] == 0x6F || s[7] == 0x4F) && (s[8] == 0x66 || s[8] == 0x46) && s[9] == 0x2D
                && (10...14).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 })
            {
                return String(noExt.dropLast(15))
            }
        }
        return noExt
    }

    private static func matchesExactGGUFSuffix(_ stemUpper: String, token: String) -> Bool {
        guard stemUpper.hasSuffix(token) else { return false }
        if stemUpper.count == token.count { return true }
        let prev = stemUpper[stemUpper.index(stemUpper.endIndex, offsetBy: -token.count - 1)]
        return prev == "-" || prev == "_" || prev == "." || prev == "/"
    }

    private static func matchesQuantToken(_ upper: String, token: String) -> Bool {
        let sep: (Character) -> Bool = { $0 == "-" || $0 == "_" || $0 == "." || $0 == "/" }
        var pos = upper.startIndex
        while let r = upper.range(of: token, range: pos..<upper.endIndex) {
            if (r.lowerBound == upper.startIndex || sep(upper[upper.index(before: r.lowerBound)]))
                && (r.upperBound == upper.endIndex || sep(upper[r.upperBound])) { return true }
            pos = r.upperBound
        }
        return false
    }

    private static func extractSiblingByteSize(_ e: [String: Any]) -> Int64? {
        if let lfs = e["lfs"] as? [String: Any], let s = numericInt64(lfs["size"]), s > 0 { return s }
        if let d = numericInt64(e["size"]), d > 0 { return d }
        return nil
    }

    // MARK: - KV Cache Dimensions (Standard GQA/MHA, DeepSeek MLA, SWA, Multimodal, GLM)

    static func estimateKVCacheGB(from config: [String: Any]?, contextTokens: Double = defaultContextLengthTokens, bytesPerElement: Double = q8_0KVBytesPerElement) -> Double? {
        extractKVDimensions(from: config).flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: contextTokens, bytesPerElement: bytesPerElement) }
    }

    static func estimateKVCacheGBFromGGUFMetadata(_ gguf: [String: Any]?, contextTokens: Double = defaultContextLengthTokens, bytesPerElement: Double = q8_0KVBytesPerElement) -> Double? {
        extractKVDimensionsFromGGUFMetadata(gguf).flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: contextTokens, bytesPerElement: bytesPerElement) }
    }

    fileprivate struct KVDimensions: Sendable {
        let layers: Double
        /// Total KV elements stored per layer per token (`2 * num_kv_heads * head_dim` for standard attention,
        /// or `kv_lora_rank + qk_rope_head_dim` for DeepSeek MLA).
        let kvElementsPerLayerPerToken: Double
        let maxContext: Double?
    }

    private static func unwrapPrimaryTextConfig(from config: [String: Any]) -> [String: Any] {
        if let thinker = config["thinker_config"] as? [String: Any] {
            if let text = thinker["text_config"] as? [String: Any] { return text }
            return thinker
        }
        if let text = config["text_config"] as? [String: Any] { return text }
        if let llm = config["llm_config"] as? [String: Any] { return llm }
        if let lang = config["language_config"] as? [String: Any] { return lang }
        return config
    }

    private static func extractKVDimensions(from config: [String: Any]?) -> KVDimensions? {
        guard let config else { return nil }
        let tc = unwrapPrimaryTextConfig(from: config)
        guard let layers = numericDouble(tc["num_hidden_layers"] ?? tc["n_layer"] ?? tc["num_layers"]), layers > 0 else { return nil }

        let kvElementsPerLayer: Double
        // 1. DeepSeek Multi-Head Latent Attention (MLA): caches compressed latent (kv_lora_rank) + decoupled RoPE key (qk_rope_head_dim).
        if let kvLoraRank = numericDouble(tc["kv_lora_rank"]), kvLoraRank > 0 {
            let qkRopeHeadDim = numericDouble(tc["qk_rope_head_dim"]).flatMap { $0 >= 0 ? $0 : nil } ?? 0.0
            kvElementsPerLayer = kvLoraRank + qkRopeHeadDim
        } else {
            // 2. Standard GQA / MQA / MHA + GLM (`multi_query_group_num`, `kv_channels`).
            let hidden = numericDouble(tc["hidden_size"] ?? tc["n_embd"] ?? tc["d_model"])
            let headDim = numericDouble(tc["head_dim"] ?? tc["kv_channels"])
            let ah = numericDouble(tc["num_attention_heads"] ?? tc["n_head"] ?? tc["num_heads"])
            let kvh = numericDouble(tc["num_key_value_heads"] ?? tc["n_head_kv"] ?? tc["multi_query_group_num"])

            let kvW: Double
            if let kvh, kvh > 0 {
                if let hd = headDim, hd > 0 { kvW = kvh * hd }
                else if let hidden, hidden > 0, let ah, ah > 0 { kvW = kvh * (hidden / ah) }
                else { return nil }
            } else if let ah, ah > 0 {
                if let hd = headDim, hd > 0 { kvW = ah * hd }
                else if let hidden, hidden > 0 { kvW = hidden }
                else { return nil }
            } else {
                return nil
            }
            kvElementsPerLayer = 2.0 * kvW
        }

        let maxPos = numericDouble(
            tc["max_position_embeddings"] ?? tc["n_positions"] ?? tc["seq_length"]
            ?? config["max_position_embeddings"] ?? config["n_positions"] ?? config["seq_length"]
        ).flatMap { $0 > 0 ? $0 : nil }

        // SWA (`sliding_window`): cap effective KV context unless `use_sliding_window` is explicitly false.
        let useSlidingWindow = (tc["use_sliding_window"] as? Bool) ?? (config["use_sliding_window"] as? Bool)
        let slidingWindow = (useSlidingWindow == false) ? nil : numericDouble(tc["sliding_window"] ?? config["sliding_window"]).flatMap { $0 > 0 ? $0 : nil }
        let effectiveMaxContext: Double?
        if let maxPos, let sw = slidingWindow {
            effectiveMaxContext = min(maxPos, sw)
        } else {
            effectiveMaxContext = maxPos ?? slidingWindow
        }

        return KVDimensions(layers: layers, kvElementsPerLayerPerToken: kvElementsPerLayer, maxContext: effectiveMaxContext)
    }

    private static func extractKVDimensionsFromGGUFMetadata(_ gguf: [String: Any]?) -> KVDimensions? {
        guard let gguf else { return nil }
        let arch = (gguf["architecture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        func lookup(_ suffixes: [String]) -> Double? {
            for s in suffixes {
                if let arch, !arch.isEmpty, let v = numericDouble(gguf["\(arch).\(s)"]) { return v }
                if let v = numericDouble(gguf[s]) { return v }
            }
            if let arch, !arch.isEmpty, let nested = gguf[arch] as? [String: Any] {
                for s in suffixes {
                    if let v = numericDouble(nested[s]) { return v }
                    if s.hasPrefix("attention."), let a = nested["attention"] as? [String: Any], let v = numericDouble(a[String(s.dropFirst("attention.".count))]) { return v }
                }
            }
            return nil
        }
        guard let layers = lookup(["block_count", "num_hidden_layers"]), layers > 0 else { return nil }

        let kvElementsPerLayer: Double
        if let kvLoraRank = lookup(["attention.kv_lora_rank", "kv_lora_rank"]), kvLoraRank > 0 {
            let ropeDim = lookup(["rope.dimension_count", "qk_rope_head_dim"]).flatMap { $0 >= 0 ? $0 : nil } ?? 0.0
            kvElementsPerLayer = kvLoraRank + ropeDim
        } else {
            let hidden = lookup(["embedding_length", "hidden_size"]), ah = lookup(["attention.head_count", "num_attention_heads"])
            let kvh = lookup(["attention.head_count_kv", "num_key_value_heads"]), kl = lookup(["attention.key_length", "head_dim"])
            let vl = lookup(["attention.value_length"]) ?? kl
            if let kv = kvh, kv > 0 {
                if let k = kl, k > 0, let v = vl, v > 0 { kvElementsPerLayer = kv * (k + v) }
                else if let h = hidden, h > 0, let a = ah, a > 0 { kvElementsPerLayer = 2.0 * kv * (h / a) }
                else { return nil }
            } else if let a = ah, a > 0 {
                if let k = kl, k > 0, let v = vl, v > 0 { kvElementsPerLayer = a * (k + v) }
                else if let h = hidden, h > 0 { kvElementsPerLayer = 2.0 * h }
                else { return nil }
            } else { return nil }
        }

        let maxPos = lookup(["context_length", "max_position_embeddings"]).flatMap { $0 > 0 ? $0 : nil }
        let swa = lookup(["attention.sliding_window", "sliding_window"]).flatMap { $0 > 0 ? $0 : nil }
        let effectiveMaxContext = (maxPos != nil && swa != nil) ? min(maxPos!, swa!) : (maxPos ?? swa)
        return KVDimensions(layers: layers, kvElementsPerLayerPerToken: kvElementsPerLayer, maxContext: effectiveMaxContext)
    }

    private static func computeKVCacheGiB(dimensions d: KVDimensions, contextTokens: Double, bytesPerElement: Double) -> Double? {
        let ctx = d.maxContext.map { min($0, contextTokens) } ?? contextTokens
        guard d.layers.isFinite, d.kvElementsPerLayerPerToken.isFinite, ctx.isFinite, bytesPerElement.isFinite,
              d.layers > 0, d.kvElementsPerLayerPerToken > 0, ctx > 0, bytesPerElement > 0
        else { return nil }
        let total = d.layers * d.kvElementsPerLayerPerToken * bytesPerElement * ctx
        guard total.isFinite, total > 0 else { return nil }
        return max(minimumKVCacheGiB, roundTenth(total / bytesPerGiB))
    }

    private static func numericDouble(_ v: Any?) -> Double? {
        if let b = v as? Bool { _ = b; return nil }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
    private static func numericInt64(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.int64Value }
        return (v as? String).flatMap(Int64.init)
    }
    private static func numericInt(_ v: Any?) -> Int? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
        return (v as? String).flatMap(Int.init)
    }
    private static func roundTenth(_ v: Double) -> Double { (v * 10.0).rounded() / 10.0 }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

// MARK: - Generic Bounded LRU + Singleflight Cache Actor

private struct BoundedLRU<Key: Hashable, Value> {
    let maxEntries: Int
    private var storage: [Key: Value] = [:]
    private var order: [Key] = []

    init(maxEntries: Int) { self.maxEntries = maxEntries }
    func peek(_ key: Key) -> Value? { storage[key] }
    mutating func get(_ key: Key) -> Value? { guard let v = storage[key] else { return nil }; promote(key); return v }
    mutating func set(_ value: Value, for key: Key) {
        storage[key] = value; promote(key)
        while order.count > maxEntries { storage.removeValue(forKey: order.removeFirst()) }
    }
    mutating func removeAll() { storage.removeAll(); order.removeAll() }
    private mutating func promote(_ key: Key) { if let i = order.firstIndex(of: key) { order.remove(at: i) }; order.append(key) }
}

private struct MetadataCacheKey: Hashable, Sendable {
    let repoID: String
    let tokenFingerprint: String
    let route: HTTPProxyRoute
}
private struct SearchCacheKey: Hashable, Sendable {
    let normalizedQuery: String
    let limit: Int
    let tokenFingerprint: String
    let route: HTTPProxyRoute
}
private struct BrowseCacheKey: Hashable, Sendable {
    let recipe: ComputeRecipe
    let category: HFModelCatalogCategory
    let sort: HFModelCatalogSort
    let normalizedQuery: String
    let limit: Int
    let tokenFingerprint: String
    let route: HTTPProxyRoute
}
private struct KVDimsCacheKey: Hashable, Sendable {
    let repoID: String
    let route: HTTPProxyRoute
}
private struct CachedMetadataEntry: Sendable { var metadata: ComputeHFModelMetadata; var etag: String?; var expiresAt: ContinuousClock.Instant }
private struct CachedSearchEntry: Sendable { var results: [HuggingFaceCatalogClient.HFModelSearchResult]; var expiresAt: ContinuousClock.Instant }
private struct BrowseFetchOutcome: Sendable { let results: [HuggingFaceCatalogClient.HFModelSearchResult]; let shouldCache: Bool }
private struct FetchPipelineOutcome: Sendable { let metadata: ComputeHFModelMetadata; let etag: String?; let shouldCache: Bool }

private actor CatalogCacheActor {
    private let metadataTTL: Duration
    private let searchTTL: Duration
    private var metadataLRU: BoundedLRU<MetadataCacheKey, CachedMetadataEntry>
    private var inFlightMetadata: [MetadataCacheKey: Task<FetchPipelineOutcome, Never>] = [:]
    private var kvDimsLRU: BoundedLRU<KVDimsCacheKey, HuggingFaceCatalogClient.KVDimensions>
    private var searchLRU: BoundedLRU<SearchCacheKey, CachedSearchEntry>
    private var inFlightSearch: [SearchCacheKey: Task<[HuggingFaceCatalogClient.HFModelSearchResult], any Error>] = [:]
    private struct InFlightBrowseEntry {
        let id: UUID
        let task: Task<BrowseFetchOutcome, any Error>
        var waiterIDs: Set<UUID>
    }
    private var browseLRU: BoundedLRU<BrowseCacheKey, CachedSearchEntry>
    private var inFlightBrowse: [BrowseCacheKey: InFlightBrowseEntry] = [:]
    private var gen: UInt64 = 1

    init(maxEntries: Int, metadataTTL: TimeInterval, searchTTL: TimeInterval) {
        self.metadataTTL = .milliseconds(Int((metadataTTL * 1000.0).rounded()))
        self.searchTTL = .milliseconds(Int((searchTTL * 1000.0).rounded()))
        self.metadataLRU = BoundedLRU(maxEntries: maxEntries)
        self.kvDimsLRU = BoundedLRU(maxEntries: maxEntries)
        self.searchLRU = BoundedLRU(maxEntries: maxEntries)
        self.browseLRU = BoundedLRU(maxEntries: maxEntries)
    }

    func currentGeneration() -> UInt64 { gen }
    func clearAll() {
        gen &+= 1
        metadataLRU.removeAll(); inFlightMetadata.removeAll()
        kvDimsLRU.removeAll()
        searchLRU.removeAll(); inFlightSearch.removeAll()
        for entry in inFlightBrowse.values { entry.task.cancel() }
        browseLRU.removeAll(); inFlightBrowse.removeAll()
    }

    func freshMetadata(for key: MetadataCacheKey) -> ComputeHFModelMetadata? {
        guard let e = metadataLRU.peek(key),
              ContinuousClock.now < e.expiresAt,
              HuggingFaceCatalogClient.hasValidWeights(e.metadata.weightsGBByQuant)
        else { return nil }
        return metadataLRU.get(key)?.metadata
    }

    func coalesceMetadataFetch(for key: MetadataCacheKey, work: @escaping @Sendable (CachedMetadataEntry?) async -> FetchPipelineOutcome) async -> ComputeHFModelMetadata {
        if let fresh = freshMetadata(for: key) { return fresh }
        if let existing = inFlightMetadata[key] { return (await existing.value).metadata }
        let stale: CachedMetadataEntry? = metadataLRU.peek(key).flatMap {
            HuggingFaceCatalogClient.hasValidWeights($0.metadata.weightsGBByQuant) ? $0 : nil
        }
        let task = Task { await work(stale) }
        inFlightMetadata[key] = task
        let out = await task.value
        if inFlightMetadata[key] == task {
            inFlightMetadata.removeValue(forKey: key)
            if out.shouldCache && HuggingFaceCatalogClient.hasValidWeights(out.metadata.weightsGBByQuant) {
                metadataLRU.set(
                    CachedMetadataEntry(
                        metadata: out.metadata,
                        etag: out.etag,
                        expiresAt: ContinuousClock.now.advanced(by: metadataTTL)
                    ),
                    for: key
                )
            }
        }
        return out.metadata
    }

    func cachedKVDimensions(for key: KVDimsCacheKey) -> HuggingFaceCatalogClient.KVDimensions? { kvDimsLRU.get(key) }
    func storeKVDimensions(_ dims: HuggingFaceCatalogClient.KVDimensions, for key: KVDimsCacheKey, expectedGeneration: UInt64) {
        if expectedGeneration == gen { kvDimsLRU.set(dims, for: key) }
    }

    func freshSearchResults(for key: SearchCacheKey) -> [HuggingFaceCatalogClient.HFModelSearchResult]? {
        guard let e = searchLRU.peek(key), ContinuousClock.now < e.expiresAt else { return nil }
        return searchLRU.get(key)?.results
    }

    func coalesceSearchFetch(for key: SearchCacheKey, work: @escaping @Sendable () async throws -> [HuggingFaceCatalogClient.HFModelSearchResult]) async throws -> [HuggingFaceCatalogClient.HFModelSearchResult] {
        if let fresh = freshSearchResults(for: key) { return fresh }
        if let existing = inFlightSearch[key] { return try await existing.value }
        let task = Task { try await work() }
        inFlightSearch[key] = task
        do {
            let res = try await task.value
            if inFlightSearch[key] == task {
                inFlightSearch.removeValue(forKey: key)
                searchLRU.set(CachedSearchEntry(results: res, expiresAt: ContinuousClock.now.advanced(by: searchTTL)), for: key)
            }
            return res
        } catch {
            if inFlightSearch[key] == task { inFlightSearch.removeValue(forKey: key) }
            throw error
        }
    }

    func freshBrowseResults(for key: BrowseCacheKey) -> [HuggingFaceCatalogClient.HFModelSearchResult]? {
        guard let e = browseLRU.peek(key), ContinuousClock.now < e.expiresAt else { return nil }
        return browseLRU.get(key)?.results
    }

    private func registerBrowseWaiter(
        for key: BrowseCacheKey,
        waiterID: UUID,
        work: @escaping @Sendable () async throws -> BrowseFetchOutcome
    ) -> (entryID: UUID, task: Task<BrowseFetchOutcome, any Error>) {
        if var existing = inFlightBrowse[key] {
            existing.waiterIDs.insert(waiterID)
            inFlightBrowse[key] = existing
            return (existing.id, existing.task)
        }
        let id = UUID()
        let task = Task { try await work() }
        inFlightBrowse[key] = InFlightBrowseEntry(id: id, task: task, waiterIDs: [waiterID])
        return (id, task)
    }

    private func cancelBrowseWaiter(for key: BrowseCacheKey, entryID: UUID, waiterID: UUID) {
        guard var existing = inFlightBrowse[key], existing.id == entryID else { return }
        existing.waiterIDs.remove(waiterID)
        if existing.waiterIDs.isEmpty {
            inFlightBrowse.removeValue(forKey: key)
            existing.task.cancel()
        } else {
            inFlightBrowse[key] = existing
        }
    }

    private func finishBrowseWaiter(
        for key: BrowseCacheKey,
        entryID: UUID,
        waiterID: UUID,
        outcome: BrowseFetchOutcome?
    ) {
        guard var existing = inFlightBrowse[key], existing.id == entryID else { return }
        existing.waiterIDs.remove(waiterID)
        if let outcome {
            inFlightBrowse.removeValue(forKey: key)
            if outcome.shouldCache && !existing.task.isCancelled {
                browseLRU.set(
                    CachedSearchEntry(results: outcome.results, expiresAt: ContinuousClock.now.advanced(by: searchTTL)),
                    for: key
                )
            }
        } else if existing.waiterIDs.isEmpty {
            inFlightBrowse.removeValue(forKey: key)
        } else {
            inFlightBrowse[key] = existing
        }
    }

    nonisolated func coalesceBrowseFetch(
        for key: BrowseCacheKey,
        work: @escaping @Sendable () async throws -> BrowseFetchOutcome
    ) async throws -> [HuggingFaceCatalogClient.HFModelSearchResult] {
        try Task.checkCancellation()
        if let fresh = await freshBrowseResults(for: key) { return fresh }
        let waiterID = UUID()
        let (entryID, task) = await registerBrowseWaiter(for: key, waiterID: waiterID, work: work)
        return try await withTaskCancellationHandler {
            do {
                let outcome = try await task.value
                await finishBrowseWaiter(for: key, entryID: entryID, waiterID: waiterID, outcome: outcome)
                try Task.checkCancellation()
                return outcome.results
            } catch {
                await finishBrowseWaiter(for: key, entryID: entryID, waiterID: waiterID, outcome: nil)
                throw error
            }
        } onCancel: {
            Task { await self.cancelBrowseWaiter(for: key, entryID: entryID, waiterID: waiterID) }
        }
    }
}
