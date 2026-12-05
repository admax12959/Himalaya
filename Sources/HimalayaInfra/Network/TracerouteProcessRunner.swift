public import Foundation
import Darwin
import os

// MARK: - Domain Types & Protocol

public enum TracerouteAddressFamily: String, Sendable, Equatable, Hashable {
    case ipv4
    case ipv6
}

public enum TracerouteSpecialIPKind: String, Sendable, Equatable, Hashable {
    case fakeIP
    case privateOrReserved
}

public enum TracerouteInputError: Error, Sendable, Equatable, LocalizedError {
    case emptyTarget
    case invalidSyntax(String)
    case dnsResolutionFailed(String)
    case blockedFakeIP(String)
    case blockedSpecialRange(String)
    case executableUnavailable(String)
    case spawnFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTarget:
            return "Target host or IP is empty"
        case .invalidSyntax(let detail):
            return "Invalid traceroute target syntax: \(detail)"
        case .dnsResolutionFailed(let detail):
            return "DNS resolution failed: \(detail)"
        case .blockedFakeIP(let ip):
            return "Blocked Fake-IP target (\(ip) in 198.18/15)"
        case .blockedSpecialRange(let ip):
            return "Blocked private or reserved target (\(ip))"
        case .executableUnavailable(let path):
            return "Traceroute binary unavailable at \(path)"
        case .spawnFailed(let detail):
            return "Failed spawning traceroute: \(detail)"
        }
    }
}

public struct TracerouteValidatedTarget: Sendable, Equatable, Hashable {
    public let originalTarget: String
    public let canonicalIP: String
    public let family: TracerouteAddressFamily
    public let executablePath: String
    public let arguments: [String]

    public init(
        originalTarget: String,
        canonicalIP: String,
        family: TracerouteAddressFamily,
        executablePath: String,
        arguments: [String]
    ) {
        self.originalTarget = originalTarget
        self.canonicalIP = canonicalIP
        self.family = family
        self.executablePath = executablePath
        self.arguments = arguments
    }
}

public struct TracerouteRawHop: Sendable, Equatable, Hashable {
    public let hop: Int
    public let ip: String?
    public let rttMs: Double?
    public let lossPercent: Int
    public let isSilent: Bool
    public let isFakeIP: Bool
    public let isPrivateOrReserved: Bool

    public init(
        hop: Int,
        ip: String?,
        rttMs: Double?,
        lossPercent: Int,
        isSilent: Bool,
        isFakeIP: Bool,
        isPrivateOrReserved: Bool
    ) {
        self.hop = hop
        self.ip = ip
        self.rttMs = rttMs
        self.lossPercent = min(100, max(0, lossPercent))
        self.isSilent = isSilent
        self.isFakeIP = isFakeIP
        self.isPrivateOrReserved = isPrivateOrReserved
    }
}

public enum TracerouteEarlyStopReason: String, Sendable, Equatable, Hashable {
    case consecutiveSilentHops
    case fakeIPFirstHop
    case timeout
    case cancelled
}

public enum TracerouteStreamEvent: Sendable, Equatable {
    case resolved(TracerouteValidatedTarget)
    case hop(TracerouteRawHop)
}

public struct TracerouteExecutionSummary: Sendable, Equatable {
    public let target: TracerouteValidatedTarget
    public let hops: [TracerouteRawHop]
    public let exitCode: Int32
    public let earlyStoppedReason: TracerouteEarlyStopReason?
    public let stderrSummary: String?

    public init(
        target: TracerouteValidatedTarget,
        hops: [TracerouteRawHop],
        exitCode: Int32,
        earlyStoppedReason: TracerouteEarlyStopReason? = nil,
        stderrSummary: String? = nil
    ) {
        self.target = target
        self.hops = hops
        self.exitCode = exitCode
        self.earlyStoppedReason = earlyStoppedReason
        self.stderrSummary = stderrSummary
    }
}

/// Abstraction over read-only system `traceroute` / `traceroute6` execution, supporting deterministic
/// stub injection in unit tests and `--gui-smoke`.
public protocol TracerouteProcessRunning: Sendable {
    func runTrace(
        target: String,
        maxHops: Int,
        totalTimeout: Duration,
        onEvent: @escaping @Sendable (TracerouteStreamEvent) async -> Void
    ) async throws -> TracerouteExecutionSummary
}

extension TracerouteProcessRunning {
    public func runTrace(
        target: String,
        onEvent: @escaping @Sendable (TracerouteStreamEvent) async -> Void
    ) async throws -> TracerouteExecutionSummary {
        try await runTrace(
            target: target,
            maxHops: TracerouteProcessRunner.defaultMaxHops,
            totalTimeout: TracerouteProcessRunner.defaultTotalTimeout,
            onEvent: onEvent
        )
    }
}

// MARK: - Hardened Streaming Traceroute Runner

/// Hardened read-only `/usr/sbin/traceroute` and `/usr/sbin/traceroute6` streaming runner.
///
/// Security & Liveness Guarantees:
/// 1. Strict input syntax check + `getaddrinfo` -> `inet_ntop` canonical IP literal resolution.
/// 2. Fail-closed gate rejecting RFC1918, Loopback, Link-Local, CGNAT (`100.64.0.0/10`),
///    and Fake-IP (`198.18.0.0/15`) targets before spawning any subprocess.
/// 3. Fixed argument vector `["-I", "-n", "-q", "1", "-w", "1", "-m", "24", "--", canonicalIP]` with `environment = [:]`.
///    Uses ICMP Echo (`-I`) so macOS bypass routers / Clash / Sing-box TPROXY / ISP NATs that drop UDP 33434+
///    still return real physical hops without requiring root privileges.
/// 4. `OSAllocatedUnfairLock` lifecycle guard + `DispatchSource` non-blocking line streaming +
///    parent pipe write ends closed immediately after `posix_spawn` (zero 64 KB pipe deadlock).
/// 5. Bounded `150ms SIGTERM -> SIGKILL` process-group reaper (`-pid`); awaits `waitpid` before returning.
/// 6. Adaptive early stop on consecutive `*` silent hops (4 if hop 1 never responds, 10 while crossing ISP MPLS
///    tunnels before the first public hop, 5 after public backbone hops) or hop-1 Fake-IP interception.
public struct TracerouteProcessRunner: TracerouteProcessRunning, Sendable {
    public static let ipv4ExecutablePath = "/usr/sbin/traceroute"
    public static let ipv6ExecutablePath = "/usr/sbin/traceroute6"
    public static let defaultMaxHops: Int = 24
    public static let defaultProbesPerHop: Int = 1
    public static let defaultWaitSeconds: Int = 1
    public static let defaultTotalTimeout: Duration = .seconds(18)
    public static let initialSilentHopStopThreshold: Int = 4
    public static let mplsTunnelSilentHopThreshold: Int = 10
    public static let consecutiveSilentHopStopThreshold: Int = 5
    public static let sigkillGraceMs: Int = 150

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "TracerouteProcessRunner")
    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.traceroute.io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let dnsQueue = DispatchQueue(
        label: "dev.himalaya.infra.traceroute.dns",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init() {}

    public func runTrace(
        target: String,
        maxHops: Int = TracerouteProcessRunner.defaultMaxHops,
        totalTimeout: Duration = TracerouteProcessRunner.defaultTotalTimeout,
        onEvent: @escaping @Sendable (TracerouteStreamEvent) async -> Void
    ) async throws -> TracerouteExecutionSummary {
        try Task.checkCancellation()
        let validated = try await Self.validateAndResolveTarget(target, maxHops: maxHops)
        try Task.checkCancellation()

        await onEvent(.resolved(validated))

        guard FileManager.default.isExecutableFile(atPath: validated.executablePath) else {
            throw TracerouteInputError.executableUnavailable(validated.executablePath)
        }

        let (stream, continuation) = AsyncStream<TracerouteStreamEvent>.makeStream()
        let controller = ProcessSessionController(
            validatedTarget: validated,
            totalTimeout: totalTimeout,
            streamContinuation: continuation
        )

        let drainTask = Task {
            for await event in stream {
                await onEvent(event)
            }
        }

        let summary: TracerouteExecutionSummary = await withTaskCancellationHandler {
            await controller.startAndWait()
        } onCancel: {
            controller.requestTermination(reason: .cancelled)
        }

        await drainTask.value
        if summary.earlyStoppedReason == .cancelled && Task.isCancelled {
            throw CancellationError()
        }
        return summary
    }

    // MARK: - Strict Target Validation & Canonical IP Resolution

    public static func validateTargetSyntax(_ rawTarget: String) throws -> String {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw TracerouteInputError.emptyTarget
        }

        // Unwrap optional bracketed IPv6 literal such as "[2606:4700::1111]"
        let unwrapped: String
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
            unwrapped = String(trimmed.dropFirst().dropLast())
        } else {
            unwrapped = trimmed
        }

        guard !unwrapped.isEmpty, unwrapped.utf8.count <= 253 else {
            throw TracerouteInputError.invalidSyntax("Host length out of range")
        }
        guard !unwrapped.hasPrefix("-") else {
            throw TracerouteInputError.invalidSyntax("Leading hyphen is rejected")
        }

        let forbiddenChars = CharacterSet(charactersIn: "/\\?#@;%$`\"'|<>&!*()[]{}=+,~")
        for scalar in unwrapped.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value >= 0x7F {
                throw TracerouteInputError.invalidSyntax("Control or non-ASCII characters are rejected")
            }
            if forbiddenChars.contains(scalar) {
                throw TracerouteInputError.invalidSyntax("Disallowed character in target")
            }
        }

        return unwrapped
    }

    public static func buildArguments(
        canonicalIP: String,
        maxHops: Int = defaultMaxHops
    ) -> [String] {
        let clampedHops = min(max(maxHops, 1), defaultMaxHops)
        return [
            "-I",
            "-n",
            "-q", "\(defaultProbesPerHop)",
            "-w", "\(defaultWaitSeconds)",
            "-m", "\(clampedHops)",
            "--",
            canonicalIP
        ]
    }

    public static func validateAndResolveTarget(
        _ rawTarget: String,
        maxHops: Int = defaultMaxHops
    ) async throws -> TracerouteValidatedTarget {
        let sanitized = try validateTargetSyntax(rawTarget)

        // Fast path: already a numeric IPv4/IPv6 literal (0ms, zero DNS).
        if let classified = classifyIPString(sanitized) {
            try enforceFailClosedSpecialGate(ip: classified.canonicalIP, special: classified.special)
            return buildValidatedTarget(
                originalTarget: sanitized,
                canonicalIP: classified.canonicalIP,
                family: classified.family,
                maxHops: maxHops
            )
        }

        // Hostname path: resolve off Swift cooperative pool via getaddrinfo -> inet_ntop.
        let resolved: (canonicalIP: String, family: TracerouteAddressFamily, special: TracerouteSpecialIPKind?) =
            try await withCheckedThrowingContinuation { continuation in
                dnsQueue.async {
                    do {
                        let result = try resolveHostnameSynchronously(sanitized)
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }

        try enforceFailClosedSpecialGate(ip: resolved.canonicalIP, special: resolved.special)
        return buildValidatedTarget(
            originalTarget: sanitized,
            canonicalIP: resolved.canonicalIP,
            family: resolved.family,
            maxHops: maxHops
        )
    }

    private static func buildValidatedTarget(
        originalTarget: String,
        canonicalIP: String,
        family: TracerouteAddressFamily,
        maxHops: Int
    ) -> TracerouteValidatedTarget {
        let executablePath = (family == .ipv4) ? ipv4ExecutablePath : ipv6ExecutablePath
        return TracerouteValidatedTarget(
            originalTarget: originalTarget,
            canonicalIP: canonicalIP,
            family: family,
            executablePath: executablePath,
            arguments: buildArguments(canonicalIP: canonicalIP, maxHops: maxHops)
        )
    }

    private static func enforceFailClosedSpecialGate(
        ip: String,
        special: TracerouteSpecialIPKind?
    ) throws {
        guard let special else { return }
        switch special {
        case .fakeIP:
            throw TracerouteInputError.blockedFakeIP(ip)
        case .privateOrReserved:
            throw TracerouteInputError.blockedSpecialRange(ip)
        }
    }

    private static func resolveHostnameSynchronously(
        _ host: String
    ) throws -> (canonicalIP: String, family: TracerouteAddressFamily, special: TracerouteSpecialIPKind?) {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_flags = AI_ADDRCONFIG

        var resPtr: UnsafeMutablePointer<addrinfo>?
        let rc = host.withCString { hostCString in
            getaddrinfo(hostCString, nil, &hints, &resPtr)
        }
        guard rc == 0, let first = resPtr else {
            let errText = String(cString: gai_strerror(rc))
            throw TracerouteInputError.dnsResolutionFailed(errText)
        }
        defer { freeaddrinfo(first) }

        var ipv4Candidate: (String, TracerouteAddressFamily, TracerouteSpecialIPKind?)?
        var ipv6Candidate: (String, TracerouteAddressFamily, TracerouteSpecialIPKind?)?

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let addr = current.pointee.ai_addr {
                if current.pointee.ai_family == AF_INET {
                    var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    if let canonical = formatIPv4(&sin.sin_addr) {
                        let special = classifySpecialIPv4(UInt32(bigEndian: sin.sin_addr.s_addr))
                        if ipv4Candidate == nil {
                            ipv4Candidate = (canonical, .ipv4, special)
                        }
                    }
                } else if current.pointee.ai_family == AF_INET6 {
                    var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    if let canonical = formatIPv6(&sin6.sin6_addr) {
                        let special = classifySpecialIPv6(sin6.sin6_addr)
                        if ipv6Candidate == nil {
                            ipv6Candidate = (canonical, .ipv6, special)
                        }
                    }
                }
            }
            cursor = current.pointee.ai_next
        }

        // Prefer IPv4 for traceroute compatibility when both A and AAAA exist.
        if let ipv4Candidate {
            return ipv4Candidate
        }
        if let ipv6Candidate {
            return ipv6Candidate
        }
        throw TracerouteInputError.dnsResolutionFailed("No usable IPv4 or IPv6 address returned")
    }

    // MARK: - Canonical IP Parsing & Special Range Bitmask Classifiers

    public static func classifyIPString(
        _ raw: String
    ) -> (canonicalIP: String, family: TracerouteAddressFamily, special: TracerouteSpecialIPKind?)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("%") else { return nil }

        var v4 = in_addr()
        if trimmed.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1,
           let canonical = formatIPv4(&v4)
        {
            let special = classifySpecialIPv4(UInt32(bigEndian: v4.s_addr))
            return (canonical, .ipv4, special)
        }

        var v6 = in6_addr()
        if trimmed.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1,
           let canonical = formatIPv6(&v6)
        {
            let special = classifySpecialIPv6(v6)
            return (canonical, .ipv6, special)
        }

        return nil
    }

    public static func classifySpecialIPv4(_ hostOrderIP: UInt32) -> TracerouteSpecialIPKind? {
        // 198.18.0.0/15 (Fake-IP used by Clash/Mihomo/Surge TUN)
        if (hostOrderIP & 0xFFFE_0000) == 0xC612_0000 {
            return .fakeIP
        }
        // 0.0.0.0/8 (Unspecified / This network)
        if (hostOrderIP & 0xFF00_0000) == 0x0000_0000 { return .privateOrReserved }
        // 10.0.0.0/8 (RFC1918)
        if (hostOrderIP & 0xFF00_0000) == 0x0A00_0000 { return .privateOrReserved }
        // 100.64.0.0/10 (CGNAT)
        if (hostOrderIP & 0xFFC0_0000) == 0x6440_0000 { return .privateOrReserved }
        // 127.0.0.0/8 (Loopback)
        if (hostOrderIP & 0xFF00_0000) == 0x7F00_0000 { return .privateOrReserved }
        // 169.254.0.0/16 (Link-Local)
        if (hostOrderIP & 0xFFFF_0000) == 0xA9FE_0000 { return .privateOrReserved }
        // 172.16.0.0/12 (RFC1918)
        if (hostOrderIP & 0xFFF0_0000) == 0xAC10_0000 { return .privateOrReserved }
        // 192.0.0.0/24 (IETF Protocol Assignments)
        if (hostOrderIP & 0xFFFF_FF00) == 0xC000_0000 { return .privateOrReserved }
        // 192.168.0.0/16 (RFC1918)
        if (hostOrderIP & 0xFFFF_0000) == 0xC0A8_0000 { return .privateOrReserved }
        // 224.0.0.0/4 (Multicast)
        if (hostOrderIP & 0xF000_0000) == 0xE000_0000 { return .privateOrReserved }
        // 240.0.0.0/4 (Reserved)
        if (hostOrderIP & 0xF000_0000) == 0xF000_0000 { return .privateOrReserved }
        return nil
    }

    public static func classifySpecialIPv6(_ addr: in6_addr) -> TracerouteSpecialIPKind? {
        let bytes = withUnsafeBytes(of: addr) { Array($0) }
        guard bytes.count == 16 else { return .privateOrReserved }

        // ::/128 (unspecified) and ::1/128 (loopback)
        let prefix15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if prefix15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return .privateOrReserved
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isV4Mapped {
            let embedded = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return classifySpecialIPv4(embedded)
        }
        // fc00::/7 (Unique Local Address)
        if (bytes[0] & 0xFE) == 0xFC {
            return .privateOrReserved
        }
        // fe80::/10 (Link-Local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return .privateOrReserved
        }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF {
            return .privateOrReserved
        }
        return nil
    }

    private static func formatIPv4(_ addr: inout in_addr) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let len = buf.firstIndex(of: 0) ?? buf.count
        return String(decoding: buf.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func formatIPv6(_ addr: inout in6_addr) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        let len = buf.firstIndex(of: 0) ?? buf.count
        return String(decoding: buf.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    // MARK: - Streaming Hop Line Parser

    /// Parses one line of `traceroute -n -q 2` or `traceroute6 -n -q 2` output.
    /// Returns `nil` for header banners, blank lines, or malformed lines.
    public static func parseHopLine(
        _ rawLine: String,
        probesPerHop: Int = defaultProbesPerHop
    ) -> TracerouteRawHop? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("traceroute") {
            return nil
        }

        let tokens = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let first = tokens.first,
              let hopNum = Int(first),
              (1...64).contains(hopNum),
              tokens.count >= 2
        else {
            return nil
        }

        var primaryIP: String?
        var primarySpecial: TracerouteSpecialIPKind?
        var rtts: [Double] = []
        var silentCount = 0

        var idx = 1
        while idx < tokens.count {
            let token = tokens[idx]
            if token == "*" {
                silentCount += 1
                idx += 1
                continue
            }
            if token.hasPrefix("!") {
                // ICMP unreachable/filter annotation (e.g. !H, !N, !X)
                idx += 1
                continue
            }
            if let ipInfo = classifyIPString(token) {
                if primaryIP == nil {
                    primaryIP = ipInfo.canonicalIP
                    primarySpecial = ipInfo.special
                }
                idx += 1
                continue
            }
            if idx + 1 < tokens.count,
               tokens[idx + 1].lowercased() == "ms",
               let ms = Double(token),
               ms.isFinite,
               ms >= 0
            {
                rtts.append(ms)
                idx += 2
                continue
            }
            // Handle rare compact "<num>ms" form
            if token.lowercased().hasSuffix("ms") {
                let numericPart = String(token.dropLast(2))
                if let ms = Double(numericPart), ms.isFinite, ms >= 0 {
                    rtts.append(ms)
                    idx += 1
                    continue
                }
            }
            idx += 1
        }

        let totalObserved = max(probesPerHop, rtts.count + silentCount)
        let isSilent = (primaryIP == nil && rtts.isEmpty)
        let avgRTT: Double? = {
            guard !rtts.isEmpty else { return nil }
            return rtts.reduce(0, +) / Double(rtts.count)
        }()
        let lossPercent: Int = {
            if isSilent { return 100 }
            guard totalObserved > 0 else { return 0 }
            let missing = max(silentCount, totalObserved - rtts.count)
            return min(100, Int((Double(missing) / Double(totalObserved) * 100.0).rounded()))
        }()

        return TracerouteRawHop(
            hop: hopNum,
            ip: primaryIP,
            rttMs: avgRTT,
            lossPercent: lossPercent,
            isSilent: isSilent,
            isFakeIP: primarySpecial == .fakeIP,
            isPrivateOrReserved: primarySpecial != nil
        )
    }

    // MARK: - Subprocess Session Controller (OSAllocatedUnfairLock + DispatchSource + 150ms Reaper)

    private final class ProcessSessionController: @unchecked Sendable {
        private struct State: Sendable {
            var pid: pid_t = 0
            var launched: Bool = false
            var terminating: Bool = false
            var completed: Bool = false
            var exitCode: Int32 = -1
            var earlyStopReason: TracerouteEarlyStopReason?
            var consecutiveSilentHops: Int = 0
            var hasSeenRespondingHop: Bool = false
            var hasSeenPublicHop: Bool = false
            var hops: [TracerouteRawHop] = []
            var stdoutLineBuffer = Data()
            var stderrData = Data()
            var outSourceCancelled: Bool = false
            var errSourceCancelled: Bool = false
        }

        private let target: TracerouteValidatedTarget
        private let totalTimeout: Duration
        private let streamContinuation: AsyncStream<TracerouteStreamEvent>.Continuation
        private let lock = OSAllocatedUnfairLock<State>(initialState: State())
        private let sourceLock = OSAllocatedUnfairLock<(out: (any DispatchSourceRead)?, err: (any DispatchSourceRead)?)>(
            initialState: (nil, nil)
        )
        private let group = DispatchGroup()

        init(
            validatedTarget: TracerouteValidatedTarget,
            totalTimeout: Duration,
            streamContinuation: AsyncStream<TracerouteStreamEvent>.Continuation
        ) {
            self.target = validatedTarget
            self.totalTimeout = totalTimeout
            self.streamContinuation = streamContinuation
        }

        func startAndWait() async -> TracerouteExecutionSummary {
            await withCheckedContinuation { continuation in
                var outPipe: [Int32] = [-1, -1]
                var errPipe: [Int32] = [-1, -1]

                guard Darwin.pipe(&outPipe) == 0 else {
                    streamContinuation.finish()
                    continuation.resume(returning: TracerouteExecutionSummary(
                        target: target,
                        hops: [],
                        exitCode: -1,
                        stderrSummary: "Failed creating stdout pipe"
                    ))
                    return
                }
                guard Darwin.pipe(&errPipe) == 0 else {
                    Self.closeFDIfValid(outPipe[0]); Self.closeFDIfValid(outPipe[1])
                    streamContinuation.finish()
                    continuation.resume(returning: TracerouteExecutionSummary(
                        target: target,
                        hops: [],
                        exitCode: -1,
                        stderrSummary: "Failed creating stderr pipe"
                    ))
                    return
                }

                for fd in [outPipe[0], outPipe[1], errPipe[0], errPipe[1]] {
                    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                }
                for fd in [outPipe[0], errPipe[0]] {
                    let flags = fcntl(fd, F_GETFL, 0)
                    if flags >= 0 {
                        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                    }
                }

                let pid: pid_t
                do {
                    pid = try Self.spawnProcessGroupLeader(
                        executablePath: target.executablePath,
                        arguments: target.arguments,
                        outWriteFD: outPipe[1],
                        errWriteFD: errPipe[1]
                    )
                } catch {
                    Self.closeFDIfValid(outPipe[0]); Self.closeFDIfValid(outPipe[1])
                    Self.closeFDIfValid(errPipe[0]); Self.closeFDIfValid(errPipe[1])
                    streamContinuation.finish()
                    continuation.resume(returning: TracerouteExecutionSummary(
                        target: target,
                        hops: [],
                        exitCode: -1,
                        stderrSummary: error.localizedDescription
                    ))
                    return
                }

                // Close parent write ends immediately after posix_spawn to prevent 64 KB pipe deadlocks.
                Self.closeFDIfValid(outPipe[1])
                Self.closeFDIfValid(errPipe[1])

                let alreadyCancelled = lock.withLock { st -> Bool in
                    st.pid = pid
                    st.launched = true
                    return st.terminating
                }

                attachReadSources(outReadFD: outPipe[0], errReadFD: errPipe[0])
                startWaitPID(pid: pid)

                if alreadyCancelled {
                    terminateProcessGroup(pid: pid)
                }

                let timeoutMs = Self.durationToMilliseconds(totalTimeout)
                let timeoutWork = DispatchWorkItem { [weak self] in
                    self?.requestTermination(reason: .timeout)
                }
                TracerouteProcessRunner.ioQueue.asyncAfter(
                    deadline: .now() + .milliseconds(timeoutMs),
                    execute: timeoutWork
                )

                group.notify(queue: TracerouteProcessRunner.ioQueue) { [weak self] in
                    timeoutWork.cancel()
                    guard let self else {
                        continuation.resume(returning: TracerouteExecutionSummary(
                            target: self?.target ?? TracerouteValidatedTarget(
                                originalTarget: "",
                                canonicalIP: "",
                                family: .ipv4,
                                executablePath: "",
                                arguments: []
                            ),
                            hops: [],
                            exitCode: -1
                        ))
                        return
                    }
                    let summary = self.finalize()
                    self.streamContinuation.finish()
                    continuation.resume(returning: summary)
                }
            }
        }

        func requestTermination(reason: TracerouteEarlyStopReason) {
            let pidToKill: pid_t? = lock.withLock { st in
                if st.earlyStopReason == nil {
                    st.earlyStopReason = reason
                }
                guard st.launched && !st.completed && !st.terminating && st.pid > 0 else {
                    st.terminating = true
                    return nil
                }
                st.terminating = true
                return st.pid
            }
            if let pidToKill {
                terminateProcessGroup(pid: pidToKill)
            }
        }

        private func terminateProcessGroup(pid: pid_t) {
            _ = kill(-pid, SIGTERM)
            TracerouteProcessRunner.ioQueue.asyncAfter(
                deadline: .now() + .milliseconds(TracerouteProcessRunner.sigkillGraceMs)
            ) { [weak self] in
                guard let self else { return }
                let shouldKill = self.lock.withLock { !$0.completed }
                if shouldKill {
                    _ = kill(-pid, SIGKILL)
                    self.cancelAllSources()
                }
            }
        }

        private func attachReadSources(outReadFD: Int32, errReadFD: Int32) {
            let outSource = DispatchSource.makeReadSource(
                fileDescriptor: outReadFD,
                queue: TracerouteProcessRunner.ioQueue
            )
            let errSource = DispatchSource.makeReadSource(
                fileDescriptor: errReadFD,
                queue: TracerouteProcessRunner.ioQueue
            )

            sourceLock.withLock { sources in
                sources.out = outSource
                sources.err = errSource
            }

            group.enter()
            outSource.setCancelHandler { [weak self] in
                Self.closeFDIfValid(outReadFD)
                self?.lock.withLock { $0.outSourceCancelled = true }
                self?.group.leave()
            }
            outSource.setEventHandler { [weak self] in
                self?.drainStdoutChunk(fd: outReadFD, source: outSource)
            }

            group.enter()
            errSource.setCancelHandler { [weak self] in
                Self.closeFDIfValid(errReadFD)
                self?.lock.withLock { $0.errSourceCancelled = true }
                self?.group.leave()
            }
            errSource.setEventHandler { [weak self] in
                self?.drainStderrChunk(fd: errReadFD, source: errSource)
            }

            outSource.resume()
            errSource.resume()
        }

        private func startWaitPID(pid: pid_t) {
            group.enter()
            TracerouteProcessRunner.ioQueue.async { [weak self] in
                defer { self?.group.leave() }
                var status: Int32 = 0
                while true {
                    let rc = waitpid(pid, &status, 0)
                    if rc < 0 && errno == EINTR {
                        continue
                    }
                    let exitCode: Int32
                    if rc == pid {
                        if (status & 0x7f) == 0 {
                            exitCode = (status >> 8) & 0xff
                        } else {
                            exitCode = status & 0x7f
                        }
                    } else {
                        exitCode = -1
                    }
                    let isTerminating = self?.lock.withLock { st -> Bool in
                        st.exitCode = exitCode
                        return st.terminating
                    } ?? false

                    if isTerminating {
                        self?.cancelAllSources()
                    }
                    break
                }
            }
        }

        private func drainStdoutChunk(fd: Int32, source: any DispatchSourceRead) {
            var buffer = [UInt8](repeating: 0, count: 8_192)
            var eofReached = false

            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    let lines = extractCompleteLines(chunk: Data(buffer[0..<n]))
                    processParsedLines(lines)
                } else if n == 0 {
                    eofReached = true
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    eofReached = true
                    break
                }
            }

            if eofReached {
                if let trailing = flushTrailingStdoutLine() {
                    processParsedLines([trailing])
                }
                let alreadyCancelled = lock.withLock { $0.outSourceCancelled }
                if !alreadyCancelled {
                    source.cancel()
                }
            }
        }

        private func drainStderrChunk(fd: Int32, source: any DispatchSourceRead) {
            var buffer = [UInt8](repeating: 0, count: 4_096)
            var eofReached = false

            while true {
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n > 0 {
                    let slice = Data(buffer[0..<n])
                    lock.withLock { st in
                        if st.stderrData.count < 16_384 {
                            let remaining = 16_384 - st.stderrData.count
                            st.stderrData.append(slice.prefix(remaining))
                        }
                    }
                } else if n == 0 {
                    eofReached = true
                    break
                } else {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN || err == EWOULDBLOCK { break }
                    eofReached = true
                    break
                }
            }

            if eofReached {
                let alreadyCancelled = lock.withLock { $0.errSourceCancelled }
                if !alreadyCancelled {
                    source.cancel()
                }
            }
        }

        private func extractCompleteLines(chunk: Data) -> [String] {
            lock.withLock { st in
                st.stdoutLineBuffer.append(chunk)
                var lines: [String] = []
                while let newlineIndex = st.stdoutLineBuffer.firstIndex(of: 0x0A) {
                    let lineData = st.stdoutLineBuffer[st.stdoutLineBuffer.startIndex..<newlineIndex]
                    st.stdoutLineBuffer.removeSubrange(st.stdoutLineBuffer.startIndex...newlineIndex)
                    if let line = String(data: lineData, encoding: .utf8) {
                        lines.append(line)
                    }
                }
                return lines
            }
        }

        private func flushTrailingStdoutLine() -> String? {
            lock.withLock { st in
                guard !st.stdoutLineBuffer.isEmpty else { return nil }
                let data = st.stdoutLineBuffer
                st.stdoutLineBuffer.removeAll(keepingCapacity: false)
                return String(data: data, encoding: .utf8)
            }
        }

        private func processParsedLines(_ lines: [String]) {
            for line in lines {
                guard let hop = TracerouteProcessRunner.parseHopLine(line) else { continue }
                enum Action {
                    case emit(TracerouteRawHop)
                    case emitAndStop(TracerouteRawHop, TracerouteEarlyStopReason)
                    case ignore
                }
                let action: Action = lock.withLock { st in
                    if st.terminating || st.completed {
                        return .ignore
                    }
                    st.hops.append(hop)
                    if hop.hop == 1 && hop.isFakeIP {
                        return .emitAndStop(hop, .fakeIPFirstHop)
                    }
                    if hop.isSilent {
                        st.consecutiveSilentHops += 1
                        let stopThreshold: Int = if !st.hasSeenRespondingHop {
                            TracerouteProcessRunner.initialSilentHopStopThreshold
                        } else if !st.hasSeenPublicHop {
                            TracerouteProcessRunner.mplsTunnelSilentHopThreshold
                        } else {
                            TracerouteProcessRunner.consecutiveSilentHopStopThreshold
                        }
                        if st.consecutiveSilentHops >= stopThreshold {
                            return .emitAndStop(hop, .consecutiveSilentHops)
                        }
                    } else {
                        st.hasSeenRespondingHop = true
                        if !hop.isPrivateOrReserved && !hop.isFakeIP {
                            st.hasSeenPublicHop = true
                        }
                        st.consecutiveSilentHops = 0
                    }
                    return .emit(hop)
                }

                switch action {
                case .emit(let hop):
                    streamContinuation.yield(.hop(hop))
                case .emitAndStop(let hop, let reason):
                    streamContinuation.yield(.hop(hop))
                    requestTermination(reason: reason)
                    return
                case .ignore:
                    return
                }
            }
        }

        private func cancelAllSources() {
            let sources = sourceLock.withLock { $0 }
            let outCancelled = lock.withLock { $0.outSourceCancelled }
            let errCancelled = lock.withLock { $0.errSourceCancelled }
            if !outCancelled {
                sources.out?.cancel()
            }
            if !errCancelled {
                sources.err?.cancel()
            }
        }

        private func finalize() -> TracerouteExecutionSummary {
            let snapshot = lock.withLock { st -> State in
                st.completed = true
                return st
            }
            sourceLock.withLock { sources in
                sources.out = nil
                sources.err = nil
            }
            let rawStderr = String(data: snapshot.stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stderrSummary = (rawStderr?.isEmpty == false) ? String(rawStderr!.prefix(256)) : nil
            return TracerouteExecutionSummary(
                target: target,
                hops: snapshot.hops,
                exitCode: snapshot.exitCode,
                earlyStoppedReason: snapshot.earlyStopReason,
                stderrSummary: stderrSummary
            )
        }

        private static func spawnProcessGroupLeader(
            executablePath: String,
            arguments: [String],
            outWriteFD: Int32,
            errWriteFD: Int32
        ) throws -> pid_t {
            var fileActions: posix_spawn_file_actions_t?
            let faRC = posix_spawn_file_actions_init(&fileActions)
            guard faRC == 0 else {
                throw TracerouteInputError.spawnFailed("file_actions_init(\(faRC))")
            }
            defer { _ = posix_spawn_file_actions_destroy(&fileActions) }

            _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            _ = posix_spawn_file_actions_adddup2(&fileActions, outWriteFD, STDOUT_FILENO)
            _ = posix_spawn_file_actions_adddup2(&fileActions, errWriteFD, STDERR_FILENO)

            var attr: posix_spawnattr_t?
            let attrRC = posix_spawnattr_init(&attr)
            guard attrRC == 0 else {
                throw TracerouteInputError.spawnFailed("spawnattr_init(\(attrRC))")
            }
            defer { _ = posix_spawnattr_destroy(&attr) }

            let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
            _ = posix_spawnattr_setflags(&attr, flags)
            _ = posix_spawnattr_setpgroup(&attr, 0)

            let argvStrings = [executablePath] + arguments
            var argvPtrs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
            argvPtrs.append(nil)
            defer {
                for ptr in argvPtrs {
                    if let ptr { free(ptr) }
                }
            }

            // Strictly empty environment (`environment = [:]`).
            var envPtrs: [UnsafeMutablePointer<CChar>?] = [nil]

            var childPID: pid_t = 0
            let spawnRC = executablePath.withCString { pathCStr in
                posix_spawn(&childPID, pathCStr, &fileActions, &attr, &argvPtrs, &envPtrs)
            }
            guard spawnRC == 0, childPID > 0 else {
                throw TracerouteInputError.spawnFailed(String(cString: strerror(spawnRC)))
            }
            return childPID
        }

        private static func closeFDIfValid(_ fd: Int32) {
            if fd >= 0 {
                _ = Darwin.close(fd)
            }
        }

        private static func durationToMilliseconds(_ duration: Duration) -> Int {
            let clampedSeconds = min(max(duration.components.seconds, 0), 300)
            let subsecMs = max(duration.components.attoseconds, 0) / 1_000_000_000_000_000
            return max(100, Int(clampedSeconds) * 1_000 + Int(subsecMs))
        }
    }
}
