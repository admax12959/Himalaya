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

        public init(repoID: String, downloads: Int = 0, likes: Int = 0, isGated: Bool = false) {
            self.repoID = repoID; self.downloads = max(0, downloads); self.likes = max(0, likes); self.isGated = isGated
        }
    }

    public static let allowedHosts: Set<String> = ["huggingface.co"]
    public static let maxMetadataResponseBytes: Int64 = 4 * 1024 * 1024
    public static let defaultContextLengthTokens: Double = 32_768.0
    public static let largeModelContextLengthTokens: Double = 65_536.0
    public static let q8_0KVBytesPerElement: Double = 34.0 / 32.0
    public static let maxSiblingsForBlobsExpansion: Int = 400

    private static let bytesPerGiB: Double = 1_073_741_824.0
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "HuggingFaceCatalogClient")

    private let httpTransport: HTTPTransport
    private let requestTimeout: TimeInterval
    private let defaultProxyConfigProvider: @Sendable () -> ProxyConfig
    private let cache: CatalogCacheActor

    public init(
        httpTransport: @escaping HTTPTransport = { req, route, hosts, maxBytes, timeout in
            try await ProxyAwareHTTPClient.fetchBytesLimited(request: req, route: route, allowedHosts: hosts, maxBytes: maxBytes, requestTimeout: timeout, resourceTimeout: max(timeout, 15.0))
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
        self.cache = CatalogCacheActor(maxEntries: max(4, maxCacheEntries), metadataTTL: max(0.0, metadataCacheTTL), searchTTL: max(0.0, searchCacheTTL))
    }

    public func clearCache() async { await cache.clearAll() }

    public static func makeProxyRoute(for proxyConfig: ProxyConfig) -> HTTPProxyRoute {
        proxyConfig.routingMode == .direct ? .direct : .appProxy(proxyConfig, transport: .socks5)
    }

    public static func normalizedRepoID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        for part in parts {
            let s = String(part)
            guard !s.isEmpty, s != ".", s != "..", !s.contains(".."), s.count <= 128,
                  s.unicodeScalars.allSatisfy({ ($0 >= "a" && $0 <= "z") || ($0 >= "A" && $0 <= "Z") || ($0 >= "0" && $0 <= "9") || $0 == "-" || $0 == "_" || $0 == "." })
            else { return nil }
        }
        return trimmed
    }

    // MARK: - 1. Model Metadata Lookup

    public func fetchModelMetadata(repoID: String, proxyConfig: ProxyConfig, hfToken: String? = nil) async -> ComputeHFModelMetadata {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = Self.normalizedRepoID(trimmed) else { return Self.unknownMetadata(repoID: trimmed, isGated: false) }
        let token = Self.normalizedToken(hfToken)
        let key = MetadataCacheKey(repoID: normalized.lowercased(), tokenFingerprint: Self.tokenFingerprint(for: token))
        if let fresh = await cache.freshMetadata(for: key) { return Self.rewrappingRepoCase(fresh, requestedRepoID: normalized) }
        let transport = httpTransport, timeout = requestTimeout, cacheRef = cache, route = Self.makeProxyRoute(for: proxyConfig)
        let outcome = await cache.coalesceMetadataFetch(for: key) { stale in
            await Self.performMetadataFetch(normalizedRepoID: normalized, route: route, hfToken: token, staleEntry: stale, httpTransport: transport, requestTimeout: timeout, cache: cacheRef)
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
        let key = SearchCacheKey(normalizedQuery: q.lowercased(), limit: lim, tokenFingerprint: Self.tokenFingerprint(for: token))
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
            let (resp, _) = try await Self.performWithAnon401Retry(url: searchURL, hfToken: token, route: route, httpTransport: transport, requestTimeout: timeout)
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

    private static func performWithAnon401Retry(
        url: URL, hfToken: String?, ifNoneMatch: String? = nil, route: HTTPProxyRoute, httpTransport: HTTPTransport, requestTimeout: TimeInterval
    ) async throws -> (response: HTTPByteResponse, effectiveToken: String?) {
        var resp = try await httpTransport(makeRequest(url: url, hfToken: hfToken, ifNoneMatch: ifNoneMatch), route, allowedHosts, maxMetadataResponseBytes, requestTimeout)
        var tok = hfToken
        if resp.statusCode == 401, tok != nil {
            tok = nil; try Task.checkCancellation()
            if let anon = try? await httpTransport(makeRequest(url: url, hfToken: nil), route, allowedHosts, maxMetadataResponseBytes, requestTimeout) { resp = anon }
        }
        return (resp, tok)
    }

    private static func performMetadataFetch(
        normalizedRepoID: String, route: HTTPProxyRoute, hfToken: String?, staleEntry: CachedMetadataEntry?,
        httpTransport: HTTPTransport, requestTimeout: TimeInterval, cache: CatalogCacheActor
    ) async -> FetchPipelineOutcome {
        guard let url = URL(string: "https://huggingface.co/api/models/\(normalizedRepoID)") else {
            return FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
        }
        let resp: HTTPByteResponse, effTok: String?
        do { (resp, effTok) = try await performWithAnon401Retry(url: url, hfToken: hfToken, ifNoneMatch: staleEntry?.etag, route: route, httpTransport: httpTransport, requestTimeout: requestTimeout) }
        catch {
            logger.debug("HF model metadata fetch degraded to unknown: \(error.localizedDescription, privacy: .private)")
            return FetchPipelineOutcome(metadata: staleEntry?.metadata ?? unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: staleEntry?.etag, shouldCache: false)
        }
        if resp.statusCode == 304, let staleEntry { return FetchPipelineOutcome(metadata: staleEntry.metadata, etag: resp.etag ?? staleEntry.etag, shouldCache: true) }
        if resp.statusCode == 401 || resp.statusCode == 403 { return FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: true), etag: resp.etag, shouldCache: true) }
        guard (200...299).contains(resp.statusCode), let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] else {
            return FetchPipelineOutcome(metadata: unknownMetadata(repoID: normalizedRepoID, isGated: false), etag: nil, shouldCache: false)
        }

        let isGated = parseGatedFlag(from: json)
        let inlineWeights = extractWeightsGBByQuant(from: json)
        let needRemoteWeights = (inlineWeights == nil && hasGGUFSiblingsWithoutSizes(in: json))
        let sibCount = (json["siblings"] as? [[String: Any]])?.count ?? 0
        let inlineDims = extractKVDimensions(from: json["config"] as? [String: Any]) ?? extractKVDimensionsFromGGUFMetadata(json["gguf"] as? [String: Any])
        let baseRepo = extractBaseModelRepoID(from: json)
        let baseConfigRepo: String? = (inlineDims == nil && baseRepo != nil && baseRepo!.lowercased() != normalizedRepoID.lowercased()) ? baseRepo : nil
        let canProbeOwn = (inlineDims == nil) && shouldProbeOwnConfigJSON(modelJSON: json, hadBaseModel: baseRepo != nil)

        async let fetchedWeights: [QuantizationPreset: Double]? = needRemoteWeights
            ? fetchGGUFWeightsAvoidingTruncation(repoID: normalizedRepoID, siblingCount: sibCount, route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout) : nil
        async let fetchedDims: KVDimensions? = {
            if let b = baseConfigRepo, let d = await fetchAndCacheKVDimensions(repoID: b, route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout, cache: cache) { return d }
            return canProbeOwn ? await fetchAndCacheKVDimensions(repoID: normalizedRepoID, route: route, hfToken: effTok, httpTransport: httpTransport, requestTimeout: requestTimeout, cache: cache) : nil
        }()

        let weightsByQuant: [QuantizationPreset: Double]? = if let inlineWeights { inlineWeights } else { await fetchedWeights }
        let dims: KVDimensions? = if let inlineDims { inlineDims } else { await fetchedDims }
        let ctx = (weightsByQuant?.values.min() ?? 0.0) >= 20.0 ? largeModelContextLengthTokens : defaultContextLengthTokens
        let kvCacheGB = dims.flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: ctx, bytesPerElement: q8_0KVBytesPerElement) }
        return FetchPipelineOutcome(metadata: ComputeHFModelMetadata(repoID: normalizedRepoID, isGated: isGated, weightsGBByQuant: weightsByQuant, kvCacheGB: kvCacheGB), etag: resp.etag, shouldCache: true)
    }

    private static func fetchGGUFWeightsAvoidingTruncation(
        repoID: String, siblingCount: Int, route: HTTPProxyRoute, hfToken: String?, httpTransport: HTTPTransport, requestTimeout: TimeInterval
    ) async -> [QuantizationPreset: Double]? {
        if siblingCount <= maxSiblingsForBlobsExpansion, let blobsURL = URL(string: "https://huggingface.co/api/models/\(repoID)?blobs=true") {
            do {
                let (resp, _) = try await performWithAnon401Retry(url: blobsURL, hfToken: hfToken, route: route, httpTransport: httpTransport, requestTimeout: requestTimeout)
                if (200...299).contains(resp.statusCode), let j = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any], let w = extractWeightsGBByQuant(from: j) { return w }
            } catch HTTPClientError.responseTooLarge { logger.info("HF blobs payload exceeded 4 MiB for \(repoID, privacy: .public); falling back to /tree/main") }
            catch { logger.debug("HF blobs fetch failed for \(repoID, privacy: .public)") }
        }
        guard let treeURL = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main?recursive=true") else { return nil }
        guard let (resp, _) = try? await performWithAnon401Retry(url: treeURL, hfToken: hfToken, route: route, httpTransport: httpTransport, requestTimeout: requestTimeout),
              (200...299).contains(resp.statusCode), let entries = try? JSONSerialization.jsonObject(with: resp.data) as? [[String: Any]] else { return nil }
        return extractGGUFWeights(from: entries)
    }

    private static func fetchAndCacheKVDimensions(
        repoID: String, route: HTTPProxyRoute, hfToken: String?, httpTransport: HTTPTransport, requestTimeout: TimeInterval, cache: CatalogCacheActor
    ) async -> KVDimensions? {
        let lower = repoID.lowercased(), gen = await cache.currentGeneration()
        if let hit = await cache.cachedKVDimensions(for: lower) { return hit }
        guard let url = URL(string: "https://huggingface.co/\(repoID)/raw/main/config.json"),
              let (resp, _) = try? await performWithAnon401Retry(url: url, hfToken: hfToken, route: route, httpTransport: httpTransport, requestTimeout: requestTimeout),
              (200...299).contains(resp.statusCode),
              let json = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any],
              let dims = extractKVDimensions(from: json) else { return nil }
        await cache.storeKVDimensions(dims, for: lower, expectedGeneration: gen)
        return dims
    }

    // MARK: - Strict Metadata Parsers (Zero Guessing)

    private static func unknownMetadata(repoID: String, isGated: Bool) -> ComputeHFModelMetadata {
        ComputeHFModelMetadata(repoID: repoID, isGated: isGated, weightsGBByQuant: nil, kvCacheGB: nil)
    }

    private static func rewrappingRepoCase(_ m: ComputeHFModelMetadata, requestedRepoID: String) -> ComputeHFModelMetadata {
        m.repoID == requestedRepoID ? m : ComputeHFModelMetadata(repoID: requestedRepoID, isGated: m.isGated, weightsGBByQuant: m.weightsGBByQuant, kvCacheGB: m.kvCacheGB)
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
        if let etag = ifNoneMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        if let tok = hfToken?.trimmingCharacters(in: .whitespacesAndNewlines), !tok.isEmpty, url.scheme?.lowercased() == "https", url.host?.lowercased() == "huggingface.co" {
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private static func parseGatedFlag(from json: [String: Any]) -> Bool {
        if let b = json["gated"] as? Bool { return b }
        if let s = json["gated"] as? String { let lo = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(); return !lo.isEmpty && lo != "false" && lo != "none" }
        return false
    }

    static func isAuxiliaryGGUFPath(_ path: String) -> Bool {
        let lo = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        if lo.contains("mmproj") { return true }
        let parts = lo.split(separator: "/").map(String.init)
        let auxDirs: Set<String> = ["mtp", "draft", "eagle", "eagle3", "dflash", "speculative", "medusa", "lora", "adapter", "adapters", "projector", "mmproj", "vocab", "tokenizer"]
        if parts.dropLast().contains(where: { auxDirs.contains($0) }) { return true }
        let base = parts.last ?? lo
        if base == "imatrix.gguf" || base.hasSuffix(".imatrix.gguf") { return true }
        let stem = base.hasSuffix(".gguf") ? String(base.dropLast(5)) : base
        if stem.hasPrefix("mmproj") || stem.hasPrefix("ggml-vocab") || stem.hasPrefix("vocab-") || stem.hasPrefix("vocab_") || stem.hasPrefix("tokenizer-") || stem.hasPrefix("tokenizer_") { return true }
        let tokens = stem.split { $0 == "-" || $0 == "_" || $0 == "." }.map(String.init)
        let auxTokens: Set<String> = ["mmproj", "mtp", "dflash", "draft", "eagle3", "medusa", "lora", "adapter", "projector", "speculative"]
        if tokens.contains(where: { auxTokens.contains($0) }) { return true }
        if stem.contains("eagle-head") || stem.contains("eagle_head") { return true }
        return false
    }

    private static func hasGGUFSiblingsWithoutSizes(in json: [String: Any]) -> Bool {
        guard let siblings = json["siblings"] as? [[String: Any]] else { return false }
        var saw = false
        for e in siblings {
            guard let n = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            let lo = n.lowercased()
            guard lo.hasSuffix(".gguf"), !isAuxiliaryGGUFPath(lo) else { continue }
            saw = true
            if extractSiblingByteSize(e) != nil { return false }
        }
        return saw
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

    static func extractWeightsGBByQuant(from json: [String: Any]) -> [QuantizationPreset: Double]? {
        if let siblings = json["siblings"] as? [[String: Any]], let w = extractGGUFWeights(from: siblings) { return w }
        if let st = json["safetensors"] as? [String: Any], let p = numericDouble(st["total"]), p > 0 {
            let q8 = roundTenth((p * 8.5 / 8.0) / bytesPerGiB), q6 = roundTenth((p * 6.6 / 8.0) / bytesPerGiB), q4 = roundTenth((p * 4.85 / 8.0) / bytesPerGiB)
            return (q8 > 0 && q6 > 0 && q4 > 0) ? [.q8_0: q8, .q6_K: q6, .q4_K_M: q4] : nil
        }
        return nil
    }

    private struct PreparedGGUFFile { let pathLower: String; let pathUpper: String; let stem: String; let stemUpper: String; let size: Int64 }

    static func extractGGUFWeights(from entries: [[String: Any]]) -> [QuantizationPreset: Double]? {
        var files: [PreparedGGUFFile] = []; files.reserveCapacity(entries.count)
        for e in entries {
            if let t = e["type"] as? String, t != "file" { continue }
            guard let name = (e["rfilename"] as? String) ?? (e["path"] as? String) else { continue }
            let lo = name.lowercased()
            guard lo.hasSuffix(".gguf"), !isAuxiliaryGGUFPath(lo), let sz = extractSiblingByteSize(e), sz > 0 else { continue }
            let stem = ggufShardStem(name)
            files.append(PreparedGGUFFile(pathLower: lo, pathUpper: name.uppercased(), stem: stem, stemUpper: stem.uppercased(), size: sz))
        }
        guard !files.isEmpty else { return nil }
        var result: [QuantizationPreset: Double] = [:]
        for preset in QuantizationPreset.concretePresets {
            let tok = preset.rawValue.uppercased()
            let exact = files.filter { matchesExactGGUFSuffix($0.stemUpper, token: tok) }
            let cands = exact.isEmpty ? files.filter { matchesQuantToken($0.pathUpper, token: tok) } : exact
            guard !cands.isEmpty else { continue }
            var byStem: [String: [PreparedGGUFFile]] = [:]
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
            }), let total = totalByStem[best] else { continue }
            let gib = roundTenth(Double(total) / bytesPerGiB)
            if gib > 0 { result[preset] = gib }
        }
        return result.isEmpty ? nil : result
    }

    static func ggufShardStem(_ path: String) -> String {
        guard path.lowercased().hasSuffix(".gguf"), path.count > 5 else { return path }
        let noExt = String(path.dropLast(5))
        if noExt.utf8.count > 15 {
            let s = Array(noExt.utf8.suffix(15))
            if s[0] == 0x2D && (1...5).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 })
                && s[6] == 0x2D && (s[7] == 0x6F || s[7] == 0x4F) && (s[8] == 0x66 || s[8] == 0x46) && s[9] == 0x2D
                && (10...14).allSatisfy({ s[$0] >= 0x30 && s[$0] <= 0x39 }) { return String(noExt.dropLast(15)) }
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

    static func estimateKVCacheGB(from config: [String: Any]?, contextTokens: Double = defaultContextLengthTokens, bytesPerElement: Double = q8_0KVBytesPerElement) -> Double? {
        extractKVDimensions(from: config).flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: contextTokens, bytesPerElement: bytesPerElement) }
    }

    static func estimateKVCacheGBFromGGUFMetadata(_ gguf: [String: Any]?, contextTokens: Double = defaultContextLengthTokens, bytesPerElement: Double = q8_0KVBytesPerElement) -> Double? {
        extractKVDimensionsFromGGUFMetadata(gguf).flatMap { computeKVCacheGiB(dimensions: $0, contextTokens: contextTokens, bytesPerElement: bytesPerElement) }
    }

    fileprivate struct KVDimensions: Sendable { let layers: Double; let kvWidthTimesTwo: Double; let maxContext: Double? }

    private static func extractKVDimensions(from config: [String: Any]?) -> KVDimensions? {
        guard let config else { return nil }
        let tc = (config["text_config"] as? [String: Any]) ?? config
        guard let layers = numericDouble(tc["num_hidden_layers"] ?? tc["n_layer"]), layers > 0,
              let hidden = numericDouble(tc["hidden_size"] ?? tc["n_embd"]), hidden > 0 else { return nil }
        let kvW: Double
        if let kvh = numericDouble(tc["num_key_value_heads"] ?? tc["n_head_kv"]), kvh > 0 {
            if let hd = numericDouble(tc["head_dim"]), hd > 0 { kvW = kvh * hd }
            else if let ah = numericDouble(tc["num_attention_heads"] ?? tc["n_head"]), ah > 0 { kvW = kvh * (hidden / ah) }
            else { return nil }
        } else if let ah = numericDouble(tc["num_attention_heads"] ?? tc["n_head"]), ah > 0 {
            kvW = (numericDouble(tc["head_dim"]).flatMap { $0 > 0 ? ah * $0 : nil }) ?? hidden
        } else { return nil }
        let maxPos = numericDouble(tc["max_position_embeddings"] ?? tc["n_positions"] ?? tc["seq_length"]).flatMap { $0 > 0 ? $0 : nil }
        return KVDimensions(layers: layers, kvWidthTimesTwo: 2.0 * kvW, maxContext: maxPos)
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
        let hidden = lookup(["embedding_length", "hidden_size"]), ah = lookup(["attention.head_count", "num_attention_heads"])
        let kvh = lookup(["attention.head_count_kv", "num_key_value_heads"]), kl = lookup(["attention.key_length", "head_dim"])
        let vl = lookup(["attention.value_length"]) ?? kl
        let kvW2: Double
        if let kv = kvh, kv > 0 {
            if let k = kl, k > 0, let v = vl, v > 0 { kvW2 = kv * (k + v) }
            else if let h = hidden, h > 0, let a = ah, a > 0 { kvW2 = 2.0 * kv * (h / a) }
            else { return nil }
        } else if let a = ah, a > 0 {
            if let k = kl, k > 0, let v = vl, v > 0 { kvW2 = a * (k + v) }
            else if let h = hidden, h > 0 { kvW2 = 2.0 * h }
            else { return nil }
        } else { return nil }
        return KVDimensions(layers: layers, kvWidthTimesTwo: kvW2, maxContext: lookup(["context_length", "max_position_embeddings"]).flatMap { $0 > 0 ? $0 : nil })
    }

    private static func computeKVCacheGiB(dimensions d: KVDimensions, contextTokens: Double, bytesPerElement: Double) -> Double? {
        let ctx = d.maxContext.map { min($0, contextTokens) } ?? contextTokens
        guard d.layers.isFinite, d.kvWidthTimesTwo.isFinite, ctx.isFinite, bytesPerElement.isFinite, d.layers > 0, d.kvWidthTimesTwo > 0, ctx > 0, bytesPerElement > 0 else { return nil }
        let total = d.layers * d.kvWidthTimesTwo * bytesPerElement * ctx
        guard total.isFinite, total > 0 else { return nil }
        let gib = roundTenth(total / bytesPerGiB)
        return gib > 0 ? gib : nil
    }

    private static func numericDouble(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { let d = n.doubleValue; return d.isFinite ? d : nil }
        if let s = v as? String, let d = Double(s), d.isFinite { return d }
        return nil
    }
    private static func numericInt64(_ v: Any?) -> Int64? { (v as? NSNumber)?.int64Value ?? (v as? String).flatMap(Int64.init) }
    private static func numericInt(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap(Int.init) }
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

private struct MetadataCacheKey: Hashable, Sendable { let repoID: String; let tokenFingerprint: String }
private struct SearchCacheKey: Hashable, Sendable { let normalizedQuery: String; let limit: Int; let tokenFingerprint: String }
private struct CachedMetadataEntry: Sendable { var metadata: ComputeHFModelMetadata; var etag: String?; var expiresAt: ContinuousClock.Instant }
private struct CachedSearchEntry: Sendable { var results: [HuggingFaceCatalogClient.HFModelSearchResult]; var expiresAt: ContinuousClock.Instant }
private struct FetchPipelineOutcome: Sendable { let metadata: ComputeHFModelMetadata; let etag: String?; let shouldCache: Bool }

private actor CatalogCacheActor {
    private let metadataTTL: Duration
    private let searchTTL: Duration
    private var metadataLRU: BoundedLRU<MetadataCacheKey, CachedMetadataEntry>
    private var inFlightMetadata: [MetadataCacheKey: Task<FetchPipelineOutcome, Never>] = [:]
    private var kvDimsLRU: BoundedLRU<String, HuggingFaceCatalogClient.KVDimensions>
    private var searchLRU: BoundedLRU<SearchCacheKey, CachedSearchEntry>
    private var inFlightSearch: [SearchCacheKey: Task<[HuggingFaceCatalogClient.HFModelSearchResult], any Error>] = [:]
    private var gen: UInt64 = 1

    init(maxEntries: Int, metadataTTL: TimeInterval, searchTTL: TimeInterval) {
        self.metadataTTL = .milliseconds(Int((metadataTTL * 1000.0).rounded()))
        self.searchTTL = .milliseconds(Int((searchTTL * 1000.0).rounded()))
        self.metadataLRU = BoundedLRU(maxEntries: maxEntries)
        self.kvDimsLRU = BoundedLRU(maxEntries: maxEntries)
        self.searchLRU = BoundedLRU(maxEntries: maxEntries)
    }

    func currentGeneration() -> UInt64 { gen }
    func clearAll() { gen &+= 1; metadataLRU.removeAll(); inFlightMetadata.removeAll(); kvDimsLRU.removeAll(); searchLRU.removeAll(); inFlightSearch.removeAll() }

    func freshMetadata(for key: MetadataCacheKey) -> ComputeHFModelMetadata? {
        guard let e = metadataLRU.peek(key), ContinuousClock.now < e.expiresAt else { return nil }
        return metadataLRU.get(key)?.metadata
    }

    func coalesceMetadataFetch(for key: MetadataCacheKey, work: @escaping @Sendable (CachedMetadataEntry?) async -> FetchPipelineOutcome) async -> ComputeHFModelMetadata {
        if let fresh = freshMetadata(for: key) { return fresh }
        if let existing = inFlightMetadata[key] { return (await existing.value).metadata }
        let stale = metadataLRU.peek(key)
        let task = Task { await work(stale) }
        inFlightMetadata[key] = task
        let out = await task.value
        if inFlightMetadata[key] == task {
            inFlightMetadata.removeValue(forKey: key)
            if out.shouldCache { metadataLRU.set(CachedMetadataEntry(metadata: out.metadata, etag: out.etag, expiresAt: ContinuousClock.now.advanced(by: metadataTTL)), for: key) }
        }
        return out.metadata
    }

    func cachedKVDimensions(for lowerRepoID: String) -> HuggingFaceCatalogClient.KVDimensions? { kvDimsLRU.get(lowerRepoID) }
    func storeKVDimensions(_ dims: HuggingFaceCatalogClient.KVDimensions, for lowerRepoID: String, expectedGeneration: UInt64) {
        if expectedGeneration == gen { kvDimsLRU.set(dims, for: lowerRepoID) }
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
}
