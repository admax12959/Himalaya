import Darwin
import Foundation
import os
import Testing
import HimalayaCore
@testable import HimalayaInfra

@Suite("HuggingFaceCatalogClient, ComputeSecretStore, ColabHistoryRedactor & AppSupportPaths Hardening")
struct HuggingFaceCatalogAndSecretStoreTests {

    private func makeTempDir(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-hf-sec-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 1. Real GGUF Repositories Without config.json (Base Model, Inline GGUF, Single Quant, Oversized)

    @Test("Real GGUF repos without own config.json resolve KV via base_model or gguf metadata, deduplicate shard stems, and preserve single-quant weights")
    func realGGUFRepositoryResolutionAndPartialPreservation() async throws {
        let proxy = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7897)

        // Case A: Real HF Hub GGUF repo with non-sized siblings + cardData.base_model + Q6_K/Q6_K_L + imatrix duplicate
        let requestedPathsA = OSAllocatedUnfairLock<[String]>(initialState: [])
        let clientA = HuggingFaceCatalogClient(
            httpTransport: { req, route, hosts, _, _ in
                #expect(route == .appProxy(proxy, transport: .socks5))
                #expect(hosts == ["huggingface.co"])
                let urlStr = req.url?.absoluteString ?? ""
                requestedPathsA.withLock { $0.append(urlStr) }

                if urlStr == "https://huggingface.co/api/models/bartowski/Qwen3-32B-GGUF?blobs=true" {
                    let body = """
                    {
                      "gated": false,
                      "cardData": { "base_model": ["Qwen/Qwen3-32B"] },
                      "siblings": [
                        {"rfilename": ".gitattributes", "size": 512},
                        {"rfilename": "README.md", "size": 1024},
                        {"rfilename": "Qwen3-32B-Q8_0.gguf", "lfs": {"size": 37580963840}},
                        {"rfilename": "Qwen3-32B-Q6_K.gguf", "lfs": {"size": 28991029248}},
                        {"rfilename": "Qwen3-32B-Q6_K_L.gguf", "lfs": {"size": 30064771072}},
                        {"rfilename": "Qwen3-32B-Q4_K_M-00001-of-00002.gguf", "lfs": {"size": 10737418240}},
                        {"rfilename": "Qwen3-32B-Q4_K_M-00002-of-00002.gguf", "lfs": {"size": 11811160064}},
                        {"rfilename": "alt/Qwen3-32B-Q4_K_M-00001-of-00003.gguf", "lfs": {"size": 9663676416}},
                        {"rfilename": "alt/Qwen3-32B-Q4_K_M-00002-of-00003.gguf", "lfs": {"size": 9663676416}},
                        {"rfilename": "alt/Qwen3-32B-Q4_K_M-00003-of-00003.gguf", "lfs": {"size": 9663676416}}
                      ]
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: "\"etag-a1\"", data: Data(body.utf8))
                }
                if urlStr == "https://huggingface.co/Qwen/Qwen3-32B/raw/main/config.json" {
                    let cfg = """
                    {
                      "num_hidden_layers": 64,
                      "hidden_size": 5120,
                      "num_attention_heads": 64,
                      "num_key_value_heads": 8,
                      "head_dim": 128,
                      "max_position_embeddings": 131072
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(cfg.utf8))
                }
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            }
        )

        let metaA = await clientA.fetchModelMetadata(repoID: "bartowski/Qwen3-32B-GGUF", proxyConfig: proxy)
        #expect(metaA.isGated == false)
        #expect(metaA.weightsGBByQuant?[.q8_0] == 35.0)
        // Must pick exact Q6_K (27.0 GiB) and NOT add Q6_K_L (28.0 GiB)!
        #expect(metaA.weightsGBByQuant?[.q6_K] == 27.0)
        // Must pick 2-shard stem (10 + 11 = 21.0 GiB) and NOT sum the 3-shard `alt/` duplicate (27 GiB)!
        #expect(metaA.weightsGBByQuant?[.q4_K_M] == 21.0)
        // Q8_0 KV at 65536 ctx (since minWeight 21.0 >= 20 GiB): 2 * 64 * (8*128) * 1.0625 * 65536 / GiB = 8.5 GiB
        #expect(metaA.kvCacheGB == 8.5)
        #expect(metaA.hasGGUFFiles == true)
        #expect(metaA.maxContextTokens == 131_072)
        #expect((metaA.kvBytesPerToken ?? 0) > 130_000)
        let urlsA = requestedPathsA.withLock { $0 }
        #expect(urlsA.count == 2, "First-hop ?blobs=true should resolve weights + base config in 2 total requests")
        #expect(!urlsA.contains("https://huggingface.co/bartowski/Qwen3-32B-GGUF/raw/main/config.json"),
                "Must never fire guaranteed-404 own config.json request on GGUF repo")

        // Case B: Inline `gguf` header metadata resolves KV cache in 1 request without any config.json hop
        let callCountB = OSAllocatedUnfairLock<Int>(initialState: 0)
        let clientB = HuggingFaceCatalogClient(
            httpTransport: { req, _, _, _, _ in
                callCountB.withLock { $0 += 1 }
                #expect(req.url?.absoluteString == "https://huggingface.co/api/models/unsloth/Qwen2.5-7B-GGUF?blobs=true")
                let body = """
                {
                  "gated": false,
                  "gguf": {
                    "architecture": "qwen2",
                    "context_length": 32768,
                    "qwen2.block_count": 28,
                    "qwen2.embedding_length": 3584,
                    "qwen2.attention.head_count": 28,
                    "qwen2.attention.head_count_kv": 4
                  },
                  "siblings": [
                    {"rfilename": "README.md", "size": 512},
                    {"rfilename": "Qwen2.5-7B-Q4_K_M.gguf", "size": 4831838208}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
        )
        let metaB = await clientB.fetchModelMetadata(repoID: "unsloth/Qwen2.5-7B-GGUF", proxyConfig: proxy)
        #expect(callCountB.withLock { $0 } == 1)
        #expect(metaB.weightsGBByQuant == [.q4_K_M: 4.5])
        #expect(metaB.kvCacheGB == 0.9)

        // Case C: Single-quantization GGUF repo with NO config.json and NO KV dims -> MUST preserve weightsGBByQuant!
        let clientC = HuggingFaceCatalogClient(
            httpTransport: { req, _, _, _, _ in
                let urlStr = req.url?.absoluteString ?? ""
                if urlStr == "https://huggingface.co/api/models/community/Custom-Single-Q4-GGUF?blobs=true" {
                    let body = """
                    {
                      "gated": false,
                      "siblings": [
                        {"rfilename": "README.md", "size": 200},
                        {"rfilename": "custom-model-Q4_K_M.gguf", "size": 8589934592}
                      ]
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
                }
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            }
        )
        let metaC = await clientC.fetchModelMetadata(repoID: "community/Custom-Single-Q4-GGUF", proxyConfig: proxy)
        #expect(metaC.weightsGBByQuant == [.q4_K_M: 8.0], "Single-quant weights must not be discarded when kvCacheGB is nil")
        #expect(metaC.kvCacheGB == nil)
        #expect(metaC.hasGGUFFiles == true)

        // Case D: Oversized >4 MiB repo hits responseTooLarge on ?blobs=true and falls back to compact metadata + /tree/{sha}?recursive=true
        let recordedURLsD = OSAllocatedUnfairLock<[String]>(initialState: [])
        let clientD = HuggingFaceCatalogClient(
            httpTransport: { req, _, _, _, _ in
                let urlStr = req.url?.absoluteString ?? ""
                recordedURLsD.withLock { $0.append(urlStr) }
                if urlStr == "https://huggingface.co/api/models/giant/Monorepo-GGUF?blobs=true" {
                    throw HTTPClientError.responseTooLarge(limit: HuggingFaceCatalogClient.maxMetadataResponseBytes)
                }
                if urlStr == "https://huggingface.co/api/models/giant/Monorepo-GGUF" {
                    var siblings: [[String: Any]] = [["rfilename": "README.md"], ["rfilename": "Model-Q8_0.gguf"]]
                    for idx in 0..<410 {
                        siblings.append(["rfilename": "sub/extra-\(idx).bin"])
                    }
                    let data = try JSONSerialization.data(withJSONObject: ["gated": false, "sha": "abc123def456", "siblings": siblings])
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: data)
                }
                if urlStr == "https://huggingface.co/api/models/giant/Monorepo-GGUF/tree/abc123def456?recursive=true" {
                    let tree: [[String: Any]] = [
                        ["type": "file", "path": "Q8_0/Model-Q8_0.gguf", "lfs": ["size": 10_737_418_240]]
                    ]
                    let data = try JSONSerialization.data(withJSONObject: tree)
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: data)
                }
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            }
        )
        let metaD = await clientD.fetchModelMetadata(repoID: "giant/Monorepo-GGUF", proxyConfig: proxy)
        #expect(recordedURLsD.withLock { $0 }.contains("https://huggingface.co/api/models/giant/Monorepo-GGUF/tree/abc123def456?recursive=true"))
        #expect(metaD.weightsGBByQuant == [.q8_0: 10.0])
        #expect(metaD.hasGGUFFiles == true)
    }

    // MARK: - 2. 100x LRU Cache, ETag 304 Revalidation, Singleflight Coalescing & clearCache()

    @Test("HuggingFaceCatalogClient coalesces concurrent requests, hits LRU cache, revalidates via ETag 304, and supports clearCache")
    func cacheHitETagRevalidationAndSingleflight() async throws {
        let proxy = ProxyConfig(routingMode: .direct)
        let networkCalls = OSAllocatedUnfairLock<[String]>(initialState: [])
        let (call3EnteredStream, call3EnteredCont) = AsyncStream<Void>.makeStream()
        let (call3ReleaseStream, call3ReleaseCont) = AsyncStream<Void>.makeStream()

        let client = HuggingFaceCatalogClient(
            httpTransport: { req, _, _, _, _ in
                let ifNoneMatch = req.value(forHTTPHeaderField: "If-None-Match")
                let urlStr = req.url?.absoluteString ?? ""
                let callNumber = networkCalls.withLock { calls -> Int in
                    calls.append("\(urlStr)|\(ifNoneMatch ?? "-")")
                    return calls.count
                }
                if callNumber == 1 {
                    // Hold briefly so all 8 concurrent callers deterministically coalesce even on 3-vCPU CI.
                    try? await Task.sleep(for: .milliseconds(120))
                } else if callNumber == 3 {
                    // Deterministic barrier for testing clearCache() while request #3 is mid-flight.
                    call3EnteredCont.yield(())
                    for await _ in call3ReleaseStream {
                        break
                    }
                }
                if ifNoneMatch == "\"v1-etag\"" {
                    return HTTPByteResponse(statusCode: 304, etag: "\"v1-etag\"", data: Data())
                }
                let body = """
                {
                  "gated": false,
                  "siblings": [
                    {"rfilename": "README.md", "size": 100},
                    {"rfilename": "m-Q4_K_M.gguf", "size": 5368709120}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: "\"v1-etag\"", data: Data(body.utf8))
            },
            maxCacheEntries: 4,
            metadataCacheTTL: 0.45
        )

        // 1. 8 concurrent calls for the same (repoID, token) -> coalesced into 1 single HTTP request!
        let concurrentResults = await withTaskGroup(of: ComputeHFModelMetadata.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await client.fetchModelMetadata(repoID: "Qwen/Qwen2.5-7B-GGUF", proxyConfig: proxy, hfToken: "hf_tok1")
                }
            }
            var out: [ComputeHFModelMetadata] = []
            for await item in group { out.append(item) }
            return out
        }
        #expect(concurrentResults.count == 8)
        #expect(concurrentResults.allSatisfy { $0.weightsGBByQuant?[.q4_K_M] == 5.0 })
        #expect(networkCalls.withLock { $0.count } == 1, "Singleflight must coalesce 8 concurrent lookups into 1 request")

        // 2. Immediate repeat within TTL -> 0 new network calls!
        let cachedHit = await client.fetchModelMetadata(repoID: "Qwen/Qwen2.5-7B-GGUF", proxyConfig: proxy, hfToken: "hf_tok1")
        #expect(cachedHit.weightsGBByQuant?[.q4_K_M] == 5.0)
        #expect(networkCalls.withLock { $0.count } == 1)

        // 3. Wait for TTL expiry -> sends If-None-Match: "v1-etag" and revalidates on 304!
        try await Task.sleep(for: .milliseconds(550))
        let revalidated = await client.fetchModelMetadata(repoID: "Qwen/Qwen2.5-7B-GGUF", proxyConfig: proxy, hfToken: "hf_tok1")
        #expect(revalidated.weightsGBByQuant?[.q4_K_M] == 5.0)
        let callsAfter304 = networkCalls.withLock { $0 }
        #expect(callsAfter304.count == 2)
        #expect(callsAfter304[1].hasSuffix("|\"v1-etag\""))

        // 4. clearCache() drops cached entry so next fetch performs a clean unconditional GET,
        //    AND an in-flight request started BEFORE clearCache() never writes stale data back after clearCache()!
        await client.clearCache()
        async let inFlightBeforeClear = client.fetchModelMetadata(
            repoID: "Qwen/Qwen2.5-7B-GGUF",
            proxyConfig: proxy,
            hfToken: "hf_tok1"
        )
        for await _ in call3EnteredStream {
            break
        }
        await client.clearCache()
        call3ReleaseCont.yield(())
        call3ReleaseCont.finish()
        _ = await inFlightBeforeClear

        // Because clearCache() ran while inFlightBeforeClear was mid-flight, the next call must NOT hit stale cache!
        _ = await client.fetchModelMetadata(repoID: "Qwen/Qwen2.5-7B-GGUF", proxyConfig: proxy, hfToken: "hf_tok1")
        let callsAfterClear = networkCalls.withLock { $0 }
        #expect(callsAfterClear.count == 4)
        #expect(callsAfterClear[3].hasSuffix("|-"))
    }

    // MARK: - 3. Live GGUF Model Search (`searchGGUFModels`) & Invalid Token 401 Anonymous Fallback

    @Test("searchGGUFModels queries proxy-enforced GGUF catalog endpoint with short-TTL caching and 401 anonymous fallback")
    func searchGGUFModelsAndAnonymousTokenFallback() async throws {
        let proxy = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
        let searchRequests = OSAllocatedUnfairLock<[(url: String, auth: String?, route: HTTPProxyRoute)]>(initialState: [])

        let client = HuggingFaceCatalogClient(
            httpTransport: { req, route, hosts, _, _ in
                #expect(hosts == ["huggingface.co"])
                let urlStr = req.url?.absoluteString ?? ""
                let auth = req.value(forHTTPHeaderField: "Authorization")
                searchRequests.withLock { $0.append((urlStr, auth, route)) }

                // Simulate expired HF token triggering HTTP 401 on public endpoints; anonymous succeeds!
                if auth == "Bearer hf_expired_bad" {
                    return HTTPByteResponse(statusCode: 401, etag: nil, data: Data(#"{"error":"Invalid token"}"#.utf8))
                }

                if urlStr.contains("search=") {
                    let payload = """
                    [
                      {"id": "bartowski/Qwen3-32B-GGUF", "downloads": 128500, "likes": 340, "gated": false},
                      {"id": "Qwen/Qwen3-32B-GGUF", "downloads": 95400, "likes": 510, "gated": "auto"},
                      {"id": "../invalid/traversal", "downloads": 999999, "likes": 1, "gated": false},
                      {"id": "bartowski/qwen3-32b-gguf", "downloads": 10, "likes": 1, "gated": false}
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                if urlStr == "https://huggingface.co/api/models/Qwen/Public-Model-GGUF?blobs=true" {
                    let body = """
                    {
                      "gated": false,
                      "siblings": [
                        {"rfilename": "README.md", "size": 64},
                        {"rfilename": "pub-Q8_0.gguf", "size": 10737418240}
                      ]
                    }
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
                }

                // Private repo returns 401 even anonymously
                return HTTPByteResponse(statusCode: 401, etag: nil, data: Data())
            },
            defaultProxyConfigProvider: { proxy }
        )

        // Empty query returns [] with zero network requests
        let empty = try await client.searchGGUFModels(query: "   ", hfToken: nil, limit: 8)
        #expect(empty.isEmpty)
        #expect(searchRequests.withLock { $0.isEmpty })

        // Search with expired token falls back anonymously and parses ranked, deduplicated results
        let found = try await client.searchGGUFModels(query: "qwen3 32b", hfToken: "hf_expired_bad", limit: 5)
        #expect(found.count == 2)
        #expect(found[0] == HFModelSearchResult(repoID: "bartowski/Qwen3-32B-GGUF", downloads: 128_500, likes: 340, isGated: false))
        #expect(found[1] == HFModelSearchResult(repoID: "Qwen/Qwen3-32B-GGUF", downloads: 95_400, likes: 510, isGated: true))

        let recordedAfterFirst = searchRequests.withLock { $0 }
        #expect(recordedAfterFirst.count == 2, "Expected 401 bearer attempt followed by anonymous fallback")
        #expect(recordedAfterFirst[0].route == .appProxy(proxy, transport: .socks5))
        #expect(recordedAfterFirst[0].url.contains("filter=gguf"))
        #expect(recordedAfterFirst[0].url.contains("sort=downloads"))
        #expect(recordedAfterFirst[0].url.contains("direction=-1"))
        #expect(recordedAfterFirst[0].url.contains("limit=5"))

        // Second search for same query hits short-TTL cache (zero new HTTP calls)
        let cachedSearch = try await client.searchGGUFModels(query: "QWEN3 32B", hfToken: "hf_expired_bad", limit: 5)
        #expect(cachedSearch == found)
        #expect(searchRequests.withLock { $0.count } == 2)

        // Metadata lookup on public repo with expired token MUST NOT mislabel isGated = true!
        let publicMeta = await client.fetchModelMetadata(
            repoID: "Qwen/Public-Model-GGUF",
            proxyConfig: proxy,
            hfToken: "hf_expired_bad"
        )
        #expect(publicMeta.isGated == false)
        #expect(publicMeta.weightsGBByQuant == [.q8_0: 10.0])

        // Truly private repo returning 401 anonymously IS marked isGated = true
        let privateMeta = await client.fetchModelMetadata(
            repoID: "secret/Private-Model-GGUF",
            proxyConfig: proxy,
            hfToken: "hf_expired_bad"
        )
        #expect(privateMeta.isGated == true)
        #expect(privateMeta.weightsGBByQuant == nil)
    }

    // MARK: - 4. `verifyToken` Error Unwrapping (`HTTPClientError`, Timeout `-1001`, Cancellation, HTTP 429)

    @Test("verifyToken accurately classifies ProxyAwareHTTPClient wrapped timeouts (-1001), cancellation, invalid proxy, and HTTP 429")
    func verifyTokenAccurateClassificationAnd429Handling() async throws {
        let proxy = ProxyConfig(routingMode: .direct)

        // 1. Wrapped URLError(-1001) inside HTTPClientError.networkFailed -> .failed(.timeout) (NOT .offline!)
        let timeoutClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.networkFailed("URLError(-1001): The request timed out.")
            }
        )
        #expect(await timeoutClient.verifyToken("hf_tok", proxyConfig: proxy) == .failed(.timeout))

        // 2. Invalid proxy configuration -> .failed(.unavailable) (NOT .offline!)
        let badProxyClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.invalidProxyConfiguration("SOCKS5 port 0 invalid")
            }
        )
        #expect(await badProxyClient.verifyToken("hf_tok", proxyConfig: proxy) == .failed(.unavailable))

        // 3. CancellationError & wrapped URLError(-999) -> .unchecked (NOT .offline!)
        let cancelClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw CancellationError()
            }
        )
        #expect(await cancelClient.verifyToken("hf_tok", proxyConfig: proxy) == .unchecked)

        let cancelWrappedClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.networkFailed("URLError(-999): cancelled")
            }
        )
        #expect(await cancelWrappedClient.verifyToken("hf_tok", proxyConfig: proxy) == .unchecked)

        // 4. Genuine offline error -> .failed(.offline)
        let offlineClient = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                throw HTTPClientError.networkFailed("URLError(-1009): The Internet connection appears to be offline.")
            }
        )
        #expect(await offlineClient.verifyToken("hf_tok", proxyConfig: proxy) == .failed(.offline))

        // 5. Transient HTTP 429 with short Retry-After -> retries once and succeeds (.passed)!
        let attempts429 = OSAllocatedUnfairLock<Int>(initialState: 0)
        let transient429Client = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                let current = attempts429.withLock { val -> Int in
                    val += 1
                    return val
                }
                if current == 1 {
                    return HTTPByteResponse(statusCode: 429, etag: nil, data: Data(), retryAfterSeconds: 0.02)
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"name":"ok"}"#.utf8))
            }
        )
        #expect(await transient429Client.verifyToken("hf_tok", proxyConfig: proxy) == .passed)
        #expect(attempts429.withLock { $0 } == 2)

        // 6. Persistent HTTP 429 with long Retry-After -> returns .failed(.unavailable) promptly (never .invalid/.offline)
        let persistent429Client = HuggingFaceCatalogClient(
            httpTransport: { _, _, _, _, _ in
                HTTPByteResponse(statusCode: 429, etag: nil, data: Data(), retryAfterSeconds: 60.0)
            }
        )
        #expect(await persistent429Client.verifyToken("hf_tok", proxyConfig: proxy) == .failed(.unavailable))
    }

    // MARK: - 5. ComputeSecretStore Fail-Closed Corruption/Schema Guard & Snapshot Cache

    @Test("HuggingFaceCatalogClient.extractGGUFWeights excludes MTP/dflash/draft/eagle3/lora/vocab/mmproj sidecars without false positives and sums real model shards")
    func extractGGUFWeightsExcludesAuxiliarySidecars() {
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("MTP/dflash-Qwen4-35B-A3B-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("draft/model-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("eagle/head-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("eagle3-Qwen-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Model-Q8_0-mtp.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("lora-adapter-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("ggml-vocab-qwen.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("imatrix.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("mmproj-BF16.gguf"))
        // Anti-false-positive: legitimate Eagle models & imatrix-quantized model dirs MUST NOT be excluded
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("RWKV-v5-Eagle-7B-Q4_K_M.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Eagle-7B-Q8_0.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("imatrix/Model-Q4_K_M-imatrix.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Q8_0/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"))

        let gib: Int64 = 1_073_741_824
        let entries: [[String: Any]] = [
            ["type": "file", "path": "MTP/dflash-Qwen4-35B-A3B-Q4_K_M.gguf", "lfs": ["size": Int64(236_000_000)]],
            ["type": "file", "path": "MTP/dflash-Qwen4-35B-A3B-Q8_0.gguf", "lfs": ["size": Int64(430_000_000)]],
            ["type": "file", "path": "MTP/mtp-Qwen4-35B-A3B-Q6_K.gguf", "lfs": ["size": Int64(1_800_000_000)]],
            ["type": "file", "path": "MTP/mtp-Qwen4-35B-A3B-Q8_0.gguf", "lfs": ["size": Int64(2_007_000_000)]],
            // Even an unnamed rogue tiny 1-file Q8_0 (0.5 GiB) must NOT beat the 2-shard 56 GiB main model
            ["type": "file", "path": "TinyHead-Q8_0.gguf", "lfs": ["size": Int64(536_870_912)]],
            ["type": "file", "path": "Q8_0/Qwen4-35B-A3B-Q8_0-00001-of-00002.gguf", "lfs": ["size": 36 * gib]],
            ["type": "file", "path": "Q8_0/Qwen4-35B-A3B-Q8_0-00002-of-00002.gguf", "lfs": ["size": 20 * gib]],
            ["type": "file", "path": "UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00001-of-00002.gguf", "lfs": ["size": 27 * gib]],
            ["type": "file", "path": "UD-Q6_K/Qwen4-35B-A3B-UD-Q6_K-00002-of-00002.gguf", "lfs": ["size": 20 * gib]],
            ["type": "file", "path": "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "lfs": ["size": 22 * gib]],
            ["type": "file", "path": "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf", "lfs": ["size": 11 * gib]],
            ["type": "file", "path": "mmproj-F16.gguf", "lfs": ["size": Int64(900_000_000)]]
        ]
        let weights = HuggingFaceCatalogClient.extractGGUFWeights(from: entries)
        #expect(weights?[.q8_0] == 56.0)
        #expect(weights?[.q6_K] == 47.0)
        #expect(weights?[.q4_K_M] == 33.0)
    }

    @Test("ComputeSecretStore fails closed on corrupted JSON or future schemaVersion without erasing sibling tokens")
    func secretStoreFailClosedOnCorruptionAndUnsupportedSchema() async throws {
        let dir = try makeTempDir("secret-failclosed")
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir.appendingPathComponent("support", isDirectory: true))
        let store = ComputeSecretStore(paths: paths)

        // 1. Save HF token and verify cached reads return exact values
        try await store.setToken("hf_keepSiblingToken12345", for: .huggingFaceToken)
        #expect(try store.token(for: .huggingFaceToken) == "hf_keepSiblingToken12345")
        #expect(try await store.tokenAsync(for: .huggingFaceToken) == "hf_keepSiblingToken12345")
        #expect(try store.maskedPreview(for: .huggingFaceToken) == "hf_****2345")

        // 2. Corrupt secrets.json on disk -> setToken MUST fail closed and NOT overwrite file!
        let corruptedRaw = "{ broken_json_preserving_evidence: hf_keepSiblingToken12345"
        try AtomicFileStore.writeAtomically(Data(corruptedRaw.utf8), to: paths.computeSecretsFileURL, permissions: 0o600)

        await #expect(throws: ComputeSecretStoreError.self) {
            try await store.setToken("hf_newTokenShouldNotOverwrite", for: .huggingFaceToken)
        }
        let diskAfterCorruptAttempt = String(decoding: try AtomicFileStore.readData(at: paths.computeSecretsFileURL), as: UTF8.self)
        #expect(diskAfterCorruptAttempt == corruptedRaw, "Fail-closed store must never wipe corrupted secrets.json")

        // 3. Unsupported future schemaVersion (v2) with unknown fields -> setToken & load MUST fail closed without self-lockout overwrite!
        let futureV2JSON = """
        {
          "schemaVersion": 2,
          "huggingFaceToken": "hf_v2_token_9999",
          "futureQuantumKey": "preserve-me"
        }
        """
        try AtomicFileStore.writeAtomically(Data(futureV2JSON.utf8), to: paths.computeSecretsFileURL, permissions: 0o600)

        #expect(throws: ComputeSecretStoreError.self) {
            _ = try store.load()
        }
        await #expect(throws: ComputeSecretStoreError.self) {
            try await store.setToken("hf_attempt_on_v2", for: .huggingFaceToken)
        }
        let diskAfterV2Attempt = String(decoding: try AtomicFileStore.readData(at: paths.computeSecretsFileURL), as: UTF8.self)
        #expect(diskAfterV2Attempt == futureV2JSON, "Future schemaVersion payload must remain untouched")

        // 4. Optional Cloudflare Named Tunnel token round-trips atomically alongside huggingFaceToken in schemaVersion=1
        let withBothJSON = """
        {
          "schemaVersion": 1,
          "huggingFaceToken": "hf_preserved_7777",
          "cloudflareTunnelToken": "eyJ_cf_token_preserved_1234",
          "updatedAt": "2026-12-01T00:00:00Z"
        }
        """
        try AtomicFileStore.writeAtomically(Data(withBothJSON.utf8), to: paths.computeSecretsFileURL, permissions: 0o600)

        let loadedBoth = try store.load()
        #expect(loadedBoth.huggingFaceToken == "hf_preserved_7777")
        #expect(loadedBoth.cloudflareTunnelToken == "eyJ_cf_token_preserved_1234")
        #expect(!loadedBoth.isEmpty)
        #expect(try await store.tokenAsync(for: .huggingFaceToken) == "hf_preserved_7777")
        #expect(try await store.tokenAsync(for: .cloudflareTunnelToken) == "eyJ_cf_token_preserved_1234")

        try await store.setToken("hf_updated_8888", for: .huggingFaceToken)
        #expect(try await store.tokenAsync(for: .cloudflareTunnelToken) == "eyJ_cf_token_preserved_1234", "Updating HF token must preserve CF token")

        try await store.setToken("eyJ_cf_token_updated_9999", for: .cloudflareTunnelToken)
        #expect(try await store.tokenAsync(for: .huggingFaceToken) == "hf_updated_8888")
        #expect(try await store.tokenAsync(for: .cloudflareTunnelToken) == "eyJ_cf_token_updated_9999")

        // 5. Clearing HF token while CF token remains keeps secrets.json non-empty; clearing both removes secrets.json cleanly
        try await store.setToken(nil, for: .huggingFaceToken)
        #expect(FileManager.default.fileExists(atPath: paths.computeSecretsFileURL.path))
        let cfOnly = try store.load()
        #expect(cfOnly.huggingFaceToken == nil)
        #expect(cfOnly.cloudflareTunnelToken == "eyJ_cf_token_updated_9999")
        #expect(!cfOnly.isEmpty)

        try await store.setToken(nil, for: .cloudflareTunnelToken)
        #expect(!FileManager.default.fileExists(atPath: paths.computeSecretsFileURL.path))
    }

    // MARK: - 6. ColabHistoryRedactor Single-Pass Streaming, `\/` Escapes, Dotfiles Symlink & Failure Alert

    @Test("ColabHistoryRedactor single-pass matcher scrubs forward-slash JSON escapes, resolves user-UID dotfiles symlinks, and reports redaction errors")
    func historyRedactorSinglePassForwardSlashAndDotfilesSymlink() async throws {
        let dir = try makeTempDir("redactor-stream")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Base64 CF token containing `/` serialized with JSON `\/` and double-JSON `\\/` forward-slash escapes
        let slashCFToken = "eyJh/CF+Slash/Secret==99"
        let complexHFToken = #"hf_q'w"e\r/t_密钥_88"#

        let jsonWithEscapedSlashes = #"""
        {"line":1,"raw":"eyJh/CF+Slash/Secret==99","escaped_slash":"eyJh\/CF+Slash\/Secret==99"}
        {"line":2,"double_slash":"{\"tok\":\"eyJh\\\/CF+Slash\\\/Secret==99\"}","hf":"hf_q'w\"e\\r\/t_\u5bc6\u94a5_88"}
        """#

        let largePayload = Array(repeating: jsonWithEscapedSlashes, count: 250).joined(separator: "\n")
        let (scrubbed, replacements) = ColabHistoryRedactor.redactText(
            largePayload,
            secrets: [slashCFToken, complexHFToken]
        )
        #expect(replacements == 1_000)
        #expect(!scrubbed.contains("CF+Slash"))
        #expect(!scrubbed.contains("Secret==99"))
        #expect(!scrubbed.contains("hf_q"))
        #expect(!scrubbed.contains("88"))

        // 2. User-owned UID dotfiles directory symlink (`~/.config -> dotfiles/config`) is safely resolved and scrubbed
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dotfilesConfig = dir.appendingPathComponent("dotfiles/config", isDirectory: true)
        let historyDir = dotfilesConfig.appendingPathComponent("colab-cli/history", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fakeHome.appendingPathComponent(".config"),
            withDestinationURL: dotfilesConfig
        )

        let sessionHistURL = try ColabHistoryRedactor.historyFileURL(homeDirectory: fakeHome, sessionName: "dotfiles-run")
        let realTargetFile = historyDir.appendingPathComponent("dotfiles-run.jsonl")
        try AtomicFileStore.writeAtomically(
            Data("{\"env\":\"\(slashCFToken)\"}\n".utf8),
            to: realTargetFile,
            permissions: 0o644
        )

        let failures = OSAllocatedUnfairLock<[String]>(initialState: [])
        try await ColabHistoryRedactor.withGuaranteedRedaction(
            historyFileURL: sessionHistURL,
            secrets: [slashCFToken],
            onRedactionFailure: { err in
                failures.withLock { $0.append(err.localizedDescription) }
            }
        ) {
            // Simulated workload finished
        }
        #expect(failures.withLock { $0.isEmpty })

        // Verify dotfiles `.config` symlink was preserved AND real history file was scrubbed with 0o600
        var linkSt = stat()
        #expect(lstat(fakeHome.appendingPathComponent(".config").path, &linkSt) == 0)
        #expect((linkSt.st_mode & S_IFMT) == S_IFLNK)

        var fileSt = stat()
        #expect(lstat(realTargetFile.path, &fileSt) == 0)
        #expect((fileSt.st_mode & 0o777) == 0o600)
        let afterDotfilesScrub = String(decoding: try AtomicFileStore.readData(at: realTargetFile), as: UTF8.self)
        #expect(afterDotfilesScrub == "{\"env\":\"[REDACTED]\"}\n")

        // 3. Non-regular file (directory placed at `.jsonl` path) triggers explicit `onRedactionFailure` callback (zero silent `try?`)
        let bogusHistPath = dir.appendingPathComponent("bogus-dir.jsonl", isDirectory: true)
        try FileManager.default.createDirectory(at: bogusHistPath, withIntermediateDirectories: true)
        let capturedErrors = OSAllocatedUnfairLock<Int>(initialState: 0)
        try await ColabHistoryRedactor.withGuaranteedRedaction(
            historyFileURL: bogusHistPath,
            secrets: [slashCFToken],
            onRedactionFailure: { _ in
                capturedErrors.withLock { $0 += 1 }
            }
        ) {}
        #expect(capturedErrors.withLock { $0 } == 1, "Redaction failure must never be silently swallowed")
    }

    // MARK: - 7. AppSupportPaths Semantic Errors, APFS Case Disambiguation & Decoupled Compute Directories

    @Test("AppSupportPaths throws AppSupportPathsError.invalidAccountID, prevents APFS case collisions, and isolates ensureComputeDirectories from updates")
    func appSupportPathsAccountIDAndComputeIsolation() throws {
        let dir = try makeTempDir("app-paths")
        defer { try? FileManager.default.removeItem(at: dir) }

        let root = dir.appendingPathComponent("support", isDirectory: true)
        let paths = AppSupportPaths(rootURL: root)

        // 1. Semantic AppSupportPathsError.invalidAccountID on traversal, separators, empty, or untrimmed whitespace
        for invalid in ["", "../escape", "a/b", "..", ".", " acct-1", "acct-1 "] {
            #expect(throws: AppSupportPathsError.invalidAccountID(invalid)) {
                _ = try paths.computeAccountDirectoryURL(accountID: invalid)
            }
        }

        // 2. Pure lowercase IDs stay verbatim; mixed-case variants never collide on case-insensitive APFS
        let lowerURL = try paths.computeAccountDirectoryURL(accountID: "acct-1")
        let titleURL = try paths.computeAccountDirectoryURL(accountID: "Acct-1")
        let upperURL = try paths.computeAccountDirectoryURL(accountID: "ACCT-1")
        #expect(lowerURL.lastPathComponent == "acct-1")
        #expect(lowerURL.lastPathComponent.lowercased() != titleURL.lastPathComponent.lowercased())
        #expect(titleURL.lastPathComponent.lowercased() != upperURL.lastPathComponent.lowercased())
        #expect(lowerURL.lastPathComponent.lowercased() != upperURL.lastPathComponent.lowercased())

        // 3. Poisoning `updates` directory with a symlink blocks `ensureBaseDirectories` but NEVER blocks `ensureComputeDirectories`!
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let decoy = dir.appendingPathComponent("decoy-updates", isDirectory: true)
        try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: paths.updatesDirectoryURL, withDestinationURL: decoy)

        #expect(throws: AtomicFileStoreError.self) {
            try paths.ensureBaseDirectories()
        }

        try paths.ensureComputeDirectories()
        let acctDir = try paths.ensureComputeAccountDirectory(accountID: "Acct-1")
        var st = stat()
        #expect(lstat(acctDir.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o700)
    }

    // MARK: - 8. Base64 Redaction Variants, Batch `scrubAllHistoryFiles` & Startup Scrub

    @Test("ColabHistoryRedactor scrubs Base64 and JSON-escaped Base64 variants, scrubAllHistoryFiles handles dotfiles symlinks/failures, and LiveComputeBackendService scrubs once on cold start")
    func base64VariantsAndStartupHistoryScrub() async throws {
        let dir = try makeTempDir("b64-startup-scrub")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Base64 variant + JSON forward-slash escape redaction
        let secretWithSlashB64 = "hf_Base64/Test+Secret?99_密钥"
        let b64 = Data(secretWithSlashB64.utf8).base64EncodedString()
        #expect(b64.contains("/") || b64.contains("+"))
        let b64EscapedSlash = b64.replacingOccurrences(of: "/", with: "\\/")

        let variants = ColabHistoryRedactor.redactionVariants(for: [secretWithSlashB64])
        #expect(variants.contains(secretWithSlashB64))
        #expect(variants.contains(b64))
        #expect(variants.contains(b64EscapedSlash))

        let mixedScriptHistory = """
        {"stdin":"_himalaya_b64 = {\\"HF_TOKEN\\": \\"\(b64)\\"}"}
        {"escaped_b64":"\(b64EscapedSlash)","literal":"\(secretWithSlashB64)"}
        """
        let (scrubbedText, replacements) = ColabHistoryRedactor.redactText(
            mixedScriptHistory,
            secrets: [secretWithSlashB64]
        )
        #expect(replacements >= 3)
        #expect(!scrubbedText.contains(secretWithSlashB64))
        #expect(!scrubbedText.contains(b64))
        #expect(!scrubbedText.contains(b64EscapedSlash))

        // 2. scrubAllHistoryFiles: dotfiles symlink directory, multiple .jsonl, leaf symlink skip, non-jsonl ignore, non-regular failure callback
        let fakeHome = dir.appendingPathComponent("home", isDirectory: true)
        let dotfilesConfig = dir.appendingPathComponent("dotfiles/config", isDirectory: true)
        let historyDir = dotfilesConfig.appendingPathComponent("colab-cli/history", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: historyDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: fakeHome.appendingPathComponent(".config"),
            withDestinationURL: dotfilesConfig
        )

        let cfToken = "eyJ_CF_Startup_Secret_Token_ABC+123/XYZ=="
        let cfB64 = Data(cfToken.utf8).base64EncodedString()
        let histA = historyDir.appendingPathComponent("sess-a.jsonl")
        let histB = historyDir.appendingPathComponent("sess-b.jsonl")
        let nonJSONL = historyDir.appendingPathComponent("keep-notes.txt")
        let outsideTarget = dir.appendingPathComponent("outside-secret.txt")
        let leafLink = historyDir.appendingPathComponent("leaf-link.jsonl")
        let bogusDir = historyDir.appendingPathComponent("bogus-dir.jsonl", isDirectory: true)

        try AtomicFileStore.writeAtomically(
            Data("{\"raw\":\"\(secretWithSlashB64)\",\"b64\":\"\(b64)\"}\n".utf8),
            to: histA,
            permissions: 0o644
        )
        try AtomicFileStore.writeAtomically(
            Data("{\"cf_b64\":\"\(cfB64)\"}\n".utf8),
            to: histB,
            permissions: 0o644
        )
        try AtomicFileStore.writeAtomically(
            Data("do_not_touch \(secretWithSlashB64)\n".utf8),
            to: nonJSONL,
            permissions: 0o644
        )
        try AtomicFileStore.writeAtomically(
            Data("external \(cfToken)\n".utf8),
            to: outsideTarget,
            permissions: 0o644
        )
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: outsideTarget)
        try FileManager.default.createDirectory(at: bogusDir, withIntermediateDirectories: true)

        // Empty secrets / absent home dir -> 0 replacements, no errors
        #expect(ColabHistoryRedactor.scrubAllHistoryFiles(homeDirectory: dir.appendingPathComponent("missing-home"), secrets: [secretWithSlashB64]) == 0)
        #expect(ColabHistoryRedactor.scrubAllHistoryFiles(homeDirectory: fakeHome, secrets: []) == 0)

        let failureCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let totalScrubbed = ColabHistoryRedactor.scrubAllHistoryFiles(
            homeDirectory: fakeHome,
            secrets: [secretWithSlashB64, cfToken],
            onRedactionFailure: { _ in
                failureCount.withLock { $0 += 1 }
            }
        )
        #expect(totalScrubbed == 3)
        #expect(failureCount.withLock { $0 } == 1, "Non-regular bogus-dir.jsonl must trigger callback without blocking other files")

        let scrubbedA = String(decoding: try AtomicFileStore.readData(at: histA), as: UTF8.self)
        let scrubbedB = String(decoding: try AtomicFileStore.readData(at: histB), as: UTF8.self)
        #expect(!scrubbedA.contains(secretWithSlashB64))
        #expect(!scrubbedA.contains(b64))
        #expect(scrubbedA.contains("[REDACTED]"))
        #expect(!scrubbedB.contains(cfB64))
        #expect(scrubbedB.contains("[REDACTED]"))

        var stA = stat()
        #expect(lstat(histA.path, &stA) == 0)
        #expect((stA.st_mode & 0o777) == 0o600)

        // Non-.jsonl and symlink targets must remain untouched
        #expect(String(decoding: try AtomicFileStore.readData(at: nonJSONL), as: UTF8.self).contains(secretWithSlashB64))
        #expect(String(decoding: try AtomicFileStore.readData(at: outsideTarget), as: UTF8.self).contains(cfToken))
        try? FileManager.default.removeItem(at: bogusDir)

        // 3. LiveComputeBackendService cold-start scrub (loadSecretMetadata + inspectToolchain + once-only guard)
        let supportPaths = AppSupportPaths(rootURL: dir.appendingPathComponent("app-support", isDirectory: true))
        let store = ComputeSecretStore(paths: supportPaths)
        try await store.setToken(secretWithSlashB64, for: .huggingFaceToken)

        let crashedByMetadata = historyDir.appendingPathComponent("crashed-meta.jsonl")
        try AtomicFileStore.writeAtomically(
            Data("{\"script\":\"\(b64)\",\"raw\":\"\(secretWithSlashB64)\"}\n".utf8),
            to: crashedByMetadata,
            permissions: 0o644
        )

        let serviceA = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: supportPaths,
            secretStore: store,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin"] }
        )
        _ = try await serviceA.loadSecretMetadata()

        let metaDeadline = Date().addingTimeInterval(5.0)
        var metaCleaned = false
        while Date() < metaDeadline {
            let content = String(decoding: try AtomicFileStore.readData(at: crashedByMetadata), as: UTF8.self)
            if !content.contains(b64) && !content.contains(secretWithSlashB64) && content.contains("[REDACTED]") {
                metaCleaned = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(metaCleaned, "loadSecretMetadata must asynchronously scrub residual secrets on cold start")

        // Subsequent calls on the same LiveComputeBackendService instance must not re-scan (once-only guard)
        let postStartupFile = historyDir.appendingPathComponent("post-startup.jsonl")
        try AtomicFileStore.writeAtomically(
            Data("{\"late\":\"\(secretWithSlashB64)\"}\n".utf8),
            to: postStartupFile,
            permissions: 0o644
        )
        _ = try await serviceA.loadSecretMetadata()
        try await Task.sleep(for: .milliseconds(100))
        let postStartupContent = String(decoding: try AtomicFileStore.readData(at: postStartupFile), as: UTF8.self)
        #expect(postStartupContent.contains(secretWithSlashB64), "hasScrubbedResidualHistoryOnStartup should gate scrub to once per service lifecycle")

        // Second fresh service instance cold-starting via concurrent inspectToolchain + loadSecretMetadata
        let crashedByToolchain = historyDir.appendingPathComponent("crashed-toolchain.jsonl")
        try AtomicFileStore.writeAtomically(
            Data("{\"hf\":\"\(secretWithSlashB64)\",\"hf_b64\":\"\(b64)\"}\n".utf8),
            to: crashedByToolchain,
            permissions: 0o644
        )
        let serviceB = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: supportPaths,
            secretStore: store,
            homeDirectoryURL: fakeHome,
            baseEnvironmentProvider: { ["PATH": "/usr/bin:/bin"] }
        )
        async let tcReport = serviceB.inspectToolchain(requiresPySocks: false)
        async let metaAgain = serviceB.loadSecretMetadata()
        _ = try await (tcReport, metaAgain)

        let tcDeadline = Date().addingTimeInterval(5.0)
        var tcCleaned = false
        while Date() < tcDeadline {
            let content = String(decoding: try AtomicFileStore.readData(at: crashedByToolchain), as: UTF8.self)
            if !content.contains(secretWithSlashB64) && !content.contains(b64) && content.contains("[REDACTED]") {
                tcCleaned = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(tcCleaned, "inspectToolchain cold start must scrub residual history files without blocking")
    }

    // MARK: - 9. SharedProxyHTTPTransport: SOCKS5h 3-Hop Same-Host Redirects & Header Forwarding

    @Test("SharedProxyHTTPTransport follows up to 3 same-host redirects (301/302/307/308), forwards If-None-Match/Authorization/ETag, and blocks cross-host or >3 hops")
    func sharedProxyTransportRedirectsAndHeaders() async throws {
        let proxy = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
        var initialReq = URLRequest(url: URL(string: "https://huggingface.co/api/models/old/repo?blobs=true")!)
        initialReq.setValue("Bearer hf_secret_token", forHTTPHeaderField: "Authorization")
        initialReq.setValue("\"etag-v1\"", forHTTPHeaderField: "If-None-Match")

        // Verify wire encoding preserves both Authorization and If-None-Match
        let validated = try Socks5hHTTPSClient.validateTargetURL(initialReq.url, allowedHosts: HuggingFaceCatalogClient.allowedHosts)
        let wireData = try Socks5hHTTPSClient.buildHTTPRequestData(
            request: initialReq,
            targetHost: validated.host,
            targetPort: validated.port,
            requestTarget: validated.requestTarget
        )
        let wireText = String(decoding: wireData, as: UTF8.self)
        #expect(wireText.contains("Authorization: Bearer hf_secret_token\r\n"))
        #expect(wireText.contains("If-None-Match: \"etag-v1\"\r\n"))

        // Verify Location extraction helper
        let rawRedirectHead = Data("HTTP/1.1 307 Temporary Redirect\r\nLocation: /api/models/new/repo?blobs=true\r\nETag: \"r1\"\r\n\r\n".utf8)
        #expect(SharedProxyHTTPTransport.extractLocationHeader(from: rawRedirectHead) == "/api/models/new/repo?blobs=true")

        // 1. Exactly 3 same-host redirects (301 -> 302 -> 308 -> 200) succeed with headers preserved
        let seenHops = OSAllocatedUnfairLock<[(url: String, auth: String?, inm: String?)]>(initialState: [])
        let response3Hops = try await SharedProxyHTTPTransport.fetchOverSocks5hWithRedirects(
            request: initialReq,
            proxyConfig: proxy,
            allowedHosts: HuggingFaceCatalogClient.allowedHosts,
            maxBytes: 1024 * 1024,
            requestTimeout: 5.0
        ) { req, _, _, _, _ in
            let u = req.url?.absoluteString ?? ""
            seenHops.withLock {
                $0.append((u, req.value(forHTTPHeaderField: "Authorization"), req.value(forHTTPHeaderField: "If-None-Match")))
            }
            switch u {
            case "https://huggingface.co/api/models/old/repo?blobs=true":
                return SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 301, etag: nil, data: Data()),
                    locationHeader: "/api/models/mid1/repo?blobs=true"
                )
            case "https://huggingface.co/api/models/mid1/repo?blobs=true":
                return SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 302, etag: nil, data: Data()),
                    locationHeader: "https://huggingface.co/api/models/mid2/repo?blobs=true"
                )
            case "https://huggingface.co/api/models/mid2/repo?blobs=true":
                return SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 308, etag: nil, data: Data()),
                    locationHeader: "/api/models/final/repo?blobs=true"
                )
            default:
                return SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 200, etag: "\"etag-final\"", data: Data(#"{"ok":true}"#.utf8)),
                    locationHeader: nil
                )
            }
        }
        #expect(response3Hops.statusCode == 200)
        #expect(response3Hops.etag == "\"etag-final\"")
        #expect(String(decoding: response3Hops.data, as: UTF8.self) == #"{"ok":true}"#)
        let hops = seenHops.withLock { $0 }
        #expect(hops.count == 4)
        #expect(hops.allSatisfy { $0.auth == "Bearer hf_secret_token" && $0.inm == "\"etag-v1\"" })

        // 2. Exceeding 3 redirects fails closed
        await #expect(throws: HTTPClientError.networkFailed("Exceeded maximum same-host redirects (3)")) {
            _ = try await SharedProxyHTTPTransport.fetchOverSocks5hWithRedirects(
                request: initialReq,
                proxyConfig: proxy,
                allowedHosts: HuggingFaceCatalogClient.allowedHosts
            ) { req, _, _, _, _ in
                SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 307, etag: nil, data: Data()),
                    locationHeader: "\(req.url?.path ?? "/")/next"
                )
            }
        }

        // 3. Cross-host redirect and http:// downgrade are rejected fail-closed before touching external host
        await #expect(throws: HTTPClientError.self) {
            _ = try await SharedProxyHTTPTransport.fetchOverSocks5hWithRedirects(
                request: initialReq,
                proxyConfig: proxy,
                allowedHosts: HuggingFaceCatalogClient.allowedHosts
            ) { _, _, _, _, _ in
                SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 302, etag: nil, data: Data()),
                    locationHeader: "https://evil.example/steal-bearer"
                )
            }
        }
        await #expect(throws: HTTPClientError.self) {
            _ = try await SharedProxyHTTPTransport.fetchOverSocks5hWithRedirects(
                request: initialReq,
                proxyConfig: proxy,
                allowedHosts: HuggingFaceCatalogClient.allowedHosts
            ) { _, _, _, _, _ in
                SharedProxyHTTPTransport.SingleHopResponse(
                    response: HTTPByteResponse(statusCode: 302, etag: nil, data: Data()),
                    locationHeader: "http://huggingface.co/api/models/downgraded"
                )
            }
        }
    }

    // MARK: - 10. End-to-End HF Catalog -> ComputeModelSpec.fromHFMetadata -> ComputeVRAMEstimator.estimate

    @Test("E2E Phase 3: Gated 403 base, Unsloth/IQ4/MXFP4/Q5/BF16 GGUF, AWQ I32, DeepSeek MLA, SWA, Multimodal/GLM, ComfyUI single safetensors, tiny KV floor, and safetensors-in-LLM hard block")
    func endToEndPhase3MetadataToVRAMEstimation() async throws {
        let proxy = ProxyConfig(routingMode: .direct)
        let gib: Int64 = 1_073_741_824

        // 1. Public GGUF repo whose base_model is gated (403) -> kvCacheGB == nil, weights intact -> NEVER .unknown!
        let gatedBaseClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/bartowski/Llama-3.3-70B-GGUF?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "cardData": { "base_model": "meta-llama/Llama-3.3-70B-Instruct" },
                  "siblings": [
                    {"rfilename": "README.md", "size": 512},
                    {"rfilename": "Llama-3.3-70B-Instruct-Q4_K_M.gguf", "lfs": {"size": \(42 * gib)}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: "\"gated-base-1\"", data: Data(body.utf8))
            }
            if url == "https://huggingface.co/meta-llama/Llama-3.3-70B-Instruct/raw/main/config.json" {
                return HTTPByteResponse(statusCode: 403, etag: nil, data: Data())
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let gatedBaseMeta = await gatedBaseClient.fetchModelMetadata(repoID: "bartowski/Llama-3.3-70B-GGUF", proxyConfig: proxy)
        #expect(gatedBaseMeta.hasGGUFFiles == true)
        #expect(gatedBaseMeta.weightsGBByQuant == [.q4_K_M: 42.0])
        #expect(gatedBaseMeta.kvCacheGB == nil)
        let gatedBaseSpec = ComputeModelSpec.fromHFMetadata(gatedBaseMeta, recipe: .llm)
        var a100Config = ComputeDraftConfig.defaultConfig(for: .llm)
        a100Config.accelerator = .a100
        a100Config.require80GB = true
        let gatedBaseEstimate = ComputeVRAMEstimator.estimate(config: a100Config, model: gatedBaseSpec)
        #expect(!gatedBaseEstimate.isUnknown, "Gated 403 base_model with valid GGUF weights MUST NEVER degrade to .unknown")
        #expect(gatedBaseEstimate.breakdown?.weightsGB == 42.0)
        #expect(gatedBaseEstimate.breakdown?.fits == true)

        // 2. Unsloth UD-Q4_K_XL / IQ4_XS / MXFP4 / Q5_K_M / Q4_0 / BF16 / unlabelled GGUF aliases
        let udEntries: [[String: Any]] = [
            ["rfilename": "Qwen3-30B-A3B-UD-Q4_K_XL.gguf", "lfs": ["size": 18 * gib]],
            ["rfilename": "Qwen3-30B-A3B-IQ4_XS.gguf", "lfs": ["size": 16 * gib]],
            ["rfilename": "Qwen3-30B-A3B-Q5_K_M.gguf", "lfs": ["size": 21 * gib]],
            ["rfilename": "Qwen3-30B-A3B-BF16.gguf", "lfs": ["size": 57 * gib]]
        ]
        let udWeights = HuggingFaceCatalogClient.extractGGUFWeights(from: udEntries)
        #expect(udWeights?[.q4_K_M] == 18.0, "UD-Q4_K_XL should map to .q4_K_M tier")
        #expect(udWeights?[.q6_K] == 21.0, "Q5_K_M should map to .q6_K tier when no Q6_K exists")
        #expect(udWeights?[.q8_0] == 57.0, "BF16 should map to .q8_0 tier when no Q8_0 exists")

        #expect(HuggingFaceCatalogClient.extractGGUFWeights(from: [
            ["rfilename": "DeepSeek-R1-IQ4_XS.gguf", "lfs": ["size": 14 * gib]]
        ]) == [.q4_K_M: 14.0])
        #expect(HuggingFaceCatalogClient.extractGGUFWeights(from: [
            ["rfilename": "gpt-oss-20b-MXFP4.gguf", "lfs": ["size": 12 * gib]]
        ]) == [.q4_K_M: 12.0])
        #expect(HuggingFaceCatalogClient.extractGGUFWeights(from: [
            ["rfilename": "Llama-3-8B-Q4_0.gguf", "lfs": ["size": 5 * gib]],
            ["rfilename": "Llama-3-8B-Q5_K_S.gguf", "lfs": ["size": 6 * gib]],
            ["rfilename": "Llama-3-8B-F16.gguf", "lfs": ["size": 15 * gib]]
        ]) == [.q4_K_M: 5.0, .q6_K: 6.0, .q8_0: 15.0])
        #expect(HuggingFaceCatalogClient.extractGGUFWeights(from: [
            ["rfilename": "bespoke-custom-quant-00001-of-00002.gguf", "lfs": ["size": 4 * gib]],
            ["rfilename": "bespoke-custom-quant-00002-of-00002.gguf", "lfs": ["size": 3 * gib]]
        ]) == [.q4_K_M: 7.0], "Valid non-auxiliary GGUF with unknown custom label must fall back to stem grouping instead of nil")

        // 3. AWQ / GPTQ packed I32 safetensors weights (eliminates 7.4x underestimate bug!) + pure safetensors blocked in .llm
        let awqClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/Qwen/Qwen2.5-32B-Instruct-AWQ?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "config": {
                    "num_hidden_layers": 64,
                    "hidden_size": 5120,
                    "num_attention_heads": 40,
                    "num_key_value_heads": 8,
                    "max_position_embeddings": 32768,
                    "quantization_config": { "quant_method": "awq", "bits": 4 }
                  },
                  "safetensors": {
                    "parameters": { "I32": 4000000000, "F16": 1500000000 },
                    "total": 5500000000
                  },
                  "siblings": [
                    {"rfilename": "config.json", "size": 1024},
                    {"rfilename": "model-00001-of-00005.safetensors", "lfs": {"size": 3800000000}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let awqMeta = await awqClient.fetchModelMetadata(repoID: "Qwen/Qwen2.5-32B-Instruct-AWQ", proxyConfig: proxy)
        // Exact packed bytes: 4e9 * 4 + 1.5e9 * 2 = 19e9 bytes = 17.7 GiB (previously wildly underestimated as 3.1 GiB!)
        #expect(awqMeta.weightsGBByQuant?[.q4_K_M] == 17.7)
        #expect(awqMeta.hasGGUFFiles == false)
        // Pure safetensors repo selected for `.llm` MUST fail-closed as `.incompatibleFormat(.missingGGUFForLLM)`!
        let awqLLMSpec = ComputeModelSpec.fromHFMetadata(awqMeta, recipe: .llm)
        let awqLLMEstimate = ComputeVRAMEstimator.estimate(config: a100Config, model: awqLLMSpec)
        #expect(awqLLMEstimate.isIncompatibleFormat)
        #expect(awqLLMEstimate.incompatibilityReason == .missingGGUFForLLM)

        // Also verify safetensors.total-only fallback with AWQ quantization_config does NOT underestimate
        let awqTotalOnlyJSON: [String: Any] = [
            "config": ["quantization_config": ["quant_method": "awq", "bits": 4]],
            "safetensors": ["total": 4_000_000_000]
        ]
        #expect(HuggingFaceCatalogClient.extractWeightsGBByQuant(from: awqTotalOnlyJSON)?[.q4_K_M] == 14.9)

        // 4. DeepSeek MLA (`kv_lora_rank` + `qk_rope_head_dim`) eliminates 25x KV overestimate!
        let mlaClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/unsloth/DeepSeek-R1-GGUF?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "cardData": { "base_model": "deepseek-ai/DeepSeek-R1" },
                  "siblings": [
                    {"rfilename": "README.md", "size": 512},
                    {"rfilename": "DeepSeek-R1-UD-Q4_K_XL.gguf", "lfs": {"size": \(40 * gib)}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
            if url == "https://huggingface.co/deepseek-ai/DeepSeek-R1/raw/main/config.json" {
                let cfg = """
                {
                  "num_hidden_layers": 61,
                  "hidden_size": 7168,
                  "num_attention_heads": 128,
                  "num_key_value_heads": 128,
                  "kv_lora_rank": 512,
                  "qk_rope_head_dim": 64,
                  "max_position_embeddings": 163840
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(cfg.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let mlaMeta = await mlaClient.fetchModelMetadata(repoID: "unsloth/DeepSeek-R1-GGUF", proxyConfig: proxy)
        // MLA bytes/token: 61 * (512 + 64) * (34/32) = 37,332 bytes/token -> at 64K ctx: 2.3 GiB (NOT 57+ GiB!)
        #expect(mlaMeta.kvBytesPerToken == 37_332.0)
        #expect(mlaMeta.kvCacheGB == 2.3)
        #expect(mlaMeta.maxContextTokens == 163_840)
        let mlaSpec = ComputeModelSpec.fromHFMetadata(mlaMeta, recipe: .llm)
        let mlaEst = ComputeVRAMEstimator.estimate(config: a100Config, model: mlaSpec)
        #expect(mlaEst.breakdown != nil)
        #expect((mlaEst.breakdown?.kvCacheGB ?? 99.0) <= 5.0, "MLA KV must remain compressed (~2.3 GiB, never 25x overestimated)")

        // 5. SWA (`sliding_window`) caps effective context unless `use_sliding_window == false`
        let swaConfig: [String: Any] = [
            "num_hidden_layers": 32, "hidden_size": 4096, "num_attention_heads": 32, "num_key_value_heads": 8,
            "max_position_embeddings": 32768, "sliding_window": 4096
        ]
        let swaDisabledConfig: [String: Any] = [
            "num_hidden_layers": 32, "hidden_size": 4096, "num_attention_heads": 32, "num_key_value_heads": 8,
            "max_position_embeddings": 32768, "sliding_window": 4096, "use_sliding_window": false
        ]
        #expect(HuggingFaceCatalogClient.estimateKVCacheGB(from: swaConfig) == 0.3)
        #expect(HuggingFaceCatalogClient.estimateKVCacheGB(from: swaDisabledConfig) == 2.1)

        // 6. Multimodal nested configs (`language_config`, `llm_config`, `thinker_config.text_config`) + GLM keys
        let langConfig: [String: Any] = [
            "language_config": [
                "num_hidden_layers": 32, "hidden_size": 4096, "num_attention_heads": 32, "num_key_value_heads": 8,
                "max_position_embeddings": 32768
            ]
        ]
        let thinkerConfig: [String: Any] = [
            "thinker_config": [
                "text_config": [
                    "num_hidden_layers": 28, "hidden_size": 3584, "num_attention_heads": 28, "num_key_value_heads": 4,
                    "max_position_embeddings": 32768
                ]
            ]
        ]
        let glmConfig: [String: Any] = [
            "num_layers": 40, "multi_query_group_num": 2, "kv_channels": 128, "seq_length": 131072
        ]
        #expect(HuggingFaceCatalogClient.estimateKVCacheGB(from: langConfig) == 2.1)
        #expect(HuggingFaceCatalogClient.estimateKVCacheGB(from: thinkerConfig) == 0.9)
        #expect(HuggingFaceCatalogClient.estimateKVCacheGB(from: glmConfig) == 0.7)

        // 7. Custom ComfyUI single `.safetensors` repo (no safetensors metadata object, no config.json) -> NEVER .unknown!
        let comfyClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/artist/Custom-Flux-Checkpoint?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "siblings": [
                    {"rfilename": "README.md", "size": 256},
                    {"rfilename": "my-custom-flux.safetensors", "lfs": {"size": 23837073408}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let comfyMeta = await comfyClient.fetchModelMetadata(repoID: "artist/Custom-Flux-Checkpoint", proxyConfig: proxy)
        #expect(comfyMeta.hasGGUFFiles == false)
        #expect(comfyMeta.weightsGBByQuant?[.q4_K_M] == 22.2)
        let comfySpec = ComputeModelSpec.fromHFMetadata(comfyMeta, recipe: .comfyui)
        var comfyA100 = ComputeDraftConfig.defaultConfig(for: .comfyui)
        comfyA100.accelerator = .a100
        let comfyEstimate = ComputeVRAMEstimator.estimate(config: comfyA100, model: comfySpec)
        #expect(!comfyEstimate.isUnknown, "Custom ComfyUI single .safetensors repo must produce concrete VRAM estimate")
        #expect(comfyEstimate.breakdown?.weightsGB == 22.2)
        #expect(comfyEstimate.breakdown?.fits == true)

        // 8. Tiny model (<0.05 GiB KV) clamps to 0.1 GiB floor and NEVER becomes nil!
        let tinyClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/Qwen/Qwen2.5-0.5B-GGUF?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "config": {
                    "num_hidden_layers": 24,
                    "hidden_size": 896,
                    "num_attention_heads": 14,
                    "num_key_value_heads": 2,
                    "head_dim": 64,
                    "max_position_embeddings": 4096
                  },
                  "siblings": [
                    {"rfilename": "Qwen2.5-0.5B-Q4_K_M.gguf", "lfs": {"size": 419430400}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let tinyMeta = await tinyClient.fetchModelMetadata(repoID: "Qwen/Qwen2.5-0.5B-GGUF", proxyConfig: proxy)
        #expect(tinyMeta.kvCacheGB == 0.1, "Small model KV <0.05 GiB must floor at 0.1 GiB, never nil")
        #expect(tinyMeta.weightsGBByQuant?[.q4_K_M] == 0.4)
        #expect(tinyMeta.maxContextTokens == 4096)
        let tinySpec = ComputeModelSpec.fromHFMetadata(tinyMeta, recipe: .llm)
        var t4Config = ComputeDraftConfig.defaultConfig(for: .llm)
        t4Config.accelerator = .t4
        let tinyEst = ComputeVRAMEstimator.estimate(config: t4Config, model: tinySpec)
        #expect(tinyEst.breakdown?.kvCacheGB == 0.1)
        #expect(tinyEst.breakdown?.fits == true)
    }

    // MARK: - 11. Cache Hardening: No Negative/Subrequest-Failure Cache, Route Isolation, 304 Safety & 403 Anon Fallback

    @Test("Cache hardening: subrequest failure never caches, weightless 304 never renews, proxy switch isolates cache, 403 triggers anon fallback, and CanonicalHFRepoID normalizes URLs")
    func cacheHardeningProxyIsolationAnd403AnonFallback() async throws {
        let proxyA = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7897)
        let proxyB = ProxyConfig(routingMode: .externalProxy, portMode: .mixed, host: "127.0.0.1", mixedPort: 7898)
        let direct = ProxyConfig(routingMode: .direct)
        let gib: Int64 = 1_073_741_824

        // 1. Subrequest (config.json) transient failure must NOT cache incomplete metadata; retry immediately resolves full KV!
        let configAttempt = OSAllocatedUnfairLock<Int>(initialState: 0)
        let subfailClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            if url == "https://huggingface.co/api/models/org/Subfail-GGUF?blobs=true" {
                let body = """
                {
                  "gated": false,
                  "cardData": { "base_model": "org/Subfail-Base" },
                  "siblings": [
                    {"rfilename": "README.md", "size": 128},
                    {"rfilename": "Subfail-Q4_K_M.gguf", "lfs": {"size": \(6 * gib)}}
                  ]
                }
                """
                return HTTPByteResponse(statusCode: 200, etag: "\"subfail-etag\"", data: Data(body.utf8))
            }
            if url == "https://huggingface.co/org/Subfail-Base/raw/main/config.json" {
                let n = configAttempt.withLock { v -> Int in v += 1; return v }
                if n == 1 {
                    throw HTTPClientError.networkFailed("simulated proxy glitch on config.json")
                }
                let cfg = #"{"num_hidden_layers":32,"hidden_size":4096,"num_attention_heads":32,"num_key_value_heads":8,"max_position_embeddings":32768}"#
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(cfg.utf8))
            }
            return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
        })
        let firstMeta = await subfailClient.fetchModelMetadata(repoID: "org/Subfail-GGUF", proxyConfig: proxyA)
        #expect(firstMeta.weightsGBByQuant == [.q4_K_M: 6.0])
        #expect(firstMeta.kvCacheGB == nil)
        let secondMeta = await subfailClient.fetchModelMetadata(repoID: "org/Subfail-GGUF", proxyConfig: proxyA)
        #expect(secondMeta.weightsGBByQuant == [.q4_K_M: 6.0])
        #expect(secondMeta.kvCacheGB == 2.1, "Second call must penetrate cache after transient subrequest failure")
        #expect(configAttempt.withLock { $0 } == 2)

        // 2. Weightless response (even with 200 + ETag) is NEVER cached and NEVER sends If-None-Match or renews via 304
        let weightlessCalls = OSAllocatedUnfairLock<[(inm: String?, call: Int)]>(initialState: [])
        let weightlessClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let url = req.url?.absoluteString ?? ""
            guard url.contains("/api/models/") else {
                return HTTPByteResponse(statusCode: 404, etag: nil, data: Data())
            }
            let inm = req.value(forHTTPHeaderField: "If-None-Match")
            let callNum = weightlessCalls.withLock { arr -> Int in
                let next = arr.count + 1
                arr.append((inm, next))
                return next
            }
            if callNum == 1 {
                // Incomplete payload with no weight files and an ETag
                return HTTPByteResponse(statusCode: 200, etag: "\"empty-etag\"", data: Data(#"{"gated":false,"siblings":[{"rfilename":"README.md","size":64}]}"#.utf8))
            }
            if callNum == 2 {
                // Even if server erroneously replies 304, client must never cache/renew a weightless entry
                return HTTPByteResponse(statusCode: 304, etag: "\"empty-etag\"", data: Data())
            }
            let validBody = """
            {"gated":false,"siblings":[{"rfilename":"README.md","size":64},{"rfilename":"model-Q4_K_M.gguf","lfs":{"size":\(5 * gib)}}]}
            """
            return HTTPByteResponse(statusCode: 200, etag: "\"valid-etag\"", data: Data(validBody.utf8))
        })
        let w1 = await weightlessClient.fetchModelMetadata(repoID: "org/Empty-Then-Populated", proxyConfig: direct)
        #expect(w1.weightsGBByQuant == nil)
        let w2 = await weightlessClient.fetchModelMetadata(repoID: "org/Empty-Then-Populated", proxyConfig: direct)
        #expect(w2.weightsGBByQuant == nil)
        let w3 = await weightlessClient.fetchModelMetadata(repoID: "org/Empty-Then-Populated", proxyConfig: direct)
        #expect(w3.weightsGBByQuant == [.q4_K_M: 5.0])
        let recordedW = weightlessCalls.withLock { $0 }
        #expect(recordedW.count == 3, "Weightless responses and 304 without valid cached weights must never be cached")
        #expect(recordedW.allSatisfy { $0.inm == nil }, "If-None-Match must never be sent for weightless entries")

        // 3. Proxy route isolation for BOTH metadata and search caches + CanonicalHFRepoID URL/case cache-key sharing
        let routeCalls = OSAllocatedUnfairLock<[HTTPProxyRoute]>(initialState: [])
        let routeClient = HuggingFaceCatalogClient(httpTransport: { req, route, _, _, _ in
            routeCalls.withLock { $0.append(route) }
            let url = req.url?.absoluteString ?? ""
            if url.contains("search=") {
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"[{"id":"Qwen/Qwen3-32B-GGUF","downloads":100,"likes":5,"gated":false}]"#.utf8))
            }
            let body = #"{"gated":false,"siblings":[{"rfilename":"README.md","size":64},{"rfilename":"m-Q8_0.gguf","lfs":{"size":\#(10 * gib)}}]}"#
            return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
        })
        // Canonical URL + :quant + case variants on SAME route share 1 cached fetch
        _ = await routeClient.fetchModelMetadata(repoID: "https://huggingface.co/Qwen/Qwen3-32B-GGUF/tree/main", proxyConfig: proxyA)
        _ = await routeClient.fetchModelMetadata(repoID: "qwen/qwen3-32b-gguf:Q8_0", proxyConfig: proxyA)
        #expect(routeCalls.withLock { $0.count } == 1)
        // Switching proxy port isolates cache -> triggers fresh fetch on proxyB!
        _ = await routeClient.fetchModelMetadata(repoID: "Qwen/Qwen3-32B-GGUF", proxyConfig: proxyB)
        #expect(routeCalls.withLock { $0.count } == 2)
        // Search cache also isolates by proxy route
        _ = try await routeClient.searchGGUFModels(query: "qwen3", proxyConfig: proxyA, limit: 5)
        _ = try await routeClient.searchGGUFModels(query: "qwen3", proxyConfig: proxyA, limit: 5)
        _ = try await routeClient.searchGGUFModels(query: "qwen3", proxyConfig: proxyB, limit: 5)
        #expect(routeCalls.withLock { $0.count } == 4)

        // 4. Fine-grained token returning HTTP 403 on public repo falls back anonymously once; clearCache() resets
        let authAttempts = OSAllocatedUnfairLock<[String?]>(initialState: [])
        let fallback403Client = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            let auth = req.value(forHTTPHeaderField: "Authorization")
            authAttempts.withLock { $0.append(auth) }
            if auth == "Bearer hf_scoped_403" {
                return HTTPByteResponse(statusCode: 403, etag: nil, data: Data())
            }
            let body = #"{"gated":false,"siblings":[{"rfilename":"README.md","size":64},{"rfilename":"pub-Q4_K_M.gguf","lfs":{"size":\#(7 * gib)}}]}"#
            return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
        })
        let meta403Fallback = await fallback403Client.fetchModelMetadata(
            repoID: "public/Model-GGUF",
            proxyConfig: direct,
            hfToken: "hf_scoped_403"
        )
        #expect(meta403Fallback.isGated == false)
        #expect(meta403Fallback.weightsGBByQuant == [.q4_K_M: 7.0])
        #expect(authAttempts.withLock { $0 } == ["Bearer hf_scoped_403", nil])

        await fallback403Client.clearCache()
        _ = await fallback403Client.fetchModelMetadata(
            repoID: "public/Model-GGUF",
            proxyConfig: direct,
            hfToken: "hf_scoped_403"
        )
        #expect(authAttempts.withLock { $0.count } == 4, "clearCache() must evict cached entry and trigger fresh lookup")
    }

    @Test("HuggingFaceCatalogClient filters GLM-5.3-Flash-Maya-GGUF DFlash2/refusal-direction/vocab sidecars and tiny probes without false positives on abliterated models")
    func extractGGUFWeightsGLM53FlashMayaTreeAndGuardrail() throws {
        // Positive auxiliary filters: DFlash2, DSpark, numbered eagle/medusa, refusal-direction, control-vector, *-vocab.gguf, mmproj
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("DFlash2/GLM-5.3-Flash-DFlash2-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-DFlash2-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("DFlash2-Q4_K_M/GLM-5.3-Flash-DFlash2-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("dspark/dspark-DeepSeek-V4.1-Flash-1214-BF16.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("dspark-DeepSeek-V4.1-Flash-1214-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("DeepSeek-V4.1-Flash-1214-DSpark.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("DeepSeek-V4.1-Flash-1214-DSpark-MXFP4.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("refusal-direction/GLM-5.3-Flash-refusal-direction.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("refusal-directions/GLM-5.3-Flash-F16.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-refusal-direction-F32.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("control-vector/GLM-5.3-Flash-cv.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash_control_vector.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-abliteration-direction.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-vocab.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-tokenizer.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("eagle2/GLM-eagle2-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Model-eagle2-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("medusa2/head-Q8_0.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Model-medusa2-Q4_K_M.gguf"))
        #expect(HuggingFaceCatalogClient.isAuxiliaryGGUFPath("vision/mmproj-GLM-5.3-Flash-F16.gguf"))

        // Anti-false-positive: full abliterated main models & Maya main shards MUST NOT be excluded
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("GLM-5.3-Flash-abliterated-Q4_K_M.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("abliterated/GLM-5.3-Flash-abliterated-Q8_0.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00001-of-00002.gguf"))
        #expect(!HuggingFaceCatalogClient.isAuxiliaryGGUFPath("Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00002-of-00002.gguf"))

        let gib: Int64 = 1_073_741_824
        let mib: Int64 = 1_048_576
        // Complete multi-variant peasantsmith/GLM-5.3-Flash-Maya-GGUF realistic tree:
        // Maya-L (156.3 GiB), Maya-M (116.0 GiB), Maya-S-v2 (96.5 GiB), Maya-S24 (94.7 GiB), Maya-XS (73.4 GiB)
        // + vision/mmproj-GLM-5.3-Flash-F16.gguf (1.1 GiB) + auxiliary DFlash2/refusal-direction/control-vector/vocab/probe
        let mayaFullEntries: [[String: Any]] = [
            ["type": "file", "path": "DFlash2/GLM-5.3-Flash-DFlash2-Q4_K_M.gguf", "lfs": ["size": Int64(Double(gib) * 0.65)]],
            ["type": "file", "path": "refusal-direction/GLM-5.3-Flash-refusal-direction.gguf", "lfs": ["size": 16 * mib]],
            ["type": "file", "path": "control-vector/GLM-5.3-Flash-control-vector.gguf", "lfs": ["size": 12 * mib]],
            ["type": "file", "path": "GLM-5.3-Flash-vocab.gguf", "lfs": ["size": 20 * mib]],
            ["type": "file", "path": "vision/mmproj-GLM-5.3-Flash-F16.gguf", "lfs": ["size": Int64(Double(gib) * 1.1)]],
            // Unnamed tiny probe (< 5% of max stem AND < 512 MiB) -> dropped by cross-stem relative size guardrail
            ["type": "file", "path": "mystery-probe-Q4_K_M.gguf", "lfs": ["size": 120 * mib]],
            ["type": "file", "path": "Maya-L/GLM-5.3-Flash-Maya-L-IQ3_XXS-00001-of-00003.gguf", "lfs": ["size": 60 * gib]],
            ["type": "file", "path": "Maya-L/GLM-5.3-Flash-Maya-L-IQ3_XXS-00002-of-00003.gguf", "lfs": ["size": 60 * gib]],
            ["type": "file", "path": "Maya-L/GLM-5.3-Flash-Maya-L-IQ3_XXS-00003-of-00003.gguf", "lfs": ["size": Int64(Double(gib) * 36.3)]],
            ["type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00001-of-00003.gguf", "lfs": ["size": 40 * gib]],
            ["type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00002-of-00003.gguf", "lfs": ["size": 40 * gib]],
            ["type": "file", "path": "Maya-M/GLM-5.3-Flash-Maya-M-IQ2_XXS-00003-of-00003.gguf", "lfs": ["size": 36 * gib]],
            ["type": "file", "path": "Maya-S-v2/GLM-5.3-Flash-Maya-S-v2-IQ1_S-00001-of-00002.gguf", "lfs": ["size": 50 * gib]],
            ["type": "file", "path": "Maya-S-v2/GLM-5.3-Flash-Maya-S-v2-IQ1_S-00002-of-00002.gguf", "lfs": ["size": Int64(Double(gib) * 46.5)]],
            ["type": "file", "path": "Maya-S24/GLM-5.3-Flash-Maya-S24-IQ1_S-00001-of-00002.gguf", "lfs": ["size": 50 * gib]],
            ["type": "file", "path": "Maya-S24/GLM-5.3-Flash-Maya-S24-IQ1_S-00002-of-00002.gguf", "lfs": ["size": Int64(Double(gib) * 44.7)]],
            ["type": "file", "path": "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00001-of-00002.gguf", "lfs": ["size": 40 * gib]],
            ["type": "file", "path": "Maya-XS/GLM-5.3-Flash-Maya-XS-IQ1_S-00002-of-00002.gguf", "lfs": ["size": Int64(Double(gib) * 33.4)]]
        ]
        let weights = HuggingFaceCatalogClient.extractGGUFWeights(from: mayaFullEntries)
        #expect(weights != nil)
        #expect(weights?[.q4_K_M] != 0.65)
        let autoCandidates = try #require(HuggingFaceCatalogClient.extractAutoGGUFWeightCandidatesGB(from: mayaFullEntries))
        #expect(autoCandidates == [156.3, 116.0, 96.5, 94.7, 73.4], "Expected full priority-ordered multi-stem ladder, got \(autoCandidates)")
        let mmprojGB = try #require(HuggingFaceCatalogClient.extractMMProjWeightGB(from: mayaFullEntries))
        #expect(mmprojGB == 1.1)

        // End-to-end Swift VRAM alignment with Python on G4 (95.0 pre-alloc & 95.6 measured) + T4 (15.0)
        let mayaMeta = ComputeHFModelMetadata(
            repoID: "peasantsmith/GLM-5.3-Flash-Maya-GGUF",
            isGated: false,
            weightsGBByQuant: weights,
            kvCacheGB: 6.0,
            hasGGUFFiles: true,
            autoWeightCandidatesGB: autoCandidates,
            mmprojWeightGB: mmprojGB
        )
        let mayaSpec = ComputeModelSpec.fromHFMetadata(mayaMeta, recipe: .llm)
        var g4AutoDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        g4AutoDraft.accelerator = .g4
        g4AutoDraft.quantization = .auto
        g4AutoDraft.customModelRepoID = "peasantsmith/GLM-5.3-Flash-Maya-GGUF"

        let g4PreAllocEst = ComputeVRAMEstimator.estimate(config: g4AutoDraft, model: mayaSpec, actualMeasuredVRAMGB: nil)
        let g4PreAllocBreakdown = try #require(g4PreAllocEst.breakdown)
        #expect(g4PreAllocBreakdown.fits, "G4 95.0 GB + .auto MUST fit Maya-XS (73.4 + 1.1 mmproj GiB), got \(g4PreAllocBreakdown)")
        #expect(abs(g4PreAllocBreakdown.weightsGB - 74.5) < 0.05, "Expected 73.4 + 1.1 = 74.5 GiB weights, got \(g4PreAllocBreakdown.weightsGB)")

        let g4MeasuredEst = ComputeVRAMEstimator.estimate(config: g4AutoDraft, model: mayaSpec, actualMeasuredVRAMGB: 95.6)
        let g4MeasuredBreakdown = try #require(g4MeasuredEst.breakdown)
        #expect(g4MeasuredBreakdown.fits, "G4 measured 95.6 GB + .auto MUST fit Maya-XS")
        #expect(abs(g4MeasuredBreakdown.weightsGB - 74.5) < 0.05)

        // T4 (16 GB) + .auto MUST fail closed (fits == false) and report smallest real candidate (74.5 GiB weights), never 0.65 GiB
        var t4AutoDraft = g4AutoDraft
        t4AutoDraft.accelerator = .t4
        let t4Est = ComputeVRAMEstimator.estimate(config: t4AutoDraft, model: mayaSpec, actualMeasuredVRAMGB: 15.0)
        let t4Breakdown = try #require(t4Est.breakdown)
        #expect(!t4Breakdown.fits)
        #expect(abs(t4Breakdown.weightsGB - 74.5) < 0.05)

        // Explicit quant also accounts for mmproj weight
        var explicitQ4Draft = g4AutoDraft
        explicitQ4Draft.quantization = .q4_K_M
        let explicitEst = ComputeVRAMEstimator.estimate(config: explicitQ4Draft, model: mayaSpec, actualMeasuredVRAMGB: 95.6)
        let explicitBreakdown = try #require(explicitEst.breakdown)
        let rawQ4Weight = try #require(weights?[.q4_K_M])
        #expect(abs(explicitBreakdown.weightsGB - (rawQ4Weight + 1.1)) < 0.05)
    }

    @Test("HuggingFaceCatalogClient rejects incomplete split-GGUF shard sets (e.g. DeepSeek-V4.1-Flash-1214-Maya-S 1/4 shards) so VRAM preflight fails closed")
    func extractGGUFWeightsRejectsIncompleteSplitShards() throws {
        let gib: Int64 = 1_073_741_824
        // Exact real-world tree from peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF:
        // Maya-S only has shard 00001-of-00004 (44.24 GiB); Maya-XS has all 5-of-5 shards (259.02 GiB).
        let deepSeekMayaEntries: [[String: Any]] = [
            ["type": "file", "path": "Maya-S/DeepSeek-V4.1-Flash-1214-Maya-S-IQ2_XXS-00001-of-00004.gguf", "lfs": ["size": Int64(47_502_366_464)]],
            ["type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00001-of-00005.gguf", "lfs": ["size": Int64(47_592_530_496)]],
            ["type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00002-of-00005.gguf", "lfs": ["size": Int64(47_886_741_408)]],
            ["type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00003-of-00005.gguf", "lfs": ["size": Int64(21_359_426_432)]],
            ["type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00004-of-00005.gguf", "lfs": ["size": Int64(80_641_295_472)]],
            ["type": "file", "path": "Maya-XS/DeepSeek-V4.1-Flash-1214-Maya-XS-IQ1_S-00005-of-00005.gguf", "lfs": ["size": Int64(80_643_503_412)]],
        ]
        let weights = try #require(HuggingFaceCatalogClient.extractGGUFWeights(from: deepSeekMayaEntries))
        let q4Fallback = try #require(weights[.q4_K_M])
        #expect(q4Fallback > 250.0, "Incomplete Maya-S 1/4 shard (44.2 GiB) MUST be dropped; expected complete Maya-XS ~259.0 GiB, got \(q4Fallback)")
        let autoCandidates = try #require(HuggingFaceCatalogClient.extractAutoGGUFWeightCandidatesGB(from: deepSeekMayaEntries))
        #expect(autoCandidates.count == 1 && autoCandidates[0] > 250.0, "Only complete Maya-XS (~259.0 GiB) may remain, got \(autoCandidates)")

        // End-to-end VRAM preflight on G4 (95.6 GB) MUST hard-block (.fits == false) instead of false-greening on 44.2 GiB
        let meta = ComputeHFModelMetadata(
            repoID: "peasantsmith/DeepSeek-V4.1-Flash-1214-Maya-GGUF",
            isGated: false,
            weightsGBByQuant: weights,
            kvCacheGB: 6.0,
            hasGGUFFiles: true,
            autoWeightCandidatesGB: autoCandidates,
            mmprojWeightGB: nil
        )
        let spec = ComputeModelSpec.fromHFMetadata(meta, recipe: .llm)
        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.accelerator = .g4
        draft.quantization = .q4_K_M
        draft.customModelRepoID = meta.repoID
        let est = ComputeVRAMEstimator.estimate(config: draft, model: spec, actualMeasuredVRAMGB: 95.6)
        let bd = try #require(est.breakdown)
        #expect(!bd.fits, "G4 95.6 GB MUST hard-block 259.0 GiB Maya-XS instead of fitting incomplete 44.2 GiB Maya-S")

        // All-incomplete repo returns nil for both weight extraction APIs
        let onlyIncomplete: [[String: Any]] = [
            ["type": "file", "path": "Model-Q4_K_M-00001-of-00004.gguf", "lfs": ["size": 40 * gib]],
            ["type": "file", "path": "Model-Q4_K_M-00002-of-00004.gguf", "lfs": ["size": 40 * gib]],
        ]
        #expect(HuggingFaceCatalogClient.extractGGUFWeights(from: onlyIncomplete) == nil)
        #expect(HuggingFaceCatalogClient.extractAutoGGUFWeightCandidatesGB(from: onlyIncomplete) == nil)

        // Same stem with both unsplit file and incomplete split shard keeps the complete unsplit file
        let mixedUnsplitAndBrokenSplit: [[String: Any]] = [
            ["type": "file", "path": "Model-Q4_K_M.gguf", "lfs": ["size": 20 * gib]],
            ["type": "file", "path": "Model-Q4_K_M-00001-of-00004.gguf", "lfs": ["size": 10 * gib]],
        ]
        let mixedWeights = try #require(HuggingFaceCatalogClient.extractGGUFWeights(from: mixedUnsplitAndBrokenSplit))
        #expect(mixedWeights[.q4_K_M] == 20.0)
    }

    @Test("browseModels maps LLM & ComfyUI categories, sorts, expand[] metadata, trustedQuants merge, TTL cache, and 429 degradation")
    func browseModelsCategoriesSortsMetadataCacheAnd429() async throws {
        let proxyA = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 1080)
        let proxyB = ProxyConfig(routingMode: .externalProxy, portMode: .socks5Only, host: "127.0.0.1", socksPort: 2080)
        let recordedURLs = OSAllocatedUnfairLock<[String]>(initialState: [])
        let failWith429 = OSAllocatedUnfairLock<Bool>(initialState: false)

        let client = HuggingFaceCatalogClient(
            httpTransport: { req, _, hosts, _, _ in
                #expect(hosts == ["huggingface.co"])
                let url = try #require(req.url)
                let urlStr = url.absoluteString
                recordedURLs.withLock { $0.append(urlStr) }

                if failWith429.withLock({ $0 }) {
                    return HTTPByteResponse(statusCode: 429, etag: nil, data: Data(#"{"error":"Too Many Requests"}"#.utf8))
                }

                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let author = items.first(where: { $0.name == "author" })?.value
                let pipeline = items.first(where: { $0.name == "pipeline_tag" })?.value
                let search = items.first(where: { $0.name == "search" })?.value

                if author == "unsloth" {
                    let payload = """
                    [
                      {
                        "id": "unsloth/Qwen3-32B-GGUF",
                        "downloads": 250000,
                        "likes": 910,
                        "trendingScore": 61.5,
                        "pipeline_tag": "text-generation",
                        "gated": false,
                        "lastModified": "2026-04-02T10:00:00.000Z",
                        "tags": ["gguf", "reasoning"],
                        "gguf": {"total": 99999999999, "architecture": "qwen3", "context_length": 40960}
                      },
                      {
                        "id": "unsloth/Shared-Model-GGUF",
                        "downloads": 12000,
                        "likes": 80,
                        "trendingScore": 10.0,
                        "gated": false,
                        "lastModified": "2026-03-01T00:00:00.000Z"
                      }
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                if author == "bartowski" {
                    let payload = """
                    [
                      {
                        "id": "bartowski/DeepSeek-R1-GGUF",
                        "downloads": 410000,
                        "likes": 1250,
                        "trendingScore": 74.0,
                        "pipeline_tag": "text-generation",
                        "gated": false,
                        "lastModified": "2026-04-05T12:00:00.000Z",
                        "tags": ["gguf", "thinking"],
                        "gguf": {"architecture": "qwen2", "qwen2.context_length": 131072}
                      },
                      {
                        "id": "UNSLOTH/shared-model-gguf",
                        "downloads": 5,
                        "likes": 1,
                        "trendingScore": 1.0,
                        "gated": false
                      }
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                if author == "Qwen" {
                    let payload = """
                    [
                      {
                        "id": "Qwen/Qwen3-14B-GGUF",
                        "downloads": 180000,
                        "likes": 640,
                        "trendingScore": 48.0,
                        "pipeline_tag": "text-generation",
                        "gated": false,
                        "lastModified": "2026-04-01T08:00:00.000Z",
                        "gguf": {"architecture": "qwen3", "context_length": 32768}
                      }
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                if pipeline == "image-text-to-text" {
                    let payload = """
                    [
                      {
                        "id": "unsloth/Qwen2.5-VL-7B-Instruct-GGUF",
                        "downloads": 89000,
                        "likes": 430,
                        "trendingScore": 38.2,
                        "pipeline_tag": "image-text-to-text",
                        "gated": false,
                        "lastModified": "2026-04-03T09:00:00.000Z",
                        "tags": ["gguf", "image-text-to-text", "vision"],
                        "gguf": {"architecture": "qwen2vl", "context_length": 32768}
                      }
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                if pipeline == "text-to-image" {
                    let id = (search == "sdxl") ? "stabilityai/stable-diffusion-xl-base-1.0" : "black-forest-labs/FLUX.1-dev"
                    let payload = """
                    [
                      {
                        "id": "\(id)",
                        "downloads": 1950000,
                        "likes": 8200,
                        "trendingScore": 91.0,
                        "pipeline_tag": "text-to-image",
                        "gated": true,
                        "lastModified": "2026-04-04T00:00:00.000Z",
                        "tags": ["safetensors", "text-to-image"]
                      }
                    ]
                    """
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
                }

                let payload = """
                [
                  {
                    "id": "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF",
                    "downloads": 310000,
                    "likes": 1020,
                    "trendingScore": 52.5,
                    "pipeline_tag": "text-generation",
                    "gated": false,
                    "lastModified": "2026-04-02T18:30:00.000Z",
                    "tags": ["gguf", "coding"],
                    "gguf": {"architecture": "qwen2", "context_length": 32768}
                  }
                ]
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(payload.utf8))
            },
            defaultProxyConfigProvider: { proxyA }
        )

        // 1. Local-only `.myModels` & `.notebook` never touch network
        #expect(try await client.browseModels(recipe: .llm, category: .myModels).isEmpty)
        #expect(try await client.browseModels(recipe: .notebook, category: .trending).isEmpty)
        #expect(recordedURLs.withLock { $0.isEmpty })

        // 2. LLM trending verifies expand[], sort=trendingScore, direction=-1, limit clamped <= 24, metadata parsing
        let trending = try await client.browseModels(recipe: .llm, category: .trending, sort: .trending, limit: 99)
        #expect(trending.count == 1)
        #expect(trending[0].repoID == "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF")
        #expect(trending[0].pipelineTag == "text-generation")
        #expect(trending[0].trendingScore == 52.5)
        #expect(trending[0].architecture == "qwen2")
        #expect(trending[0].contextLength == 32_768)
        #expect(trending[0].lastModified == "2026-04-02T18:30:00.000Z")
        #expect(trending[0].tags.contains("coding"))

        let firstURL = try #require(recordedURLs.withLock { $0.last })
        #expect(firstURL.contains("filter=gguf"))
        #expect(firstURL.contains("sort=trendingScore"))
        #expect(firstURL.contains("direction=-1"))
        #expect(firstURL.contains("limit=24"))
        for field in ["gguf", "pipeline_tag", "downloads", "likes", "trendingScore", "gated", "lastModified"] {
            #expect(firstURL.contains("expand%5B%5D=\(field)") || firstURL.contains("expand[]=\(field)"))
        }

        // 3. TTL cache hit on identical request (0 new HTTP calls); sort or proxy switch triggers fresh request
        let countBeforeCacheHit = recordedURLs.withLock { $0.count }
        let cachedTrending = try await client.browseModels(recipe: .llm, category: .trending, sort: .trending, limit: 24)
        #expect(cachedTrending == trending)
        #expect(recordedURLs.withLock { $0.count } == countBeforeCacheHit)

        _ = try await client.browseModels(recipe: .llm, category: .trending, sort: .downloads, limit: 24)
        #expect(recordedURLs.withLock { $0.last }?.contains("sort=downloads") == true)
        _ = try await client.browseModels(recipe: .llm, category: .trending, sort: .trending, proxyConfig: proxyB, limit: 24)
        #expect(recordedURLs.withLock { $0.count } == countBeforeCacheHit + 2)

        // 4. LLM vision, coding (default vs explicit user query), reasoning (default vs explicit user query)
        let vision = try await client.browseModels(recipe: .llm, category: .vision, sort: .trending)
        #expect(vision.first?.pipelineTag == "image-text-to-text")
        #expect(recordedURLs.withLock { $0.last }?.contains("pipeline_tag=image-text-to-text") == true)

        _ = try await client.browseModels(recipe: .llm, category: .coding, sort: .downloads, query: "")
        #expect(recordedURLs.withLock { $0.last }?.contains("search=coder") == true)
        _ = try await client.browseModels(recipe: .llm, category: .coding, sort: .downloads, query: "deepseek")
        let codingCustomURL = try #require(recordedURLs.withLock { $0.last })
        #expect(codingCustomURL.contains("search=deepseek") && !codingCustomURL.contains("search=coder"))

        _ = try await client.browseModels(recipe: .llm, category: .reasoning, sort: .likes, query: "")
        let reasoningURL = try #require(recordedURLs.withLock { $0.last })
        #expect(reasoningURL.contains("search=thinking") && reasoningURL.contains("sort=likes"))

        // 5. LLM trustedQuants merges multi-author parallel requests, deduplicates case-insensitively, and sorts by `sort`
        let beforeTrustedCount = recordedURLs.withLock { $0.count }
        let trusted = try await client.browseModels(recipe: .llm, category: .trustedQuants, sort: .downloads, limit: 24)
        let trustedURLs = recordedURLs.withLock { Array($0[beforeTrustedCount...]) }
        #expect(trustedURLs.contains { $0.contains("author=unsloth") })
        #expect(trustedURLs.contains { $0.contains("author=bartowski") })
        #expect(trustedURLs.contains { $0.contains("author=Qwen") })
        #expect(trusted.count == 4, "Duplicate unsloth/shared-model-gguf must be deduplicated case-insensitively")
        #expect(trusted[0].repoID == "bartowski/DeepSeek-R1-GGUF", "Highest downloads must rank first when sort == .downloads")
        #expect(trusted[0].contextLength == 131_072, "Architecture-prefixed gguf.qwen2.context_length must parse")
        #expect(trusted[1].repoID == "unsloth/Qwen3-32B-GGUF")
        #expect(trusted[2].repoID == "Qwen/Qwen3-14B-GGUF")

        // 6. ComfyUI categories: trending, flux, sdxl
        let comfyTrending = try await client.browseModels(recipe: .comfyui, category: .trending, sort: .recent)
        #expect(comfyTrending.first?.isGated == true)
        let comfyTrendingURL = try #require(recordedURLs.withLock { $0.last })
        #expect(comfyTrendingURL.contains("filter=safetensors") && comfyTrendingURL.contains("pipeline_tag=text-to-image") && comfyTrendingURL.contains("sort=lastModified"))

        _ = try await client.browseModels(recipe: .comfyui, category: .flux, sort: .trending)
        #expect(recordedURLs.withLock { $0.last }?.contains("search=flux") == true)

        let comfySDXL = try await client.browseModels(recipe: .comfyui, category: .sdxl, sort: .trending)
        #expect(comfySDXL.first?.repoID == "stabilityai/stable-diffusion-xl-base-1.0")
        #expect(recordedURLs.withLock { $0.last }?.contains("search=sdxl") == true)

        // 7. HTTP 429 fails loudly and never caches the error (next attempt succeeds)
        failWith429.withLock { $0 = true }
        var saw429Error = false
        do {
            _ = try await client.browseModels(recipe: .llm, category: .trending, sort: .recent, query: "rate-limit-check")
        } catch let err as HTTPClientError {
            if case .networkFailed(let detail) = err, detail.contains("429") { saw429Error = true }
        }
        #expect(saw429Error, "HTTP 429 must propagate a clear rate-limit error")

        failWith429.withLock { $0 = false }
        let recovered = try await client.browseModels(recipe: .llm, category: .trending, sort: .recent, query: "rate-limit-check")
        #expect(!recovered.isEmpty, "Failed 429 call must not poison cache")
    }

    @Test("browseModels skips TTL cache on partial trustedQuants 429 and propagates caller cancellation to in-flight HTTP tasks")
    func browseModelsPartial429NoDirtyCacheAndCancellationPropagation() async throws {
        // 1. Partial 429 in `.trustedQuants` (unsloth succeeds, bartowski & Qwen return 429) must NOT poison browseLRU
        let partial429Active = OSAllocatedUnfairLock<Bool>(initialState: true)
        let callCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let partialClient = HuggingFaceCatalogClient(httpTransport: { req, _, _, _, _ in
            callCount.withLock { $0 += 1 }
            let url = try #require(req.url)
            let author = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "author" })?.value ?? ""
            if partial429Active.withLock({ $0 }) && author != "unsloth" {
                return HTTPByteResponse(statusCode: 429, etag: nil, data: Data(#"{"error":"rate limited"}"#.utf8))
            }
            let body = #"[{"id":"\#(author)/Model-GGUF","downloads":1000,"likes":10,"gated":false}]"#
            return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
        })

        let partial = try await partialClient.browseModels(recipe: .llm, category: .trustedQuants, sort: .downloads)
        #expect(partial.count == 1 && partial[0].repoID == "unsloth/Model-GGUF")
        let callsAfterPartial = callCount.withLock { $0 }
        #expect(callsAfterPartial == 3)

        // Next call after 429 clears MUST refetch (proving partial result was NOT cached!) and return all 3 authors
        partial429Active.withLock { $0 = false }
        let full = try await partialClient.browseModels(recipe: .llm, category: .trustedQuants, sort: .downloads)
        #expect(full.count == 3, "Partial 429 result must not be cached; fresh fetch must return all 3 authors")
        #expect(callCount.withLock { $0 } == 6)

        // Third call after full success hits TTL cache (zero new HTTP calls)
        let cachedFull = try await partialClient.browseModels(recipe: .llm, category: .trustedQuants, sort: .downloads)
        #expect(cachedFull == full)
        #expect(callCount.withLock { $0 } == 6)

        // 2. Cancelling all waiters on an in-flight browse immediately cancels the underlying transport Task
        let startedTransport = OSAllocatedUnfairLock<Bool>(initialState: false)
        let transportSawCancellation = OSAllocatedUnfairLock<Bool>(initialState: false)
        let slowClient = HuggingFaceCatalogClient(httpTransport: { _, _, _, _, _ in
            startedTransport.withLock { $0 = true }
            do {
                try await Task.sleep(for: .seconds(5))
            } catch is CancellationError {
                transportSawCancellation.withLock { $0 = true }
                throw CancellationError()
            }
            return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("[]".utf8))
        })

        let callerTask = Task {
            try await slowClient.browseModels(recipe: .llm, category: .trending, sort: .trending, query: "cancel-me")
        }
        for _ in 0..<100 {
            if startedTransport.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let didStart = startedTransport.withLock { $0 }
        #expect(didStart)
        callerTask.cancel()
        _ = await callerTask.result

        for _ in 0..<100 {
            if transportSawCancellation.withLock({ $0 }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let didCancel = transportSawCancellation.withLock { $0 }
        #expect(didCancel, "Cancelling the sole waiter must propagate cancellation to the underlying HTTP fetch")
    }
}
