public import Foundation
public import HimalayaCore
import Network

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

/// Bounded HTTP response snapshot returned by `ProxyAwareHTTPClient.fetchBytesLimited`.
public struct HTTPByteResponse: Sendable, Equatable {
    public let statusCode: Int
    public let etag: String?
    public let data: Data

    public init(statusCode: Int, etag: String?, data: Data) {
        self.statusCode = statusCode
        self.etag = etag
        self.data = data
    }
}

/// Fail-closed redirect delegate that allows redirects only to `https://` destinations.
public final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    public override init() {
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        if request.url?.scheme?.lowercased() == "https" {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}

/// Shared ephemeral HTTPS client with optional fail-closed SOCKS5 proxy routing and strict
/// streaming response size caps.
public enum ProxyAwareHTTPClient {
    public static let defaultMaxResponseBytes: Int64 = 16 * 1024 * 1024
    private static let maxInitialReserveBytes: Int = 4 * 1024 * 1024

    /// Builds an ephemeral `URLSession` protected by `HTTPSOnlyRedirectDelegate`.
    ///
    /// When `proxyConfig` is supplied, configures a fail-closed SOCKS5 proxy
    /// (`excludedDomains = []`, `allowFailover = false`) and disables ambient system proxy dicts.
    ///
    /// Callers MUST invoke `session.finishTasksAndInvalidate()` (or `invalidateAndCancel()`)
    /// when finished to release the strong delegate reference.
    public static func makeEphemeralSession(
        proxyConfig: ProxyConfig? = nil,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) throws -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = resourceTimeout
        config.connectionProxyDictionary = [:]

        if let proxyConfig {
            do {
                try proxyConfig.validate()
            } catch {
                throw HTTPClientError.invalidProxyConfiguration("Invalid proxy configuration: \(error)")
            }
            guard let port = NWEndpoint.Port(rawValue: UInt16(proxyConfig.effectiveSocksPort)) else {
                throw HTTPClientError.invalidProxyConfiguration(
                    "Invalid SOCKS5 proxy port \(proxyConfig.effectiveSocksPort)"
                )
            }
            let endpoint = NWEndpoint.hostPort(
                host: NWEndpoint.Host(proxyConfig.normalizedHost),
                port: port
            )
            var proxy = ProxyConfiguration(socksv5Proxy: endpoint)
            proxy.excludedDomains = []
            proxy.allowFailover = false
            config.proxyConfigurations = [proxy]
        }

        return URLSession(configuration: config, delegate: HTTPSOnlyRedirectDelegate(), delegateQueue: nil)
    }

    /// Streams an HTTPS response using an ephemeral session with chunked `URLSessionDataDelegate`
    /// delivery, aborting immediately with `HTTPClientError.responseTooLarge(limit:)` if the
    /// response body exceeds `maxBytes`.
    ///
    /// Cleanly handles `304 Not Modified` with empty `data` and extracted `ETag` header.
    public static func fetchBytesLimited(
        request: URLRequest,
        proxyConfig: ProxyConfig? = nil,
        maxBytes: Int64 = defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request)
        let session = try makeEphemeralSession(
            proxyConfig: proxyConfig,
            requestTimeout: requestTimeout,
            resourceTimeout: resourceTimeout
        )
        defer { session.finishTasksAndInvalidate() }
        return try await fetchBytesLimited(request: request, using: session, maxBytes: maxBytes)
    }

    /// Streams an HTTPS response on a caller-provided `URLSession` using chunked
    /// `URLSessionDataDelegate` delivery (avoiding per-byte async iterator overhead),
    /// aborting immediately if `expectedContentLength` or streamed bytes exceed `maxBytes`.
    public static func fetchBytesLimited(
        request: URLRequest,
        using session: URLSession,
        maxBytes: Int64 = defaultMaxResponseBytes
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request)
        try Task.checkCancellation()

        let effectiveLimit = max(0, maxBytes)
        let delegate = BoundedChunkedTransferDelegate(
            maxBytes: effectiveLimit,
            maxInitialReserveBytes: maxInitialReserveBytes
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, on: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    private static func validateHTTPSRequest(_ request: URLRequest) throws {
        guard let url = request.url,
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty
        else {
            throw HTTPClientError.insecureURL(request.url?.absoluteString ?? "")
        }
    }
}

/// Thread-safe per-task `URLSessionDataDelegate` that streams whole `Data` chunks with a strict
/// `maxBytes` ceiling, immediate `304 Not Modified` short-circuit, HTTPS-only redirect enforcement,
/// and deterministic single-resume `CheckedContinuation` semantics.
private final class BoundedChunkedTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let maxInitialReserveBytes: Int
    private let lock = NSLock()

    private var continuation: CheckedContinuation<HTTPByteResponse, any Error>?
    private var activeTask: URLSessionDataTask?
    private var httpResponse: HTTPURLResponse?
    private var etag: String?
    private var buffer = Data()
    private var receivedBytes: Int64 = 0
    private var isCancelled: Bool = false
    private var isFinished: Bool = false

    init(maxBytes: Int64, maxInitialReserveBytes: Int) {
        self.maxBytes = maxBytes
        self.maxInitialReserveBytes = maxInitialReserveBytes
        super.init()
    }

    func start(
        request: URLRequest,
        on session: URLSession,
        continuation: CheckedContinuation<HTTPByteResponse, any Error>
    ) {
        lock.lock()
        if isCancelled || isFinished {
            isFinished = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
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
        isCancelled = true
        let cont = continuation
        continuation = nil
        let task = activeTask
        activeTask = nil
        buffer = Data()
        isFinished = true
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
        if request.url?.scheme?.lowercased() == "https" {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if isFinished || continuation == nil {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let cont = continuation
            continuation = nil
            activeTask = nil
            buffer = Data()
            isFinished = true
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: HTTPClientError.invalidHTTPResponse)
            return
        }

        let rawETag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let extractedETag = (rawETag?.isEmpty == false) ? rawETag : nil

        if http.statusCode == 304 {
            let cont = continuation
            continuation = nil
            activeTask = nil
            buffer = Data()
            isFinished = true
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: HTTPByteResponse(statusCode: 304, etag: extractedETag, data: Data()))
            return
        }

        if response.expectedContentLength > maxBytes {
            let cont = continuation
            continuation = nil
            activeTask = nil
            buffer = Data()
            isFinished = true
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        self.httpResponse = http
        self.etag = extractedETag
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
        if isFinished || continuation == nil {
            lock.unlock()
            return
        }

        let chunkLen = Int64(data.count)
        let (nextTotal, overflow) = receivedBytes.addingReportingOverflow(chunkLen)
        if overflow || nextTotal > maxBytes {
            let cont = continuation
            continuation = nil
            let task = activeTask
            activeTask = nil
            buffer = Data()
            isFinished = true
            lock.unlock()
            task?.cancel()
            cont?.resume(throwing: HTTPClientError.responseTooLarge(limit: maxBytes))
            return
        }

        buffer.append(data)
        receivedBytes = nextTotal
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        guard !isFinished, let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        activeTask = nil
        isFinished = true

        if let error {
            let wasCancelled = isCancelled
            buffer = Data()
            lock.unlock()
            if wasCancelled {
                cont.resume(throwing: CancellationError())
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
        buffer = Data()
        lock.unlock()

        cont.resume(returning: HTTPByteResponse(statusCode: http.statusCode, etag: finalETag, data: finalData))
    }
}
