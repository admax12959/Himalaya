public import Foundation
public import HimalayaCore
import Network
import Security
import os

/// Minimal, fail-closed HTTPS/1.1 client over a raw RFC 1928 SOCKS5h tunnel (`ATYP=0x03` remote DNS).
///
/// Protocol stack (bottom -> top):
/// `TCP (proxyHost:proxyPort)` -> `SOCKS5h Framer (no-auth + CONNECT ATYP=0x03 targetHost:targetPort)`
/// -> `NWProtocolTLS (SNI = targetHost, ALPN = http/1.1, system trust)` -> `HTTP/1.1`.
///
/// Bypasses `URLSession` / CFNetwork proxy configuration quirks completely so mixed / SOCKS5-only
/// local proxies (with macOS system proxy disabled) are guaranteed to carry every probe through the
/// configured tunnel with remote DNS resolution.
public enum Socks5hHTTPSClient {
    public static let maxHeaderBytes: Int = 32 * 1024

    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.network.socks5h",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Performs a bounded HTTPS GET request strictly through `proxyConfig`'s SOCKS5 port using
    /// raw SOCKS5h (`ATYP=0x03` domain connect) + TLS (SNI) + HTTP/1.1.
    public static func fetchBytesLimited(
        request: URLRequest,
        proxyConfig: ProxyConfig,
        allowedHosts: Set<String>? = nil,
        maxBytes: Int64 = ProxyAwareHTTPClient.defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 8.0
    ) async throws -> HTTPByteResponse {
        try await executeRequest(
            request: request,
            proxyConfig: proxyConfig,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout,
            stopAfterHeaders: false
        )
    }

    /// Performs a pure TTFB header-only HTTPS probe over raw SOCKS5h (`ATYP=0x03` remote DNS).
    /// Completes immediately upon receiving the final HTTP/1.x status line and headers (`\r\n\r\n`),
    /// discarding any response body so large HTML/JSON pages NEVER fail with `responseTooLarge`.
    public static func probeHeadersOnly(
        request: URLRequest,
        proxyConfig: ProxyConfig,
        allowedHosts: Set<String>? = nil,
        requestTimeout: TimeInterval = 5.0
    ) async throws -> HTTPByteResponse {
        try await executeRequest(
            request: request,
            proxyConfig: proxyConfig,
            allowedHosts: allowedHosts,
            maxBytes: 0,
            requestTimeout: requestTimeout,
            stopAfterHeaders: true
        )
    }

    private static func executeRequest(
        request: URLRequest,
        proxyConfig: ProxyConfig,
        allowedHosts: Set<String>?,
        maxBytes: Int64,
        requestTimeout: TimeInterval,
        stopAfterHeaders: Bool
    ) async throws -> HTTPByteResponse {
        try Task.checkCancellation()

        let validatedTarget = try validateTargetURL(request.url, allowedHosts: allowedHosts)
        do {
            try proxyConfig.validate()
        } catch {
            throw HTTPClientError.invalidProxyConfiguration("Invalid proxy configuration: \(error)")
        }

        let rawProxyHost = proxyConfig.normalizedHost
        let effectiveProxyHost = (rawProxyHost.lowercased() == "localhost") ? "127.0.0.1" : rawProxyHost
        let socksPort = proxyConfig.effectiveSocksPort
        guard (1...65535).contains(socksPort) else {
            throw HTTPClientError.invalidProxyConfiguration("Invalid SOCKS5 proxy port \(socksPort)")
        }

        let wireRequest = try buildHTTPRequestData(
            request: request,
            targetHost: validatedTarget.host,
            targetPort: validatedTarget.port,
            requestTarget: validatedTarget.requestTarget
        )

        let effectiveTimeout = max(0.5, requestTimeout)
        let effectiveMaxBytes = max(0, maxBytes)

        let operation = Socks5hRequestOperation(
            proxyHost: effectiveProxyHost,
            proxyPort: UInt16(socksPort),
            targetHost: validatedTarget.host,
            targetPort: validatedTarget.port,
            requestData: wireRequest,
            maxBytes: effectiveMaxBytes,
            timeout: effectiveTimeout,
            stopAfterHeaders: stopAfterHeaders
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(on: ioQueue, continuation: continuation)
            }
        } onCancel: {
            operation.cancel()
        }
    }

    // MARK: - Pure RFC 1928 & HTTP/1.1 Wire Helpers (Directly Unit-Testable)

    public struct ValidatedHTTPSTarget: Sendable, Equatable {
        public let host: String
        public let port: UInt16
        public let requestTarget: String
    }

    public static func validateTargetURL(
        _ url: URL?,
        allowedHosts: Set<String>? = nil
    ) throws -> ValidatedHTTPSTarget {
        guard let url,
              url.scheme?.lowercased() == "https",
              let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty
        else {
            throw HTTPClientError.insecureURL(url?.absoluteString ?? "")
        }

        let lowerHost = rawHost.lowercased()
        if let allowedHosts {
            let normalizedAllowed = Set(allowedHosts.map { $0.lowercased() })
            guard normalizedAllowed.contains(lowerHost) else {
                throw HTTPClientError.insecureURL(url.absoluteString)
            }
        }

        let portInt = url.port ?? 443
        guard (1...65535).contains(portInt) else {
            throw HTTPClientError.insecureURL(url.absoluteString)
        }

        let hostUTF8Count = lowerHost.utf8.count
        guard (1...255).contains(hostUTF8Count) else {
            throw HTTPClientError.insecureURL(url.absoluteString)
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            throw HTTPClientError.insecureURL(url.absoluteString)
        }
        let encodedPath = components.percentEncodedPath
        var target = encodedPath.isEmpty ? "/" : encodedPath
        if let encodedQuery = components.percentEncodedQuery, !encodedQuery.isEmpty {
            target += "?\(encodedQuery)"
        }
        guard !target.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            throw HTTPClientError.insecureURL(url.absoluteString)
        }
        return ValidatedHTTPSTarget(host: lowerHost, port: UInt16(portInt), requestTarget: target)
    }

    /// Encodes an RFC 1928 SOCKS5 `CONNECT` request strictly with `ATYP = 0x03` (domain name)
    /// so DNS resolution always happens remotely at the SOCKS5 proxy.
    public static func encodeSocks5hConnectRequest(host: String, port: UInt16) throws -> [UInt8] {
        let hostBytes = Array(host.utf8)
        guard !hostBytes.isEmpty, hostBytes.count <= 255 else {
            throw HTTPClientError.networkFailed("SOCKS5h target hostname length out of range (\(hostBytes.count))")
        }
        var frame: [UInt8] = [
            0x05, // VER: SOCKS5
            0x01, // CMD: CONNECT
            0x00, // RSV
            0x03, // ATYP: DOMAINNAME (remote DNS)
            UInt8(hostBytes.count)
        ]
        frame.append(contentsOf: hostBytes)
        frame.append(UInt8(port >> 8))
        frame.append(UInt8(port & 0xFF))
        return frame
    }

    /// Describes an RFC 1928 SOCKS5 reply code (`REP`) for diagnostics.
    public static func describeSocks5ReplyCode(_ code: UInt8) -> String {
        switch code {
        case 0x00: return "succeeded"
        case 0x01: return "general SOCKS server failure"
        case 0x02: return "connection not allowed by ruleset"
        case 0x03: return "network unreachable"
        case 0x04: return "host unreachable"
        case 0x05: return "connection refused"
        case 0x06: return "TTL expired"
        case 0x07: return "command not supported"
        case 0x08: return "address type not supported"
        default: return "SOCKS5 error code 0x\(String(code, radix: 16))"
        }
    }

    /// Validates an outbound HTTP header value against CR/LF/NUL injection at the Unicode scalar level
    /// (avoiding Swift `Character`-level `"\r\n"` grapheme-cluster bypasses).
    public static func validateHeaderValue(_ value: String) throws -> String {
        let hasForbiddenScalar = value.unicodeScalars.contains { scalar in
            scalar.value == 0x0D || scalar.value == 0x0A || scalar.value == 0x00
        }
        guard !hasForbiddenScalar else {
            throw HTTPClientError.networkFailed("Invalid CR/LF/NUL control characters in HTTP header value")
        }
        return value
    }

    /// Builds a minimal HTTP/1.1 GET wire request (`Accept-Encoding: identity`, `Connection: close`).
    public static func buildHTTPRequestData(
        request: URLRequest,
        targetHost: String,
        targetPort: UInt16,
        requestTarget: String
    ) throws -> Data {
        let method = (request.httpMethod ?? "GET").uppercased()
        guard method == "GET" else {
            throw HTTPClientError.networkFailed("Socks5hHTTPSClient supports GET only (got \(method))")
        }
        guard !requestTarget.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }) else {
            throw HTTPClientError.insecureURL(requestTarget)
        }

        let hostHeader = (targetPort == 443) ? targetHost : "\(targetHost):\(targetPort)"
        let rawUserAgent = request.value(forHTTPHeaderField: "User-Agent") ?? "Himalaya-Diagnostics"
        let userAgent = try validateHeaderValue(rawUserAgent)
        let reservedHeaders: Set<String> = [
            "host", "connection", "accept-encoding", "user-agent", "content-length", "transfer-encoding"
        ]

        var lines: [String] = [
            "\(method) \(requestTarget) HTTP/1.1",
            "Host: \(hostHeader)",
            "User-Agent: \(userAgent)",
            "Accept: */*",
            "Accept-Encoding: identity",
            "Connection: close"
        ]

        if let allHeaders = request.allHTTPHeaderFields {
            for (name, value) in allHeaders.sorted(by: { $0.key.lowercased() < $1.key.lowercased() }) {
                let lower = name.lowercased()
                guard !reservedHeaders.contains(lower) else { continue }
                let invalidName = name.unicodeScalars.contains { $0.value <= 0x20 || $0.value >= 0x7F || $0 == ":" }
                guard !invalidName, let safeValue = try? validateHeaderValue(value) else {
                    continue
                }
                lines.append("\(name): \(safeValue)")
            }
        }

        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    public struct ParsedHTTPHead: Sendable, Equatable {
        public let statusCode: Int
        public let contentLength: Int64?
        public let isChunked: Bool
        public let etag: String?
        public let retryAfterSeconds: TimeInterval?
        public let rateLimitResetEpoch: TimeInterval?
        public let bodyStartIndex: Int
    }

    /// Parses an HTTP/1.x status line and headers up to `\r\n\r\n`.
    /// Returns `nil` when `\r\n\r\n` has not been received yet.
    public static func parseHTTPResponseHead(from buffer: Data) throws -> ParsedHTTPHead? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = buffer.range(of: delimiter) else {
            if buffer.count > maxHeaderBytes {
                throw HTTPClientError.invalidHTTPResponse
            }
            return nil
        }

        let headerSlice = buffer[buffer.startIndex..<range.lowerBound]
        guard let headerText = String(data: headerSlice, encoding: .isoLatin1) else {
            throw HTTPClientError.invalidHTTPResponse
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let statusLine = lines.first else {
            throw HTTPClientError.invalidHTTPResponse
        }
        let statusParts = statusLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard statusParts.count >= 2,
              statusParts[0].hasPrefix("HTTP/1."),
              let statusCode = Int(statusParts[1]),
              (100...599).contains(statusCode)
        else {
            throw HTTPClientError.invalidHTTPResponse
        }

        var contentLength: Int64?
        var isChunked = false
        var etag: String?
        var retryAfterSeconds: TimeInterval?
        var rateLimitResetEpoch: TimeInterval?

        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "content-length":
                if let parsed = Int64(value), parsed >= 0 {
                    contentLength = parsed
                }
            case "transfer-encoding":
                if value.lowercased().contains("chunked") {
                    isChunked = true
                }
            case "etag":
                if !value.isEmpty {
                    etag = value
                }
            case "retry-after":
                if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
                    retryAfterSeconds = seconds
                }
            case "x-ratelimit-reset":
                if let epoch = TimeInterval(value), epoch.isFinite, epoch > 0 {
                    rateLimitResetEpoch = epoch
                }
            default:
                break
            }
        }

        return ParsedHTTPHead(
            statusCode: statusCode,
            contentLength: isChunked ? nil : contentLength,
            isChunked: isChunked,
            etag: etag,
            retryAfterSeconds: retryAfterSeconds,
            rateLimitResetEpoch: rateLimitResetEpoch,
            bodyStartIndex: buffer.distance(from: buffer.startIndex, to: range.upperBound)
        )
    }

    public enum ChunkedDecodeOutcome: Sendable, Equatable {
        case incomplete
        case complete(Data)
    }

    /// Upper bound on raw wire bytes buffered for a `Transfer-Encoding: chunked` body before failing closed.
    public static func maxRawChunkedBufferBytes(forMaxDecodedBytes maxBytes: Int64) -> Int64 {
        let clamped = max(0, maxBytes)
        let (doubled, overflow1) = clamped.multipliedReportingOverflow(by: 2)
        let base = overflow1 ? Int64.max : doubled
        let framingOverhead: Int64 = 64 * 1024
        let (sum, overflow2) = base.addingReportingOverflow(framingOverhead)
        return overflow2 ? Int64.max : sum
    }

    /// Incrementally validates and decodes an HTTP/1.1 `Transfer-Encoding: chunked` body
    /// while enforcing `maxBytes` and a bounded raw wire buffer cap.
    public static func decodeChunkedBody(_ rawBody: Data, maxBytes: Int64) throws -> ChunkedDecodeOutcome {
        let rawCap = maxRawChunkedBufferBytes(forMaxDecodedBytes: maxBytes)
        if Int64(rawBody.count) > rawCap {
            throw HTTPClientError.responseTooLarge(limit: maxBytes)
        }
        var decoded = Data()
        var cursor = rawBody.startIndex
        let crlf = Data([0x0D, 0x0A])

        while true {
            guard let lineEnd = rawBody.range(of: crlf, in: cursor..<rawBody.endIndex) else {
                return .incomplete
            }
            let sizeSlice = rawBody[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeSlice, encoding: .ascii) else {
                throw HTTPClientError.invalidHTTPResponse
            }
            let hexToken = sizeLine.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            guard !hexToken.isEmpty, let chunkSize = Int(hexToken, radix: 16), chunkSize >= 0 else {
                throw HTTPClientError.invalidHTTPResponse
            }

            let dataStart = lineEnd.upperBound
            if chunkSize == 0 {
                // Consume optional trailer headers terminated by CRLF (or immediate CRLF when no trailers).
                if dataStart == rawBody.endIndex {
                    return .incomplete
                }
                if rawBody[dataStart...].starts(with: crlf) {
                    return .complete(decoded)
                }
                let trailerEnd = Data([0x0D, 0x0A, 0x0D, 0x0A])
                if rawBody.range(of: trailerEnd, in: dataStart..<rawBody.endIndex) != nil {
                    return .complete(decoded)
                }
                return .incomplete
            }

            let (nextTotal, overflow) = Int64(decoded.count).addingReportingOverflow(Int64(chunkSize))
            if overflow || nextTotal > maxBytes {
                throw HTTPClientError.responseTooLarge(limit: maxBytes)
            }

            guard let dataEnd = rawBody.index(dataStart, offsetBy: chunkSize, limitedBy: rawBody.endIndex),
                  let afterCRLF = rawBody.index(dataEnd, offsetBy: 2, limitedBy: rawBody.endIndex)
            else {
                return .incomplete
            }

            guard rawBody[dataEnd..<afterCRLF] == crlf else {
                throw HTTPClientError.invalidHTTPResponse
            }

            decoded.append(rawBody[dataStart..<dataEnd])
            cursor = afterCRLF
        }
    }
}

// MARK: - Per-Connection Raw SOCKS5h + TLS NWConnection Operation

private final class Socks5hRequestOperation: @unchecked Sendable {
    private enum LifecycleState {
        case idle
        case running
        case finished
    }

    private enum FramerState {
        case awaitingGreetingReply
        case awaitingConnectHeader
        case awaitingDomainLength
        case awaitingAddressTail(remaining: Int)
        case passedThrough
        case failed
    }

    private struct SharedState {
        var lifecycle: LifecycleState = .idle
        var continuation: CheckedContinuation<HTTPByteResponse, any Error>?
        var connection: nw_connection_t?
        var timeoutItem: DispatchWorkItem?
        var framerFailureReason: String?
        var receiveBuffer = Data()
        var parsedHead: Socks5hHTTPSClient.ParsedHTTPHead?
        var requestSent: Bool = false
    }

    private let proxyHost: String
    private let proxyPort: UInt16
    private let targetHost: String
    private let targetPort: UInt16
    private let requestData: Data
    private let maxBytes: Int64
    private let timeout: TimeInterval
    private let stopAfterHeaders: Bool
    private let lock = NSLock()
    private var shared = SharedState()

    init(
        proxyHost: String,
        proxyPort: UInt16,
        targetHost: String,
        targetPort: UInt16,
        requestData: Data,
        maxBytes: Int64,
        timeout: TimeInterval,
        stopAfterHeaders: Bool = false
    ) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.requestData = requestData
        self.maxBytes = maxBytes
        self.timeout = timeout
        self.stopAfterHeaders = stopAfterHeaders
    }

    func start(
        on queue: DispatchQueue,
        continuation: CheckedContinuation<HTTPByteResponse, any Error>
    ) {
        lock.lock()
        guard shared.lifecycle == .idle else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        shared.lifecycle = .running
        shared.continuation = continuation
        lock.unlock()

        let endpoint = nw_endpoint_create_host(proxyHost, String(proxyPort))
        let parameters = makeParameters()
        let connection = nw_connection_create(endpoint, parameters)

        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.finish(with: .failure(HTTPClientError.networkFailed("SOCKS5h request timed out")))
        }

        lock.lock()
        guard shared.lifecycle == .running else {
            lock.unlock()
            nw_connection_cancel(connection)
            return
        }
        shared.connection = connection
        shared.timeoutItem = timeoutItem
        lock.unlock()

        queue.asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

        nw_connection_set_queue(connection, queue)
        nw_connection_set_state_changed_handler(connection) { [weak self] newState, nwError in
            guard let self else { return }
            switch newState {
            case nw_connection_state_ready:
                self.sendHTTPRequestAndRead(on: connection)
            case nw_connection_state_waiting:
                // Fail fast on unreachable proxy rather than hanging until timeout.
                let reason = self.describeFailure(nwError: nwError)
                self.finish(with: .failure(HTTPClientError.networkFailed(reason)))
            case nw_connection_state_failed:
                let reason = self.describeFailure(nwError: nwError)
                self.finish(with: .failure(HTTPClientError.networkFailed(reason)))
            case nw_connection_state_cancelled:
                self.finish(with: .failure(CancellationError()))
            default:
                break
            }
        }
        nw_connection_start(connection)
    }

    func cancel() {
        finish(with: .failure(CancellationError()))
    }

    // MARK: - Protocol Stack Assembly (TCP -> SOCKS5h Framer -> Dynamic TLS on CONNECT Ready)

    private func makeParameters() -> nw_parameters_t {
        // Use `nw_parameters_create()` + explicit TCP transport rather than
        // `nw_parameters_create_secure_tcp(_nw_parameters_configure_protocol_disable, ...)`:
        // Swift bridges C block sentinels through a thunk, breaking Network.framework's
        // pointer-identity check and silently enabling TLS underneath the SOCKS5h framer.
        let parameters = nw_parameters_create()
        let stack = nw_parameters_copy_default_protocol_stack(parameters)

        let tcpOptions = nw_tcp_create_options()
        nw_tcp_options_set_no_delay(tcpOptions, true)
        nw_protocol_stack_set_transport_protocol(stack, tcpOptions)

        // Place ONLY the SOCKS5h Framer above TCP initially; once `CONNECT ATYP=0x03` succeeds,
        // the framer dynamically prepends TLS above itself via `nw_framer_prepend_application_protocol`
        // before calling `nw_framer_mark_ready` (guaranteeing zero TLS bytes prior to tunnel ready).
        let framerOptions = makeSocks5hFramerOptions()
        nw_protocol_stack_prepend_application_protocol(stack, framerOptions)

        return parameters
    }

    private func makeSocks5hFramerOptions() -> nw_protocol_options_t {
        let capturedHost = targetHost
        let capturedPort = targetPort

        let definition = nw_framer_create_definition(
            "dev.himalaya.socks5h",
            UInt32(NW_FRAMER_CREATE_FLAGS_DEFAULT)
        ) { [weak self] framer in
            let framerStateLock = OSAllocatedUnfairLock<FramerState>(initialState: .awaitingGreetingReply)

            func failFramer(_ reason: String, posixError: Int32 = ECONNABORTED) {
                framerStateLock.withLock { $0 = .failed }
                self?.recordFramerFailure(reason)
                nw_framer_mark_failed_with_error(framer, posixError)
            }

            nw_framer_set_output_handler(framer) { framer, _, messageLength, _ in
                _ = nw_framer_write_output_no_copy(framer, messageLength)
            }

            nw_framer_set_input_handler(framer) { framer in
                while true {
                    let current = framerStateLock.withLock { $0 }
                    switch current {
                    case .passedThrough, .failed:
                        return 0

                    case .awaitingGreetingReply:
                        var reply = [UInt8](repeating: 0, count: 2)
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, 2, 2, nil) { buffer, length, _ in
                            guard let buffer, length >= 2 else { return 0 }
                            reply[0] = buffer[0]
                            reply[1] = buffer[1]
                            gotBytes = true
                            return 2
                        }
                        if !parsed || !gotBytes {
                            return 2
                        }
                        guard reply[0] == 0x05 else {
                            failFramer("SOCKS5 greeting rejected (unexpected version byte 0x\(String(reply[0], radix: 16)))")
                            return 0
                        }
                        guard reply[1] == 0x00 else {
                            failFramer("SOCKS5 proxy requires authentication (method 0x\(String(reply[1], radix: 16)))")
                            return 0
                        }

                        let connectBytes: [UInt8]
                        do {
                            connectBytes = try Socks5hHTTPSClient.encodeSocks5hConnectRequest(
                                host: capturedHost,
                                port: capturedPort
                            )
                        } catch {
                            failFramer("Failed encoding SOCKS5h CONNECT frame: \(error.localizedDescription)")
                            return 0
                        }

                        framerStateLock.withLock { $0 = .awaitingConnectHeader }
                        connectBytes.withUnsafeBytes { raw in
                            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                nw_framer_write_output(framer, base, raw.count)
                            }
                        }

                    case .awaitingConnectHeader:
                        var header = [UInt8](repeating: 0, count: 4)
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, 4, 4, nil) { buffer, length, _ in
                            guard let buffer, length >= 4 else { return 0 }
                            for i in 0..<4 { header[i] = buffer[i] }
                            gotBytes = true
                            return 4
                        }
                        if !parsed || !gotBytes {
                            return 4
                        }
                        guard header[0] == 0x05 else {
                            failFramer("Invalid SOCKS5 CONNECT reply version 0x\(String(header[0], radix: 16))")
                            return 0
                        }
                        guard header[1] == 0x00 else {
                            let detail = Socks5hHTTPSClient.describeSocks5ReplyCode(header[1])
                            failFramer("SOCKS5h CONNECT to \(capturedHost):\(capturedPort) failed: \(detail)")
                            return 0
                        }
                        switch header[3] {
                        case 0x01: // IPv4 (4) + port (2)
                            framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: 6) }
                        case 0x04: // IPv6 (16) + port (2)
                            framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: 18) }
                        case 0x03: // Domain length byte followed by domain + port (2)
                            framerStateLock.withLock { $0 = .awaitingDomainLength }
                        default:
                            failFramer("Unsupported SOCKS5 reply address type 0x\(String(header[3], radix: 16))")
                            return 0
                        }

                    case .awaitingDomainLength:
                        var domainLen: UInt8 = 0
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, 1, 1, nil) { buffer, length, _ in
                            guard let buffer, length >= 1 else { return 0 }
                            domainLen = buffer[0]
                            gotBytes = true
                            return 1
                        }
                        if !parsed || !gotBytes {
                            return 1
                        }
                        let tailLen = Int(domainLen) + 2
                        framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: tailLen) }

                    case .awaitingAddressTail(let remaining):
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, remaining, remaining, nil) { buffer, length, _ in
                            guard buffer != nil, length >= remaining else { return 0 }
                            gotBytes = true
                            return remaining
                        }
                        if !parsed || !gotBytes {
                            return remaining
                        }

                        framerStateLock.withLock { $0 = .passedThrough }
                        let tlsOptions = nw_tls_create_options()
                        let secOptions = nw_tls_copy_sec_protocol_options(tlsOptions)
                        capturedHost.withCString { hostCString in
                            sec_protocol_options_set_tls_server_name(secOptions, hostCString)
                        }
                        "http/1.1".withCString { alpnCString in
                            sec_protocol_options_add_tls_application_protocol(secOptions, alpnCString)
                        }
                        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)

                        let prepended = nw_framer_prepend_application_protocol(framer, tlsOptions)
                        guard prepended else {
                            failFramer("Failed attaching TLS layer above SOCKS5h tunnel")
                            return 0
                        }
                        nw_framer_pass_through_input(framer)
                        nw_framer_pass_through_output(framer)
                        nw_framer_mark_ready(framer)
                        return 0
                    }
                }
            }

            // Send RFC 1928 no-auth greeting immediately once underlying TCP connects.
            let greeting: [UInt8] = [0x05, 0x01, 0x00]
            greeting.withUnsafeBytes { raw in
                if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    nw_framer_write_output(framer, base, raw.count)
                }
            }

            return nw_framer_start_result_will_mark_ready
        }

        return nw_framer_create_options(definition)
    }

    // MARK: - HTTP/1.1 Send & Bounded Receive

    private func sendHTTPRequestAndRead(on connection: nw_connection_t) {
        lock.lock()
        guard shared.lifecycle == .running, !shared.requestSent else {
            lock.unlock()
            return
        }
        shared.requestSent = true
        lock.unlock()

        let dispatchData = requestData.withUnsafeBytes { raw -> dispatch_data_t in
            DispatchData(bytes: raw) as dispatch_data_t
        }

        nw_connection_send(
            connection,
            dispatchData,
            _nw_content_context_default_message,
            true
        ) { [weak self] sendError in
            guard let self else { return }
            if let sendError {
                self.finish(with: .failure(HTTPClientError.networkFailed(self.describeFailure(nwError: sendError))))
                return
            }
            self.receiveNextChunk(on: connection)
        }
    }

    private func receiveNextChunk(on connection: nw_connection_t) {
        lock.lock()
        let isRunning = (shared.lifecycle == .running)
        lock.unlock()
        guard isRunning else { return }

        nw_connection_receive(connection, 1, 16_384) { [weak self] content, _, isComplete, error in
            guard let self else { return }

            if let content {
                let chunk = Data(content as DispatchData)
                if !chunk.isEmpty {
                    if let terminalResult = self.ingestChunk(chunk, isComplete: isComplete) {
                        self.finish(with: terminalResult)
                        return
                    }
                }
            }

            if let error {
                // Only finalize on transport error if we already received a completely framed response.
                if let completed = self.tryFinalizeOnEOF(allowUnframedEOF: false) {
                    self.finish(with: completed)
                    return
                }
                self.finish(with: .failure(HTTPClientError.networkFailed(self.describeFailure(nwError: error))))
                return
            }

            if isComplete {
                if let finalized = self.tryFinalizeOnEOF(allowUnframedEOF: true) {
                    self.finish(with: finalized)
                } else {
                    self.finish(with: .failure(HTTPClientError.invalidHTTPResponse))
                }
                return
            }

            self.receiveNextChunk(on: connection)
        }
    }

    private func resolveFinalHead(from buffer: Data) throws -> (head: Socks5hHTTPSClient.ParsedHTTPHead, buffer: Data)? {
        var working = buffer
        while true {
            guard let parsed = try Socks5hHTTPSClient.parseHTTPResponseHead(from: working) else {
                return nil
            }
            // Skip interim 1xx responses (e.g. 100 Continue, 103 Early Hints) and wait for the final response.
            if (100...199).contains(parsed.statusCode) && parsed.statusCode != 101 {
                let nextStart = working.index(working.startIndex, offsetBy: parsed.bodyStartIndex)
                working = Data(working[nextStart...])
                continue
            }
            return (parsed, working)
        }
    }

    private func ingestChunk(_ chunk: Data, isComplete: Bool) -> Result<HTTPByteResponse, any Error>? {
        lock.lock()
        guard shared.lifecycle == .running else {
            lock.unlock()
            return nil
        }
        if let parsedHead = shared.parsedHead, parsedHead.isChunked {
            let maxRawChunkedBytes = Socks5hHTTPSClient.maxRawChunkedBufferBytes(forMaxDecodedBytes: maxBytes)
            let existingBodyBytes = max(0, shared.receiveBuffer.count - parsedHead.bodyStartIndex)
            let (projectedBytes, overflow) = Int64(existingBodyBytes).addingReportingOverflow(Int64(chunk.count))
            if overflow || projectedBytes > maxRawChunkedBytes {
                lock.unlock()
                return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
            }
        }
        shared.receiveBuffer.append(chunk)
        var buffer = shared.receiveBuffer
        let existingHead = shared.parsedHead
        lock.unlock()

        let head: Socks5hHTTPSClient.ParsedHTTPHead
        if let existingHead {
            head = existingHead
        } else {
            do {
                guard let resolved = try resolveFinalHead(from: buffer) else {
                    return nil
                }
                head = resolved.head
                buffer = resolved.buffer
                lock.lock()
                shared.receiveBuffer = resolved.buffer
                shared.parsedHead = resolved.head
                lock.unlock()
            } catch {
                return .failure(error)
            }
        }

        // Responses with no message body (204 / 304) complete immediately upon receiving final headers.
        if stopAfterHeaders || head.statusCode == 204 || head.statusCode == 304 {
            return .success(
                HTTPByteResponse(
                    statusCode: head.statusCode,
                    etag: head.etag,
                    data: Data(),
                    retryAfterSeconds: head.retryAfterSeconds,
                    rateLimitResetEpoch: head.rateLimitResetEpoch
                )
            )
        }

        if let expectedLen = head.contentLength, expectedLen > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }

        let bodyStart = buffer.index(buffer.startIndex, offsetBy: head.bodyStartIndex)
        let rawBody = Data(buffer[bodyStart...])

        if head.isChunked {
            do {
                switch try Socks5hHTTPSClient.decodeChunkedBody(rawBody, maxBytes: maxBytes) {
                case .incomplete:
                    return nil
                case .complete(let decoded):
                    return .success(
                        HTTPByteResponse(
                            statusCode: head.statusCode,
                            etag: head.etag,
                            data: decoded,
                            retryAfterSeconds: head.retryAfterSeconds,
                            rateLimitResetEpoch: head.rateLimitResetEpoch
                        )
                    )
                }
            } catch {
                return .failure(error)
            }
        }

        if let expectedLen = head.contentLength {
            if Int64(rawBody.count) >= expectedLen {
                let exactBody = rawBody.prefix(Int(expectedLen))
                return .success(
                    HTTPByteResponse(
                        statusCode: head.statusCode,
                        etag: head.etag,
                        data: Data(exactBody),
                        retryAfterSeconds: head.retryAfterSeconds,
                        rateLimitResetEpoch: head.rateLimitResetEpoch
                    )
                )
            }
            return nil
        }

        if Int64(rawBody.count) > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }

        if isComplete {
            return .success(
                HTTPByteResponse(
                    statusCode: head.statusCode,
                    etag: head.etag,
                    data: rawBody,
                    retryAfterSeconds: head.retryAfterSeconds,
                    rateLimitResetEpoch: head.rateLimitResetEpoch
                )
            )
        }

        return nil
    }

    private func tryFinalizeOnEOF(allowUnframedEOF: Bool) -> Result<HTTPByteResponse, any Error>? {
        lock.lock()
        var buffer = shared.receiveBuffer
        let existingHead = shared.parsedHead
        lock.unlock()
        guard !buffer.isEmpty else { return nil }

        let head: Socks5hHTTPSClient.ParsedHTTPHead
        if let existingHead {
            head = existingHead
        } else {
            do {
                guard let resolved = try resolveFinalHead(from: buffer) else {
                    return nil
                }
                head = resolved.head
                buffer = resolved.buffer
            } catch {
                return .failure(error)
            }
        }

        if stopAfterHeaders || head.statusCode == 204 || head.statusCode == 304 {
            return .success(
                HTTPByteResponse(
                    statusCode: head.statusCode,
                    etag: head.etag,
                    data: Data(),
                    retryAfterSeconds: head.retryAfterSeconds,
                    rateLimitResetEpoch: head.rateLimitResetEpoch
                )
            )
        }

        let bodyStart = buffer.index(buffer.startIndex, offsetBy: head.bodyStartIndex)
        let rawBody = Data(buffer[bodyStart...])

        if head.isChunked {
            do {
                if case .complete(let decoded) = try Socks5hHTTPSClient.decodeChunkedBody(rawBody, maxBytes: maxBytes) {
                    return .success(
                        HTTPByteResponse(
                            statusCode: head.statusCode,
                            etag: head.etag,
                            data: decoded,
                            retryAfterSeconds: head.retryAfterSeconds,
                            rateLimitResetEpoch: head.rateLimitResetEpoch
                        )
                    )
                }
                return allowUnframedEOF ? .failure(HTTPClientError.invalidHTTPResponse) : nil
            } catch {
                return .failure(error)
            }
        }

        if let expectedLen = head.contentLength {
            guard Int64(rawBody.count) >= expectedLen else {
                return allowUnframedEOF ? .failure(HTTPClientError.networkFailed("Truncated HTTP response body")) : nil
            }
            return .success(
                HTTPByteResponse(
                    statusCode: head.statusCode,
                    etag: head.etag,
                    data: Data(rawBody.prefix(Int(expectedLen))),
                    retryAfterSeconds: head.retryAfterSeconds,
                    rateLimitResetEpoch: head.rateLimitResetEpoch
                )
            )
        }

        guard allowUnframedEOF else {
            return nil
        }

        if Int64(rawBody.count) > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }

        return .success(
            HTTPByteResponse(
                statusCode: head.statusCode,
                etag: head.etag,
                data: rawBody,
                retryAfterSeconds: head.retryAfterSeconds,
                rateLimitResetEpoch: head.rateLimitResetEpoch
            )
        )
    }

    // MARK: - Single-Resume Terminal Cleanup

    private func recordFramerFailure(_ reason: String) {
        lock.lock()
        if shared.framerFailureReason == nil {
            shared.framerFailureReason = reason
        }
        lock.unlock()
    }

    private func describeFailure(nwError: nw_error_t?) -> String {
        lock.lock()
        let framerReason = shared.framerFailureReason
        lock.unlock()
        if let framerReason {
            return framerReason
        }
        guard let nwError else {
            return "SOCKS5h connection failed"
        }
        let domain = nw_error_get_error_domain(nwError)
        let code = nw_error_get_error_code(nwError)
        switch domain {
        case nw_error_domain_posix:
            return "SOCKS5h POSIX error (\(code)): \(String(cString: strerror(code)))"
        case nw_error_domain_tls:
            return "TLS handshake error (OSStatus \(code))"
        case nw_error_domain_dns:
            return "DNS error (\(code))"
        default:
            return "Network error (\(code))"
        }
    }

    private func finish(with result: Result<HTTPByteResponse, any Error>) {
        lock.lock()
        guard shared.lifecycle != .finished else {
            lock.unlock()
            return
        }
        shared.lifecycle = .finished
        let cont = shared.continuation
        shared.continuation = nil
        let conn = shared.connection
        shared.connection = nil
        let timer = shared.timeoutItem
        shared.timeoutItem = nil
        shared.receiveBuffer = Data()
        lock.unlock()

        timer?.cancel()
        if let conn {
            nw_connection_set_state_changed_handler(conn, nil)
            nw_connection_cancel(conn)
        }
        cont?.resume(with: result)
    }
}
