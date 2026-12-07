public import Foundation
public import HimalayaCore
import os

/// Proxy-enforced Hugging Face model catalog client built exclusively on `ProxyAwareHTTPClient`
/// (`allowFailover = false`, `waitsForConnectivity = false`, zero raw `Network.NWParameters` TLS).
///
/// Never guesses or fabricates VRAM figures: whenever network calls fail or required fields
/// (`weightsGBByQuant` / `config.json` KV parameters) are missing, explicitly degrades to
/// unknown metadata (`weightsGBByQuant: nil, kvCacheGB: nil`).
public struct HuggingFaceCatalogClient: Sendable {
    public typealias HTTPTransport = @Sendable (
        URLRequest,
        HTTPProxyRoute,
        Set<String>,
        Int64,
        TimeInterval
    ) async throws -> HTTPByteResponse

    public static let allowedHosts: Set<String> = ["huggingface.co"]
    public static let maxMetadataResponseBytes: Int64 = 4 * 1024 * 1024
    public static let defaultContextLengthTokens: Double = 8_192.0
    private static let bytesPerGiB: Double = 1_073_741_824.0
    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "HuggingFaceCatalogClient")

    private let httpTransport: HTTPTransport
    private let requestTimeout: TimeInterval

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
        requestTimeout: TimeInterval = 10.0
    ) {
        self.httpTransport = httpTransport
        self.requestTimeout = max(1.0, requestTimeout)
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

    /// Fetches Hugging Face model metadata (`isGated`, concrete quantization weights, and KV cache estimate).
    /// On network failure, HTTP errors, or incomplete fields, explicitly degrades to unknown metadata
    /// (`weightsGBByQuant: nil, kvCacheGB: nil`) without guessing.
    public func fetchModelMetadata(
        repoID: String,
        proxyConfig: ProxyConfig,
        hfToken: String? = nil
    ) async -> ComputeHFModelMetadata {
        let trimmedInput = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized = Self.normalizedRepoID(trimmedInput),
              let modelAPIURL = URL(string: "https://huggingface.co/api/models/\(normalized)?blobs=true")
        else {
            return Self.unknownMetadata(repoID: trimmedInput, isGated: false)
        }

        let route = Self.makeProxyRoute(for: proxyConfig)
        let modelRequest = Self.makeRequest(url: modelAPIURL, hfToken: hfToken)

        let modelResponse: HTTPByteResponse
        do {
            modelResponse = try await httpTransport(
                modelRequest,
                route,
                Self.allowedHosts,
                Self.maxMetadataResponseBytes,
                requestTimeout
            )
        } catch {
            Self.logger.debug("HF model metadata fetch degraded to unknown: \(error.localizedDescription, privacy: .private)")
            return Self.unknownMetadata(repoID: normalized, isGated: false)
        }

        if modelResponse.statusCode == 401 || modelResponse.statusCode == 403 {
            return Self.unknownMetadata(repoID: normalized, isGated: true)
        }
        guard (200...299).contains(modelResponse.statusCode),
              let modelJSON = try? JSONSerialization.jsonObject(with: modelResponse.data) as? [String: Any]
        else {
            return Self.unknownMetadata(repoID: normalized, isGated: false)
        }

        let isGated = Self.parseGatedFlag(from: modelJSON)
        let weightsByQuant = Self.extractWeightsGBByQuant(from: modelJSON)

        var configJSON: [String: Any]? = modelJSON["config"] as? [String: Any]
        if Self.estimateKVCacheGB(from: configJSON) == nil,
           let configURL = URL(string: "https://huggingface.co/\(normalized)/raw/main/config.json")
        {
            let configRequest = Self.makeRequest(url: configURL, hfToken: hfToken)
            if let cfgResp = try? await httpTransport(
                configRequest,
                route,
                Self.allowedHosts,
                Self.maxMetadataResponseBytes,
                requestTimeout
            ),
               (200...299).contains(cfgResp.statusCode),
               let parsedConfig = try? JSONSerialization.jsonObject(with: cfgResp.data) as? [String: Any]
            {
                configJSON = parsedConfig
            }
        }

        let kvCacheGB = Self.estimateKVCacheGB(from: configJSON)

        guard let weightsByQuant, let kvCacheGB else {
            return ComputeHFModelMetadata(
                repoID: normalized,
                isGated: isGated,
                weightsGBByQuant: nil,
                kvCacheGB: nil
            )
        }

        return ComputeHFModelMetadata(
            repoID: normalized,
            isGated: isGated,
            weightsGBByQuant: weightsByQuant,
            kvCacheGB: kvCacheGB
        )
    }

    /// Verifies a stored Hugging Face access token via `/api/whoami-v2` strictly over `ProxyAwareHTTPClient`.
    public func verifyToken(
        _ token: String,
        proxyConfig: ProxyConfig
    ) async -> ComputeCheckStatus {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failed(.missing)
        }
        guard let url = URL(string: "https://huggingface.co/api/whoami-v2") else {
            return .failed(.unavailable)
        }
        let route = Self.makeProxyRoute(for: proxyConfig)
        let request = Self.makeRequest(url: url, hfToken: trimmed)

        do {
            let response = try await httpTransport(
                request,
                route,
                Self.allowedHosts,
                256 * 1024,
                requestTimeout
            )
            if (200...299).contains(response.statusCode) {
                return .passed
            }
            if response.statusCode == 401 || response.statusCode == 403 {
                return .failed(.invalid)
            }
            return .failed(.unavailable)
        } catch let urlError as URLError where urlError.code == .timedOut {
            return .failed(.timeout)
        } catch {
            return .failed(.offline)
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

    private static func makeRequest(url: URL, hfToken: String?) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Himalaya/Compute", forHTTPHeaderField: "User-Agent")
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

    /// Extracts concrete per-quantization GiB weights strictly from reported GGUF sibling file sizes
    /// or explicit `safetensors.total` parameter counts. Returns `nil` unless ALL three concrete
    /// quantization presets (`Q8_0`, `Q6_K`, `Q4_K_M`) can be determined from real metadata.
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

    private static func extractGGUFWeights(from siblings: [[String: Any]]) -> [QuantizationPreset: Double]? {
        var bytesByPreset: [QuantizationPreset: Int64] = [:]

        for entry in siblings {
            guard let filename = entry["rfilename"] as? String,
                  filename.lowercased().hasSuffix(".gguf")
            else {
                continue
            }
            guard let sizeBytes = extractSiblingByteSize(entry), sizeBytes > 0 else {
                continue
            }
            let upper = filename.uppercased()
            if matchesQuantToken(upper, token: "Q8_0") {
                bytesByPreset[.q8_0, default: 0] += sizeBytes
            } else if matchesQuantToken(upper, token: "Q6_K") {
                bytesByPreset[.q6_K, default: 0] += sizeBytes
            } else if matchesQuantToken(upper, token: "Q4_K_M") {
                bytesByPreset[.q4_K_M, default: 0] += sizeBytes
            }
        }

        guard QuantizationPreset.concretePresets.allSatisfy({ (bytesByPreset[$0] ?? 0) > 0 }) else {
            return nil
        }

        var result: [QuantizationPreset: Double] = [:]
        for preset in QuantizationPreset.concretePresets {
            let bytes = Double(bytesByPreset[preset] ?? 0)
            let gib = roundTenth(bytes / bytesPerGiB)
            guard gib > 0 else { return nil }
            result[preset] = gib
        }
        return result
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
        if let direct = numericInt64(entry["size"]), direct > 0 {
            return direct
        }
        if let lfs = entry["lfs"] as? [String: Any],
           let lfsSize = numericInt64(lfs["size"]), lfsSize > 0
        {
            return lfsSize
        }
        return nil
    }

    /// Computes fp16 KV cache GiB strictly from explicit `config.json` transformer dimensions:
    /// `2 * num_hidden_layers * num_key_value_heads * head_dim * 2 bytes * context_tokens`.
    /// Returns `nil` if dimensions are absent (never guesses).
    static func estimateKVCacheGB(
        from config: [String: Any]?,
        contextTokens: Double = defaultContextLengthTokens
    ) -> Double? {
        guard let config else { return nil }

        let textConfig = (config["text_config"] as? [String: Any]) ?? config
        guard let layers = numericDouble(textConfig["num_hidden_layers"]), layers > 0,
              let hiddenSize = numericDouble(textConfig["hidden_size"]), hiddenSize > 0
        else {
            return nil
        }

        let kvWidth: Double
        if let kvHeads = numericDouble(textConfig["num_key_value_heads"]), kvHeads > 0 {
            if let explicitHeadDim = numericDouble(textConfig["head_dim"]), explicitHeadDim > 0 {
                kvWidth = kvHeads * explicitHeadDim
            } else if let attnHeads = numericDouble(textConfig["num_attention_heads"]), attnHeads > 0 {
                kvWidth = kvHeads * (hiddenSize / attnHeads)
            } else {
                return nil
            }
        } else if let attnHeads = numericDouble(textConfig["num_attention_heads"]), attnHeads > 0 {
            kvWidth = hiddenSize
        } else {
            return nil
        }

        let effectiveContext: Double
        if let maxPos = numericDouble(textConfig["max_position_embeddings"]), maxPos > 0 {
            effectiveContext = min(maxPos, contextTokens)
        } else {
            effectiveContext = contextTokens
        }

        // 2 (K and V) * layers * kvWidth * 2 bytes (FP16) * context length
        let totalBytes = 2.0 * layers * kvWidth * 2.0 * effectiveContext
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

    private static func roundTenth(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }
}
