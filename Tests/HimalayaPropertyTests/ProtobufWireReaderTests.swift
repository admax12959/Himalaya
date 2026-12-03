import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI
import Testing

@Suite("ProtobufWireReader, ProxyAwareHTTPClient & UsageModuleMark Tests")
struct ProtobufWireReaderTests {

    // MARK: - Test Wire Encoder Helpers

    private static func encodeVarint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                byte |= 0x80
            }
            out.append(byte)
        } while v != 0
        return out
    }

    private static func encodeTag(fieldNumber: UInt32, wireType: UInt8) -> [UInt8] {
        encodeVarint((UInt64(fieldNumber) << 3) | UInt64(wireType & 0x07))
    }

    private static func varintField(_ fieldNumber: UInt32, _ value: UInt64) -> [UInt8] {
        encodeTag(fieldNumber: fieldNumber, wireType: 0) + encodeVarint(value)
    }

    private static func signedVarintField(_ fieldNumber: UInt32, _ value: Int64) -> [UInt8] {
        varintField(fieldNumber, UInt64(bitPattern: value))
    }

    private static func fixed64Field(_ fieldNumber: UInt32, _ value: UInt64) -> [UInt8] {
        var bytes = encodeTag(fieldNumber: fieldNumber, wireType: 1)
        for i in 0..<8 {
            bytes.append(UInt8((value >> UInt64(i * 8)) & 0xFF))
        }
        return bytes
    }

    private static func fixed32Field(_ fieldNumber: UInt32, _ value: UInt32) -> [UInt8] {
        var bytes = encodeTag(fieldNumber: fieldNumber, wireType: 5)
        for i in 0..<4 {
            bytes.append(UInt8((value >> UInt32(i * 8)) & 0xFF))
        }
        return bytes
    }

    private static func lengthDelimitedField(_ fieldNumber: UInt32, _ payload: [UInt8]) -> [UInt8] {
        encodeTag(fieldNumber: fieldNumber, wireType: 2) + encodeVarint(UInt64(payload.count)) + payload
    }

    private static func stringField(_ fieldNumber: UInt32, _ value: String) -> [UInt8] {
        lengthDelimitedField(fieldNumber, Array(value.utf8))
    }

    // MARK: - Low-Level Wire Format Tests

    @Test("readFields decodes varint, fixed64, lengthDelimited, and fixed32 accurately")
    func wireTypesRoundTrip() throws {
        var bytes: [UInt8] = []
        bytes += Self.varintField(1, 0)
        bytes += Self.varintField(2, 127)
        bytes += Self.varintField(3, 128)
        bytes += Self.varintField(4, 300)
        bytes += Self.varintField(5, UInt64.max)
        bytes += Self.fixed64Field(16, 0x0123_4567_89AB_CDEF)
        bytes += Self.stringField(20, "gemini-4-neon")
        bytes += Self.fixed32Field(1000, 0xDEAD_BEEF)

        let fields = try ProtobufWireReader.readFields(from: Data(bytes))
        #expect(fields.count == 8)
        #expect(fields[0] == ProtobufWireField(fieldNumber: 1, value: .varint(0)))
        #expect(fields[1] == ProtobufWireField(fieldNumber: 2, value: .varint(127)))
        #expect(fields[2] == ProtobufWireField(fieldNumber: 3, value: .varint(128)))
        #expect(fields[3] == ProtobufWireField(fieldNumber: 4, value: .varint(300)))
        #expect(fields[4] == ProtobufWireField(fieldNumber: 5, value: .varint(UInt64.max)))
        #expect(fields[5] == ProtobufWireField(fieldNumber: 16, value: .fixed64(0x0123_4567_89AB_CDEF)))
        #expect(fields[6] == ProtobufWireField(fieldNumber: 20, value: .lengthDelimited(Data("gemini-4-neon".utf8))))
        #expect(fields[7] == ProtobufWireField(fieldNumber: 1000, value: .fixed32(0xDEAD_BEEF)))
    }

    @Test("readFields rejects malformed, truncated, oversized, and over-nested blobs fail-closed")
    func boundsAndGuardEnforcement() {
        // Blob size guard
        let oversized = Data(repeating: 0x08, count: 65)
        #expect(throws: ProtobufWireError.blobTooLarge(size: 65, limit: 64)) {
            _ = try ProtobufWireReader.readFields(from: oversized, maxBlobSize: 64)
        }

        // Max nesting depth guard
        #expect(throws: ProtobufWireError.maxNestingDepthExceeded(limit: 16)) {
            _ = try ProtobufWireReader.readFields(from: Data(), depth: 17, maxDepth: 16)
        }

        // Invalid tag (fieldNumber == 0)
        #expect(throws: ProtobufWireError.invalidTag(0)) {
            _ = try ProtobufWireReader.readFields(from: Data([0x00]))
        }

        // Unsupported wire types (3, 4, 6, 7)
        for wt: UInt8 in [3, 4, 6, 7] {
            let tagByte: UInt8 = (1 << 3) | wt
            #expect(throws: ProtobufWireError.unsupportedWireType(wt)) {
                _ = try ProtobufWireReader.readFields(from: Data([tagByte]))
            }
        }

        // Truncated varint (MSB set at EOF)
        #expect(throws: ProtobufWireError.truncatedInput) {
            _ = try ProtobufWireReader.readFields(from: Data([0x08, 0x80]))
        }

        // Overlong varint (>10 bytes / invalid 10th byte > 0x01)
        let overlong = Data([0x08] + Array(repeating: 0x80 as UInt8, count: 9) + [0x02])
        #expect(throws: ProtobufWireError.malformedVarint) {
            _ = try ProtobufWireReader.readFields(from: overlong)
        }
        let elevenBytes = Data([0x08] + Array(repeating: 0x80 as UInt8, count: 10) + [0x00])
        #expect(throws: ProtobufWireError.malformedVarint) {
            _ = try ProtobufWireReader.readFields(from: elevenBytes)
        }

        // Length-delimited overflow / exceeds bounds (including UInt64.max)
        let hugeLen = Data(Self.encodeTag(fieldNumber: 1, wireType: 2) + Self.encodeVarint(UInt64.max))
        #expect(throws: ProtobufWireError.lengthExceedsBounds(length: UInt64.max, remaining: 0)) {
            _ = try ProtobufWireReader.readFields(from: hugeLen)
        }

        let shortLen = Data(Self.encodeTag(fieldNumber: 1, wireType: 2) + Self.encodeVarint(10) + [0x41, 0x42])
        #expect(throws: ProtobufWireError.lengthExceedsBounds(length: 10, remaining: 2)) {
            _ = try ProtobufWireReader.readFields(from: shortLen)
        }

        // Truncated fixed64 and fixed32
        #expect(throws: ProtobufWireError.truncatedInput) {
            _ = try ProtobufWireReader.readFields(from: Data(Self.encodeTag(fieldNumber: 1, wireType: 1) + [1, 2, 3]))
        }
        #expect(throws: ProtobufWireError.truncatedInput) {
            _ = try ProtobufWireReader.readFields(from: Data(Self.encodeTag(fieldNumber: 1, wireType: 5) + [1, 2]))
        }
    }

    @Test("Property-based fuzzing over 500 random/corrupted blobs never crashes or hangs")
    func fuzzCorruptedBlobsImmunity() {
        var rng = SplitMix64(seed: 0x9F07_B00F_2026)

        for _ in 0..<500 {
            let length = rng.nextInt(in: 0...256)
            let raw = Data(rng.randomBytes(count: length))

            do {
                _ = try ProtobufWireReader.readFields(from: raw)
            } catch is ProtobufWireError {
                // Expected fail-closed rejection on malformed random bytes.
            } catch {
                Issue.record("Unexpected non-ProtobufWireError: \(error)")
            }

            do {
                _ = try ProtobufWireReader.parseStepMetadata(from: raw)
            } catch is ProtobufWireError {
                // Expected fail-closed rejection.
            } catch {
                Issue.record("Unexpected error in parseStepMetadata: \(error)")
            }

            do {
                _ = try ProtobufWireReader.parseGenMetadata(from: raw)
            } catch is ProtobufWireError {
                // Expected fail-closed rejection.
            } catch {
                Issue.record("Unexpected error in parseGenMetadata: \(error)")
            }
        }
    }

    // MARK: - AntigravityStepMetadataPayload Tests

    @Test("parseStepMetadata decodes Timestamp and enforces Proto3 zero-value fallback for generationIndex")
    func stepMetadataParsingAndProto3ZeroOmission() throws {
        let expectedSeconds: Int64 = 1_796_150_400 // 2026-12-01T16:00:00Z
        let expectedNanos: Int64 = 500_000_000
        let tsMessage = Self.signedVarintField(1, expectedSeconds) + Self.signedVarintField(2, expectedNanos)

        // Case 1: tag 20 present WITH explicit tag 3 = 7
        let tag20Explicit = Self.varintField(1, 100) + Self.varintField(3, 7) + Self.varintField(4, 1)
        let blob1 = Data(
            Self.lengthDelimitedField(1, tsMessage)
                + Self.lengthDelimitedField(20, tag20Explicit)
        )
        let parsed1 = try ProtobufWireReader.parseStepMetadata(from: blob1)
        let ts1 = try #require(parsed1.timestamp)
        #expect(abs(ts1.timeIntervalSince1970 - 1_796_150_400.5) < 0.0001)
        #expect(parsed1.generationIndex == 7)

        // Case 2 (CRITICAL Proto3 zero omission): tag 20 present with subfields [1, 2, 4] and NO tag 3 -> MUST default to 0!
        let tag20OmittedZero = Self.varintField(1, 1) + Self.varintField(2, 42) + Self.varintField(4, 9)
        let blob2 = Data(
            Self.lengthDelimitedField(1, tsMessage)
                + Self.lengthDelimitedField(20, tag20OmittedZero)
        )
        let parsed2 = try ProtobufWireReader.parseStepMetadata(from: blob2)
        #expect(parsed2.timestamp != nil)
        #expect(parsed2.generationIndex == 0)

        // Case 3: tag 20 present as empty 0-byte submessage -> MUST default to 0!
        let blob3 = Data(Self.lengthDelimitedField(20, []))
        let parsed3 = try ProtobufWireReader.parseStepMetadata(from: blob3)
        #expect(parsed3.timestamp == nil)
        #expect(parsed3.generationIndex == 0)

        // Case 4: tag 20 ABSENT -> generationIndex MUST be nil!
        let blob4 = Data(Self.lengthDelimitedField(1, tsMessage) + Self.varintField(5, 99))
        let parsed4 = try ProtobufWireReader.parseStepMetadata(from: blob4)
        #expect(parsed4.timestamp != nil)
        #expect(parsed4.generationIndex == nil)

        // Case 5: repeated tag 20 merges across occurrences
        let blob5 = Data(
            Self.lengthDelimitedField(20, Self.varintField(1, 10))
                + Self.lengthDelimitedField(20, Self.varintField(3, 12))
        )
        let parsed5 = try ProtobufWireReader.parseStepMetadata(from: blob5)
        #expect(parsed5.generationIndex == 12)
    }

    @Test("parseStepMetadata decodes step-level tag 9 usage and tag 20 -> tag 4 sourceSession string while ignoring legacy varint tag 4")
    func stepMetadataStepUsageAndSourceSession() throws {
        var stepUsageMsg: [UInt8] = []
        stepUsageMsg += Self.varintField(2, 2_805)   // input
        stepUsageMsg += Self.varintField(3, 1_811)   // billedOutput
        stepUsageMsg += Self.varintField(4, 120)     // cacheWrite
        stepUsageMsg += Self.varintField(5, 153_000) // cacheRead
        stepUsageMsg += Self.varintField(9, 1_000)   // thinking
        stepUsageMsg += Self.varintField(10, 900)    // responseOutput -> effectiveOutput = 1_900

        let genRefWithSource = Self.varintField(3, 7) + Self.stringField(4, "00000000-0000-0000-0000-000000000001")
        let blob = Data(
            Self.lengthDelimitedField(9, stepUsageMsg)
                + Self.lengthDelimitedField(20, genRefWithSource)
        )
        let parsed = try ProtobufWireReader.parseStepMetadata(from: blob)
        #expect(parsed.generationIndex == 7)
        #expect(parsed.sourceSession == "00000000-0000-0000-0000-000000000001")
        let usage = try #require(parsed.stepUsage)
        #expect(usage.inputTokens == 2_805)
        #expect(usage.billedOutputTokens == 1_811)
        #expect(usage.cacheWriteTokens == 120)
        #expect(usage.cacheReadTokens == 153_000)
        #expect(usage.thinkingTokens == 1_000)
        #expect(usage.responseOutputTokens == 900)
        #expect(usage.effectiveOutputTokens == 1_900)

        // Legacy varint tag 4 on tag 20 MUST NOT be misread as sourceSession
        let legacyGenRef = Self.varintField(3, 5) + Self.varintField(4, 999)
        let legacyParsed = try ProtobufWireReader.parseStepMetadata(from: Data(Self.lengthDelimitedField(20, legacyGenRef)))
        #expect(legacyParsed.generationIndex == 5)
        #expect(legacyParsed.sourceSession == nil)
    }

    // MARK: - AntigravityGenMetadataPayload Tests

    @Test("parseGenMetadata extracts model, durations, token usage, and ignores vendor enum #6")
    func genMetadataFullExtraction() throws {
        let ttftDuration = Self.signedVarintField(1, 1) + Self.signedVarintField(2, 250_000_000) // 1250 ms
        let streamingDuration = Self.signedVarintField(1, 4) + Self.signedVarintField(2, 789_000_000) // 4789 ms

        var usageMsg: [UInt8] = []
        usageMsg += Self.signedVarintField(1, 42) // modelEnum
        usageMsg += Self.signedVarintField(2, 12_345) // inputTokens
        usageMsg += Self.signedVarintField(3, 1_500) // outputTokens (900 + 600)
        usageMsg += Self.signedVarintField(4, 2_000) // cacheWriteTokens
        usageMsg += Self.signedVarintField(5, 80_000) // cacheReadTokens
        usageMsg += Self.signedVarintField(6, 26) // Vendor enum (Anthropic=26) — MUST be ignored
        usageMsg += Self.signedVarintField(9, 900) // thinkingTokens
        usageMsg += Self.signedVarintField(10, 600) // responseOutputTokens
        usageMsg += Self.stringField(11, "resp_abc123") // responseId

        var responseMsg: [UInt8] = []
        responseMsg += Self.stringField(19, "gemini-4-neon")
        responseMsg += Self.stringField(21, "Gemini 4 Neon (High)")
        responseMsg += Self.lengthDelimitedField(11, ttftDuration)
        responseMsg += Self.lengthDelimitedField(12, streamingDuration)
        responseMsg += Self.lengthDelimitedField(4, usageMsg)

        let blob = Data(Self.lengthDelimitedField(1, responseMsg))
        let parsed = try ProtobufWireReader.parseGenMetadata(from: blob)

        #expect(parsed.canonicalModel == "gemini-4-neon")
        #expect(parsed.displayLabel == "Gemini 4 Neon (High)")
        #expect(parsed.ttftMs == 1_250)
        #expect(parsed.streamingMs == 4_789)
        #expect(parsed.modelEnum == 42)
        #expect(parsed.inputTokens == 12_345)
        #expect(parsed.outputTokens == 1_500)
        #expect(parsed.cacheWriteTokens == 2_000)
        #expect(parsed.cacheReadTokens == 80_000)
        #expect(parsed.thinkingTokens == 900)
        #expect(parsed.responseOutputTokens == 600)
        #expect(parsed.responseId == "resp_abc123")
        #expect(parsed.hasUsageField)
        #expect(parsed.hasExplicitCacheFields)
    }

    @Test("parseGenMetadata distinguishes cold-start usage, missing usage, negative varints, and duration overflow")
    func genMetadataEdgeCases() throws {
        // Cold-start turn: tag 4 present with input/output, vendor enum #6=24 (Google), NO #4/#5 cache fields
        let coldUsage = Self.signedVarintField(2, 5_000)
            + Self.signedVarintField(3, 300)
            + Self.signedVarintField(6, 24)
        let coldResponse = Self.stringField(19, "claude-opus-4-6")
            + Self.lengthDelimitedField(11, []) // empty Duration = 0ms
            + Self.lengthDelimitedField(4, coldUsage)
        let coldParsed = try ProtobufWireReader.parseGenMetadata(from: Data(Self.lengthDelimitedField(1, coldResponse)))

        #expect(coldParsed.canonicalModel == "claude-opus-4-6")
        #expect(coldParsed.ttftMs == 0)
        #expect(coldParsed.streamingMs == nil)
        #expect(coldParsed.inputTokens == 5_000)
        #expect(coldParsed.outputTokens == 300)
        #expect(coldParsed.cacheWriteTokens == 0)
        #expect(coldParsed.cacheReadTokens == 0)
        #expect(coldParsed.hasUsageField)
        #expect(!coldParsed.hasExplicitCacheFields)

        // Missing tag 4 altogether
        let noUsageResponse = Self.stringField(19, "gemini-3.8-flash")
        let noUsageParsed = try ProtobufWireReader.parseGenMetadata(from: Data(Self.lengthDelimitedField(1, noUsageResponse)))
        #expect(noUsageParsed.canonicalModel == "gemini-3.8-flash")
        #expect(!noUsageParsed.hasUsageField)
        #expect(!noUsageParsed.hasExplicitCacheFields)

        // Corrupted negative token varints clamp to 0; overflowing Duration returns nil safely
        let overflowDuration = Self.signedVarintField(1, Int64.max) + Self.signedVarintField(2, 999_000_000)
        let negativeUsage = Self.signedVarintField(2, -42) + Self.signedVarintField(3, -1)
        let badResponse = Self.lengthDelimitedField(11, overflowDuration)
            + Self.lengthDelimitedField(4, negativeUsage)
        let badParsed = try ProtobufWireReader.parseGenMetadata(from: Data(Self.lengthDelimitedField(1, badResponse)))
        #expect(badParsed.ttftMs == nil)
        #expect(badParsed.inputTokens == 0)
        #expect(badParsed.outputTokens == 0)
    }

    // MARK: - ProxyAwareHTTPClient Tests

    private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
        struct StubResponse: Sendable {
            let statusCode: Int
            let headers: [String: String]
            let chunks: [Data]
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var routes: [String: StubResponse] = [:]

        static func register(path: String, response: StubResponse) {
            lock.lock()
            routes[path] = response
            lock.unlock()
        }

        static func unregister(path: String) {
            lock.lock()
            routes.removeValue(forKey: path)
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "himalaya-stub.test"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func startLoading() {
            guard let url = request.url else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }

            Self.lock.lock()
            let stub = Self.routes[url.path]
            Self.lock.unlock()

            guard let stub else {
                client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
                return
            }

            let http = HTTPURLResponse(
                url: url,
                statusCode: stub.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            for chunk in stub.chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(), delegateQueue: nil)
    }

    @Test("ProxyAwareHTTPClient handles 200, 304 Not Modified, streaming size limits, and HTTPS enforcement")
    func proxyAwareHTTPClientContracts() async throws {
        let session = makeStubSession()
        defer { session.finishTasksAndInvalidate() }

        // 1. 200 OK with ETag and multi-chunk payload
        let okPath = "/ok-\(UUID().uuidString)"
        StubURLProtocol.register(
            path: okPath,
            response: .init(
                statusCode: 200,
                headers: ["ETag": "\"v1-etag\""],
                chunks: [Data("hello ".utf8), Data("himalaya".utf8)]
            )
        )
        defer { StubURLProtocol.unregister(path: okPath) }

        let okURL = URL(string: "https://himalaya-stub.test\(okPath)")!
        let okResponse = try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: URLRequest(url: okURL),
            using: session,
            maxBytes: 14 // exact size succeeds
        )
        #expect(okResponse.statusCode == 200)
        #expect(okResponse.etag == "\"v1-etag\"")
        #expect(okResponse.data == Data("hello himalaya".utf8))

        // 2. 304 Not Modified returns cleanly with empty data and preserved ETag
        let notModifiedPath = "/304-\(UUID().uuidString)"
        StubURLProtocol.register(
            path: notModifiedPath,
            response: .init(
                statusCode: 304,
                headers: ["ETag": "\"cached-etag\""],
                chunks: []
            )
        )
        defer { StubURLProtocol.unregister(path: notModifiedPath) }

        let notModifiedURL = URL(string: "https://himalaya-stub.test\(notModifiedPath)")!
        let notModifiedResponse = try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: URLRequest(url: notModifiedURL),
            using: session,
            maxBytes: 1024
        )
        #expect(notModifiedResponse.statusCode == 304)
        #expect(notModifiedResponse.etag == "\"cached-etag\"")
        #expect(notModifiedResponse.data.isEmpty)

        // 3. Streaming response exceeding maxBytes (without Content-Length) aborts with .responseTooLarge(limit:)
        let largePath = "/large-\(UUID().uuidString)"
        StubURLProtocol.register(
            path: largePath,
            response: .init(
                statusCode: 200,
                headers: [:],
                chunks: [Data(repeating: 0x41, count: 64), Data(repeating: 0x42, count: 64)]
            )
        )
        defer { StubURLProtocol.unregister(path: largePath) }

        let largeURL = URL(string: "https://himalaya-stub.test\(largePath)")!
        await #expect(throws: HTTPClientError.responseTooLarge(limit: 100)) {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: URLRequest(url: largeURL),
                using: session,
                maxBytes: 100
            )
        }

        // 3b. Response declaring Content-Length > maxBytes aborts immediately on response headers
        let headerLargePath = "/header-large-\(UUID().uuidString)"
        StubURLProtocol.register(
            path: headerLargePath,
            response: .init(
                statusCode: 200,
                headers: ["Content-Length": "4096"],
                chunks: [Data(repeating: 0x43, count: 64)]
            )
        )
        defer { StubURLProtocol.unregister(path: headerLargePath) }

        let headerLargeURL = URL(string: "https://himalaya-stub.test\(headerLargePath)")!
        await #expect(throws: HTTPClientError.responseTooLarge(limit: 1024)) {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: URLRequest(url: headerLargeURL),
                using: session,
                maxBytes: 1024
            )
        }

        // 3c. Large multi-chunk streaming (6 MiB across 96x64 KiB chunks) completes with exact fidelity
        let bulkPath = "/bulk-\(UUID().uuidString)"
        let chunk64K = Data(repeating: 0x5A, count: 64 * 1024)
        let bulkChunks = Array(repeating: chunk64K, count: 96) // 6 MiB
        StubURLProtocol.register(
            path: bulkPath,
            response: .init(
                statusCode: 200,
                headers: ["Content-Length": "\(96 * 64 * 1024)", "ETag": "\"bulk-v1\""],
                chunks: bulkChunks
            )
        )
        defer { StubURLProtocol.unregister(path: bulkPath) }

        let bulkURL = URL(string: "https://himalaya-stub.test\(bulkPath)")!
        let bulkResponse = try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: URLRequest(url: bulkURL),
            using: session,
            maxBytes: ProxyAwareHTTPClient.defaultMaxResponseBytes
        )
        #expect(bulkResponse.statusCode == 200)
        #expect(bulkResponse.etag == "\"bulk-v1\"")
        #expect(bulkResponse.data.count == 96 * 64 * 1024)

        // 3d. ProtobufWireReader clamps Int64.max token counts to safe physical ceiling
        let hugeUsage = Self.signedVarintField(2, Int64.max) + Self.signedVarintField(3, Int64.max)
        let hugeGenBlob = Data(Self.lengthDelimitedField(1, Self.lengthDelimitedField(4, hugeUsage)))
        let parsedHuge = try ProtobufWireReader.parseGenMetadata(from: hugeGenBlob)
        #expect(parsedHuge.inputTokens == UsageTokenLimits.maxTokensPerField)
        #expect(parsedHuge.outputTokens == UsageTokenLimits.maxTokensPerField)

        // 4. Non-HTTPS URL rejected fail-closed
        let insecureReq = URLRequest(url: URL(string: "http://himalaya-stub.test/insecure")!)
        await #expect(throws: HTTPClientError.insecureURL("http://himalaya-stub.test/insecure")) {
            _ = try await ProxyAwareHTTPClient.fetchBytesLimited(
                request: insecureReq,
                using: session,
                maxBytes: 1024
            )
        }

        // 5. makeEphemeralSession configures SOCKS5 proxy and validates ProxyConfig
        let validProxy = ProxyConfig(host: "127.0.0.1", mixedPort: 2081)
        let proxiedSession = try ProxyAwareHTTPClient.makeEphemeralSession(
            proxyConfig: validProxy,
            requestTimeout: 15,
            resourceTimeout: 45
        )
        defer { proxiedSession.finishTasksAndInvalidate() }
        #expect(proxiedSession.configuration.proxyConfigurations.count == 1)
        #expect(proxiedSession.configuration.timeoutIntervalForRequest == 15)
        #expect(proxiedSession.configuration.timeoutIntervalForResource == 45)

        let invalidProxy = ProxyConfig(host: "", mixedPort: 0)
        #expect {
            _ = try ProxyAwareHTTPClient.makeEphemeralSession(proxyConfig: invalidProxy)
        } throws: { error in
            if case HTTPClientError.invalidProxyConfiguration = error {
                return true
            }
            return false
        }
    }

    @Test("HTTPSOnlyRedirectDelegate allows HTTPS redirects and blocks HTTP downgrades")
    func httpsOnlyRedirectDelegateBehavior() async {
        let delegate = HTTPSOnlyRedirectDelegate()
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }

        let originURL = URL(string: "https://models.dev/api.json")!
        let dummyTask = session.dataTask(with: originURL)
        let redirectHTTP = HTTPURLResponse(
            url: originURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!

        let httpsTarget = URLRequest(url: URL(string: "https://cdn.models.dev/api.json")!)
        let allowedRequest: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: redirectHTTP,
                newRequest: httpsTarget
            ) { result in
                continuation.resume(returning: result)
            }
        }
        #expect(allowedRequest?.url == httpsTarget.url)

        let httpDowngrade = URLRequest(url: URL(string: "http://evil.example/api.json")!)
        let blockedRequest: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(
                session,
                task: dummyTask,
                willPerformHTTPRedirection: redirectHTTP,
                newRequest: httpDowngrade
            ) { result in
                continuation.resume(returning: result)
            }
        }
        #expect(blockedRequest == nil)
    }

    // MARK: - UsageModuleMark Tests

    @Test("UsageModuleMark and UsageModuleMarkShape satisfy Equatable, Sendable, and non-empty vector geometry")
    func usageModuleMarkContracts() {
        let u1 = UsageModuleMark(size: 16, isSelected: true)
        let u2 = UsageModuleMark(size: 16, isSelected: true)
        let u3 = UsageModuleMark(size: 16, isSelected: false)
        #expect(u1 == u2)
        #expect(u1 != u3)
        let _: any Sendable = u1

        let shape = UsageModuleMarkShape()
        let _: any Sendable = shape
        #expect(shape == UsageModuleMarkShape())
        #expect(!shape.path(in: CGRect(x: 0, y: 0, width: 16, height: 16)).isEmpty)
        #expect(shape.path(in: .zero).isEmpty)
    }
}
