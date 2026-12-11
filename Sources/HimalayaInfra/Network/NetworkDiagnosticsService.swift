public import Foundation
public import HimalayaCore
import Darwin
import Network
import Security
import os

/// Immutable input context for a 5-probe Antigravity network environment diagnostic run.
public struct NetworkDiagnosticsContext: Sendable, Equatable, Hashable {
    public let config: ProxyConfig
    public let target: AntigravityLaunchTarget
    public let sourceAppURL: URL?
    public let sourceBundleIdentifier: String?
    public let managedPID: Int32?
    public let requireAppBundlePresence: Bool
    public let discoveredAgyCLIPath: String?
    public let cliManagedPID: Int32?

    public init(
        config: ProxyConfig,
        target: AntigravityLaunchTarget = .app,
        sourceAppURL: URL? = nil,
        sourceBundleIdentifier: String? = nil,
        managedPID: Int32? = nil,
        requireAppBundlePresence: Bool = false,
        discoveredAgyCLIPath: String? = nil,
        cliManagedPID: Int32? = nil
    ) {
        self.config = config
        self.target = target
        self.sourceAppURL = sourceAppURL
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.managedPID = managedPID
        self.requireAppBundlePresence = requireAppBundlePresence
        self.discoveredAgyCLIPath = discoveredAgyCLIPath
        self.cliManagedPID = cliManagedPID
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

/// Pure public-network & local read-only 5-probe diagnostic service for Antigravity App & CLI launches.
///
/// Structured concurrency pipeline:
/// - **Stage 1 (parallel)**: `P1 (local proxy handshake)` || `P4 (NO_PROXY & env policy)` || `P5 (target readiness: App bundle/conflict + CLI binary/terminal)`
/// - **Stage 2 (parallel, gated on P1 success)**: `P2 (egress IP/region)` || `P3 (P3a gstatic || P3b googleapis)`
///   If P1 fails (`.unreachable`, `.authRequired`, `.httpOnly`), P2 and P3 fail-closed as `.skipped` with
///   zero upstream HTTP traffic and zero vacuous green.
/// - Output rows are ALWAYS assembled deterministically in `DiagnosticProbeID.rawValue` order (0...4).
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
    public typealias AppBundleValidator = @Sendable (URL) -> Bool
    public typealias CLIReadinessProvider = @Sendable (NetworkDiagnosticsContext) -> AgyCLIReadinessReport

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
    public static let hardBlockedRegionCodes: Set<String> = ProxyEgressRegionPolicy.hardBlockedRegionCodes
    /// Additional restricted regions that produce a `.restricted` warning.
    public static let restrictedRegionCodes: Set<String> = ProxyEgressRegionPolicy.restrictedRegionCodes
    public static let protectedNoProxyHosts: [String] = AntigravityLaunchOverrides.protectedNoProxyHosts

    public static let sharedDirectBaselineCache = DirectBaselineCache(ttl: directBaselineCacheTTL)

    public static let defaultProxyProbe: ProxyProbeExecutor = { config, timeoutMs in
        await ProxyHealthProbe.probe(config: config, timeoutMs: timeoutMs)
    }

    public static let defaultHTTPTransport: HTTPTransport = { request, route, allowedHosts, maxBytes, requestTimeout in
        try await SharedProxyHTTPTransport.fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout
        )
    }

    public static let defaultDirectBaselineProvider: DirectBaselineProvider = {
        try await fetchDirectBaseline(
            cache: sharedDirectBaselineCache,
            httpTransport: defaultHTTPTransport
        )
    }

    public static let defaultAppBundleValidator: AppBundleValidator = { bundleURL in
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: bundleURL.path, isDirectory: &isDir),
              isDir.boolValue,
              let execURL = Bundle(url: bundleURL)?.executableURL
        else {
            return false
        }
        return fm.isExecutableFile(atPath: execURL.path)
    }

    /// Deterministic CLI readiness provider for injected/unit-test contexts (never scans host PATH unless passed explicitly).
    public static let defaultCLIReadinessProvider: CLIReadinessProvider = { context in
        AgyCLILauncher.checkReadiness(
            config: context.config,
            discoveredAgyCLIPath: context.discoveredAgyCLIPath
        )
    }

    /// Production CLI readiness provider that falls back to read-only `AgyCLIDiscovery.discover()` when no path was pre-supplied.
    public static let liveCLIReadinessProvider: CLIReadinessProvider = { context in
        AgyCLILauncher.checkReadiness(
            config: context.config,
            discoveredAgyCLIPath: context.discoveredAgyCLIPath ?? AgyCLIDiscovery.discover()?.path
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
    private let appBundleValidator: AppBundleValidator
    private let cliReadinessProvider: CLIReadinessProvider
    private let logCenter: AppLogCenter

    public init(
        conflictDetector: OriginalAppConflictDetector,
        proxyProbe: @escaping ProxyProbeExecutor = NetworkDiagnosticsService.defaultProxyProbe,
        httpTransport: @escaping HTTPTransport = NetworkDiagnosticsService.defaultHTTPTransport,
        directBaselineProvider: DirectBaselineProvider? = nil,
        systemProxyProvider: @escaping SystemProxyProvider = { SystemProxyReader.readCurrent() },
        appBundleValidator: @escaping AppBundleValidator = NetworkDiagnosticsService.defaultAppBundleValidator,
        cliReadinessProvider: @escaping CLIReadinessProvider = NetworkDiagnosticsService.defaultCLIReadinessProvider,
        logCenter: AppLogCenter = .shared
    ) {
        self.conflictDetector = conflictDetector
        self.proxyProbe = proxyProbe
        self.httpTransport = httpTransport
        self.directBaselineProvider = directBaselineProvider
        self.systemProxyProvider = systemProxyProvider
        self.appBundleValidator = appBundleValidator
        self.cliReadinessProvider = cliReadinessProvider
        self.logCenter = logCenter
    }

    /// Production configuration backed by live local proxy probing, raw SOCKS5h HTTPS transport,
    /// macOS system proxy reader, read-only host conflict inspection, and read-only CLI readiness probing.
    ///
    /// Privacy & topology hard rule: NEVER issues an unrequested direct (non-proxied) baseline probe
    /// by default — doing so both leaks local DNS / real ISP egress IP and falsely blocks bypass-router
    /// or TUN topologies whose direct and proxy egress share the same overseas node.
    public static func live(logCenter: AppLogCenter = .shared) -> NetworkDiagnosticsService {
        NetworkDiagnosticsService(
            conflictDetector: .live(),
            proxyProbe: defaultProxyProbe,
            httpTransport: defaultHTTPTransport,
            directBaselineProvider: nil,
            systemProxyProvider: { SystemProxyReader.readCurrent() },
            appBundleValidator: defaultAppBundleValidator,
            cliReadinessProvider: liveCLIReadinessProvider,
            logCenter: logCenter
        )
    }

    // MARK: - Execution Pipeline (2-Stage Structured Concurrency)

    private enum Stage1Output: Sendable {
        case probe1(DiagnosticProbeResult, LocalProxyOutcome)
        case probe4(DiagnosticProbeResult)
        case probe5(DiagnosticProbeResult)
    }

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
            "Starting parallel 5-probe network diagnostics for \(endpointSummary) (target=\(context.target.rawValue))"
        )

        var orderedResults = [DiagnosticProbeResult?](repeating: nil, count: NetworkDiagnosticsMachine.probeCount)
        var localProxyOutcome: LocalProxyOutcome = .unreachable(reason: "probe1 did not complete")

        // Stage 1 (parallel): P1 (local proxy handshake) || P4 (NO_PROXY & env policy) || P5 (target readiness)
        let stage1Outputs = try await withThrowingTaskGroup(of: Stage1Output.self, returning: [Stage1Output].self) { group in
            group.addTask {
                try Task.checkCancellation()
                await onProbeStarted(.localProxyHandshake)
                let (result, outcome) = try await self.runProbe1LocalProxyHandshake(config: context.config)
                try Task.checkCancellation()
                await onProbeCompleted(result)
                return .probe1(result, outcome)
            }

            group.addTask {
                try Task.checkCancellation()
                await onProbeStarted(.dnsAndProtocolPolicy)
                let result = self.runProbe4DNSAndProtocolPolicy(context: context)
                try Task.checkCancellation()
                await onProbeCompleted(result)
                return .probe4(result)
            }

            group.addTask {
                try Task.checkCancellation()
                await onProbeStarted(.singleInstance)
                let result = self.runProbe5TargetReadiness(context: context)
                try Task.checkCancellation()
                await onProbeCompleted(result)
                return .probe5(result)
            }

            var collected: [Stage1Output] = []
            collected.reserveCapacity(3)
            for try await item in group {
                collected.append(item)
            }
            return collected
        }

        for output in stage1Outputs {
            switch output {
            case .probe1(let result, let outcome):
                orderedResults[DiagnosticProbeID.localProxyHandshake.rawValue] = result
                localProxyOutcome = outcome
            case .probe4(let result):
                orderedResults[DiagnosticProbeID.dnsAndProtocolPolicy.rawValue] = result
            case .probe5(let result):
                orderedResults[DiagnosticProbeID.singleInstance.rawValue] = result
            }
        }

        try Task.checkCancellation()

        // Stage 2 (parallel): P2 (egress IP/region) || P3 (P3a gstatic || P3b googleapis)
        // Executed ONLY when P1 succeeded; otherwise P2 & P3 fail-closed as `.skipped` with zero upstream HTTP traffic.
        switch localProxyOutcome {
        case .unreachable(let reason):
            try await emitFailClosedStage2Skipped(
                detail: "Skipped because local proxy handshake failed (\(reason))",
                orderedResults: &orderedResults,
                onProbeStarted: onProbeStarted,
                onProbeCompleted: onProbeCompleted
            )

        case .authRequired:
            try await emitFailClosedStage2Skipped(
                detail: "Skipped because local SOCKS5 proxy requires authentication",
                orderedResults: &orderedResults,
                onProbeStarted: onProbeStarted,
                onProbeCompleted: onProbeCompleted
            )

        case .httpOnly:
            try await emitFailClosedStage2Skipped(
                detail: "Skipped because local proxy port is HTTP-only (SOCKS5 or mixed port required)",
                orderedResults: &orderedResults,
                onProbeStarted: onProbeStarted,
                onProbeCompleted: onProbeCompleted
            )

        case .directTransparent, .socksAvailable:
            let isDirectTransparent: Bool
            let route: HTTPProxyRoute
            switch localProxyOutcome {
            case .directTransparent:
                isDirectTransparent = true
                route = .systemProxy
            case .socksAvailable:
                isDirectTransparent = false
                route = .appProxy(context.config, transport: .socks5)
            case .httpOnly, .authRequired, .unreachable:
                isDirectTransparent = false
                route = .appProxy(context.config, transport: .socks5)
            }

            let stage2Results = try await withThrowingTaskGroup(of: DiagnosticProbeResult.self, returning: [DiagnosticProbeResult].self) { group in
                group.addTask {
                    try Task.checkCancellation()
                    await onProbeStarted(.egressGeo)
                    let result = try await self.runProbe2EgressGeo(
                        route: route,
                        isDirectTransparent: isDirectTransparent
                    )
                    try Task.checkCancellation()
                    await onProbeCompleted(result)
                    return result
                }

                group.addTask {
                    try Task.checkCancellation()
                    await onProbeStarted(.upstreamTLS)
                    let result = try await self.runProbe3UpstreamTLS(route: route)
                    try Task.checkCancellation()
                    await onProbeCompleted(result)
                    return result
                }

                var collected: [DiagnosticProbeResult] = []
                collected.reserveCapacity(2)
                for try await result in group {
                    collected.append(result)
                }
                return collected
            }

            for result in stage2Results {
                orderedResults[result.probe.rawValue] = result
            }
        }

        try Task.checkCancellation()

        // Deterministic 5-row output ordered strictly by `DiagnosticProbeID.rawValue` (0...4) with fail-closed fallback.
        let results: [DiagnosticProbeResult] = DiagnosticProbeID.allCases.map { probe in
            orderedResults[probe.rawValue] ?? DiagnosticProbeResult(
                probe: probe,
                severity: .fail,
                summary: "检测项未完成",
                detailLines: ["Fail-closed guard: missing probe result for \(probe)"],
                blockReason: .internetFailed
            )
        }

        let elapsedMs = Self.elapsedMilliseconds(since: startClock)
        let verdict = NetworkDiagnosticsMachine.reduceVerdict(from: results, for: context.target)

        // Privacy hard rule: NEVER log plaintext egress IP; log region code & latencies only.
        let regionLog = results[DiagnosticProbeID.egressGeo.rawValue].egressCountryCode ?? "n/a"
        let p1LatencyLog = results[DiagnosticProbeID.localProxyHandshake.rawValue].latencyMs.map { "\($0)ms" } ?? "n/a"
        let p3LatencyLog = results[DiagnosticProbeID.upstreamTLS.rawValue].latencyMs.map { "\($0)ms" } ?? "n/a"
        let verdictLog = Self.verdictLogDescription(verdict)
        let summaryMessage =
            "Diagnostics completed (\(verdictLog)) in \(elapsedMs)ms [target=\(context.target.rawValue), endpoint=\(endpointSummary), proxy=\(p1LatencyLog), region=\(regionLog), tls=\(p3LatencyLog)]"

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

    private func emitFailClosedStage2Skipped(
        detail: String,
        orderedResults: inout [DiagnosticProbeResult?],
        onProbeStarted: @escaping @Sendable (DiagnosticProbeID) async -> Void,
        onProbeCompleted: @escaping @Sendable (DiagnosticProbeResult) async -> Void
    ) async throws {
        for probe in [DiagnosticProbeID.egressGeo, .upstreamTLS] {
            try Task.checkCancellation()
            await onProbeStarted(probe)
            let skipped = DiagnosticProbeResult.skipped(
                probe: probe,
                summary: "依赖本地代理握手",
                detailLines: [detail]
            )
            orderedResults[probe.rawValue] = skipped
            await onProbeCompleted(skipped)
        }
    }

    // MARK: - Probe 1: Local Proxy Handshake

    private enum LocalProxyOutcome: Sendable {
        case directTransparent
        case socksAvailable(ProxyHealthReport)
        case httpOnly(ProxyHealthReport)
        case authRequired(ProxyHealthReport)
        case unreachable(reason: String)
    }

    private func runProbe1LocalProxyHandshake(
        config: ProxyConfig
    ) async throws -> (DiagnosticProbeResult, LocalProxyOutcome) {
        if config.routingMode == .direct {
            return (
                DiagnosticProbeResult(
                    probe: .localProxyHandshake,
                    severity: .pass,
                    summary: "透明网关 / 直连模式 · 无需本地代理端口",
                    detailLines: [
                        "Routing mode: direct (bypass router / TUN / VPN / direct)",
                        "Local proxy handshake: not required"
                    ]
                ),
                .directTransparent
            )
        }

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
            let httpMissingOnMixed = (config.portMode == .mixed) && (!report.httpReachable || !report.httpsReachable)
            let splitHTTPHealthy = (config.portMode != .split) || (report.httpReachable && report.httpsReachable)
            let latencyMs = report.latencyMs
            let isHighLatency = (latencyMs ?? 0) >= Self.highLatencyWarningThresholdMs

            if splitHTTPHealthy && !httpMissingOnMixed && !isHighLatency {
                let modeTag = (config.portMode == .socks5Only) ? "（纯 SOCKS5）" : ""
                let summary = latencyMs.map { "SOCKS5 可达\(modeTag) · \($0) ms" } ?? "SOCKS5 可达\(modeTag)"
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
                } else if httpMissingOnMixed {
                    details.append("Hint: Port responded to SOCKS5 but not HTTP CONNECT; switch to SOCKS5-only mode if your proxy is not mixed-port.")
                    summary = latencyMs.map { "SOCKS5 可达（\($0) ms），未检测到 HTTP CONNECT" }
                        ?? "SOCKS5 可达，未检测到 HTTP CONNECT"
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
        route: HTTPProxyRoute,
        isDirectTransparent: Bool
    ) async throws -> DiagnosticProbeResult {
        let baselineProvider = isDirectTransparent ? nil : directBaselineProvider
        let transportLabel = Self.describeRouteTransport(route)

        // Optional baseline provider (nil in production live() to avoid leaking direct ISP traffic
        // and to avoid false positives on bypass-router / TUN topologies).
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
                transportLabel: transportLabel,
                fallbackNotes: resolvedAttempt == nil ? failureNotes : (resolvedAttempt?.provider == "ipinfo.io/json" ? failureNotes : [])
            )
        }

        Self.logger.error(
            "Egress IP lookup failed (transport=\(transportLabel, privacy: .public), timeout=\(sawTimeout, privacy: .public))"
        )
        let summary = sawTimeout
            ? (isDirectTransparent ? "查询出口 IP 超时" : "经代理查询出口 IP 超时")
            : (isDirectTransparent ? "查询出口 IP 失败" : "经代理查询出口 IP 失败")
        var details = ["Transport: \(transportLabel)"]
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
        transportLabel: String,
        fallbackNotes: [String]
    ) -> DiagnosticProbeResult {
        let maskedIP = maskEgressIP(attempt.ip)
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

    // MARK: - Probe 3: Public HTTPS / TLS Reachability (Parallel P3a || P3b)

    private enum UpstreamEndpointOutcome: Sendable {
        case success(latencyMs: Int, detailLine: String)
        case unexpectedStatus(statusCode: Int, detailLines: [String])
        case networkError(detailLine: String)
    }

    private func runProbe3UpstreamTLS(
        route: HTTPProxyRoute
    ) async throws -> DiagnosticProbeResult {
        let transportLabel = Self.describeRouteTransport(route)

        // Run P3a (gstatic) and P3b (googleapis) concurrently with structured cancellation.
        async let gstaticTask = probeGstaticGenerate204(route: route)
        async let googleAPIsTask = probeGoogleAPIsGenerate204(route: route)

        let (gstaticOutcome, googleAPIsOutcome) = try await (gstaticTask, googleAPIsTask)
        try Task.checkCancellation()

        var details: [String] = ["Transport: \(transportLabel)"]
        switch gstaticOutcome {
        case .success(_, let line):
            details.append(line)
        case .unexpectedStatus(_, let lines):
            details.append(contentsOf: lines)
        case .networkError(let line):
            details.append(line)
        }
        switch googleAPIsOutcome {
        case .success(_, let line):
            details.append(line)
        case .unexpectedStatus(_, let lines):
            details.append(contentsOf: lines)
        case .networkError(let line):
            details.append(line)
        }

        switch gstaticOutcome {
        case .unexpectedStatus(let statusCode, _):
            return DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .fail,
                summary: "公共 HTTPS 连通性异常（HTTP \(statusCode)）",
                detailLines: details,
                blockReason: .internetFailed
            )
        case .networkError:
            return DiagnosticProbeResult(
                probe: .upstreamTLS,
                severity: .fail,
                summary: "公共 HTTPS / TLS 连通性检测失败",
                detailLines: details,
                blockReason: .internetFailed
            )
        case .success(let gstaticLatencyMs, _):
            switch googleAPIsOutcome {
            case .unexpectedStatus(let statusCode, _):
                return DiagnosticProbeResult(
                    probe: .upstreamTLS,
                    severity: .fail,
                    summary: "HTTPS / TLS 响应异常（HTTP \(statusCode)）",
                    detailLines: details,
                    blockReason: .internetFailed
                )
            case .networkError:
                return DiagnosticProbeResult(
                    probe: .upstreamTLS,
                    severity: .fail,
                    summary: "TLS 握手或上游 HTTPS 不可达",
                    detailLines: details,
                    blockReason: .internetFailed
                )
            case .success:
                return DiagnosticProbeResult(
                    probe: .upstreamTLS,
                    severity: .pass,
                    summary: "HTTPS / TLS 连通 · \(gstaticLatencyMs) ms",
                    detailLines: details,
                    latencyMs: gstaticLatencyMs
                )
            }
        }
    }

    private func probeGstaticGenerate204(route: HTTPProxyRoute) async throws -> UpstreamEndpointOutcome {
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
            let line = "connectivitycheck.gstatic.com/generate_204: HTTP \(response.statusCode) (\(elapsed) ms)"
            guard response.statusCode == 204 else {
                return .unexpectedStatus(
                    statusCode: response.statusCode,
                    detailLines: [line, "Expected HTTP 204 from connectivitycheck.gstatic.com/generate_204"]
                )
            }
            return .success(latencyMs: elapsed, detailLine: line)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .networkError(detailLine: "connectivitycheck.gstatic.com/generate_204 error: \(Self.describeNetworkError(error))")
        }
    }

    private func probeGoogleAPIsGenerate204(route: HTTPProxyRoute) async throws -> UpstreamEndpointOutcome {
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
            let line = "www.googleapis.com/generate_204: HTTP \(response.statusCode) (\(elapsed) ms)"
            guard (100...599).contains(response.statusCode) else {
                return .unexpectedStatus(
                    statusCode: response.statusCode,
                    detailLines: [line, "Unexpected HTTP status code \(response.statusCode) from www.googleapis.com"]
                )
            }
            return .success(latencyMs: elapsed, detailLine: line)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .networkError(detailLine: "www.googleapis.com/generate_204 error: \(Self.describeNetworkError(error))")
        }
    }

    // MARK: - Probe 4: Local Deterministic NO_PROXY, Launch Overrides & Protocol Policy

    private func runProbe4DNSAndProtocolPolicy(
        context: NetworkDiagnosticsContext
    ) -> DiagnosticProbeResult {
        let config = context.config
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

        // Validate proxy endpoint fields first
        do {
            try config.validate()
        } catch {
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "无法生成直启代理参数",
                detailLines: [
                    "ProxyConfig validation failed: \(error)",
                    "macOS system proxy snapshot: \(systemProxySummary)"
                ],
                blockReason: .unreachable
            )
        }

        // Evaluate custom overrides & NO_PROXY policy deterministically (fail-closed on protected flag/env/NO_PROXY conflicts)
        let matcher = NoProxyMatcher(raw: config.noProxy)
        let offendingNoProxyMatches = config.routingMode == .externalProxy
            ? Self.findOffendingNoProxyRules(matcher: matcher)
            : []
        let overrideIssues = Self.targetRelevantOverrideIssues(for: context)

        if !offendingNoProxyMatches.isEmpty || !overrideIssues.isEmpty {
            var details: [String] = [
                "Routing mode: \(config.routingMode.rawValue)",
                "Target: \(context.target.rawValue)",
                "NO_PROXY rules: \(matcher.rules.count)",
                "macOS system proxy snapshot: \(systemProxySummary)"
            ]
            for conflict in offendingNoProxyMatches {
                details.append("NO_PROXY conflict: \(conflict)")
            }
            for issue in overrideIssues {
                details.append("Launch override violation: \(DirectOriginalEngineError.describeOverrideError(issue))")
            }

            var failedItems: [String] = []
            if !offendingNoProxyMatches.isEmpty {
                failedItems.append("NO_PROXY 误覆盖关键域名")
            }
            if !overrideIssues.isEmpty {
                failedItems.append("自定义启动参数与受保护代理策略冲突")
            }
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: failedItems.joined(separator: "、"),
                detailLines: details,
                blockReason: .policyViolation
            )
        }

        let engine = DirectOriginalEngine()
        let launchArguments: [String]
        let launchEnvironment: [String: String]
        let planSource: String

        do {
            if context.target == .cli {
                let env = try DirectOriginalEngine.buildProxyEnvironment(config: config)
                launchArguments = []
                launchEnvironment = env
                planSource = "DirectOriginalEngine.buildProxyEnvironment"
            } else if let sourceAppURL = context.sourceAppURL,
                      let plan = try? engine.prepareLaunchPlan(sourceAppURL: sourceAppURL, config: config)
            {
                launchArguments = plan.arguments
                launchEnvironment = plan.environment
                planSource = "DirectOriginalEngine.prepareLaunchPlan"
            } else {
                let params = try DirectOriginalEngine.buildLaunchParameters(config: config)
                launchArguments = params.arguments
                launchEnvironment = params.environment
                planSource = "DirectOriginalEngine.buildLaunchParameters"
            }
        } catch let engineError as DirectOriginalEngineError {
            let blockReason: LaunchBlockReason = {
                switch engineError {
                case .invalidProxyConfiguration, .missingBundleExecutable:
                    return .unreachable
                case .invalidLaunchOverrides:
                    return .policyViolation
                }
            }()
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: engineError.localizedDescription,
                detailLines: [
                    "DirectOriginalEngine rejected launch parameters: \(engineError.localizedDescription)",
                    "macOS system proxy snapshot: \(systemProxySummary)"
                ],
                blockReason: blockReason
            )
        } catch {
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "无法生成直启代理参数",
                detailLines: [
                    "DirectOriginalEngine failed: \(error.localizedDescription)",
                    "macOS system proxy snapshot: \(systemProxySummary)"
                ],
                blockReason: .unreachable
            )
        }

        if config.routingMode == .direct {
            let hasManagedProxyEnv = launchEnvironment.keys.contains {
                AntigravityLaunchOverrides.isProtectedEnvironmentKey($0)
            }
            let hasProxyServerArg = launchArguments.contains { $0.hasPrefix("--proxy-server=") }
            let noLocalProxyInjected = !hasManagedProxyEnv && !hasProxyServerArg
            let hasDisableQUIC = launchArguments.contains("--disable-quic")
            let hasWebRTCDisable = launchArguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
            let udpOK = (context.target == .cli) || !config.blockUDP || (hasDisableQUIC && hasWebRTCDisable)
            let details: [String] = [
                "Plan source: \(planSource)",
                "Routing mode: direct / transparent gateway (zero local proxy flags injected)",
                "[1/2] Clean direct launch plan: \(noLocalProxyInjected ? "PASS" : "FAIL")",
                "[2/2] UDP/QUIC policy: \(udpOK ? "PASS" : "FAIL") (blockUDP=\(config.blockUDP), --disable-quic=\(hasDisableQUIC), WebRTC policy=\(hasWebRTCDisable))",
                "macOS system proxy snapshot: \(systemProxySummary)"
            ]
            if !noLocalProxyInjected {
                return DiagnosticProbeResult(
                    probe: .dnsAndProtocolPolicy,
                    severity: .fail,
                    summary: "直连模式下检测到残留代理参数",
                    detailLines: details,
                    blockReason: .policyViolation
                )
            }
            if !config.blockUDP && context.target == .app {
                return DiagnosticProbeResult(
                    probe: .dnsAndProtocolPolicy,
                    severity: .warn,
                    summary: "直连 / 旁路由模式（未启用 QUIC / UDP 阻断）",
                    detailLines: details
                )
            }
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .pass,
                summary: "直连 / 旁路由策略已就绪",
                detailLines: details
            )
        }

        // Sub-check 1: ALL_PROXY / all_proxy use socks5h://, and Chromium --host-resolver-rules blocks local DNS (for App)
        let allProxyUpper = launchEnvironment["ALL_PROXY"] ?? ""
        let allProxyLower = launchEnvironment["all_proxy"] ?? ""
        let hasSocks5hEnv = allProxyUpper.hasPrefix("socks5h://") && allProxyLower.hasPrefix("socks5h://")
        let expectedResolverValue = DirectOriginalEngine.buildHostResolverRules(
            proxyHost: config.normalizedHost,
            matcher: matcher
        )
        let expectedResolverRule = "--host-resolver-rules=\(expectedResolverValue)"
        let matchingResolverArgs = launchArguments.filter { $0.hasPrefix("--host-resolver-rules=") }
        let hasHostResolverRule: Bool = (context.target == .cli) || (
            matchingResolverArgs.count == 1
                && matchingResolverArgs[0] == expectedResolverRule
                && DirectOriginalEngine.isValidHostResolverRules(expectedResolverValue, proxyHost: config.normalizedHost)
        )
        let subcheck1OK = hasSocks5hEnv && hasHostResolverRule

        // Sub-check 2: blockUDP enabled & Chromium QUIC/WebRTC UDP leak-prevention flags present (App only; CLI is HTTP/SOCKS env)
        let hasDisableQUIC = launchArguments.contains("--disable-quic")
        let hasWebRTCDisable = launchArguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        let subcheck2OK = (context.target == .cli) || (config.blockUDP && hasDisableQUIC && hasWebRTCDisable)

        // Sub-check 3: NoProxyMatcher must not accidentally match critical Google domains, wildcard "*", or catch-all CIDRs
        let subcheck3OK = offendingNoProxyMatches.isEmpty

        // Sub-check 4: Protocol-appropriate Node/HTTP proxy env vars
        let hasNodeEnvProxy: Bool
        if config.supportsHTTPProxy {
            hasNodeEnvProxy = launchEnvironment["NODE_USE_ENV_PROXY"] == "1"
        } else {
            // In SOCKS5-only mode, HTTP_PROXY/HTTPS_PROXY/NODE_USE_ENV_PROXY MUST be omitted so Node/Go/curl don't send HTTP to a SOCKS5 port.
            hasNodeEnvProxy = launchEnvironment["NODE_USE_ENV_PROXY"] == nil
                && launchEnvironment["HTTP_PROXY"] == nil
                && launchEnvironment["HTTPS_PROXY"] == nil
        }

        let details: [String] = [
            "Plan source: \(planSource)",
            "[1/4] Remote DNS (socks5h + host-resolver-rules): \(subcheck1OK ? "PASS" : "FAIL") (ALL_PROXY=\(allProxyUpper), hostResolverRule=\(hasHostResolverRule))",
            "[2/4] UDP/QUIC block: \(subcheck2OK ? "PASS" : "FAIL") (blockUDP=\(config.blockUDP), --disable-quic=\(hasDisableQUIC), WebRTC policy=\(hasWebRTCDisable))",
            "[3/4] NO_PROXY scope: \(subcheck3OK ? "PASS" : "FAIL") (rules=\(matcher.rules.count))",
            "[4/4] Node/HTTP env policy: \(hasNodeEnvProxy ? "PASS" : "FAIL") (mode=\(config.portMode.rawValue), NODE_USE_ENV_PROXY=\(launchEnvironment["NODE_USE_ENV_PROXY"] ?? "unset"))",
            "macOS system proxy snapshot: \(systemProxySummary)"
        ]

        if !subcheck1OK {
            return DiagnosticProbeResult(
                probe: .dnsAndProtocolPolicy,
                severity: .fail,
                summary: "SOCKS5h / Chromium 远程 DNS 隔离策略未满足（可能存在本地 DNS 泄漏）",
                detailLines: details,
                blockReason: .policyViolation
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

    private static func targetRelevantOverrideIssues(
        for context: NetworkDiagnosticsContext
    ) -> [AntigravityLaunchOverrideValidationError] {
        let overrides = context.config.launchOverrides
        var issues: [AntigravityLaunchOverrideValidationError] = []

        do throws(AntigravityLaunchOverrideValidationError) {
            _ = try overrides.validatedEnvironment()
        } catch {
            issues.append(error)
        }

        switch context.target {
        case .app:
            do throws(AntigravityLaunchOverrideValidationError) {
                _ = try overrides.validatedAppArguments()
            } catch {
                issues.append(error)
            }
        case .cli:
            do throws(AntigravityLaunchOverrideValidationError) {
                _ = try overrides.normalizedCustomAgyPath()
            } catch {
                issues.append(error)
            }
            do throws(AntigravityLaunchOverrideValidationError) {
                _ = try overrides.validatedAgyArguments()
            } catch {
                issues.append(error)
            }
        }
        return issues
    }

    // MARK: - Probe 5: Dual-Target Readiness Check (App Bundle/Conflict + CLI Executable/Terminal)

    private struct TargetEvaluation: Sendable {
        let status: DiagnosticTargetProbeStatus
        let severity: DiagnosticProbeSeverity
        let summary: String
        let detailLines: [String]
        let blockReason: LaunchBlockReason?
    }

    private func runProbe5TargetReadiness(
        context: NetworkDiagnosticsContext
    ) -> DiagnosticProbeResult {
        let appEval = evaluateAppTargetReadiness(context: context)
        let cliEval = evaluateCLITargetReadiness(context: context)
        let readiness = DiagnosticTargetReadiness(app: appEval.status, cli: cliEval.status)

        switch context.target {
        case .app:
            return DiagnosticProbeResult(
                probe: .singleInstance,
                severity: appEval.severity,
                summary: appEval.summary,
                detailLines: appEval.detailLines + cliEval.detailLines,
                blockReason: appEval.blockReason,
                targetReadiness: readiness
            )
        case .cli:
            return DiagnosticProbeResult(
                probe: .singleInstance,
                severity: cliEval.severity,
                summary: cliEval.summary,
                detailLines: cliEval.detailLines + appEval.detailLines,
                blockReason: cliEval.blockReason,
                targetReadiness: readiness
            )
        }
    }

    private func evaluateAppTargetReadiness(
        context: NetworkDiagnosticsContext
    ) -> TargetEvaluation {
        if let sourceAppURL = context.sourceAppURL {
            if !appBundleValidator(sourceAppURL) {
                return TargetEvaluation(
                    status: .fail(.targetUnavailable),
                    severity: .fail,
                    summary: "未找到有效的 Antigravity.app 可执行文件",
                    detailLines: ["[App] Invalid or missing executable bundle at \(sourceAppURL.path)"],
                    blockReason: .targetUnavailable
                )
            }
        } else if context.requireAppBundlePresence {
            return TargetEvaluation(
                status: .fail(.targetUnavailable),
                severity: .fail,
                summary: "未检测到已安装的 Antigravity.app",
                detailLines: ["[App] No installed Antigravity.app bundle selected"],
                blockReason: .targetUnavailable
            )
        }

        let conflictResult = conflictDetector.detect(
            sourceAppURL: context.sourceAppURL,
            bundleIdentifier: context.sourceBundleIdentifier,
            managedPID: context.managedPID
        )

        switch conflictResult.status {
        case .clear:
            return TargetEvaluation(
                status: .pass,
                severity: .pass,
                summary: "可启动",
                detailLines: ["[App] No conflicting Antigravity instance detected"],
                blockReason: nil
            )

        case .managedInstanceRunning(let pid):
            return TargetEvaluation(
                status: .pass,
                severity: .pass,
                summary: "运行中 · PID \(pid) · 已携带代理参数",
                detailLines: ["[App] Tracked direct-launch Antigravity instance active (PID \(pid)); zero external conflict"],
                blockReason: nil
            )

        case .externalConflict(let detail):
            return TargetEvaluation(
                status: .fail(.originalAppRunning),
                severity: .fail,
                summary: "检测到原版 Antigravity 正在运行（PID \(detail.pid)）",
                detailLines: [
                    "[App] Conflict source: \(detail.summary)",
                    "Please quit Antigravity (⌘Q) and re-run diagnostics before launching"
                ],
                blockReason: .originalAppRunning
            )
        }
    }

    private func evaluateCLITargetReadiness(
        context: NetworkDiagnosticsContext
    ) -> TargetEvaluation {
        // App single-instance conflict MUST NEVER block CLI readiness.
        let cliReport = cliReadinessProvider(context)
        let activeCLIPID: Int32? = context.cliManagedPID.flatMap { pid in
            conflictDetector.isPIDRunning(pid) ? pid : nil
        }

        if cliReport.isReady {
            let terminalName = cliReport.resolvedTerminalURL?.lastPathComponent ?? cliReport.terminalPreference.rawValue
            let execLabel = cliReport.executablePath ?? "agy"
            if let activeCLIPID {
                return TargetEvaluation(
                    status: .pass,
                    severity: .pass,
                    summary: "CLI 运行中 · PID \(activeCLIPID)",
                    detailLines: ["[CLI] Tracked agy CLI session active (PID \(activeCLIPID)); executable=\(execLabel), terminal=\(terminalName)"],
                    blockReason: nil
                )
            }
            return TargetEvaluation(
                status: .pass,
                severity: .pass,
                summary: "CLI 可启动",
                detailLines: ["[CLI] agy executable ready (\(execLabel)); terminal=\(terminalName)"],
                blockReason: nil
            )
        }

        let failureSummary = cliReport.failureSummary ?? "CLI 启动目标不可用"
        let execDesc = cliReport.executablePath ?? "none"
        let terminalDesc = cliReport.resolvedTerminalURL?.lastPathComponent ?? "missing(\(cliReport.terminalPreference.rawValue))"
        return TargetEvaluation(
            status: .fail(.targetUnavailable),
            severity: .fail,
            summary: failureSummary,
            detailLines: ["[CLI] Unavailable: \(failureSummary) (executable=\(execDesc), terminal=\(terminalDesc))"],
            blockReason: .targetUnavailable
        )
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
        if config.routingMode == .direct {
            return "Direct / Transparent Gateway"
        }
        let host = config.formattedHostForURL
        guard !host.isEmpty else { return "<invalid>" }
        switch config.portMode {
        case .mixed:
            return "\(host):\(config.effectiveSocksPort)"
        case .socks5Only:
            return "SOCKS5 \(host):\(config.effectiveSocksPort)"
        case .split:
            if config.effectiveHttpPort == config.effectiveHttpsPort {
                return "SOCKS \(host):\(config.effectiveSocksPort) · HTTP \(config.effectiveHttpPort)"
            }
            return "SOCKS \(host):\(config.effectiveSocksPort) · HTTP \(config.effectiveHttpPort) · HTTPS \(config.effectiveHttpsPort)"
        }
    }

    private static func describeRouteTransport(_ route: HTTPProxyRoute) -> String {
        switch route {
        case .direct:
            return "direct"
        case .systemProxy:
            return "system/transparent"
        case .appProxy(_, let transport):
            return (transport == .socks5) ? "socks5h (raw ATYP=0x03)" : transport.rawValue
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
        if matcher.hasForbiddenControlScalars {
            conflicts.append("NO_PROXY contains forbidden control or non-ASCII whitespace characters")
        }
        if let malformed = matcher.firstMalformedRule {
            conflicts.append("malformed NO_PROXY token '\(malformed)' contains whitespace or control characters")
        }
        if matcher.hasWildcardAll {
            conflicts.append("wildcard '*' bypasses all domains")
        }
        if let catchAllCIDR = matcher.firstCatchAllCIDRRule {
            conflicts.append("catch-all CIDR '\(catchAllCIDR)' bypasses all IPs")
        }
        if let disallowedWildcard = matcher.firstDisallowedWildcardRule {
            conflicts.append("disallowed glob wildcard '\(disallowedWildcard)' bypasses proxy policy")
        }
        for rule in matcher.rules {
            let lower = rule.lowercased()
            if lower == "*.google" || lower == ".google" || lower == "google" {
                conflicts.append("broad TLD rule '\(rule)' bypasses *.google domains")
            }
        }
        for host in protectedNoProxyHosts {
            let matchesApex = matcher.matches(host: host)
            let matchesSub = matcher.matches(host: "www.\(host)")
            guard matchesApex || matchesSub else { continue }
            var matchingRules = matcher.matchingRules(for: host).filter { $0 != "*" }
            if matchingRules.isEmpty {
                matchingRules = matcher.matchingRules(for: "www.\(host)").filter { $0 != "*" }
            }
            if matchingRules.isEmpty {
                if !matcher.hasWildcardAll {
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

// MARK: - Shared External Proxy HTTPS Transport (SOCKS5h + Same-Host Redirects / HTTP CONNECT)

/// Shared reusable HTTPS transport for `HimalayaInfra` services (`NetworkDiagnosticsService`,
/// `HuggingFaceCatalogClient`, etc.).
///
/// - `.appProxy(config, transport: .socks5)`: routes fail-closed through raw RFC 1928 SOCKS5h
///   (`ATYP=0x03` remote DNS) + TLS (SNI) + HTTP/1.1, bypassing macOS `URLSession` SOCKS5 quirks
///   when system proxy is disabled, while supporting up to `maxSameHostRedirects` (3) strictly
///   same-origin redirects (`301/302/307/308`) and preserving `If-None-Match`, `Authorization`,
///   and `ETag` headers.
/// - `.appProxy(config, transport: .httpConnect)`, `.direct`, `.systemProxy`: delegates to
///   `ProxyAwareHTTPClient.fetchBytesLimited`.
public enum SharedProxyHTTPTransport {
    public static let maxSameHostRedirects: Int = 3
    public static let redirectStatusCodes: Set<Int> = [301, 302, 307, 308]

    public struct SingleHopResponse: Sendable, Equatable {
        public let response: HTTPByteResponse
        public let locationHeader: String?

        public init(response: HTTPByteResponse, locationHeader: String? = nil) {
            self.response = response
            self.locationHeader = locationHeader
        }
    }

    public typealias Socks5hHopExecutor = @Sendable (
        _ request: URLRequest,
        _ proxyConfig: ProxyConfig,
        _ allowedHosts: Set<String>?,
        _ maxBytes: Int64,
        _ requestTimeout: TimeInterval
    ) async throws -> SingleHopResponse

    private static let ioQueue = DispatchQueue(
        label: "dev.himalaya.infra.network.shared-socks5h",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static func fetchBytesLimited(
        request: URLRequest,
        route: HTTPProxyRoute,
        allowedHosts: Set<String>? = nil,
        maxBytes: Int64 = ProxyAwareHTTPClient.defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 10.0,
        maxRedirects: Int = maxSameHostRedirects
    ) async throws -> HTTPByteResponse {
        if case .appProxy(let proxyConfig, let transport) = route, transport == .socks5 {
            return try await fetchOverSocks5hWithRedirects(
                request: request,
                proxyConfig: proxyConfig,
                allowedHosts: allowedHosts,
                maxBytes: maxBytes,
                requestTimeout: requestTimeout,
                maxRedirects: maxRedirects
            )
        }
        return try await ProxyAwareHTTPClient.fetchBytesLimited(
            request: request,
            route: route,
            allowedHosts: allowedHosts,
            maxBytes: maxBytes,
            requestTimeout: requestTimeout,
            resourceTimeout: max(requestTimeout + 2.0, 15.0)
        )
    }

    public static func fetchOverSocks5hWithRedirects(
        request: URLRequest,
        proxyConfig: ProxyConfig,
        allowedHosts: Set<String>? = nil,
        maxBytes: Int64 = ProxyAwareHTTPClient.defaultMaxResponseBytes,
        requestTimeout: TimeInterval = 10.0,
        maxRedirects: Int = maxSameHostRedirects,
        hopExecutor: Socks5hHopExecutor = liveSocks5hHopExecutor
    ) async throws -> HTTPByteResponse {
        let originTarget = try Socks5hHTTPSClient.validateTargetURL(request.url, allowedHosts: allowedHosts)
        let allowedHops = max(0, maxRedirects)
        var currentRequest = request

        for hop in 0...allowedHops {
            try Task.checkCancellation()
            let hopResult = try await hopExecutor(
                currentRequest,
                proxyConfig,
                allowedHosts,
                maxBytes,
                requestTimeout
            )
            guard redirectStatusCodes.contains(hopResult.response.statusCode),
                  let rawLocation = hopResult.locationHeader?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawLocation.isEmpty
            else {
                return hopResult.response
            }

            guard hop < allowedHops else {
                throw HTTPClientError.networkFailed("Exceeded maximum same-host redirects (\(allowedHops))")
            }

            let nextURL = try resolveSameHostRedirectURL(
                from: currentRequest.url,
                location: rawLocation,
                origin: originTarget,
                allowedHosts: allowedHosts
            )
            var nextRequest = currentRequest
            nextRequest.url = nextURL
            nextRequest.httpMethod = "GET"
            currentRequest = nextRequest
        }

        throw HTTPClientError.networkFailed("Exceeded maximum same-host redirects (\(allowedHops))")
    }

    /// Resolves a `Location` header against `currentURL`, enforcing HTTPS, `allowedHosts`,
    /// and strict same-origin (`host` + `port`) so `Authorization` and `If-None-Match` never leak cross-host.
    public static func resolveSameHostRedirectURL(
        from currentURL: URL?,
        location rawLocation: String,
        origin: Socks5hHTTPSClient.ValidatedHTTPSTarget,
        allowedHosts: Set<String>? = nil
    ) throws -> URL {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let currentURL,
              let resolved = URL(string: trimmed, relativeTo: currentURL)?.absoluteURL
        else {
            throw HTTPClientError.insecureURL(rawLocation)
        }
        let target = try Socks5hHTTPSClient.validateTargetURL(resolved, allowedHosts: allowedHosts)
        guard target.host == origin.host && target.port == origin.port else {
            throw HTTPClientError.insecureURL(resolved.absoluteString)
        }
        return resolved
    }

    /// Extracts the HTTP `Location` response header (case-insensitive) from a raw HTTP/1.x response buffer.
    public static func extractLocationHeader(from buffer: Data) -> String? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = buffer.range(of: delimiter),
              let headerText = String(data: buffer[buffer.startIndex..<range.lowerBound], encoding: .isoLatin1)
        else {
            return nil
        }
        for line in headerText.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if key == "location" {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    public static let liveSocks5hHopExecutor: Socks5hHopExecutor = { request, proxyConfig, allowedHosts, maxBytes, requestTimeout in
        try Task.checkCancellation()
        let validatedTarget = try Socks5hHTTPSClient.validateTargetURL(request.url, allowedHosts: allowedHosts)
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

        let wireRequest = try Socks5hHTTPSClient.buildHTTPRequestData(
            request: request,
            targetHost: validatedTarget.host,
            targetPort: validatedTarget.port,
            requestTarget: validatedTarget.requestTarget
        )

        let operation = Socks5hRedirectAwareHopOperation(
            proxyHost: effectiveProxyHost,
            proxyPort: UInt16(socksPort),
            targetHost: validatedTarget.host,
            targetPort: validatedTarget.port,
            requestData: wireRequest,
            maxBytes: max(0, maxBytes),
            timeout: max(0.5, requestTimeout)
        )

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(on: ioQueue, continuation: continuation)
            }
        } onCancel: {
            operation.cancel()
        }
    }
}

private final class Socks5hRedirectAwareHopOperation: @unchecked Sendable {
    private enum LifecycleState { case idle, running, finished }
    private enum FramerState {
        case awaitingGreetingReply, awaitingConnectHeader, awaitingDomainLength
        case awaitingAddressTail(remaining: Int)
        case passedThrough, failed
    }

    private struct SharedState {
        var lifecycle: LifecycleState = .idle
        var continuation: CheckedContinuation<SharedProxyHTTPTransport.SingleHopResponse, any Error>?
        var connection: nw_connection_t?
        var timeoutItem: DispatchWorkItem?
        var framerFailureReason: String?
        var receiveBuffer = Data()
        var parsedHead: Socks5hHTTPSClient.ParsedHTTPHead?
        var locationHeader: String?
        var requestSent: Bool = false
    }

    private let proxyHost: String
    private let proxyPort: UInt16
    private let targetHost: String
    private let targetPort: UInt16
    private let requestData: Data
    private let maxBytes: Int64
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var shared = SharedState()

    init(
        proxyHost: String,
        proxyPort: UInt16,
        targetHost: String,
        targetPort: UInt16,
        requestData: Data,
        maxBytes: Int64,
        timeout: TimeInterval
    ) {
        self.proxyHost = proxyHost
        self.proxyPort = proxyPort
        self.targetHost = targetHost
        self.targetPort = targetPort
        self.requestData = requestData
        self.maxBytes = maxBytes
        self.timeout = timeout
    }

    func start(
        on queue: DispatchQueue,
        continuation: CheckedContinuation<SharedProxyHTTPTransport.SingleHopResponse, any Error>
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
        let connection = nw_connection_create(endpoint, makeParameters())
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
            case nw_connection_state_waiting, nw_connection_state_failed:
                self.finish(with: .failure(HTTPClientError.networkFailed(self.describeFailure(nwError: nwError))))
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

    private func makeParameters() -> nw_parameters_t {
        let parameters = nw_parameters_create()
        let stack = nw_parameters_copy_default_protocol_stack(parameters)
        let tcpOptions = nw_tcp_create_options()
        nw_tcp_options_set_no_delay(tcpOptions, true)
        nw_protocol_stack_set_transport_protocol(stack, tcpOptions)
        nw_protocol_stack_prepend_application_protocol(stack, makeSocks5hFramerOptions())
        return parameters
    }

    private func makeSocks5hFramerOptions() -> nw_protocol_options_t {
        let capturedHost = targetHost
        let capturedPort = targetPort
        let definition = nw_framer_create_definition(
            "dev.himalaya.shared.socks5h",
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
                    switch framerStateLock.withLock({ $0 }) {
                    case .passedThrough, .failed:
                        return 0

                    case .awaitingGreetingReply:
                        var reply = [UInt8](repeating: 0, count: 2)
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, 2, 2, nil) { buffer, length, _ in
                            guard let buffer, length >= 2 else { return 0 }
                            reply[0] = buffer[0]; reply[1] = buffer[1]; gotBytes = true
                            return 2
                        }
                        if !parsed || !gotBytes { return 2 }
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
                            connectBytes = try Socks5hHTTPSClient.encodeSocks5hConnectRequest(host: capturedHost, port: capturedPort)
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
                        if !parsed || !gotBytes { return 4 }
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
                        case 0x01: framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: 6) }
                        case 0x04: framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: 18) }
                        case 0x03: framerStateLock.withLock { $0 = .awaitingDomainLength }
                        default:
                            failFramer("Unsupported SOCKS5 reply address type 0x\(String(header[3], radix: 16))")
                            return 0
                        }

                    case .awaitingDomainLength:
                        var domainLen: UInt8 = 0
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, 1, 1, nil) { buffer, length, _ in
                            guard let buffer, length >= 1 else { return 0 }
                            domainLen = buffer[0]; gotBytes = true
                            return 1
                        }
                        if !parsed || !gotBytes { return 1 }
                        let tailLen = Int(domainLen) + 2
                        framerStateLock.withLock { $0 = .awaitingAddressTail(remaining: tailLen) }

                    case .awaitingAddressTail(let remaining):
                        var gotBytes = false
                        let parsed = nw_framer_parse_input(framer, remaining, remaining, nil) { buffer, length, _ in
                            guard buffer != nil, length >= remaining else { return 0 }
                            gotBytes = true
                            return remaining
                        }
                        if !parsed || !gotBytes { return remaining }

                        framerStateLock.withLock { $0 = .passedThrough }
                        let tlsOptions = nw_tls_create_options()
                        let secOptions = nw_tls_copy_sec_protocol_options(tlsOptions)
                        capturedHost.withCString { sec_protocol_options_set_tls_server_name(secOptions, $0) }
                        "http/1.1".withCString { sec_protocol_options_add_tls_application_protocol(secOptions, $0) }
                        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv12)
                        guard nw_framer_prepend_application_protocol(framer, tlsOptions) else {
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

    private func sendHTTPRequestAndRead(on connection: nw_connection_t) {
        lock.lock()
        guard shared.lifecycle == .running, !shared.requestSent else {
            lock.unlock()
            return
        }
        shared.requestSent = true
        lock.unlock()

        let dispatchData = requestData.withUnsafeBytes { DispatchData(bytes: $0) as dispatch_data_t }
        nw_connection_send(connection, dispatchData, _nw_content_context_default_message, true) { [weak self] sendError in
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
                if !chunk.isEmpty, let terminal = self.ingestChunk(chunk, isComplete: isComplete) {
                    self.finish(with: terminal)
                    return
                }
            }
            if let error {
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

    private func resolveFinalHead(from buffer: Data) throws -> (head: Socks5hHTTPSClient.ParsedHTTPHead, location: String?, buffer: Data)? {
        var working = buffer
        while true {
            guard let parsed = try Socks5hHTTPSClient.parseHTTPResponseHead(from: working) else { return nil }
            if (100...199).contains(parsed.statusCode) && parsed.statusCode != 101 {
                let nextStart = working.index(working.startIndex, offsetBy: parsed.bodyStartIndex)
                working = Data(working[nextStart...])
                continue
            }
            let location = SharedProxyHTTPTransport.extractLocationHeader(from: working)
            return (parsed, location, working)
        }
    }

    private func makeHopResponse(head: Socks5hHTTPSClient.ParsedHTTPHead, data: Data, location: String?) -> SharedProxyHTTPTransport.SingleHopResponse {
        SharedProxyHTTPTransport.SingleHopResponse(
            response: HTTPByteResponse(
                statusCode: head.statusCode,
                etag: head.etag,
                data: data,
                retryAfterSeconds: head.retryAfterSeconds,
                rateLimitResetEpoch: head.rateLimitResetEpoch
            ),
            locationHeader: location
        )
    }

    private func ingestChunk(_ chunk: Data, isComplete: Bool) -> Result<SharedProxyHTTPTransport.SingleHopResponse, any Error>? {
        lock.lock()
        guard shared.lifecycle == .running else {
            lock.unlock()
            return nil
        }
        if let parsedHead = shared.parsedHead, parsedHead.isChunked {
            let maxRawChunked = Socks5hHTTPSClient.maxRawChunkedBufferBytes(forMaxDecodedBytes: maxBytes)
            let existingBody = max(0, shared.receiveBuffer.count - parsedHead.bodyStartIndex)
            let (projected, overflow) = Int64(existingBody).addingReportingOverflow(Int64(chunk.count))
            if overflow || projected > maxRawChunked {
                lock.unlock()
                return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
            }
        }
        shared.receiveBuffer.append(chunk)
        var buffer = shared.receiveBuffer
        let existingHead = shared.parsedHead
        var location = shared.locationHeader
        lock.unlock()

        let head: Socks5hHTTPSClient.ParsedHTTPHead
        if let existingHead {
            head = existingHead
        } else {
            do {
                guard let resolved = try resolveFinalHead(from: buffer) else { return nil }
                head = resolved.head
                location = resolved.location
                buffer = resolved.buffer
                lock.lock()
                shared.receiveBuffer = resolved.buffer
                shared.parsedHead = resolved.head
                shared.locationHeader = resolved.location
                lock.unlock()
            } catch {
                return .failure(error)
            }
        }

        if head.statusCode == 204 || head.statusCode == 304 ||
            (SharedProxyHTTPTransport.redirectStatusCodes.contains(head.statusCode) && location != nil)
        {
            return .success(makeHopResponse(head: head, data: Data(), location: location))
        }

        if let expectedLen = head.contentLength, expectedLen > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }

        let bodyStart = buffer.index(buffer.startIndex, offsetBy: head.bodyStartIndex)
        let rawBody = Data(buffer[bodyStart...])

        if head.isChunked {
            do {
                switch try Socks5hHTTPSClient.decodeChunkedBody(rawBody, maxBytes: maxBytes) {
                case .incomplete: return nil
                case .complete(let decoded): return .success(makeHopResponse(head: head, data: decoded, location: location))
                }
            } catch {
                return .failure(error)
            }
        }

        if let expectedLen = head.contentLength {
            if Int64(rawBody.count) >= expectedLen {
                return .success(makeHopResponse(head: head, data: Data(rawBody.prefix(Int(expectedLen))), location: location))
            }
            return nil
        }

        if Int64(rawBody.count) > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }
        return isComplete ? .success(makeHopResponse(head: head, data: rawBody, location: location)) : nil
    }

    private func tryFinalizeOnEOF(allowUnframedEOF: Bool) -> Result<SharedProxyHTTPTransport.SingleHopResponse, any Error>? {
        lock.lock()
        var buffer = shared.receiveBuffer
        let existingHead = shared.parsedHead
        var location = shared.locationHeader
        lock.unlock()
        guard !buffer.isEmpty else { return nil }

        let head: Socks5hHTTPSClient.ParsedHTTPHead
        if let existingHead {
            head = existingHead
        } else {
            do {
                guard let resolved = try resolveFinalHead(from: buffer) else { return nil }
                head = resolved.head
                location = resolved.location
                buffer = resolved.buffer
            } catch {
                return .failure(error)
            }
        }

        if head.statusCode == 204 || head.statusCode == 304 ||
            (SharedProxyHTTPTransport.redirectStatusCodes.contains(head.statusCode) && location != nil)
        {
            return .success(makeHopResponse(head: head, data: Data(), location: location))
        }

        let bodyStart = buffer.index(buffer.startIndex, offsetBy: head.bodyStartIndex)
        let rawBody = Data(buffer[bodyStart...])

        if head.isChunked {
            do {
                if case .complete(let decoded) = try Socks5hHTTPSClient.decodeChunkedBody(rawBody, maxBytes: maxBytes) {
                    return .success(makeHopResponse(head: head, data: decoded, location: location))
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
            return .success(makeHopResponse(head: head, data: Data(rawBody.prefix(Int(expectedLen))), location: location))
        }

        guard allowUnframedEOF else { return nil }
        if Int64(rawBody.count) > maxBytes {
            return .failure(HTTPClientError.responseTooLarge(limit: maxBytes))
        }
        return .success(makeHopResponse(head: head, data: rawBody, location: location))
    }

    private func recordFramerFailure(_ reason: String) {
        lock.lock()
        if shared.framerFailureReason == nil { shared.framerFailureReason = reason }
        lock.unlock()
    }

    private func describeFailure(nwError: nw_error_t?) -> String {
        lock.lock()
        let framerReason = shared.framerFailureReason
        lock.unlock()
        if let framerReason { return framerReason }
        guard let nwError else { return "SOCKS5h connection failed" }
        let domain = nw_error_get_error_domain(nwError)
        let code = nw_error_get_error_code(nwError)
        switch domain {
        case nw_error_domain_posix: return "SOCKS5h POSIX error (\(code)): \(String(cString: strerror(code)))"
        case nw_error_domain_tls: return "TLS handshake error (OSStatus \(code))"
        case nw_error_domain_dns: return "DNS error (\(code))"
        default: return "Network error (\(code))"
        }
    }

    private func finish(with result: Result<SharedProxyHTTPTransport.SingleHopResponse, any Error>) {
        lock.lock()
        guard shared.lifecycle != .finished else {
            lock.unlock()
            return
        }
        shared.lifecycle = .finished
        let cont = shared.continuation; shared.continuation = nil
        let conn = shared.connection; shared.connection = nil
        let timer = shared.timeoutItem; shared.timeoutItem = nil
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
