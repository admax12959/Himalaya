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
    private static let cancellationCheckStride: Int = 64 * 1024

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

    /// Streams an HTTPS response using an ephemeral session, aborting immediately with
    /// `HTTPClientError.responseTooLarge(limit:)` if the response body exceeds `maxBytes`.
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

    /// Streams an HTTPS response on a caller-provided `URLSession`, aborting immediately if
    /// the response body exceeds `maxBytes`.
    public static func fetchBytesLimited(
        request: URLRequest,
        using session: URLSession,
        maxBytes: Int64 = defaultMaxResponseBytes
    ) async throws -> HTTPByteResponse {
        try validateHTTPSRequest(request)
        let effectiveLimit = max(0, maxBytes)

        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw HTTPClientError.networkFailed(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw HTTPClientError.invalidHTTPResponse
        }

        let rawETag = http.value(forHTTPHeaderField: "ETag")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let etag = (rawETag?.isEmpty == false) ? rawETag : nil

        if http.statusCode == 304 {
            bytes.task.cancel()
            return HTTPByteResponse(statusCode: 304, etag: etag, data: Data())
        }

        if response.expectedContentLength > effectiveLimit {
            bytes.task.cancel()
            throw HTTPClientError.responseTooLarge(limit: effectiveLimit)
        }

        var data = Data()
        if response.expectedContentLength > 0 {
            let cappedExpected = min(response.expectedContentLength, effectiveLimit)
            let initialReserve = min(Int(cappedExpected), maxInitialReserveBytes)
            if initialReserve > 0 {
                data.reserveCapacity(initialReserve)
            }
        }

        var receivedBytes: Int64 = 0
        var sinceLastCancelCheck = 0

        do {
            for try await byte in bytes {
                if receivedBytes >= effectiveLimit {
                    bytes.task.cancel()
                    throw HTTPClientError.responseTooLarge(limit: effectiveLimit)
                }
                data.append(byte)
                receivedBytes += 1
                sinceLastCancelCheck += 1
                if sinceLastCancelCheck >= cancellationCheckStride {
                    sinceLastCancelCheck = 0
                    try Task.checkCancellation()
                }
            }
        } catch let error as HTTPClientError {
            throw error
        } catch is CancellationError {
            bytes.task.cancel()
            throw CancellationError()
        } catch {
            bytes.task.cancel()
            throw HTTPClientError.networkFailed(error.localizedDescription)
        }

        return HTTPByteResponse(statusCode: http.statusCode, etag: etag, data: data)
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
