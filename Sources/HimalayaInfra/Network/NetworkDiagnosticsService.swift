public import Foundation
public import HimalayaCore
import os

/// Immutable input context for a 5-probe Antigravity network environment diagnostic run.
public struct NetworkDiagnosticsContext: Sendable, Equatable, Hashable {
    public let config: ProxyConfig
    public let sourceAppURL: URL?
    public let sourceBundleIdentifier: String?
    public let managedPID: Int32?

    public init(
        config: ProxyConfig,
        sourceAppURL: URL? = nil,
        sourceBundleIdentifier: String? = nil,
        managedPID: Int32? = nil
    ) {
        self.config = config
        self.sourceAppURL = sourceAppURL
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.managedPID = managedPID
    }
}

/// Completed 5-row diagnostic execution output ready to feed into `NetworkDiagnosticsMachine.Event.finishRun`.
public struct NetworkDiagnosticsRunOutput: Sendable, Equatable, Hashable {
    /// Always 5 elements ordered strictly by `DiagnosticProbeID.rawValue` (0...4).
    public let rows: [DiagnosticProbeResult]
    public let endpointSummary: String
    public let elapsedMs: Int

    public init(
        rows: [DiagnosticProbeResult],
        endpointSummary: String,
        elapsedMs: Int
    ) {
        self.rows = rows
        self.endpointSummary = endpointSummary
        self.elapsedMs = max(0, elapsedMs)
    }
}

/// Injectable diagnostic runner abstraction enabling 100% offline deterministic stubs
/// in `--gui-smoke` and unit/contract tests.
public protocol NetworkDiagnosticsProbing: Sendable {
    func runDiagnostics(
        context: NetworkDiagnosticsContext,
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws -> NetworkDiagnosticsRunOutput
}

extension NetworkDiagnosticsProbing {
    public func runDiagnostics(
        context: NetworkDiagnosticsContext
    ) async throws -> NetworkDiagnosticsRunOutput {
        try await runDiagnostics(
            context: context,
            onProbeStarted: { _ in },
            onProbeCompleted: { _ in }
        )
    }
}

/// Direct (non-proxied) egress baseline snapshot used to detect proxy tunnel leaks.
public struct DirectEgressBaseline: Sendable, Equatable, Hashable {
    public let ip: String
    public let countryCode: String?

    public init(ip: String, countryCode: String? = nil) {
        self.ip = ip
        self.countryCode = countryCode
    }
}

/// Thread-safe 60-second TTL cache for the direct (non-proxied) egress baseline.
public final class DirectBaselineCache: Sendable {
    private struct Entry: Sendable {
        let baseline: DirectEgressBaseline
        let fetchedAt: ContinuousClock.Instant
    }

    private let ttl: Duration
    private let state = OSAllocatedUnfairLock<Entry?>(initialState: nil)

    public init(ttl: Duration = .seconds(60)) {
        self.ttl = ttl
    }

    public func cachedValue(now: ContinuousClock.Instant = .now) -> DirectEgressBaseline? {
        state.withLock { entry in
            guard let entry else { return nil }
            if entry.fetchedAt.duration(to: now) <= ttl {
                return entry.baseline
            }
            return nil
        }
    }

    public func store(_ baseline: DirectEgressBaseline, now: ContinuousClock.Instant = .now) {
        state.withLock { $0 = Entry(baseline: baseline, fetchedAt: now) }
    }

    public func clear() {
        state.withLock { $0 = nil }
    }
}

/// Pure public-network & local read-only 5-probe diagnostic service for Antigravity direct launch.
///
/// Compliance & privacy guarantees:
/// - Zero Antigravity private APIs, zero OAuth tokens, zero cookies, zero account credentials.
/// - Strictly allowlisted public network endpoints only (`cloudflare.com`, `ipinfo.io`,
///   `connectivitycheck.gstatic.com`, `www.googleapis.com`) routed fail-closed through raw SOCKS5h
///   (`ATYP=0x03` remote DNS) when SOCKS5 is available.
/// - NEVER writes plaintext public egress IP addresses into `AppLogCenter`, `os.Logger`, or `detailLines`
///   (structured `DiagnosticProbeResult.egressIP` is provided strictly for on-demand UI reveal with
///   `maskEgressIP(_:)` default masking).
/// - Cooperative structured concurrency cancellation (`Task.isCancelled` / `CancellationError`) aborts
///   in-flight socket and `NWConnection` / `URLSession` requests immediately.
public struct NetworkDiagnosticsService: NetworkDiagnosticsProbing, Sendable {
    public typealias ProxyProbeExecutor = @Sendable (ProxyConfig, Int) async -> ProxyHealthReport
    public typealias HTTPTransport = @Sendable (
        _ request: URLRequest,
        _ route: HTTPProxyRoute,
        _ allowedHosts: Set<String>,
        _ maxBytes: Int64,
        _ requestTimeout: TimeInterval
    ) async throws -> HTTPByteResponse
    public typealias DirectBaselineProvider = @Sendable () async throws -> DirectEgressBaseline?
    public typealias SystemProxyProvider = @Sendable () -> SystemProxySnapshot?

    public static let localProxyTimeoutMs: Int = 1500
    public static let highLatencyWarningThresholdMs: Int = 200
    public static let httpRequestTimeout: TimeInterval = 8.0
    public static let directBaselineTimeout: TimeInterval = 3.0
    public static let directBaselineCacheTTL: Duration = .seconds(60)
    public static let egressMaxBytes: Int64 = 16_384
    public static let upstreamTLSMaxBytes: Int64 = 4_096

    public static let cloudflareTraceURL = URL(string: "https://cloudflare.com/cdn-cgi/trace")!
    public static let ipInfoFallbackURL = URL(string: "https://ipinfo.io/json")!
    public static let gstaticGenerate204URL = URL(string: "https://connectivitycheck.gstatic.com/generate_204")!
    public static let googleAPIsGenerate204URL = URL(string: "https://www.googleapis.com/generate_204")!

    public static let egressAllowedHosts: Set<String> = [
        "cloudflare.com",
        "ipinfo.io"
    ]
    public static let upstreamTLSAllowedHosts: Set<String> = [
        "connectivitycheck.gstatic.com",
        "www.googleapis.com"
    ]
    /// Egress regions that always fail closed (e.g., CN indicates direct leak or unsupported domestic egress).
    public static let hardBlockedRegionCodes: Set<String> = [
        "CN"
    ]
    /// Additional restricted regions that produce a `.restricted` warning.
    public static let restrictedRegionCodes: Set<String> = [
        "CN", "HK", "MO", "RU", "BY", "CU", "IR", "KP", "SY"
    ]
    public static let protectedNoProxyHosts: [String] = [
        "googleapis.com",
        "gstatic.com",
        "google.com"
    ]

    public static let sharedDirectBaselineCache = DirectBaselineCache(ttl: directBaselineCacheTTL)

    public static let defaultProxyProbe: ProxyProbeExecutor = { config, timeoutMs in
        await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
    }

    public static let defaultHTTPTransport: HTTPTransport = { request, route, allowedHosts, maxBytes, requestTimeout in
        if case .appProxy(let proxyConfig, let transport) = route, transport == .socks5 {
            return try await Socks5hHTTPSClient.fetchBytesLimited(
                request: request,
                proxyConfig: proxyConfig,
                allowedHosts: allowedHosts,
                maxBytes: maxBytes,
                requestTimeout: requestTimeout
            )
        }
        return try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout,
            resourceTimeout: max(requestTimeout + 2.0, 10.0)
        )
    }

    public static let defaultDirectBaselineProvider: DirectBaselineProvider = {
        try await fetchDirectBaseline(
            cache: sharedDirectBaselineCache,
            httpTransport: defaultHTTPTransport
        )
    }

    /// Fetches the direct (non-proxied) egress baseline from `https://cloudflare.com/cdn-cgi/trace`,
    /// reusing any valid entry cached within `cache`'s TTL (default 60s).
    /// Non-cancellation network errors safely degrade to `nil` so offline-direct / proxy-only networks
    /// are not falsely blocked.
    public static func fetchDirectBaseline(
        cache: DirectBaselineCache = sharedDirectBaselineCache,
        httpTransport: HTTPTransport = defaultHTTPTransport
    ) async throws -> DirectEgressBaseline? {
        try Task.checkCancellation()
        if let cached = cache.cachedValue() {
            return cached
        }
        do {
            let response = try await httpTransport(
                makeDiagnosticGETRequest(url: cloudflareTraceURL),
                .direct,
                ["cloudflare.com"],
                egressMaxBytes,
                directBaselineTimeout
            )
            try Task.checkCancellation()
            guard (200...299).contains(response.statusCode),
                  let text = String(data: response.data, encoding: .utf8),
                  let parsed = parseCloudflareTrace(text)
            else {
                return nil
            }
            let baseline = DirectEgressBaseline(ip: parsed.ip, countryCode: parsed.countryCode)
            cache.store(baseline)
            return baseline
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private static let logger = Logger(subsystem: "dev.himalaya.infra", category: "NetworkDiagnosticsService")
    private static let logSource = "NetworkDiagnosticsService"

    private let conflictDetector: OriginalAppConflictDetector
    private let proxyProbe: ProxyProbeExecutor
    private let httpTransport: HTTPTransport
    private let directBaselineProvider: DirectBaselineProvider?
    private let systemProxyProvider: SystemProxyProvider
    private let logCenter: AppLogCenter

    public init(
        conflictDetector: OriginalAppConflictDetector,
        proxyProbe: @escaping ProxyProbeExecutor = NetworkDiagnosticsService.defaultProxyProbe,
        httpTransport: @escaping HTTPTransport = NetworkDiagnosticsService.defaultHTTPTransport,
        directBaselineProvider: DirectBaselineProvider? = nil,
        systemProxyProvider: @escaping SystemProxyProvider = { SystemProxyReader.readCurrent() },
        logCenter: AppLogCenter = .shared
    ) {
        self.conflictDetector = conflictDetector
        self.proxyProbe = proxyProbe
        self.httpTransport = httpTransport
        self.directBaselineProvider = directBaselineProvider
        self.systemProxyProvider = systemProxyProvider
        self.logCenter = logCenter
    }

    /// Production configuration backed by live local proxy probing, raw SOCKS5h HTTPS transport,
    /// 60s-cached direct baseline leak detection, macOS system proxy reader, and read-only host
    /// conflict inspection.
    public static func live(logCenter: AppLogCenter = .shared) -> NetworkDiagnosticsService {
        NetworkDiagnosticsService(
            conflictDetector: .live(),
            proxyProbe: defaultProxyProbe,
            httpTransport: defaultHTTPTransport,
            directBaselineProvider: defaultDirectBaselineProvider,
            systemProxyProvider: { SystemProxyReader.readCurrent() },
            logCenter: logCenter
        )
    }

    // MARK: - Execution Pipeline

    public func runDiagnostics(
        context: NetworkDiagnosticsContext,
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws -> NetworkDiagnosticsRunOutput {
        try Task.checkCancellation()

        let startClock = ContinuousClock.now
        let endpointSummary = Self.formatEndpointSummary(for: context.config)
        logCenter.info(
            category: .diagnostics,
            source: Self.logSource,
            "Starting 5-probe network diagnostics for \(endpointSummary)"
        )

        var results: [DiagnosticProbeResult] = []
        results.reserveCapacity(NetworkDiagnosticsMachine.probeCount)

        // Probe 1: Local proxy SOCKS5 / HTTP handshake & latency
        try Task.checkCancellation()
        await onProbeStarted(.localProxyHandshake)
        let (probe1Result, localProxyOutcome) = try await runProbe1LocalProxyHandshake(config: context.config)
        try Task.checkCancellation()
        results.append(probe1Result)
        await onProbeCompleted(probe1Result)

        // Probes 2, 3, 4: Explicitly skipped in order if local proxy cannot route traffic, otherwise executed
        switch localProxyOutcome {
        case .unreachable(let reason):
            let skipDetail = "Skipped because local proxy handshake failed (\(reason))"
            for probe in [DiagnosticProbeID.egressGeo, .upstreamTLS, .dnsAndProtocolPolicy] {
                try Task.checkCancellation()
                await onProbeStarted(probe)
                let skipped = DiagnosticProbeResult.skipped(
                    probe: probe,
                    summary: "依赖本地代理握手",
                    detailLines: [skipDetail]
                )
                results.append(skipped)
                await onProbeCompleted(skipped)
            }

        case .authRequired:
            let skipDetail = "Skipped because local SOCKS5 proxy requires authentication"
            for probe in [DiagnosticProbeID.egressGeo, .upstreamTLS, .dnsAndProtocolPolicy] {
                try Task.checkCancellation()
                await onProbeStarted(probe)
                let skipped = DiagnosticProbeResult.skipped(
                    probe: probe,
                    summary: "依赖本地代理握手",
                    detailLines: [skipDetail]
                )
                results.append(skipped)
                await onProbeCompleted(skipped)
            }

        case .socksAvailable, .httpOnly:
            let transport: AppProxyTransport = {
                if case .httpOnly = localProxyOutcome {
                    return .httpConnect
                }
                return .socks5
            }()

            // Probe 2: Public egress IP & regional availability
            try Task.checkCancellation()
            await onProbeStarted(.egressGeo)
            let probe2Result = try await runProbe2EgressGeo(
                config: context.config,
                transport: transport
            )
            try Task.checkCancellation()
            results.append(probe2Result)
            await onProbeCompleted(probe2Result)

            // Probe 3: Public HTTPS/TLS reachability
            try Task.checkCancellation()
            await onProbeStarted(.upstreamTLS)
            let probe3Result = try await runProbe3UpstreamTLS(
                config: context.config,
                transport: transport
            )
            try Task.checkCancellation()
            results.append(probe3Result)
            await onProbeCompleted(probe3Result)

            // Probe 4: Local deterministic DNS & protocol leak policy check
            try Task.checkCancellation()
            await onProbeStarted(.dnsAndProtocolPolicy)
            let probe4Result = runProbe4DNSAndProtocolPolicy(
                context: context,
                localProxyOutcome: localProxyOutcome
            )
            try Task.checkCancellation()
            results.append(probe4Result)
            await onProbeCompleted(probe4Result)
        }

        // Probe 5: Original Antigravity single-instance conflict inspection (ALWAYS runs)
        try Task.checkCancellation()
        await onProbeStarted(.singleInstance)
        let probe5Result = runProbe5SingleInstance(context: context)
        try Task.checkCancellation()
        results.append(probe5Result)
        await onProbeCompleted(probe5Result)

        let elapsedMs = Self.elapsedMilliseconds(since: startClock)
        let verdict = NetworkDiagnosticsMachine.reduceVerdict(from: results)

        // Privacy hard rule: NEVER log plaintext egress IP; log region code & latencies only.
        let regionLog = results[DiagnosticProbeID.egressGeo.rawValue].egressCountryCode ?? "n/a"
        let p1LatencyLog = results[DiagnosticProbeID.localProxyHandshake.rawValue].latencyMs.map { "\($0)ms" } ?? "n/a"
        let p3LatencyLog = results[DiagnosticProbeID.upstreamTLS.rawValue].latencyMs.map { "\($0)ms" } ?? "n/a"
        let verdictLog = Self.verdictLogDescription(verdict)
        let summaryMessage =
            "Diagnostics completed (\(verdictLog)) in \(elapsedMs)ms [endpoint=\(endpointSummary), proxy=\(p1LatencyLog), region=\(regionLog), tls=\(p3LatencyLog)]"

        switch verdict {
        case .ready:
            logCenter.info(category: .diagnostics, source: Self.logSource, summaryMessage)
        case .restricted:
            logCenter.warning(category: .diagnostics, source: Self.logSource, summaryMessage)
        case .blocked:
            logCenter.error(category: .diagnostics, source: Self.logSource, summaryMessage)
        }

        return NetworkDiagnosticsRunOutput(
            rows: results,
            endpointSummary: endpointSummary,
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Probe 1: Local Proxy Handshake

    private enum LocalProxyOutcome: Sendable {
        case socksAvailable(ProxyHealthReport)
        case httpOnly(ProxyHealthReport)
        case authRequired(ProxyHealthReport)
        case unreachable(reason: String)
    }

    private func runProbe1LocalProxyHandshake(
        config: ProxyConfig
    ) async throws -> (DiagnosticProbeResult, LocalProxyOutcome) {
        do {
            try config.validate()
        } catch {
            let reason = "invalid proxy configuration: \(error)"
            let result = DiagnosticProbeResult(
                probe: .localProxyHandshake,
                severity: .fail,
                summary: "代理配置无效",
                detailLines: [
                    "Endpoint: \(Self.formatEndpointSummary(for: config))",
                    "Validation error: \(error)"
                ],
                blockReason: .unreachable
            )
            return (result, .unreachable(reason: reason))
        }

        let report = await proxyProbe(config, Self.localProxyTimeoutMs)
        try Task.checkCancellation()

        let endpoint = Self.formatEndpointSummary(for: config)
        var details: [String] = [
            "Endpoint: \(endpoint)",
            "Port mode: \(config.portMode.rawValue)",
            "SOCKS5 reachable: \(report.socksReachable)",
            "HTTP reachable: \(report.httpReachable)",
            "HTTPS reachable: \(report.httpsReachable)"
        ]
        if let latency = report.latencyMs {
            details.append("Handshake latency: \(latency) ms")
        }
        if let errorSummary = report.errorSummary, !errorSummary.isEmpty {
            details.append("Probe detail: \(errorSummary)")
        }

        if report.socksReachable {
            let splitHTTPHealthy = (config.portMode == .mixed) || (report.httpReachable && report.httpsReachable)
            let latencyMs = report.latencyMs
            let isHighLatency = (latencyMs ?? 0) >= Self.highLatencyWarningThresholdMs

            if splitHTTPHealthy && !isHighLatency {
                let summary = latencyMs.map { "SOCKS5 可达 · \($0) ms" } ?? "SOCKS5 可达"
                return (
                    DiagnosticProbeResult(
                        probe: .localProxyHandshake,
                        severity: .pass,
                        summary: summary,
                        detailLines: details,
                        latencyMs: latencyMs
                    ),
                    .socksAvailable(report)
                )
            } else {
                let summary: String
                if !splitHTTPHealthy {
                    summary = latencyMs.map { "SOCKS5 可达（\($0) ms），HTTP/HTTPS 分端口不可达" }
                        ?? "SOCKS5 可达，HTTP/HTTPS 分端口不可达"
                } else {
                    summary = "SOCKS5 可达但延迟较高 · \(latencyMs ?? Self.highLatencyWarningThresholdMs) ms"
                }
                return (
                    DiagnosticProbeResult(
                        probe: .localProxyHandshake,
                        severity: .warn,
                        summary: summary,
                        detailLines: details,
                        latencyMs: latencyMs
                    ),
                    .socksAvailable(report)
                )
            }
        }

        if report.httpOnlyDetected {
            return (
                DiagnosticProbeResult(
                    probe: .localProxyHandshake,
                    severity: .fail,
                    summary: "检测到纯 HTTP 代理端口（需要 SOCKS5 或混合端口）",
                    detailLines: details,
                    blockReason: .httpOnlyPort
                ),
                .httpOnly(report)
            )
        }

        if report.authRequired {
            return (
                DiagnosticProbeResult(
                    probe: .localProxyHandshake,
                    severity: .fail,
                    summary: "SOCKS5 代理需要认证（当前仅支持无认证本地端口）",
                    detailLines: details,
                    blockReason: .authRequired
                ),
                .authRequired(report)
            )
        }

        let unreachableReason = report.errorSummary ?? "unreachable"
        return (
            DiagnosticProbeResult(
                probe: .localProxyHandshake,
                severity: .fail,
                summary: "本地代理端口不可达",
                detailLines: details,
                blockReason: .unreachable
            ),
            .unreachable(reason: unreachableReason)
        )
    }

    // MARK: - Probe 2: Public Egress IP & Region Availability

    private struct EgressLookupAttempt: Sendable {
        let provider: String
        let ip: String
        let countryCode: String?
        let latencyMs: Int
    }

    private func runProbe2EgressGeo(
        config: ProxyConfig,
        transport: AppProxyTransport
    ) async throws -> DiagnosticProbeResult {
        let route: HTTPProxyRoute = .appProxy(config, transport: transport)
        let baselineProvider = directBaselineProvider

        // Fetch direct baseline concurrently with proxied egress check (zero extra latency when cached or fast).
        async let directBaselineTask: DirectEgressBaseline? = {
            guard let baselineProvider else { return nil }
            return try await baselineProvider()
        }()

        var failureNotes: [String] = []
        var sawTimeout = false
        var partialPrimary: EgressLookupAttempt?
        var resolvedAttempt: EgressLookupAttempt?

        // Primary: GET https://cloudflare.com/cdn-cgi/trace over raw SOCKS5h tunnel
        do {
            let start = ContinuousClock.now
            let response = try await httpTransport(
                Self.makeDiagnosticGETRequest(url: Self.cloudflareTraceURL),
                route,
                Self.egressAllowedHosts,
                Self.egressMaxBytes,
                Self.httpRequestTimeout
            )
            let latencyMs = Self.elapsedMilliseconds(since: start)

            if (200...299).contains(response.statusCode),
               let text = String(data: response.data, encoding: .utf8),
               let parsed = Self.parseCloudflareTrace(text)
            {
                let attempt = EgressLookupAttempt(
                    provider: "cloudflare.com/cdn-cgi/trace",
                    ip: parsed.ip,
                    countryCode: parsed.countryCode,
                    latencyMs: latencyMs
                )
                if attempt.countryCode != nil {
                    resolvedAttempt = attempt
                } else {
                    partialPrimary = attempt
                    failureNotes.append("Primary (cloudflare.com): missing valid country code")
                }
            } else {
                failureNotes.append("Primary (cloudflare.com): HTTP \(response.statusCode)")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if Self.isTimeoutError(error) {
                sawTimeout = true
            }
            failureNotes.append("Primary (cloudflare.com): \(Self.describeNetworkError(error))")
        }

        try Task.checkCancellation()

        // Fallback: GET https://ipinfo.io/json over the same proxy tunnel
        if resolvedAttempt == nil {
            do {
                let start = ContinuousClock.now
                let response = try await httpTransport(
                    Self.makeDiagnosticGETRequest(url: Self.ipInfoFallbackURL),
                    route,
                    Self.egressAllowedHosts,
                    Self.egressMaxBytes,
                    Self.httpRequestTimeout
                )
                let latencyMs = Self.elapsedMilliseconds(since: start)

                if (200...299).contains(response.statusCode),
                   let parsed = Self.parseIPInfoJSON(response.data)
                {
                    resolvedAttempt = EgressLookupAttempt(
                        provider: "ipinfo.io/json",
                        ip: parsed.ip,
                        countryCode: parsed.countryCode,
                        latencyMs: latencyMs
                    )
                } else {
                    failureNotes.append("Fallback (ipinfo.io): HTTP \(response.statusCode)")
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isTimeoutError(error) {
                    sawTimeout = true
                }
                failureNotes.append("Fallback (ipinfo.io): \(Self.describeNetworkError(error))")
            }
        }

        let directBaseline = try await directBaselineTask

        if let attempt = resolvedAttempt ?? partialPrimary {
            return Self.buildEgressResult(
                attempt: attempt,
                directBaseline: directBaseline,
                transport: transport,
                fallbackNotes: resolvedAttempt == nil ? failureNotes : (resolvedAttempt?.provider == "ipinfo.io/json" ? failureNotes : [])
            )
        }

        Self.logger.error(
            "Egress IP lookup failed (transport=\(transport.rawValue, privacy: .public), timeout=\(sawTimeout, privacy: .public))"
        )
        let summary = sawTimeout
            ? "经代理查询出口 IP 超时"
            : "经代理查询出口 IP 失败"
        var details = ["Transport: \(transport == .socks5 ? "socks5h (raw ATYP=0x03)" : transport.rawValue)"]
        details.append(contentsOf: failureNotes)
        return DiagnosticProbeResult(
            probe: .egressGeo,
            severity: .fail,
            summary: summary,
            detailLines: details,
            blockReason: .internetFailed
        )
    }

    private static func buildEgressResult(
        attempt: EgressLookupAttempt,
        directBaseline: DirectEgressBaseline?,
        transport: AppProxyTransport,
        fallbackNotes: [String]
    ) -> DiagnosticProbeResult {
        let maskedIP = maskEgressIP(attempt.ip)
        let transportLabel = (transport == .socks5) ? "socks5h (raw ATYP=0x03)" : transport.rawValue
        var details: [String] = [
            "Provider: \(attempt.provider)",
            "Transport: \(transportLabel)",
            "Egress IP (masked): \(maskedIP)",
            "Country: \(attempt.countryCode ?? "unknown")",
            "Latency: \(attempt.latencyMs) ms"
        ]

        let normalizedEgressIP = attempt.ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedDirectIP = directBaseline?.ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let directBaseline, let normalizedDirectIP, !normalizedDirectIP.isEmpty {
            let maskedDirect = maskEgressIP(directBaseline.ip)
            let matchesDirect = (normalizedEgressIP == normalizedDirectIP)
            details.append(
                "Direct baseline (masked): \(maskedDirect) (loc=\(directBaseline.countryCode ?? "unknown"), match=\(matchesDirect))"
            )
            if matchesDirect {
                details.append(contentsOf: fallbackNotes)
                return DiagnosticProbeResult(
                    probe: .egressGeo,
                    severity: .fail,
                    summary: "出口 IP 与本机直连一致（疑似流量未走代理）",
                    detailLines: details,
                    latencyMs: attempt.latencyMs,
                    egressIP: attempt.ip,
                    egressCountryCode: attempt.countryCode,
                    blockReason: .egressBlocked
                )
            }
        }

        details.append(contentsOf: fallbackNotes)

        guard let countryCode = attempt.countryCode else {
            return DiagnosticProbeResult(
                probe: .egressGeo,
                severity: .warn,
                summary: "已获取出口 IP，但地域识别不可用",
                detailLines: details,
                latencyMs: attempt.latencyMs,
                egressIP: attempt.ip,
                egressCountryCode: nil
            )
        }

        if hardBlockedRegionCodes.contains(countryCode) {
            return DiagnosticProbeResult(
                probe: .egressGeo,
                severity: .fail,
                summary: "出口地域 \(countryCode) 受限（疑似直连或国内出口），已拦截",
                detailLines: details,
                latencyMs: attempt.latencyMs,
                egressIP: attempt.ip,
                egressCountryCode: countryCode,
                blockReason: .egressBlocked
            )
        }

        if restrictedRegionCodes.contains(countryCode) {
            return DiagnosticProbeResult(
                probe: .egressGeo,
                severity: .warn,
                summary: "出口地域 \(countryCode) 可能受限，建议切换节点",
                detailLines: details,
                latencyMs: attempt.latencyMs,
                egressIP: attempt.ip,
                egressCountryCode: countryCode
            )
        }

        return DiagnosticProbeResult(
            probe: .egressGeo,
            severity: .pass,
            summary: "出口地域 \(countryCode) 可用",
            detailLines: details,
            latencyMs: attempt.latencyMs,
            egressIP: attempt.ip,
            egressCountryCode: countryCode
        )
    }

    // MARK: - Probe 3: Public HTTPS / TLS Reachability

    private func runProbe3UpstreamTLS(
        config: ProxyConfig,
        transport: AppProxyTransport
    ) async throws -> DiagnosticProbeResult {
        let route: HTTPProxyRoute = .appProxy(config, transport: transport)
        let transportLabel = (transport == .socks5) ? "socks5h (raw ATYP=0x03)" : transport.rawValue
        var details: [String] = ["Transport: \(transportLabel)"]

        // Step 1: GET https://connectivitycheck.gstatic.com/generate_204 (assert HTTP 204 + measure latency)
        let gstaticLatencyMs: Int
        do {
            let start = ContinuousClock.now
            let response = try await httpTransport(
                Self.makeDiagnosticGETRequest(url: Self.gstaticGenerate204URL),
                route,
                Self.upstreamTLSAllowedHosts,
                Self.upstreamTLSMaxBytes,
                Self.httpRequestTimeout
            )
            let elapsed = Self.elapsedMilliseconds(since: start)
            details.append("connectivitycheck.gstatic.com/generate_204: HTTP \(response.statusCode) (\(elapsed) ms)")
            guard response.statusCode == 204 else {
                details.append("Expected HTTP 204 from connectivitycheck.gstatic.com/generate_204")
                return DiagnosticProbeResult(
                    probe: .upstreamTLS,
                    severity: .fail,
                    summary: "公共 HTTPS 连通性异常（HTTP \(response.statusCode)）",
                    detailLines: details,
                    blockReason: .internetFailed
                )
            }
            gstaticLatencyMs = elapsed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            details.append("connectivitycheck.gstatic.com/generate_204 error: \(Self.describeNetworkError(error))")
            return DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .fail,
                summary: "公共 HTTPS / TLS 连通性检测失败",
                detailLines: details,
                blockReason: .internetFailed
            )
        }

        try Task.checkCancellation()

        // Step 2: GET https://www.googleapis.com/generate_204 (verify standard HTTPS/TLS handshake & reachability)
        do {
            let start = ContinuousClock.now
            let response = try await httpTransport(
                Self.makeDiagnosticGETRequest(url: Self.googleAPIsGenerate204URL),
                route,
                Self.upstreamTLSAllowedHosts,
                Self.upstreamTLSMaxBytes,
                Self.httpRequestTimeout
            )
            let elapsed = Self.elapsedMilliseconds(since: start)
            details.append("www.googleapis.com/generate_204: HTTP \(response.statusCode) (\(elapsed) ms)")

            guard (100...599).contains(response.statusCode) else {
                details.append("Unexpected HTTP status code \(response.statusCode) from www.googleapis.com")
                return DiagnosticProbeResult(
                    probe: .upstreamTLS,
                    severity: .fail,
                    summary: "HTTPS / TLS 响应异常（HTTP \(response.statusCode)）",
                    detailLines: details,
                    blockReason: .internetFailed
                )
            }

            return DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .pass,
                summary: "HTTPS / TLS 连通 · \(gstaticLatencyMs) ms",
                detailLines: details,
                latencyMs: gstaticLatencyMs
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            details.append("www.googleapis.com/generate_204 error: \(Self.describeNetworkError(error))")
            return DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .fail,
                summary: "TLS 握手或上游 HTTPS 不可达",
                detailLines: details,
                blockReason: .internetFailed
            )
        }
    }

    // MARK: - Probe 4: Local Deterministic DNS & Protocol Policy

    private func runProbe4DNSAndProtocolPolicy(
        context: NetworkDiagnosticsContext,
        localProxyOutcome: LocalProxyOutcome
    ) -> DiagnosticProbeResult {
        let config = context.config
        let engine = DirectOriginalEngine()
        let launchArguments: [String]
        let launchEnvironment: [String: String]
        let planSource: String

        if let sourceAppURL = context.sourceAppURL,
           let plan = try? engine.prepareLaunchPlan(sourceAppURL: sourceAppURL, config: config)
        {
            launchArguments = plan.arguments
            launchEnvironment = plan.environment
            planSource = "DirectOriginalEngine.prepareLaunchPlan"
        } else if let params = try? DirectOriginalEngine.buildLaunchParameters(config: config) {
            launchArguments = params.arguments
            launchEnvironment = params.environment
            planSource = "DirectOriginalEngine.buildLaunchParameters"
        } else {
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "无法生成直启代理参数",
                detailLines: ["DirectOriginalEngine failed validating proxy config"],
                blockReason: .unreachable
            )
        }

        let probe1SocksConfirmed: Bool
        let probe1HTTPOnly: Bool
        switch localProxyOutcome {
        case .socksAvailable:
            probe1SocksConfirmed = true
            probe1HTTPOnly = false
        case .httpOnly:
            probe1SocksConfirmed = false
            probe1HTTPOnly = true
        case .authRequired, .unreachable:
            probe1SocksConfirmed = false
            probe1HTTPOnly = false
        }

        // Sub-check 1: ALL_PROXY / all_proxy use socks5h:// remote DNS & Probe 1 confirmed SOCKS5
        let allProxyUpper = launchEnvironment["ALL_PROXY"] ?? ""
        let allProxyLower = launchEnvironment["all_proxy"] ?? ""
        let hasSocks5hEnv = allProxyUpper.hasPrefix("socks5h://") && allProxyLower.hasPrefix("socks5h://")
        let subcheck1OK = hasSocks5hEnv && probe1SocksConfirmed

        // Sub-check 2: blockUDP enabled & Chromium QUIC/WebRTC UDP leak-prevention flags present
        let hasDisableQUIC = launchArguments.contains("--disable-quic")
        let hasWebRTCDisable = launchArguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        let subcheck2OK = config.blockUDP && hasDisableQUIC && hasWebRTCDisable

        // Sub-check 3: NoProxyMatcher must not accidentally match critical Google domains or wildcard "*"
        let matcher = NoProxyMatcher(raw: config.noProxy)
        let offendingNoProxyMatches = Self.findOffendingNoProxyRules(matcher: matcher)
        let subcheck3OK = offendingNoProxyMatches.isEmpty

        // Sub-check 4: NODE_USE_ENV_PROXY=1 for Electron / Node helper processes & informational system proxy snapshot
        let hasNodeEnvProxy = launchEnvironment["NODE_USE_ENV_PROXY"] == "1"
        let systemProxy = systemProxyProvider()
        let systemProxySummary: String
        if let systemProxy {
            let socksStr = systemProxy.socksPort.map(String.init) ?? "off"
            let httpStr = systemProxy.httpPort.map(String.init) ?? "off"
            let httpsStr = systemProxy.httpsPort.map(String.init) ?? "off"
            systemProxySummary =
                "host=\(systemProxy.host), mode=\(systemProxy.portMode.rawValue), socks=\(socksStr), http=\(httpStr), https=\(httpsStr)"
        } else {
            systemProxySummary = "none configured (not required)"
        }

        var details: [String] = [
            "Plan source: \(planSource)",
            "[1/4] Remote DNS (socks5h): \(subcheck1OK ? "PASS" : "FAIL") (ALL_PROXY=\(allProxyUpper), probe1Socks=\(probe1SocksConfirmed))",
            "[2/4] UDP/QUIC block: \(subcheck2OK ? "PASS" : "FAIL") (blockUDP=\(config.blockUDP), --disable-quic=\(hasDisableQUIC), WebRTC policy=\(hasWebRTCDisable))",
            "[3/4] NO_PROXY scope: \(subcheck3OK ? "PASS" : "FAIL") (rules=\(matcher.rules.count))",
            "[4/4] Node env proxy: \(hasNodeEnvProxy ? "PASS" : "FAIL") (NODE_USE_ENV_PROXY=\(launchEnvironment["NODE_USE_ENV_PROXY"] ?? "unset"))",
            "macOS system proxy snapshot: \(systemProxySummary)"
        ]
        for conflict in offendingNoProxyMatches {
            details.append("NO_PROXY conflict: \(conflict)")
        }

        if probe1HTTPOnly || !subcheck1OK {
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "SOCKS5h 远程 DNS 不可用（可能存在本地 DNS 泄漏）",
                detailLines: details,
                blockReason: probe1HTTPOnly ? .httpOnlyPort : .policyViolation
            )
        }

        let passedCount = 1 + (subcheck2OK ? 1 : 0) + (subcheck3OK ? 1 : 0) + (hasNodeEnvProxy ? 1 : 0)
        if !subcheck2OK || !subcheck3OK || !hasNodeEnvProxy {
            var failedItems: [String] = []
            if !subcheck2OK {
                failedItems.append("未启用 QUIC / UDP 阻断")
            }
            if !subcheck3OK {
                failedItems.append("NO_PROXY 误覆盖关键域名")
            }
            if !hasNodeEnvProxy {
                failedItems.append("缺少 NODE_USE_ENV_PROXY=1")
            }
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "\(passedCount) / 4 · \(failedItems.joined(separator: "、"))",
                detailLines: details,
                blockReason: .policyViolation
            )
        }

        return DiagnosticProbeResult(
            probe: .dnsAndProtocolPolicy,
            severity: .pass,
            summary: "4 / 4",
            detailLines: details
        )
    }

    // MARK: - Probe 5: Single-Instance Conflict Check

    private func runProbe5SingleInstance(
        context: NetworkDiagnosticsContext
    ) -> DiagnosticProbeResult {
        let conflictResult = conflictDetector.detect(
            sourceAppURL: context.sourceAppURL,
            bundleIdentifier: context.sourceBundleIdentifier,
            managedPID: context.managedPID
        )

        switch conflictResult.status {
        case .clear:
            return DiagnosticProbeResult(
                probe: .singleInstance,
                severity: .pass,
                summary: "可启动",
                detailLines: ["No conflicting Antigravity instance detected"]
            )

        case .managedInstanceRunning(let pid):
            return DiagnosticProbeResult(
                probe: .singleInstance,
                severity: .pass,
                summary: "运行中 · PID \(pid) · 已携带代理参数",
                detailLines: ["Tracked direct-launch Antigravity instance active (PID \(pid)); zero external conflict"]
            )

        case .externalConflict(let detail):
            return DiagnosticProbeResult(
                probe: .singleInstance,
                severity: .fail,
                summary: "检测到原版 Antigravity 正在运行（PID \(detail.pid)）",
                detailLines: [
                    "Conflict source: \(detail.summary)",
                    "Please quit Antigravity (⌘Q) and re-run diagnostics before launching"
                ],
                blockReason: .originalAppRunning
            )
        }
    }

    // MARK: - Pure Parsing, Formatting & Privacy Masking Helpers

    /// Masks a public IPv4 or IPv6 address for privacy-safe default display
    /// (e.g. `"203.0.113.42"` -> `"203.0.•••.•••"`, `"2001:db8:85a3::1"` -> `"2001:db8:••••:••••"`).
    public static func maskEgressIP(_ rawIP: String) -> String {
        let trimmed = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "•••.•••" }

        let ipv4Parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        if ipv4Parts.count == 4, ipv4Parts.allSatisfy({ UInt8($0) != nil }) {
            return "\(ipv4Parts[0]).\(ipv4Parts[1]).•••.•••"
        }

        if trimmed.contains(":") {
            let segments = trimmed.split(separator: ":", omittingEmptySubsequences: false)
            let visible = segments.prefix(2).map(String.init)
            if visible.count == 2 {
                return "\(visible[0]):\(visible[1]):••••:••••"
            }
            return "••••:••••"
        }

        return "••••••"
    }

    /// Parses key-value lines returned by `https://cloudflare.com/cdn-cgi/trace`.
    public static func parseCloudflareTrace(_ text: String) -> (ip: String, countryCode: String?)? {
        var ip: String?
        var loc: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = line.firstIndex(of: "=") else { continue }
            let key = line[..<eqIdx]
            let value = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            if key == "ip" {
                ip = value
            } else if key == "loc" {
                loc = normalizeCountryCode(value)
            }
        }

        guard let ip, !ip.isEmpty else { return nil }
        return (ip: ip, countryCode: loc)
    }

    private struct IPInfoPayloadDTO: Decodable {
        let ip: String?
        let country: String?
    }

    /// Parses public `ip` and `country` fields returned by `https://ipinfo.io/json`.
    public static func parseIPInfoJSON(_ data: Data) -> (ip: String, countryCode: String?)? {
        guard let decoded = try? JSONDecoder().decode(IPInfoPayloadDTO.self, from: data) else {
            return nil
        }
        guard let rawIP = decoded.ip?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawIP.isEmpty else {
            return nil
        }
        let country = decoded.country.flatMap(normalizeCountryCode)
        return (ip: rawIP, countryCode: country)
    }

    public static func formatEndpointSummary(for config: ProxyConfig) -> String {
        let host = config.formattedHostForURL
        guard !host.isEmpty else { return "<invalid>" }
        switch config.portMode {
        case .mixed:
            return "\(host):\(config.effectiveSocksPort)"
        case .split:
            if config.effectiveHttpPort == config.effectiveHttpsPort {
                return "SOCKS \(host):\(config.effectiveSocksPort) · HTTP \(config.effectiveHttpPort)"
            }
            return "SOCKS \(host):\(config.effectiveSocksPort) · HTTP \(config.effectiveHttpPort) · HTTPS \(config.effectiveHttpsPort)"
        }
    }

    private static func normalizeCountryCode(_ raw: String) -> String? {
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard upper.count == 2,
              upper != "XX",
              upper.unicodeScalars.allSatisfy({ $0 >= "A" && $0 <= "Z" })
        else {
            return nil
        }
        return upper
    }

    private static func findOffendingNoProxyRules(matcher: NoProxyMatcher) -> [String] {
        var conflicts: [String] = []
        if matcher.rules.contains("*") {
            conflicts.append("wildcard '*' bypasses all domains")
        }
        for host in protectedNoProxyHosts where matcher.matches(host: host) {
            let matchingRules = matcher.rules.filter { rule in
                rule != "*" && NoProxyMatcher(raw: rule).matches(host: host)
            }
            if matchingRules.isEmpty {
                if !matcher.rules.contains("*") {
                    conflicts.append("\(host) matched NO_PROXY")
                }
            } else {
                conflicts.append("\(host) matched rule(s): \(matchingRules.joined(separator: ", "))")
            }
        }
        return conflicts
    }

    private static func makeDiagnosticGETRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = httpRequestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Himalaya-Diagnostics", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func describeNetworkError(_ error: any Error) -> String {
        if let httpError = error as? HTTPClientError {
            switch httpError {
            case .invalidProxyConfiguration(let detail):
                return "HTTPClientError.invalidProxyConfiguration(\(detail))"
            case .insecureURL(let url):
                return "HTTPClientError.insecureURL(\(url))"
            case .responseTooLarge(let limit):
                return "HTTPClientError.responseTooLarge(\(limit))"
            case .invalidHTTPResponse:
                return "HTTPClientError.invalidHTTPResponse"
            case .networkFailed(let detail):
                return "HTTPClientError.networkFailed(\(detail))"
            }
        }
        if let urlError = error as? URLError {
            return "URLError(\(urlError.errorCode)): \(urlError.localizedDescription)"
        }
        return error.localizedDescription
    }

    private static func isTimeoutError(_ error: any Error) -> Bool {
        if let urlError = error as? URLError {
            return urlError.code == .timedOut
        }
        if case let HTTPClientError.networkFailed(detail) = error {
            return detail.contains("URLError(\(URLError.timedOut.rawValue))")
                || detail.localizedCaseInsensitiveContains("timed out")
        }
        return false
    }

    private static func verdictLogDescription(_ verdict: DiagnosticVerdict) -> String {
        switch verdict {
        case .ready:
            return "ready"
        case .restricted:
            return "restricted"
        case .blocked(let reason):
            return "blocked:\(reason.rawValue)"
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: ContinuousClock.now)
        let secondsMs = max(0, elapsed.components.seconds) * 1_000
        let subsecMs = max(0, elapsed.components.attoseconds) / 1_000_000_000_000_000
        return max(1, Int(secondsMs + subsecMs))
    }
}
