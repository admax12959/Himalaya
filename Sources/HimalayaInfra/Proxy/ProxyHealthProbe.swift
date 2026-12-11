public import Foundation
public import HimalayaCore
import Darwin
import os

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

    private static let probeQueue = DispatchQueue(
        label: "dev.himalaya.infra.proxy.probe",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static func probe(config: ProxyConfig, timeoutMs: Int = 1200) async -> ProxyHealthReport {
        if config.routingMode == .direct {
            return ProxyHealthReport(
                isHealthy: true,
                latencyMs: 0,
                socksReachable: false,
                httpReachable: false,
                httpsReachable: false,
                httpOnlyDetected: false,
                authRequired: false,
                errorSummary: nil
            )
        }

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
        async let httpTask: Bool = {
            if config.portMode == .socks5Only {
                return false
            }
            return await probeHTTPProxy(host: host, port: httpPort, timeoutMs: timeoutMs)
        }()
        async let separateHttpsTask: Bool? = {
            if config.portMode == .socks5Only || httpsPort == httpPort {
                return nil
            }
            return await probeHTTPProxy(host: host, port: httpsPort, timeoutMs: timeoutMs)
        }()

        let socksResult = await socksTask
        let httpOK = await httpTask
        let httpsOK = await separateHttpsTask ?? httpOK

        if Task.isCancelled {
            return ProxyHealthReport(
                isHealthy: false,
                latencyMs: nil,
                socksReachable: false,
                httpReachable: false,
                httpsReachable: false,
                errorSummary: "Cancelled"
            )
        }

        switch socksResult {
        case .reachable(let latency):
            let overallHealthy: Bool = switch config.portMode {
            case .mixed, .socks5Only:
                true
            case .split:
                httpOK && httpsOK
            }
            if overallHealthy {
                if config.portMode == .mixed && (!httpOK || !httpsOK) {
                    AppLogCenter.shared.warning(
                        category: .proxy,
                        source: "ProxyHealthProbe",
                        "SOCKS5 reachable at \(host):\(socksPort) (\(latency)ms), but HTTP CONNECT did not respond on mixed port (port appears SOCKS5-only)"
                    )
                } else {
                    AppLogCenter.shared.debug(
                        category: .proxy,
                        source: "ProxyHealthProbe",
                        "Proxy healthy at \(host):\(socksPort) (\(latency)ms, mode=\(config.portMode.rawValue), http=\(httpOK), https=\(httpsOK))"
                    )
                }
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
                httpReachable: config.portMode == .socks5Only ? false : httpOK,
                httpsReachable: config.portMode == .socks5Only ? false : httpsOK,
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
                httpReachable: config.portMode == .socks5Only ? true : httpOK,
                httpsReachable: config.portMode == .socks5Only ? true : httpsOK,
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
                httpReachable: config.portMode == .socks5Only ? false : httpOK,
                httpsReachable: config.portMode == .socks5Only ? false : httpsOK,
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
                httpReachable: config.portMode == .socks5Only ? false : httpOK,
                httpsReachable: config.portMode == .socks5Only ? false : httpsOK,
                httpOnlyDetected: false,
                authRequired: false,
                errorSummary: "Proxy unreachable"
            )
        }
    }

    /// Probes whether `host:port` speaks HTTP proxy protocol (HTTP CONNECT / HTTP status line)
    /// without opening any external upstream connection.
    public static func probeHTTPProxy(host: String, port: Int, timeoutMs: Int = 800) async -> Bool {
        let cancelPipe = ProbeCancelPipe()
        if Task.isCancelled {
            cancelPipe.cancel()
            cancelPipe.close()
            return false
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probeQueue.async {
                    defer { cancelPipe.close() }
                    let deadline = CFAbsoluteTimeGetCurrent() + Double(max(1, timeoutMs)) / 1000.0
                    let ok = isLikelyHTTPProxy(
                        host: host,
                        port: port,
                        deadline: deadline,
                        cancelPipe: cancelPipe
                    )
                    continuation.resume(returning: ok)
                }
            }
        } onCancel: {
            cancelPipe.cancel()
        }
    }

    public static func probeSocks5(host: String, port: Int, timeoutMs: Int = 1000) async -> SocksProbeOutcome {
        let cancelPipe = ProbeCancelPipe()
        if Task.isCancelled {
            cancelPipe.cancel()
            cancelPipe.close()
            return .unreachable
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probeQueue.async {
                    defer { cancelPipe.close() }
                    let outcome = probeSocks5Sync(
                        host: host,
                        port: port,
                        timeoutMs: timeoutMs,
                        cancelPipe: cancelPipe
                    )
                    continuation.resume(returning: outcome)
                }
            }
        } onCancel: {
            cancelPipe.cancel()
        }
    }

    public static func probeTCP(host: String, port: Int, timeoutMs: Int = 800) async -> Bool {
        let cancelPipe = ProbeCancelPipe()
        if Task.isCancelled {
            cancelPipe.cancel()
            cancelPipe.close()
            return false
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                probeQueue.async {
                    defer { cancelPipe.close() }
                    let deadline = CFAbsoluteTimeGetCurrent() + Double(max(1, timeoutMs)) / 1000.0
                    guard let fd = connectWithTimeout(
                        host: host,
                        port: port,
                        deadline: deadline,
                        cancelPipe: cancelPipe
                    ) else {
                        continuation.resume(returning: false)
                        return
                    }
                    _ = Darwin.close(fd)
                    continuation.resume(returning: true)
                }
            }
        } onCancel: {
            cancelPipe.cancel()
        }
    }

    // MARK: - Cooperative Cancel Wake Pipe

    private final class ProbeCancelPipe: Sendable {
        private struct State: Sendable {
            var readFD: Int32
            var writeFD: Int32
            var cancelled: Bool
        }

        private let state: OSAllocatedUnfairLock<State>

        init() {
            var fds: [Int32] = [-1, -1]
            if Darwin.pipe(&fds) == 0 {
                _ = fcntl(fds[1], F_SETNOSIGPIPE, 1)
                for fd in fds {
                    let flags = fcntl(fd, F_GETFL, 0)
                    if flags >= 0 {
                        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                    }
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                }
                self.state = OSAllocatedUnfairLock(
                    initialState: State(readFD: fds[0], writeFD: fds[1], cancelled: false)
                )
            } else {
                self.state = OSAllocatedUnfairLock(
                    initialState: State(readFD: -1, writeFD: -1, cancelled: false)
                )
            }
        }

        var isCancelled: Bool {
            state.withLock { $0.cancelled }
        }

        var readFD: Int32 {
            state.withLock { $0.readFD }
        }

        func cancel() {
            state.withLock { st in
                st.cancelled = true
                if st.writeFD >= 0 {
                    var byte: UInt8 = 1
                    _ = Darwin.write(st.writeFD, &byte, 1)
                }
            }
        }

        func close() {
            state.withLock { st in
                if st.writeFD >= 0 {
                    _ = Darwin.close(st.writeFD)
                    st.writeFD = -1
                }
                if st.readFD >= 0 {
                    _ = Darwin.close(st.readFD)
                    st.readFD = -1
                }
            }
        }

        deinit {
            close()
        }
    }

    // MARK: - Synchronous POSIX Socket Probing

    private static func probeSocks5Sync(
        host: String,
        port: Int,
        timeoutMs: Int,
        cancelPipe: ProbeCancelPipe
    ) -> SocksProbeOutcome {
        guard !cancelPipe.isCancelled else { return .unreachable }
        let clampedTimeoutMs = max(1, timeoutMs)
        let start = CFAbsoluteTimeGetCurrent()
        let deadline = start + Double(clampedTimeoutMs) / 1000.0

        guard let fd = connectWithTimeout(host: host, port: port, deadline: deadline, cancelPipe: cancelPipe) else {
            return .unreachable
        }
        defer { _ = Darwin.close(fd) }

        var greeting: [UInt8] = [0x05, 0x01, 0x00]
        guard sendAll(fd: fd, bytes: &greeting, deadline: deadline, cancelPipe: cancelPipe) else {
            return .unreachable
        }

        var reply = [UInt8](repeating: 0, count: 2)
        guard recvExact(fd: fd, into: &reply, deadline: deadline, cancelPipe: cancelPipe) else {
            guard !cancelPipe.isCancelled else { return .unreachable }
            // Some HTTP-only proxies close or stall on binary SOCKS5 greeting; test HTTP probe to distinguish
            let fallbackDeadline = CFAbsoluteTimeGetCurrent() + Double(min(clampedTimeoutMs, 500)) / 1000.0
            if isLikelyHTTPProxy(host: host, port: port, deadline: fallbackDeadline, cancelPipe: cancelPipe) {
                return .httpOnlyPort
            }
            return .unreachable
        }

        if reply[0] != 0x05 {
            guard !cancelPipe.isCancelled else { return .unreachable }
            let fallbackDeadline = CFAbsoluteTimeGetCurrent() + Double(min(clampedTimeoutMs, 500)) / 1000.0
            if reply[0] == UInt8(ascii: "H") || reply[0] == UInt8(ascii: "<") ||
               isLikelyHTTPProxy(host: host, port: port, deadline: fallbackDeadline, cancelPipe: cancelPipe) {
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

    private static func isLikelyHTTPProxy(
        host: String,
        port: Int,
        deadline: CFAbsoluteTime,
        cancelPipe: ProbeCancelPipe
    ) -> Bool {
        guard !cancelPipe.isCancelled else { return false }
        guard let fd = connectWithTimeout(host: host, port: port, deadline: deadline, cancelPipe: cancelPipe) else {
            return false
        }
        defer { _ = Darwin.close(fd) }
        // Use CONNECT to an unconnectable local port 0: every HTTP CONNECT / mixed proxy responds
        // with an HTTP/1.x status line (400/403/407/502/503) without making any external request,
        // whereas SOCKS5-only listeners reject non-0x05 bytes and close or reply with binary SOCKS.
        var req = Array("CONNECT 127.0.0.1:0 HTTP/1.1\r\nHost: 127.0.0.1:0\r\n\r\n".utf8)
        guard sendAll(fd: fd, bytes: &req, deadline: deadline, cancelPipe: cancelPipe) else { return false }
        var header = [UInt8](repeating: 0, count: 5)
        guard recvExact(fd: fd, into: &header, deadline: deadline, cancelPipe: cancelPipe) else { return false }
        return String(bytes: header, encoding: .ascii) == "HTTP/"
    }

    private static func isNumericIPLiteral(_ host: String) -> Bool {
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            return true
        }
        let strippedV6 = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var v6 = in6_addr()
        return strippedV6.withCString { inet_pton(AF_INET6, $0, &v6) } == 1
    }

    private static func connectWithTimeout(
        host: String,
        port: Int,
        deadline: CFAbsoluteTime,
        cancelPipe: ProbeCancelPipe
    ) -> Int32? {
        guard !cancelPipe.isCancelled, (1...65535).contains(port) else { return nil }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_family = AF_UNSPEC
        if isNumericIPLiteral(host) {
            hints.ai_flags = AI_NUMERICHOST
        }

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
            if cancelPipe.isCancelled || CFAbsoluteTimeGetCurrent() >= deadline {
                return nil
            }
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                var one: Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                let origFlags = fcntl(fd, F_GETFL, 0)
                if origFlags >= 0 {
                    _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)
                }

                let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    return fd
                }
                if errno == EINPROGRESS {
                    if waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline, cancelPipe: cancelPipe) {
                        var soErr: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                            return fd
                        }
                    }
                }
                _ = Darwin.close(fd)
            }
            cur = info.pointee.ai_next
        }
        return nil
    }

    private static func waitPoll(
        fd: Int32,
        events: Int16,
        deadline: CFAbsoluteTime,
        cancelPipe: ProbeCancelPipe
    ) -> Bool {
        let cancelFD = cancelPipe.readFD
        while true {
            if cancelPipe.isCancelled {
                return false
            }
            let remainingSeconds = deadline - CFAbsoluteTimeGetCurrent()
            if remainingSeconds <= 0 {
                return false
            }
            let remainingMs = Int32(min(Double(Int32.max), max(1.0, ceil(remainingSeconds * 1000.0))))

            if cancelFD >= 0 {
                var pfds: [pollfd] = [
                    pollfd(fd: fd, events: events, revents: 0),
                    pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0)
                ]
                let rc = poll(&pfds, nfds_t(pfds.count), remainingMs)
                if rc < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if rc == 0 { return false }
                if pfds[1].revents != 0 || cancelPipe.isCancelled {
                    return false
                }
                return evaluatePollRevents(pfds[0].revents, requested: events)
            } else {
                var pfd = pollfd(fd: fd, events: events, revents: 0)
                let sliceMs = min(remainingMs, 50)
                let rc = poll(&pfd, 1, sliceMs)
                if rc < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if rc == 0 {
                    continue
                }
                return evaluatePollRevents(pfd.revents, requested: events)
            }
        }
    }

    private static func evaluatePollRevents(_ revents: Int16, requested events: Int16) -> Bool {
        if (revents & Int16(POLLERR | POLLNVAL)) != 0 { return false }
        if (events & Int16(POLLIN)) != 0 {
            return (revents & Int16(POLLIN | POLLHUP)) != 0
        }
        if (events & Int16(POLLOUT)) != 0 {
            return (revents & Int16(POLLOUT)) != 0 && (revents & Int16(POLLHUP)) == 0
        }
        return false
    }

    private static func sendAll(
        fd: Int32,
        bytes: inout [UInt8],
        deadline: CFAbsoluteTime,
        cancelPipe: ProbeCancelPipe
    ) -> Bool {
        var sent = 0
        while sent < bytes.count {
            guard waitPoll(fd: fd, events: Int16(POLLOUT), deadline: deadline, cancelPipe: cancelPipe) else {
                return false
            }
            let n = bytes.withUnsafeBytes { ptr in
                send(fd, ptr.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
            }
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                return false
            }
            if n == 0 { return false }
            sent += n
        }
        return true
    }

    private static func recvExact(
        fd: Int32,
        into buffer: inout [UInt8],
        deadline: CFAbsoluteTime,
        cancelPipe: ProbeCancelPipe
    ) -> Bool {
        let total = buffer.count
        var got = 0
        while got < total {
            guard waitPoll(fd: fd, events: Int16(POLLIN), deadline: deadline, cancelPipe: cancelPipe) else {
                return false
            }
            let n = buffer.withUnsafeMutableBytes { ptr in
                recv(fd, ptr.baseAddress!.advanced(by: got), total - got, 0)
            }
            if n < 0 {
                let err = errno
                if err == EINTR || err == EAGAIN || err == EWOULDBLOCK { continue }
                return false
            }
            if n == 0 { return false }
            got += n
        }
        return true
    }
}
