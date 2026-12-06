public import Foundation
public import HimalayaCore
import CryptoKit
import Darwin
import Network
import os

/// Typed error surface for `ProxyAwareHTTPClient`.
public enum HTTPClientError: LocalizedError, Sendable, Equatable {
    case invalidProxyConfiguration(String)
    case insecureURL(String)
    case responseTooLarge(limit: Int64)
    case invalidHTTPResponse
    case networkFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidProxyConfiguration(let detail):
            return detail
        case .insecureURL(let url):
            return "Refused non-HTTPS URL: \(url)"
        case .responseTooLarge(let limit):
            return "HTTP response exceeded maximum allowed size (\(limit) bytes)"
        case .invalidHTTPResponse:
            return "Expected an HTTPURLResponse"
        case .networkFailed(let detail):
            return detail
        }
    }
}

/// Transport protocol used when routing through Himalaya's configured proxy.
public enum AppProxyTransport: String, Sendable, Equatable, Hashable {
    /// SOCKS5 proxy on `ProxyConfig.effectiveSocksPort`.
    case socks5
    /// HTTP CONNECT tunnel on `ProxyConfig.effectiveHttpsPort` (resolves DNS remotely at the proxy).
    case httpConnect
}

/// Explicit outbound routing mode for `ProxyAwareHTTPClient`.
public enum HTTPProxyRoute: Sendable, Equatable, Hashable {
    /// Direct HTTPS without consulting macOS system proxy settings (`connectionProxyDictionary = [:]`).
    case direct
    /// Respects macOS system proxy / PAC settings (falls back to direct when none configured).
    case systemProxy
    /// Fail-closed routing strictly through Himalaya's configured proxy (`allowFailover = false`).
    case appProxy(ProxyConfig, transport: AppProxyTransport = .socks5)
}

/// Bounded HTTP response snapshot returned by `ProxyAwareHTTPClient.fetchBytesLimited`.
public struct HTTPByteResponse: Sendable, Equatable {
    public let statusCode: Int
    public let etag: String?
    public let data: Data
    public let retryAfterSeconds: TimeInterval?
    public let rateLimitResetEpoch: TimeInterval?

    public init(
        statusCode: Int,
        etag: String?,
        data: Data,
        retryAfterSeconds: TimeInterval? = nil,
        rateLimitResetEpoch: TimeInterval? = nil
    ) {
        self.statusCode = statusCode
        self.etag = etag
        self.data = data
        self.retryAfterSeconds = retryAfterSeconds
        self.rateLimitResetEpoch = rateLimitResetEpoch
    }
}

/// Streaming file download progress snapshot supporting both determinate transfers (`expectedBytes != nil`)
/// and indeterminate chunked transfers (`expectedBytes == nil`, `fraction == nil`).
public struct HTTPFileDownloadProgress: Sendable, Equatable {
    public let receivedBytes: Int64
    public let expectedBytes: Int64?
    public var fraction: Double?

    public init(
        receivedBytes: Int64,
        expectedBytes: Int64?,
        fraction: Double? = nil
    ) {
        let clampedReceived = max(0, receivedBytes)
        self.receivedBytes = clampedReceived
        if let expectedBytes, expectedBytes > 0 {
            self.expectedBytes = expectedBytes
            if let fraction, fraction.isFinite {
                self.fraction = min(max(fraction, 0.0), 1.0)
            } else {
                self.fraction = min(max(Double(clampedReceived) / Double(expectedBytes), 0.0), 1.0)
            }
        } else {
            self.expectedBytes = nil
            self.fraction = nil
        }
    }
}

/// Result of a bounded streaming file download via `ProxyAwareHTTPClient.downloadFileLimited`.
public struct HTTPFileDownloadResult: Sendable, Equatable {
    public let statusCode: Int
    public let bytesWritten: Int64
    public let sha256Hex: String

    public init(statusCode: Int, bytesWritten: Int64, sha256Hex: String) {
        self.statusCode = statusCode
        self.bytesWritten = bytesWritten
        self.sha256Hex = sha256Hex
    }
}

/// Fail-closed redirect delegate that allows redirects only to `https://` destinations
/// (and, when supplied, strictly within `allowedHosts`).
public final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public let allowedHosts: Set<String>?

    public init(allowedHosts: Set<String>? = nil) {
        if let allowedHosts {
            self.allowedHosts = Set(allowedHosts.map { $0.lowercased() })
        } else {
            self.allowedHosts = nil
        }
        super.init()
    }

    public func isAllowedURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            return false
        }
        if let allowedHosts {
            return allowedHosts.contains(host)
        }
        return true
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if isAllowedURL(request.url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Shared ephemeral HTTPS client with optional fail-closed proxy routing and strict
/// streaming response size caps.
public enum ProxyAwareHTTPClient {
    public static let defaultMaxResponseBytes: Int64 = 16 * 1024 * 1024
    private static let maxInitialReserveBytes: Int = 4 * 1024 * 1024
    private static let maxPooledSessions: Int = 4

    private struct SessionPoolState {
        var sessions: [HTTPProxyRoute: URLSession] = [:]
        var lruOrder: [HTTPProxyRoute] = []
    }

    private static let sessionPool = OSAllocatedUnfairLock<SessionPoolState>(initialState: SessionPoolState())

    /// Invalidates and clears all pooled `URLSession` instances.
    public static func clearPooledSessions() {
        let removed: [URLSession] = sessionPool.withLock { state in
            let all = Array(state.sessions.values)
            state.sessions.removeAll()
            state.lruOrder.removeAll()
            return all
        }
        for session in removed {
            session.invalidateAndCancel()
        }
    }

    private static func pooledSession(for route: HTTPProxyRoute) throws -> URLSession {
        let configuration = try buildSessionConfiguration(
            route: route,
            requestTimeout: 20,
            resourceTimeout: 60
        )

        let (session, evictedSession) = sessionPool.withLock { state -> (URLSession, URLSession?) in
            if let existing = state.sessions[route] {
                if let idx = state.lruOrder.firstIndex(of: route) {
                    state.lruOrder.remove(at: idx)
                }
                state.lruOrder.append(route)
                return (existing, nil)
            }

            var evicted: URLSession?
            if state.sessions.count >= maxPooledSessions, !state.lruOrder.isEmpty {
                let oldest = state.lruOrder.removeFirst()
                evicted = state.sessions.removeValue(forKey: oldest)
            }

            let created = URLSession(
                configuration: configuration,
                delegate: HTTPSOnlyRedirectDelegate(allowedHosts: nil),
                delegateQueue: nil
            )
            state.sessions[route] = created
            state.lruOrder.append(route)
            return (created, evicted)
        }

        evictedSession?.invalidateAndCancel()
        return session
    }

    private static func buildSessionConfiguration(
        route: HTTPProxyRoute,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) throws -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout

        switch route {
        case .direct:
            config.connectionProxyDictionary = [:]

        case .systemProxy:
            // Preserve macOS system proxy configuration (do not override connectionProxyDictionary).
            break

        case .appProxy(let proxyConfig, let transport):
            // Leave `connectionProxyDictionary` unset (`nil`): on macOS, setting an empty
            // `connectionProxyDictionary = [:]` causes CFNetwork/URLSession to ignore
            // `proxyConfigurations` and bypass the configured proxy completely.
            config.connectionProxyDictionary = nil
            guard proxyConfig.usesExternalProxy else {
                throw HTTPClientError.invalidProxyConfiguration("Direct routing mode cannot use .appProxy route")
            }
            if transport == .httpConnect && !proxyConfig.supportsHTTPProxy {
                throw HTTPClientError.invalidProxyConfiguration("SOCKS5-only proxy cannot use HTTP CONNECT transport")
            }
            do {
                try proxyConfig.validate()
            } catch {
                throw HTTPClientError.invalidProxyConfiguration("Invalid proxy configuration: \(error)")
            }

            let rawHost = proxyConfig.normalizedHost
            let effectiveHost = (rawHost.lowercased() == "localhost") ? "127.0.0.1" : rawHost
            let rawPort: Int = switch transport {
            case .socks5:
                proxyConfig.effectiveSocksPort
            case .httpConnect:
                proxyConfig.effectiveHttpsPort
            }

            guard let port = NWEndpoint.Port(rawValue: UInt16(rawPort)) else {
                throw HTTPClientError.invalidProxyConfiguration("Invalid proxy port \(rawPort)")
            }
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(effectiveHost),
                port: port
            )
            var proxy: ProxyConfiguration
            switch transport {
            case .socks5:
                proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            case .httpConnect:
                proxy = ProxyConfiguration(httpCONNECTProxy: endpoint, tlsOptions: nil)
            }
            proxy.excludedDomains = []
            proxy.allowFailover = false
            config.proxyConfigurations = [proxy]
        }

        return config
    }

    /// Builds an ephemeral `URLSession` protected by `HTTPSOnlyRedirectDelegate`.
    ///
    /// Backward-compatible overload: `proxyConfig == nil` produces `.direct` (`connectionProxyDictionary = [:]`),
    /// and a non-nil `proxyConfig` routes fail-closed via SOCKS5 (`proxyConfigurations.count == 1`).
    public static func makeEphemeralSession(
        proxyConfig: ProxyConfig? = nil,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) throws -> URLSession {
        let route: HTTPProxyRoute = switch proxyConfig {
        case .some(let cfg) where cfg.usesExternalProxy:
            .appProxy(cfg, transport: .socks5)
        case .some:
            .systemProxy
        case .none:
            .direct
        }
        return try makeEphemeralSession(
            route: route,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout
        )
    }

    /// Builds an ephemeral `URLSession` using an explicit `HTTPProxyRoute` and optional HTTPS host allowlist.
    ///
    /// Explicitly disables `URLCache` so conditional `ETag` / `304 Not Modified` requests are never
    /// intercepted by local cache state.
    public static func makeEphemeralSession(
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) throws -> URLSession {
        let config = try buildSessionConfiguration(
            route: route,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout
        )

        return URLSession(
            configuration: config,
            delegate: HTTPSOnlyRedirectDelegate(allowedHosts: allowedHosts),
            delegateQueue: nil
        )
    }

    /// Streams an HTTPS response using an ephemeral session with chunked `URLSessionDataDelegate`
    /// delivery, aborting immediately with `HTTPClientError.responseTooLarge(limit:)` if the
    /// response body exceeds `maxBytes`.
    public static func fetchBytesLimited(
        request: URLRequest,
        proxyConfig: ProxyConfig? = nil,
        maxBytes: Int64 = defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) async throws -> HTTPByteResponse {
        let route: HTTPProxyRoute = switch proxyConfig {
        case .some(let cfg) where cfg.usesExternalProxy:
            .appProxy(cfg, transport: .socks5)
        case .some:
            .systemProxy
        case .none:
            .direct
        }
        return try await fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: nil,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout
        )
    }

    /// Streams an HTTPS response using a pooled `URLSession` per `HTTPProxyRoute` and a per-task
    /// `BoundedChunkedTransferDelegate` enforcing `allowedHosts` and `maxBytes`.
    public static func fetchBytesLimited(
        request: URLRequest,
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        maxBytes: Int64 = defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request, allowedHosts: allowedHosts)
        let session = try pooledSession(for: route)
        var scopedRequest = request
        scopedRequest.timeoutInterval = min(request.timeoutInterval, min(requestTimeout, resourceTimeout))
        return try await fetchBytesLimited(
            request: scopedRequest,
            using: session,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes
        )
    }

    /// Performs a pure TTFB header-only HTTPS probe over an explicit `HTTPProxyRoute`.
    /// Completes immediately upon receiving the HTTP response headers (cancelling any body download
    /// and stopping before following redirects) so arbitrary websites NEVER fail with `responseTooLarge`.
    public static func probeHeadersOnly(
        request: URLRequest,
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        requestTimeout: TimeInterval = 5.0
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request, allowedHosts: allowedHosts)
        try Task.checkCancellation()
        let session = try pooledSession(for: route)
        var sanitizedRequest = request
        sanitizedRequest.cachePolicy = .reloadIgnoringLocalCacheData
        sanitizedRequest.timeoutInterval = min(request.timeoutInterval, requestTimeout)
        let delegate = BoundedChunkedTransferDelegate(
            maxBytes: 0,
            maxInitialReserveBytes: 0,
            allowedHosts: allowedHosts,
            stopAfterHeaders: true
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: sanitizedRequest, on: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// Streams an HTTPS response on a caller-provided `URLSession` using chunked
    /// `URLSessionDataDelegate` delivery (avoiding per-byte async iterator overhead),
    /// aborting immediately if `expectedContentLength` or streamed bytes exceed `maxBytes`.
    public static func fetchBytesLimited(
        request: URLRequest,
        using session: URLSession,
        allowedHosts: Set<String>? = nil,
        maxBytes: Int64 = defaultMaxResponseBytes
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request, allowedHosts: allowedHosts)
        try Task.checkCancellation()

        var sanitizedRequest = request
        sanitizedRequest.cachePolicy = .reloadIgnoringLocalCacheData

        let effectiveLimit = max(0, maxBytes)
        let delegate = BoundedChunkedTransferDelegate(
            maxBytes: effectiveLimit,
            maxInitialReserveBytes: maxInitialReserveBytes,
            allowedHosts: allowedHosts
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: sanitizedRequest, on: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// Streams an HTTPS response directly to a file on disk using chunked `URLSessionDataDelegate`
    /// delivery, computing a streaming SHA-256 digest in one pass, enforcing strict HTTPS + optional
    /// host allowlist redirects, HTTP 2xx status gating, and `maxBytes` caps.
    public static func downloadFileLimited(
        request: URLRequest,
        to destinationURL: URL,
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        expectedAssetSize: Int64 = 0,
        maxBytes: Int64,
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 600,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> HTTPFileDownloadResult {
        try await downloadFileLimited(
            request: request,
            to: destinationURL,
            route: route,
            allowedHosts: allowedHosts,
            expectedAssetSize: expectedAssetSize,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout,
            onTransferProgress: { progress in
                if let fraction = progress.fraction {
                    onProgress(fraction)
                }
            }
        )
    }

    /// Streams an HTTPS response directly to a file on disk, emitting structured byte + fraction progress
    /// updates for both determinate and indeterminate chunked transfers.
    public static func downloadFileLimited(
        request: URLRequest,
        to destinationURL: URL,
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        expectedAssetSize: Int64 = 0,
        maxBytes: Int64,
        requestTimeout: TimeInterval = 30,
        resourceTimeout: TimeInterval = 600,
        onTransferProgress: @escaping @Sendable (HTTPFileDownloadProgress) -> Void
    ) async throws -> HTTPFileDownloadResult {
        try validateHTTPSRequest(request, allowedHosts: allowedHosts)
        let session = try makeEphemeralSession(
            route: route,
            allowedHosts: allowedHosts,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout
        )
        do {
            let result = try await downloadFileLimited(
                request: request,
                to: destinationURL,
                using: session,
                allowedHosts: allowedHosts,
                expectedAssetSize: expectedAssetSize,
                maxBytes: maxBytes,
                onTransferProgress: onTransferProgress
            )
            session.finishTasksAndInvalidate()
            return result
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    /// Streams an HTTPS response directly to `destinationURL` on a caller-provided `URLSession`.
    public static func downloadFileLimited(
        request: URLRequest,
        to destinationURL: URL,
        using session: URLSession,
        allowedHosts: Set<String>? = nil,
        expectedAssetSize: Int64 = 0,
        maxBytes: Int64,
        onProgress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> HTTPFileDownloadResult {
        try await downloadFileLimited(
            request: request,
            to: destinationURL,
            using: session,
            allowedHosts: allowedHosts,
            expectedAssetSize: expectedAssetSize,
            maxBytes: maxBytes,
            onTransferProgress: { progress in
                if let fraction = progress.fraction {
                    onProgress(fraction)
                }
            }
        )
    }

    /// Streams an HTTPS response directly to `destinationURL` on a caller-provided `URLSession`,
    /// emitting structured `HTTPFileDownloadProgress` updates for both known and unknown content lengths.
    public static func downloadFileLimited(
        request: URLRequest,
        to destinationURL: URL,
        using session: URLSession,
        allowedHosts: Set<String>? = nil,
        expectedAssetSize: Int64 = 0,
        maxBytes: Int64,
        onTransferProgress: @escaping @Sendable (HTTPFileDownloadProgress) -> Void
    ) async throws -> HTTPFileDownloadResult {
        try validateHTTPSRequest(request, allowedHosts: allowedHosts)
        try Task.checkCancellation()

        try AtomicFileStore.rejectIfSymlink(at: destinationURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        try AtomicFileStore.rejectIfSymlink(at: destinationURL)

        let fd = Darwin.open(destinationURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            let err = errno
            throw HTTPClientError.networkFailed(
                "Failed creating download file at \(destinationURL.lastPathComponent) (errno \(err))"
            )
        }
        if Darwin.fchmod(fd, 0o600) != 0 {
            let err = errno
            _ = Darwin.close(fd)
            Self.removePartialFile(at: destinationURL)
            throw HTTPClientError.networkFailed(
                "Failed securing download file permissions at \(destinationURL.lastPathComponent) (errno \(err))"
            )
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)

        var sanitizedRequest = request
        sanitizedRequest.cachePolicy = .reloadIgnoringLocalCacheData

        let delegate = BoundedFileDownloadDelegate(
            fileHandle: handle,
            destinationURL: destinationURL,
            expectedAssetSize: max(0, expectedAssetSize),
            maxBytes: max(0, maxBytes),
            allowedHosts: allowedHosts,
            onTransferProgress: onTransferProgress
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: sanitizedRequest, on: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    fileprivate static func isURLAllowed(_ url: URL?, allowedHosts: Set<String>?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty
        else {
            return false
        }
        if let allowedHosts {
            return allowedHosts.contains(host)
        }
        return true
    }

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "ProxyAwareHTTPClient")

    fileprivate static func removePartialFile(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            logger.debug("Failed removing partial download file at \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func validateHTTPSRequest(_ request: URLRequest, allowedHosts: Set<String>?) throws {
        let normalizedHosts = allowedHosts.map { Set($0.map { $0.lowercased() }) }
        guard isURLAllowed(request.url, allowedHosts: normalizedHosts) else {
            throw HTTPClientError.insecureURL(request.url?.absoluteString ?? "")
        }
    }

    fileprivate static func parseRateLimitHeaders(
        from response: HTTPURLResponse
    ) -> (retryAfterSeconds: TimeInterval?, rateLimitResetEpoch: TimeInterval?) {
        var retryAfter: TimeInterval?
        if let rawRetry = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawRetry.isEmpty,
           let seconds = TimeInterval(rawRetry),
           seconds.isFinite,
           seconds >= 0 {
            retryAfter = seconds
        }

        var resetEpoch: TimeInterval?
        if let rawReset = response.value(forHTTPHeaderField: "X-RateLimit-Reset")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawReset.isEmpty,
           let epoch = TimeInterval(rawReset),
           epoch.isFinite,
           epoch > 0 {
            resetEpoch = epoch
        }

        return (retryAfter, resetEpoch)
    }
}

/// Thread-safe per-task `URLSessionDataDelegate` that streams whole `Data` chunks with a strict
/// `maxBytes` ceiling, immediate `304 Not Modified` short-circuit, HTTPS-only (+ host allowlist)
/// redirect enforcement, and deterministic single-resume `CheckedContinuation` semantics.
private final class BoundedChunkedTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let maxInitialReserveBytes: Int
    private let allowedHosts: Set<String>?
    private let stopAfterHeaders: Bool
    private let lock = NSLock()

    private var continuation: CheckedContinuation<HTTPByteResponse, any Error>?
    private var activeTask: URLSessionDataTask?
    private var httpResponse: HTTPURLResponse?
    private var etag: String?
    private var retryAfterSeconds: TimeInterval?
    private var rateLimitResetEpoch: TimeInterval?
    private var buffer = Data()
    private var receivedBytes: Int64 = 0
    private var phaseMachine = HTTPTransferPhaseMachine()

    init(
        maxBytes: Int64,
        maxInitialReserveBytes: Int,
        allowedHosts: Set<String>?,
        stopAfterHeaders: Bool = false
    ) {
        self.maxBytes = maxBytes
        self.maxInitialReserveBytes = maxInitialReserveBytes
        self.allowedHosts = allowedHosts.map { Set($0.map { $0.lowercased() }) }
        self.stopAfterHeaders = stopAfterHeaders
        super.init()
    }

    func start(
        request: URLRequest,
        on session: URLSession,
        continuation: CheckedContinuation<HTTPByteResponse, any Error>
    ) {
        lock.lock()
        let effects = phaseMachine.transition(.start)
        if effects.contains(.resumeCancelled) {
            buffer = Data()
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        guard effects.contains(.resumeTask) else {
            lock.unlock()
            return
        }

        let task = session.dataTask(with: request)
        task.delegate = self
        self.continuation = continuation
        self.activeTask = task
        lock.unlock()

        task.resume()
    }

    func cancel() {
        lock.lock()
        let effects = phaseMachine.transition(.cancel)
        guard !effects.isEmpty else {
            lock.unlock()
            return
        }
        let cont = effects.contains(.resumeCancelled) ? continuation : nil
        if effects.contains(.resumeCancelled) {
            continuation = nil
        }
        let task = effects.contains(.cancelTask) ? activeTask : nil
        if effects.contains(.cancelTask) {
            activeTask = nil
        }
        if effects.contains(.cleanupResources) {
            buffer = Data()
        }
        lock.unlock()

        task?.cancel()
        cont?.resume(throwing: CancellationError())
    }

    // MARK: - URLSessionTaskDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if stopAfterHeaders {
            // Do not chase redirects for header-only connectivity probes: let the 3xx itself complete immediately.
            completionHandler(nil)
            return
        }
        let allowed = ProxyAwareHTTPClient.isURLAllowed(request.url, allowedHosts: allowedHosts)

        lock.lock()
        let effects = phaseMachine.transition(.redirect(allowed: allowed))
        if effects.contains(.allowRedirect) {
            lock.unlock()
            completionHandler(request)
            return
        }
        let cont = effects.contains(.resumeFailure) ? continuation : nil
        if effects.contains(.resumeFailure) {
            continuation = nil
        }
        let active = effects.contains(.cancelTask) ? activeTask : nil
        if effects.contains(.cancelTask) {
            activeTask = nil
        }
        if effects.contains(.cleanupResources) {
            buffer = Data()
        }
        let shouldCancelTask = effects.contains(.cancelTask)
        lock.unlock()

        if shouldCancelTask {
            active?.cancel()
            task.cancel()
        }
        cont?.resume(throwing: HTTPClientError.insecureURL(request.url?.absoluteString ?? ""))
        completionHandler(nil)
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard phaseMachine.phase.isRunning, continuation != nil else {
            _ = phaseMachine.transition(.receiveResponse(.reject))
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let effects = phaseMachine.transition(.receiveResponse(.reject))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            activeTask = nil
            buffer = Data()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: HTTPClientError.invalidHTTPResponse)
            return
        }

        let rawETag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let extractedETag = (rawETag?.isEmpty == false) ? rawETag : nil
        let rateLimits = ProxyAwareHTTPClient.parseRateLimitHeaders(from: http)

        if stopAfterHeaders || http.statusCode == 304 {
            let effects = phaseMachine.transition(.receiveResponse(.shortCircuitSuccess))
            let cont = effects.contains(.resumeSuccess) ? continuation : nil
            continuation = nil
            activeTask = nil
            buffer = Data()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(
                returning: HTTPByteResponse(
                    statusCode: http.statusCode,
                    etag: extractedETag,
                    data: Data(),
                    retryAfterSeconds: rateLimits.retryAfterSeconds,
                    rateLimitResetEpoch: rateLimits.rateLimitResetEpoch
                )
            )
            return
        }

        if response.expectedContentLength > maxBytes {
            let effects = phaseMachine.transition(.receiveResponse(.reject))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            activeTask = nil
            buffer = Data()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        let effects = phaseMachine.transition(.receiveResponse(.allow))
        guard effects.contains(.allowResponseDisposition) else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        self.httpResponse = http
        self.etag = extractedETag
        self.retryAfterSeconds = rateLimits.retryAfterSeconds
        self.rateLimitResetEpoch = rateLimits.rateLimitResetEpoch
        if response.expectedContentLength > 0 {
            let cappedExpected = min(response.expectedContentLength, maxBytes)
            let initialReserve = min(Int(cappedExpected), maxInitialReserveBytes)
            if initialReserve > 0 {
                buffer.reserveCapacity(initialReserve)
            }
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard phaseMachine.phase.isRunning, continuation != nil else {
            lock.unlock()
            return
        }

        let chunkLen = Int64(data.count)
        let (nextTotal, overflow) = receivedBytes.addingReportingOverflow(chunkLen)
        if overflow || nextTotal > maxBytes {
            let effects = phaseMachine.transition(.receiveData(accepted: false))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            let task = effects.contains(.cancelTask) ? activeTask : nil
            activeTask = nil
            buffer = Data()
            lock.unlock()
            task?.cancel()
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        _ = phaseMachine.transition(.receiveData(accepted: true))
        buffer.append(data)
        receivedBytes = nextTotal
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        guard phaseMachine.phase.isRunning, let cont = continuation else {
            lock.unlock()
            return
        }
        let succeeded = (error == nil && httpResponse != nil)
        let effects = phaseMachine.transition(.complete(succeeded: succeeded))
        guard effects.contains(.resumeSuccess) || effects.contains(.resumeFailure) else {
            lock.unlock()
            return
        }
        continuation = nil
        activeTask = nil

        if let error {
            buffer = Data()
            lock.unlock()
            if let urlError = error as? URLError {
                cont.resume(throwing: HTTPClientError.networkFailed("URLError(\(urlError.errorCode)): \(urlError.localizedDescription)"))
            } else {
                cont.resume(throwing: HTTPClientError.networkFailed(error.localizedDescription))
            }
            return
        }

        guard let http = httpResponse else {
            buffer = Data()
            lock.unlock()
            cont.resume(throwing: HTTPClientError.invalidHTTPResponse)
            return
        }

        let finalData = buffer
        let finalETag = etag
        let finalRetryAfter = retryAfterSeconds
        let finalRateReset = rateLimitResetEpoch
        buffer = Data()
        lock.unlock()

        cont.resume(
            returning: HTTPByteResponse(
                statusCode: http.statusCode,
                etag: finalETag,
                data: finalData,
                retryAfterSeconds: finalRetryAfter,
                rateLimitResetEpoch: finalRateReset
            )
        )
    }
}

/// Chunked streaming `URLSessionDataDelegate` that writes chunks directly to disk and computes
/// SHA-256 on the fly with strict HTTPS/host redirect gating, 2xx status gating, and `maxBytes` caps.
private final class BoundedFileDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let indeterminateReportByteStep: Int64 = 262_144

    private let destinationURL: URL
    private let expectedAssetSize: Int64
    private let maxBytes: Int64
    private let allowedHosts: Set<String>?
    private let onTransferProgress: @Sendable (HTTPFileDownloadProgress) -> Void
    private let lock = NSLock()

    private var fileHandle: FileHandle?
    private var hasher = SHA256()
    private var continuation: CheckedContinuation<HTTPFileDownloadResult, any Error>?
    private var activeTask: URLSessionDataTask?
    private var httpStatusCode: Int?
    private var totalExpectedBytes: Int64
    private var receivedBytes: Int64 = 0
    private var lastReportedProgress: Double = 0.0
    private var hasReportedIndeterminateProgress: Bool = false
    private var lastReportedIndeterminateBytes: Int64 = 0
    private var phaseMachine = HTTPTransferPhaseMachine()

    init(
        fileHandle: FileHandle,
        destinationURL: URL,
        expectedAssetSize: Int64,
        maxBytes: Int64,
        allowedHosts: Set<String>?,
        onTransferProgress: @escaping @Sendable (HTTPFileDownloadProgress) -> Void
    ) {
        self.fileHandle = fileHandle
        self.destinationURL = destinationURL
        self.expectedAssetSize = expectedAssetSize
        self.totalExpectedBytes = expectedAssetSize
        self.maxBytes = maxBytes
        self.allowedHosts = allowedHosts.map { Set($0.map { $0.lowercased() }) }
        self.onTransferProgress = onTransferProgress
        super.init()
    }

    func start(
        request: URLRequest,
        on session: URLSession,
        continuation: CheckedContinuation<HTTPFileDownloadResult, any Error>
    ) {
        lock.lock()
        let effects = phaseMachine.transition(.start)
        if effects.contains(.resumeCancelled) {
            // Partial file & handle were already cleaned up exactly once on `.pendingStart -> .cancelledBeforeStart`.
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        guard effects.contains(.resumeTask) else {
            lock.unlock()
            return
        }

        let task = session.dataTask(with: request)
        task.delegate = self
        self.continuation = continuation
        self.activeTask = task
        lock.unlock()

        task.resume()
    }

    func cancel() {
        lock.lock()
        // Explicit HTTPTransferPhaseMachine guarantees:
        // - `.completed -> .completed` emits `[]` (never deletes finalized file)
        // - `.pendingStart -> .cancelledBeforeStart` cleans up handle & partial file ONCE
        // - `.running -> .cancelled` cancels task, cleans up handle & partial file, and resumes once
        let effects = phaseMachine.transition(.cancel)
        guard !effects.isEmpty else {
            lock.unlock()
            return
        }
        let cont = effects.contains(.resumeCancelled) ? continuation : nil
        if effects.contains(.resumeCancelled) {
            continuation = nil
        }
        let task = effects.contains(.cancelTask) ? activeTask : nil
        if effects.contains(.cancelTask) {
            activeTask = nil
        }
        let shouldCleanup = effects.contains(.cleanupResources)
        let handle = shouldCleanup ? fileHandle : nil
        if shouldCleanup {
            fileHandle = nil
        }
        lock.unlock()

        task?.cancel()
        if shouldCleanup {
            Self.closeAndRemove(handle: handle, fileURL: destinationURL)
        }
        cont?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let allowed = ProxyAwareHTTPClient.isURLAllowed(request.url, allowedHosts: allowedHosts)

        lock.lock()
        let effects = phaseMachine.transition(.redirect(allowed: allowed))
        if effects.contains(.allowRedirect) {
            lock.unlock()
            completionHandler(request)
            return
        }
        let cont = effects.contains(.resumeFailure) ? continuation : nil
        if effects.contains(.resumeFailure) {
            continuation = nil
        }
        let active = effects.contains(.cancelTask) ? activeTask : nil
        if effects.contains(.cancelTask) {
            activeTask = nil
        }
        let shouldCleanup = effects.contains(.cleanupResources)
        let handle = shouldCleanup ? fileHandle : nil
        if shouldCleanup {
            fileHandle = nil
        }
        let shouldCancelTask = effects.contains(.cancelTask)
        lock.unlock()

        if shouldCancelTask {
            active?.cancel()
            task.cancel()
        }
        if shouldCleanup {
            Self.closeAndRemove(handle: handle, fileURL: destinationURL)
        }
        cont?.resume(throwing: HTTPClientError.insecureURL(request.url?.absoluteString ?? ""))
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard phaseMachine.phase.isRunning, continuation != nil else {
            _ = phaseMachine.transition(.receiveResponse(.reject))
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let effects = phaseMachine.transition(.receiveResponse(.reject))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            activeTask = nil
            let handle = effects.contains(.cleanupResources) ? fileHandle : nil
            fileHandle = nil
            lock.unlock()
            completionHandler(.cancel)
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.invalidHTTPResponse)
            return
        }

        guard (200...299).contains(http.statusCode) else {
            let effects = phaseMachine.transition(.receiveResponse(.reject))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            activeTask = nil
            let handle = effects.contains(.cleanupResources) ? fileHandle : nil
            fileHandle = nil
            lock.unlock()
            completionHandler(.cancel)
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.networkFailed("Download HTTP \(http.statusCode)"))
            return
        }

        if response.expectedContentLength > maxBytes {
            let effects = phaseMachine.transition(.receiveResponse(.reject))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            activeTask = nil
            let handle = effects.contains(.cleanupResources) ? fileHandle : nil
            fileHandle = nil
            lock.unlock()
            completionHandler(.cancel)
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        let effects = phaseMachine.transition(.receiveResponse(.allow))
        guard effects.contains(.allowResponseDisposition) else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        self.httpStatusCode = http.statusCode
        if response.expectedContentLength > 0 {
            self.totalExpectedBytes = response.expectedContentLength
        } else {
            self.totalExpectedBytes = expectedAssetSize
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var progressToReport: HTTPFileDownloadProgress?
        lock.lock()
        guard phaseMachine.phase.isRunning, continuation != nil else {
            lock.unlock()
            return
        }

        let chunkLen = Int64(data.count)
        let (nextTotal, overflow) = receivedBytes.addingReportingOverflow(chunkLen)
        if overflow || nextTotal > maxBytes {
            let effects = phaseMachine.transition(.receiveData(accepted: false))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            let task = effects.contains(.cancelTask) ? activeTask : nil
            activeTask = nil
            let handle = effects.contains(.cleanupResources) ? fileHandle : nil
            fileHandle = nil
            lock.unlock()
            task?.cancel()
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        guard let handle = fileHandle else {
            let effects = phaseMachine.transition(.receiveData(accepted: false))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            let task = effects.contains(.cancelTask) ? activeTask : nil
            activeTask = nil
            lock.unlock()
            task?.cancel()
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: nil, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.networkFailed("Download file handle closed unexpectedly"))
            return
        }

        do {
            try handle.write(contentsOf: data)
        } catch {
            let effects = phaseMachine.transition(.receiveData(accepted: false))
            let cont = effects.contains(.resumeFailure) ? continuation : nil
            continuation = nil
            let task = effects.contains(.cancelTask) ? activeTask : nil
            activeTask = nil
            fileHandle = nil
            lock.unlock()
            task?.cancel()
            if effects.contains(.cleanupResources) {
                Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            }
            cont?.resume(throwing: HTTPClientError.networkFailed("Failed writing downloaded chunk: \(error.localizedDescription)"))
            return
        }

        _ = phaseMachine.transition(.receiveData(accepted: true))
        hasher.update(data: data)
        receivedBytes = nextTotal

        if totalExpectedBytes > 0 {
            let fraction = min(Double(receivedBytes) / Double(totalExpectedBytes), 0.999)
            if fraction - lastReportedProgress >= 0.01 {
                lastReportedProgress = fraction
                progressToReport = HTTPFileDownloadProgress(
                    receivedBytes: receivedBytes,
                    expectedBytes: totalExpectedBytes,
                    fraction: fraction
                )
            }
        } else if receivedBytes > 0 {
            let delta = receivedBytes - lastReportedIndeterminateBytes
            if !hasReportedIndeterminateProgress || delta >= Self.indeterminateReportByteStep {
                hasReportedIndeterminateProgress = true
                lastReportedIndeterminateBytes = receivedBytes
                progressToReport = HTTPFileDownloadProgress(
                    receivedBytes: receivedBytes,
                    expectedBytes: nil
                )
            }
        }
        lock.unlock()

        if let progressToReport {
            onTransferProgress(progressToReport)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        guard phaseMachine.phase.isRunning, let cont = continuation else {
            lock.unlock()
            return
        }
        let succeeded = (error == nil && httpStatusCode != nil)
        let effects = phaseMachine.transition(.complete(succeeded: succeeded))
        guard effects.contains(.resumeSuccess) || effects.contains(.resumeFailure) else {
            lock.unlock()
            return
        }
        continuation = nil
        activeTask = nil
        let handle = fileHandle
        fileHandle = nil

        if let error {
            lock.unlock()
            Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            if let urlError = error as? URLError {
                cont.resume(throwing: HTTPClientError.networkFailed("URLError(\(urlError.errorCode)): \(urlError.localizedDescription)"))
            } else {
                cont.resume(throwing: HTTPClientError.networkFailed(error.localizedDescription))
            }
            return
        }

        guard let statusCode = httpStatusCode else {
            lock.unlock()
            Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            cont.resume(throwing: HTTPClientError.invalidHTTPResponse)
            return
        }

        let totalBytes = receivedBytes
        let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        lock.unlock()

        do {
            try handle?.synchronize()
            try handle?.close()
        } catch {
            Self.closeAndRemove(handle: handle, fileURL: destinationURL)
            cont.resume(throwing: HTTPClientError.networkFailed("Failed finalizing download file: \(error.localizedDescription)"))
            return
        }

        cont.resume(
            returning: HTTPFileDownloadResult(
                statusCode: statusCode,
                bytesWritten: totalBytes,
                sha256Hex: digestHex
            )
        )
    }

    private static func closeAndRemove(handle: FileHandle?, fileURL: URL) {
        if let handle {
            do {
                try handle.close()
            } catch {
                // Handle may already be closed; proceed to remove partial file.
            }
        }
        ProxyAwareHTTPClient.removePartialFile(at: fileURL)
    }
}
