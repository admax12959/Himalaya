public import Foundation
public import HimalayaCore
import Darwin

public struct ProxyHealthReport: Codable, Sendable, Equatable {
    public let isHealthy: Bool
    public let latencyMs: Int?
    public let socksReachable: Bool
    public let httpReachable: Bool
    public let httpsReachable: Bool
    public let httpOnlyDetected: Bool
    public let authRequired: Bool
    public let errorSummary: String?
    public let checkedAt: Date

    public init(
        isHealthy: Bool,
        latencyMs: Int?,
        socksReachable: Bool,
        httpReachable: Bool,
        httpsReachable: Bool,
        httpOnlyDetected: Bool = false,
        authRequired: Bool = false,
        errorSummary: String? = nil,
        checkedAt: Date = Date()
    ) {
        self.isHealthy = isHealthy
        self.latencyMs = latencyMs
        self.socksReachable = socksReachable
        self.httpReachable = httpReachable
        self.httpsReachable = httpsReachable
        self.httpOnlyDetected = httpOnlyDetected
        self.authRequired = authRequired
        self.errorSummary = errorSummary
        self.checkedAt = checkedAt
    }
}

public enum ProxyHealthProbe {
    public enum SocksProbeOutcome: Sendable, Equatable {
        case reachable(latencyMs: Int)
        case httpOnlyPort
        case authRequired
        case unreachable
    }

    public static func probe(config: ProxyConfig, timeoutMs: Int = 1200) async -> ProxyHealthReport {
        do {
            try config.validate()
        } catch {
            AppLogCenter.shared.warning(
                category: .proxy,
                source: "ProxyHealthProbe",
                "Skipped probe due to invalid proxy configuration: \(error.localizedDescription)"
            )
            return ProxyHealthReport(
                isHealthy: false,
                latencyMs: nil,
                socksReachable: false,
                httpReachable: false,
                httpsReachable: false,
                errorSummary: "Invalid proxy configuration"
            )
        }

        let host = config.normalizedHost
        let socksPort = config.effectiveSocksPort
        let httpPort = config.effectiveHttpPort
        let httpsPort = config.effectiveHttpsPort

        async let socksTask = probeSocks5(host: host, port: socksPort, timeoutMs: timeoutMs)
        async let httpTask = probeTCP(host: host, port: httpPort, timeoutMs: timeoutMs)
        async let separateHttpsTask: Bool? = (httpsPort == httpPort)
            ? nil
            : await probeTCP(host: host, port: httpsPort, timeoutMs: timeoutMs)

        let socksResult = await socksTask
        let httpOK = await httpTask
        let httpsOK = await separateHttpsTask ?? httpOK

        switch socksResult {
        case .reachable(let latency):
            let overallHealthy = (config.portMode == .mixed) ? true : (httpOK && httpsOK)
            if overallHealthy {
                AppLogCenter.shared.debug(
                    category: .proxy,
                    source: "ProxyHealthProbe",
                    "Proxy healthy at \(host):\(socksPort) (\(latency)ms)"
                )
            } else {
                AppLogCenter.shared.warning(
                    category: .proxy,
                    source: "ProxyHealthProbe",
                    "SOCKS5 reachable at \(host):\(socksPort) (\(latency)ms), but HTTP/HTTPS split port unreachable (http=\(httpOK), https=\(httpsOK))"
                )
            }
            return ProxyHealthReport(
                isHealthy: overallHealthy,
                latencyMs: latency,
                socksReachable: true,
                httpReachable: config.portMode == .mixed ? true : httpOK,
                httpsReachable: config.portMode == .mixed ? true : httpsOK,
                httpOnlyDetected: false,
                authRequired: false,
                errorSummary: overallHealthy ? nil : "HTTP/HTTPS port unreachable"
            )
        case .httpOnlyPort:
            AppLogCenter.shared.warning(
                category: .proxy,
                source: "ProxyHealthProbe",
                "HTTP-only port detected at \(host):\(socksPort); SOCKS5 or mixed port required"
            )
            return ProxyHealthReport(
                isHealthy: false,
                latencyMs: nil,
                socksReachable: false,
                httpReachable: httpOK,
                httpsReachable: httpsOK,
                httpOnlyDetected: true,
                authRequired: false,
                errorSummary: "HTTP-only port detected; SOCKS5 or mixed port required"
            )
        case .authRequired:
            AppLogCenter.shared.warning(
                category: .proxy,
                source: "ProxyHealthProbe",
                "SOCKS5 authentication required at \(host):\(socksPort)"
            )
            return ProxyHealthReport(
                isHealthy: false,
                latencyMs: nil,
                socksReachable: false,
                httpReachable: httpOK,
                httpsReachable: httpsOK,
                httpOnlyDetected: false,
                authRequired: true,
                errorSummary: "SOCKS5 authentication required"
            )
        case .unreachable:
            AppLogCenter.shared.warning(
                category: .proxy,
                source: "ProxyHealthProbe",
                "Proxy unreachable at \(host):\(socksPort)"
            )
            return ProxyHealthReport(
                isHealthy: false,
                latencyMs: nil,
                socksReachable: false,
                httpReachable: httpOK,
                httpsReachable: httpsOK,
                httpOnlyDetected: false,
                authRequired: false,
                errorSummary: "Proxy unreachable"
            )
        }
    }

    public static func probeSocks5(host: String, port: Int, timeoutMs: Int = 1000) async -> SocksProbeOutcome {
        await Task.detached(priority: .userInitiated) {
            probeSocks5Sync(host: host, port: port, timeoutMs: timeoutMs)
        }.value
    }

    public static func probeTCP(host: String, port: Int, timeoutMs: Int = 800) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let fd = connectWithTimeout(host: host, port: port, timeoutMs: timeoutMs) else {
                return false
            }
            _ = close(fd)
            return true
        }.value
    }

    // MARK: - Synchronous POSIX Socket Probing

    private static func probeSocks5Sync(host: String, port: Int, timeoutMs: Int) -> SocksProbeOutcome {
        let start = CFAbsoluteTimeGetCurrent()
        guard let fd = connectWithTimeout(host: host, port: port, timeoutMs: timeoutMs) else {
            return .unreachable
        }
        defer { _ = close(fd) }

        var greeting: [UInt8] = [0x05, 0x01, 0x00]
        guard sendAll(fd: fd, bytes: &greeting, timeoutMs: timeoutMs) else {
            return .unreachable
        }

        var reply = [UInt8](repeating: 0, count: 2)
        guard recvExact(fd: fd, into: &reply, timeoutMs: timeoutMs) else {
            // Some HTTP-only proxies close or stall on binary SOCKS5 greeting; test HTTP probe to distinguish
            if isLikelyHTTPProxy(host: host, port: port, timeoutMs: min(timeoutMs, 500)) {
                return .httpOnlyPort
            }
            return .unreachable
        }

        if reply[0] != 0x05 {
            if reply[0] == UInt8(ascii: "H") || reply[0] == UInt8(ascii: "<") ||
               isLikelyHTTPProxy(host: host, port: port, timeoutMs: min(timeoutMs, 500)) {
                return .httpOnlyPort
            }
            return .unreachable
        }
        if reply[1] != 0x00 {
            return .authRequired
        }

        let elapsedMs = max(1, Int((CFAbsoluteTimeGetCurrent() - start) * 1000.0))
        return .reachable(latencyMs: elapsedMs)
    }

    private static func isLikelyHTTPProxy(host: String, port: Int, timeoutMs: Int) -> Bool {
        guard let fd = connectWithTimeout(host: host, port: port, timeoutMs: timeoutMs) else {
            return false
        }
        defer { _ = close(fd) }
        var req = Array("GET http://localhost/ HTTP/1.0\r\nHost: localhost\r\n\r\n".utf8)
        guard sendAll(fd: fd, bytes: &req, timeoutMs: timeoutMs) else { return false }
        var header = [UInt8](repeating: 0, count: 4)
        guard recvExact(fd: fd, into: &header, timeoutMs: timeoutMs) else { return false }
        return String(bytes: header, encoding: .ascii) == "HTTP"
    }

    private static func connectWithTimeout(host: String, port: Int, timeoutMs: Int) -> Int32? {
        guard (1...65535).contains(port) else { return nil }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC

        var res: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { hostPtr in
            String(port).withCString { portPtr in
                getaddrinfo(hostPtr, portPtr, &hints, &res)
            }
        }
        guard status == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }

        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let info = cur {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var one: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                let origFlags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

                let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
                    return fd
                }
                if errno == EINPROGRESS {
                    if waitPoll(fd: fd, events: Int16(POLLOUT), timeoutMs: timeoutMs) {
                        var soErr: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                            _ = fcntl(fd, F_SETFL, origFlags & ~O_NONBLOCK)
                            return fd
                        }
                    }
                }
                _ = close(fd)
            }
            cur = info.pointee.ai_next
        }
        return nil
    }

    private static func waitPoll(fd: Int32, events: Int16, timeoutMs: Int) -> Bool {
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let rc = poll(&pfd, 1, Int32(timeoutMs))
            if rc < 0 {
                if errno == EINTR { continue }
                return false
            }
            if rc == 0 { return false }
            if (pfd.revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
            if (events & Int16(POLLIN)) != 0 {
                return (pfd.revents & Int16(POLLIN | POLLHUP)) != 0
            }
            if (events & Int16(POLLOUT)) != 0 {
                return (pfd.revents & Int16(POLLOUT)) != 0 && (pfd.revents & Int16(POLLHUP)) == 0
            }
            return false
        }
    }

    private static func sendAll(fd: Int32, bytes: inout [UInt8], timeoutMs: Int) -> Bool {
        var sent = 0
        while sent < bytes.count {
            guard waitPoll(fd: fd, events: Int16(POLLOUT), timeoutMs: timeoutMs) else { return false }
            let n = bytes.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }

    private static func recvExact(fd: Int32, into buffer: inout [UInt8], timeoutMs: Int) -> Bool {
        let total = buffer.count
        var got = 0
        while got < total {
            guard waitPoll(fd: fd, events: Int16(POLLIN), timeoutMs: timeoutMs) else { return false }
            let n = buffer.withUnsafeMutableBytes { ptr in
                recv(fd, ptr.baseAddress!.advanced(by: got), total - got, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { return false }
            got += n
        }
        return true
    }
}
