public import Foundation
public import HimalayaCore
import Darwin
import os

// MARK: - Concurrent Streaming Sweep, Route Path Trace & Active Leak Audit Outputs

public struct ProxyEgressProbeOutput: Sendable, Equatable {
    public let identity: ProxyEgressIdentity
    /// Kept strictly in-memory for explicit on-demand UI reveal; NEVER persisted to disk or written to logs.
    public let rawIPForMemoryOnly: String

    public init(identity: ProxyEgressIdentity, rawIPForMemoryOnly: String) {
        self.identity = identity
        self.rawIPForMemoryOnly = rawIPForMemoryOnly
    }
}

public struct ProxySentinelSweepOutput: Sendable, Equatable {
    public let localHealth: ProxyHealthReport
    public let samples: [ProbeTargetSample]
    public let egress: ProxyEgressProbeOutput?
    public let routePath: ProxyRoutePathSnapshot
    public let policy: ProxyPolicyCheckSnapshot
    public let passiveIPv6Status: IPv6LeakStatus
    public let elapsedMs: Int

    public init(
        localHealth: ProxyHealthReport,
        samples: [ProbeTargetSample],
        egress: ProxyEgressProbeOutput?,
        routePath: ProxyRoutePathSnapshot,
        policy: ProxyPolicyCheckSnapshot,
        passiveIPv6Status: IPv6LeakStatus,
        elapsedMs: Int
    ) {
        self.localHealth = localHealth
        self.samples = samples
        self.egress = egress
        self.routePath = routePath
        self.policy = policy
        self.passiveIPv6Status = passiveIPv6Status
        self.elapsedMs = max(1, elapsedMs)
    }
}

public struct ActiveLeakAuditOutput: Sendable, Equatable {
    public let dualPathStatus: DualPathLeakStatus
    public let ipv6Status: IPv6LeakStatus
    public let refreshedEgress: ProxyEgressProbeOutput?
    public let directMaskedIP: String?
    public let truthInput: ActiveLeakAuditTruthInput?
    public let elapsedMs: Int

    public init(
        dualPathStatus: DualPathLeakStatus,
        ipv6Status: IPv6LeakStatus,
        refreshedEgress: ProxyEgressProbeOutput?,
        directMaskedIP: String? = nil,
        truthInput: ActiveLeakAuditTruthInput? = nil,
        elapsedMs: Int
    ) {
        self.dualPathStatus = dualPathStatus
        self.ipv6Status = ipv6Status
        self.refreshedEgress = refreshedEgress
        self.directMaskedIP = directMaskedIP
        self.truthInput = truthInput
        self.elapsedMs = max(1, elapsedMs)
    }
}

public enum RouteTraceStreamUpdate: Sendable, Equatable {
    /// Phase A (0-300ms): immediate egress anchor & link snapshot before hop-by-hop trace finishes.
    case egressAnchor(
        routeSnapshot: ProxyRoutePathSnapshot,
        egress: ProxyEgressProbeOutput?,
        resolvedTargetIP: String?
    )
    /// Phase B (streaming): incremental enriched hop list and interim detour verdict.
    case hopUpdated(RouteTraceReport)
}

public struct LocalNetworkInterfacesSnapshot: Sendable, Equatable {
    public let physicalInterfaces: [String]
    public let activeTunnelInterfaces: [String]
    public let hasGlobalIPv6: Bool

    public init(
        physicalInterfaces: [String],
        activeTunnelInterfaces: [String],
        hasGlobalIPv6: Bool
    ) {
        self.physicalInterfaces = physicalInterfaces
        self.activeTunnelInterfaces = activeTunnelInterfaces
        self.hasGlobalIPv6 = hasGlobalIPv6
    }
}

public struct CloudflareTraceRich: Sendable, Equatable {
    public let ip: String
    public let countryCode: String?
    public let colo: String?
    public let tlsVersion: String?
    public let httpProtocol: String?
    public let warp: String?
}

/// Injectable concurrent probe service enabling 100% offline deterministic stubs in `--gui-smoke` and tests.
public protocol ProxySentinelProbing: Sendable {
    func runConcurrentSweep(
        config: ProxyConfig,
        targets: [ProbeTarget],
        onLocalHealthCompleted: @escaping @Sendable (ProxyHealthReport) async -> Void,
        onTargetCompleted: @escaping @Sendable (ProbeTargetSample) async -> Void,
        onEgressCompleted: @escaping @Sendable (ProxyEgressProbeOutput?) async -> Void,
        onRouteCompleted: @escaping @Sendable (ProxyRoutePathSnapshot) async -> Void,
        onPolicyCompleted: @escaping @Sendable (ProxyPolicyCheckSnapshot, IPv6LeakStatus) async -> Void
    ) async throws -> ProxySentinelSweepOutput

    func probeSingleTarget(
        _ target: ProbeTarget,
        config: ProxyConfig
    ) async throws -> ProbeTargetSample

    func preflightCustomTarget(
        url: URL,
        config: ProxyConfig
    ) async throws -> ProbeTargetSample

    func inspectRoutePath(
        config: ProxyConfig
    ) async throws -> (route: ProxyRoutePathSnapshot, egress: ProxyEgressProbeOutput?)

    func streamRouteTrace(
        targetKind: RouteTraceTargetKind,
        config: ProxyConfig,
        knownEgress: ProxyEgressProbeOutput?,
        onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void
    ) async throws -> RouteTraceReport

    func runActiveLeakAudit(
        config: ProxyConfig,
        knownProxyEgress: ProxyEgressProbeOutput?
    ) async throws -> ActiveLeakAuditOutput
}

// MARK: - Live Concurrent TTFB Streaming Probe, Route Tracer & Anti-False-Green Leak Engine

/// High-performance concurrent streaming proxy connectivity, route-path & leak sentinel engine.
///
/// Formal invariants enforced:
/// - **I1 (Body-Size Independence)**: Connectivity & preflight probes use `probeHeadersOnly` (TTFB header completion),
///   so arbitrary HTTPS endpoints with 100 KB-10 MB HTML/JSON bodies NEVER fail with `responseTooLarge`.
/// - **I3 (Failure Transparency)**: Every unreachable/restricted sample carries a normalized human-readable reason.
/// - **I7 (Host Safety & Zero Unsolicited Direct Leaks)**: Background sweeps never send non-proxied direct packets;
///   interface/TUN detection uses read-only POSIX `getifaddrs` (0ms, zero subprocess, zero sudo).
/// - **C1/C2 (Anti-False-Green)**: Missing direct baseline ALWAYS yields `.inconclusive` (never `.isolated`);
///   IPv6 probe timeout/HTTP error NEVER overwrites `.localInterfaceExposed` and NEVER yields `.verifiedClean`.
public struct ProxySentinelProbeService: ProxySentinelProbing, Sendable {
    public typealias ProxyProbeExecutor = @Sendable (ProxyConfig, Int) async -> ProxyHealthReport
    public typealias HTTPTransport = @Sendable (
        _ request: URLRequest,
        _ route: HTTPProxyRoute,
        _ allowedHosts: Set<String>,
        _ maxBytes: Int64,
        _ requestTimeout: TimeInterval
    ) async throws -> HTTPByteResponse
    public typealias HeaderOnlyTransport = @Sendable (
        _ request: URLRequest,
        _ route: HTTPProxyRoute,
        _ allowedHosts: Set<String>,
        _ requestTimeout: TimeInterval
    ) async throws -> HTTPByteResponse
    public typealias LocalInterfacesInspector = @Sendable () -> LocalNetworkInterfacesSnapshot
    public typealias SystemProxyProvider = @Sendable () -> SystemProxySnapshot?

    public static let localHandshakeTimeoutMs: Int = 1200
    public static let targetProbeTimeout: TimeInterval = 5.0
    public static let egressProbeTimeout: TimeInterval = 5.0
    public static let directBaselineTimeout: TimeInterval = 3.0
    public static let directIPv6Timeout: TimeInterval = 2.5
    public static let routeTraceTimeout: Duration = TracerouteProcessRunner.defaultTotalTimeout
    public static let enrichmentGraceTimeout: Duration = .milliseconds(1_200)
    public static let egressCacheTTL: Duration = .seconds(60)
    /// Stagger breather inserted between consecutive endpoint probes during full sweeps
    /// so local proxy queues drain cleanly without simultaneous TLS/DNS burst contention.
    public static let defaultEndpointStaggerGap: Duration = .milliseconds(120)
    public static let highLatencyThresholdMs: Int = 350
    public static let bottleneckDeltaRttThresholdMs: Double = 80.0
    public static let egressMaxBytes: Int64 = 16_384

    public static let ipInfoURL = URL(string: "https://ipinfo.io/json")!
    public static let cloudflareTraceURL = URL(string: "https://cloudflare.com/cdn-cgi/trace")!
    public static let directIPv6URL = URL(string: "https://api6.ipify.org/?format=json")!

    public static let defaultHeaderOnlyTransport: HeaderOnlyTransport = { request, route, allowedHosts, requestTimeout in
        if case .appProxy(let proxyConfig, let transport) = route, transport == .socks5 {
            return try await Socks5hHTTPSClient.probeHeadersOnly(
                request: request,
                proxyConfig: proxyConfig,
                allowedHosts: allowedHosts,
                requestTimeout: requestTimeout
            )
        }
        return try await ProxyAwareHTTPClient.probeHeadersOnly(
            request: request,
            route: route,
            allowedHosts: allowedHosts,
            requestTimeout: requestTimeout
        )
    }

    private let proxyProbe: ProxyProbeExecutor
    private let httpTransport: HTTPTransport
    private let headerTransport: HeaderOnlyTransport
    private let interfacesInspector: LocalInterfacesInspector
    private let systemProxyProvider: SystemProxyProvider
    private let tracerouteRunner: any TracerouteProcessRunning
    private let geoEnricher: GeoIPASNEnricher
    private let egressCache: EgressShortCache
    private let endpointStaggerGap: Duration
    private let logCenter: AppLogCenter

    public init(
        proxyProbe: @escaping ProxyProbeExecutor = NetworkDiagnosticsService.defaultProxyProbe,
        httpTransport: @escaping HTTPTransport = NetworkDiagnosticsService.defaultHTTPTransport,
        headerTransport: @escaping HeaderOnlyTransport = ProxySentinelProbeService.defaultHeaderOnlyTransport,
        interfacesInspector: @escaping LocalInterfacesInspector = ProxySentinelProbeService.inspectLocalInterfaces,
        systemProxyProvider: @escaping SystemProxyProvider = { SystemProxyReader.readCurrent() },
        tracerouteRunner: any TracerouteProcessRunning = TracerouteProcessRunner(),
        geoEnricher: GeoIPASNEnricher? = nil,
        endpointStaggerGap: Duration = ProxySentinelProbeService.defaultEndpointStaggerGap,
        logCenter: AppLogCenter = .shared
    ) {
        self.proxyProbe = proxyProbe
        self.httpTransport = httpTransport
        self.headerTransport = headerTransport
        self.interfacesInspector = interfacesInspector
        self.systemProxyProvider = systemProxyProvider
        self.tracerouteRunner = tracerouteRunner
        self.geoEnricher = geoEnricher ?? GeoIPASNEnricher(httpTransport: httpTransport)
        self.egressCache = EgressShortCache(ttl: Self.egressCacheTTL)
        self.endpointStaggerGap = endpointStaggerGap
        self.logCenter = logCenter
    }

    public static func live(logCenter: AppLogCenter = .shared) -> ProxySentinelProbeService {
        ProxySentinelProbeService(
            proxyProbe: NetworkDiagnosticsService.defaultProxyProbe,
            httpTransport: NetworkDiagnosticsService.defaultHTTPTransport,
            headerTransport: defaultHeaderOnlyTransport,
            interfacesInspector: inspectLocalInterfaces,
            systemProxyProvider: { SystemProxyReader.readCurrent() },
            tracerouteRunner: TracerouteProcessRunner(),
            geoEnricher: GeoIPASNEnricher(),
            endpointStaggerGap: defaultEndpointStaggerGap,
            logCenter: logCenter
        )
    }

    // MARK: - Concurrent Streaming Full Sweep

    public func runConcurrentSweep(
        config: ProxyConfig,
        targets: [ProbeTarget],
        onLocalHealthCompleted: @escaping @Sendable (ProxyHealthReport) async -> Void,
        onTargetCompleted: @escaping @Sendable (ProbeTargetSample) async -> Void,
        onEgressCompleted: @escaping @Sendable (ProxyEgressProbeOutput?) async -> Void,
        onRouteCompleted: @escaping @Sendable (ProxyRoutePathSnapshot) async -> Void,
        onPolicyCompleted: @escaping @Sendable (ProxyPolicyCheckSnapshot, IPv6LeakStatus) async -> Void
    ) async throws -> ProxySentinelSweepOutput {
        try Task.checkCancellation()
        let startClock = ContinuousClock.now
        let enabledTargets = targets.filter(\.isEnabled)

        // Phase 0: Local proxy handshake (~1-3ms) + 0ms POSIX interface & leak policy audit
        let localHealth = await proxyProbe(config, Self.localHandshakeTimeoutMs)
        try Task.checkCancellation()
        await onLocalHealthCompleted(localHealth)

        let localIfaces = interfacesInspector()
        let sysProxy = systemProxyProvider()
        let policy = evaluateLocalPolicy(config: config, localHealth: localHealth)
        let passiveIPv6: IPv6LeakStatus = {
            if config.routingMode == .externalProxy && !localHealth.isHealthy {
                return .unavailable
            }
            return localIfaces.hasGlobalIPv6 ? .localInterfaceExposed : .passiveNoLocalIPv6
        }()
        await onPolicyCompleted(policy, passiveIPv6)

        // Fail-closed if external proxy port cannot route traffic
        guard let route = resolveRoute(config: config, localHealth: localHealth) else {
            let reason = Self.formatLocalProxyFailureReason(config: config, localHealth: localHealth)
            let now = Date()
            var failedSamples: [ProbeTargetSample] = []
            failedSamples.reserveCapacity(enabledTargets.count)
            for target in enabledTargets {
                let sample = ProbeTargetSample(
                    targetID: target.id,
                    status: .unreachable,
                    latencyMs: nil,
                    httpStatusCode: nil,
                    detail: reason,
                    timestamp: now
                )
                failedSamples.append(sample)
                await onTargetCompleted(sample)
            }
            let offlineRoute = buildRoutePathSnapshot(
                config: config,
                localHealth: localHealth,
                interfaces: localIfaces,
                systemProxy: sysProxy,
                egress: nil,
                cfTrace: nil,
                cfLatencyMs: nil
            )
            await onEgressCompleted(nil)
            await onRouteCompleted(offlineRoute)
            return ProxySentinelSweepOutput(
                localHealth: localHealth,
                samples: failedSamples,
                egress: nil,
                routePath: offlineRoute,
                policy: policy,
                passiveIPv6Status: passiveIPv6,
                elapsedMs: Self.elapsedMilliseconds(since: startClock)
            )
        }

        // Phase 1: Staggered Non-Overlapping Endpoint Probing
        // Probes each enabled target (and cold egress/edge endpoints) strictly one at a time
        // with a cool-down stagger breather so requests never contend for the proxy tunnel.
        let cachedEgressEntry = egressCache.cachedValue(for: config)
        var collectedByID: [String: ProbeTargetSample] = [:]
        var collectedEgress: ProxyEgressProbeOutput? = cachedEgressEntry?.egress
        var collectedCF: (CloudflareTraceRich, Int)? = cachedEgressEntry?.cfTrace

        if let cachedEgressEntry {
            await onEgressCompleted(cachedEgressEntry.egress)
        }

        var hasProbedRemoteEndpoint = false

        func waitStaggerBreatherIfNeeded() async throws {
            guard hasProbedRemoteEndpoint else { return }
            if endpointStaggerGap > .zero {
                try await Task.sleep(for: endpointStaggerGap)
            }
            try Task.checkCancellation()
        }

        for target in enabledTargets {
            try Task.checkCancellation()
            try await waitStaggerBreatherIfNeeded()
            let sample = try await self.probeTargetOverRoute(target, route: route)
            hasProbedRemoteEndpoint = true
            try Task.checkCancellation()
            collectedByID[sample.targetID] = sample
            await onTargetCompleted(sample)
        }

        if cachedEgressEntry == nil {
            try Task.checkCancellation()
            try await waitStaggerBreatherIfNeeded()
            let egress = try await self.probeEgressIdentity(route: route)
            hasProbedRemoteEndpoint = true
            try Task.checkCancellation()
            collectedEgress = egress
            if egress != nil {
                await onEgressCompleted(egress)
            }

            try Task.checkCancellation()
            try await waitStaggerBreatherIfNeeded()
            let cf = try await self.probeCloudflareEdgeTrace(route: route)
            hasProbedRemoteEndpoint = true
            try Task.checkCancellation()
            collectedCF = cf
        }

        if cachedEgressEntry == nil {
            // Fallback: if ipinfo failed but Cloudflare trace succeeded, derive egress identity from CF trace.
            if collectedEgress == nil, let (cf, cfMs) = collectedCF {
                let fallbackIdentity = ProxyEgressIdentity(
                    maskedIP: NetworkDiagnosticsService.maskEgressIP(cf.ip),
                    countryCode: cf.countryCode,
                    city: cf.colo.map { "POP \($0)" },
                    organization: nil,
                    timezoneID: nil,
                    latencyMs: cfMs,
                    checkedAt: Date()
                )
                let fallback = ProxyEgressProbeOutput(identity: fallbackIdentity, rawIPForMemoryOnly: cf.ip)
                collectedEgress = fallback
                await onEgressCompleted(fallback)
            } else if collectedEgress == nil {
                await onEgressCompleted(nil)
            }

            if collectedEgress != nil || collectedCF != nil {
                egressCache.store(egress: collectedEgress, cfTrace: collectedCF, for: config)
            }
        }

        let routePath = buildRoutePathSnapshot(
            config: config,
            localHealth: localHealth,
            interfaces: localIfaces,
            systemProxy: sysProxy,
            egress: collectedEgress,
            cfTrace: collectedCF?.0,
            cfLatencyMs: collectedCF?.1
        )
        await onRouteCompleted(routePath)

        let orderedSamples = enabledTargets.compactMap { collectedByID[$0.id] }
        let elapsedMs = Self.elapsedMilliseconds(since: startClock)
        let okCount = orderedSamples.filter { $0.status.isHealthyOrDegradedReachable }.count
        let regionCode = collectedEgress?.identity.countryCode ?? "n/a"
        logCenter.info(
            category: .diagnostics,
            source: "ProxySentinelProbeService",
            "Concurrent sweep completed in \(elapsedMs)ms (reachable=\(okCount)/\(orderedSamples.count), region=\(regionCode), colo=\(routePath.edgeColoCode ?? "n/a"))"
        )

        return ProxySentinelSweepOutput(
            localHealth: localHealth,
            samples: orderedSamples,
            egress: collectedEgress,
            routePath: routePath,
            policy: policy,
            passiveIPv6Status: passiveIPv6,
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Independent Single Target Re-Probe & Header-Only Preflight

    public func probeSingleTarget(
        _ target: ProbeTarget,
        config: ProxyConfig
    ) async throws -> ProbeTargetSample {
        try Task.checkCancellation()
        let localHealth = await proxyProbe(config, Self.localHandshakeTimeoutMs)
        try Task.checkCancellation()
        guard let route = resolveRoute(config: config, localHealth: localHealth) else {
            return ProbeTargetSample(
                targetID: target.id,
                status: .unreachable,
                latencyMs: nil,
                httpStatusCode: nil,
                detail: Self.formatLocalProxyFailureReason(config: config, localHealth: localHealth),
                timestamp: Date()
            )
        }
        return try await probeTargetOverRoute(target, route: route)
    }

    /// Performs a lightweight Header-Only (`probeHeadersOnly`) preflight check against a candidate custom HTTPS URL
    /// before saving it to the user's probe catalog.
    public func preflightCustomTarget(
        url: URL,
        config: ProxyConfig
    ) async throws -> ProbeTargetSample {
        let syntheticTarget = ProbeTarget(
            id: "preflight.\(url.host?.lowercased() ?? "custom")",
            name: url.host ?? "Custom",
            urlString: url.absoluteString,
            category: .custom,
            expectation: .websiteReachable,
            isEnabled: true,
            isBuiltIn: false
        )
        return try await probeSingleTarget(syntheticTarget, config: config)
    }

    // MARK: - Dedicated Link Snapshot & Two-Phase Streaming Route Tracer

    public func inspectRoutePath(
        config: ProxyConfig
    ) async throws -> (route: ProxyRoutePathSnapshot, egress: ProxyEgressProbeOutput?) {
        try Task.checkCancellation()
        let localHealth = await proxyProbe(config, Self.localHandshakeTimeoutMs)
        try Task.checkCancellation()
        let localIfaces = interfacesInspector()
        let sysProxy = systemProxyProvider()

        guard let route = resolveRoute(config: config, localHealth: localHealth) else {
            let offline = buildRoutePathSnapshot(
                config: config,
                localHealth: localHealth,
                interfaces: localIfaces,
                systemProxy: sysProxy,
                egress: nil,
                cfTrace: nil,
                cfLatencyMs: nil
            )
            return (offline, nil)
        }

        async let egressTask = probeEgressIdentity(route: route)
        async let cfTask = probeCloudflareEdgeTrace(route: route)
        var egress = try await egressTask
        let cf = try await cfTask

        if egress == nil, let (cfTrace, cfMs) = cf {
            let fallbackId = ProxyEgressIdentity(
                maskedIP: NetworkDiagnosticsService.maskEgressIP(cfTrace.ip),
                countryCode: cfTrace.countryCode,
                city: cfTrace.colo.map { "POP \($0)" },
                organization: nil,
                timezoneID: nil,
                latencyMs: cfMs,
                checkedAt: Date()
            )
            egress = ProxyEgressProbeOutput(identity: fallbackId, rawIPForMemoryOnly: cfTrace.ip)
        }

        let snapshot = buildRoutePathSnapshot(
            config: config,
            localHealth: localHealth,
            interfaces: localIfaces,
            systemProxy: sysProxy,
            egress: egress,
            cfTrace: cf?.0,
            cfLatencyMs: cf?.1
        )
        return (snapshot, egress)
    }

    /// Two-phase streaming route trace:
    /// - **Phase A (0-300ms)**: Emits immediate `.egressAnchor` with NIC/proxy handoff and resolved egress target.
    /// - **Phase B (streaming)**: Invokes `TracerouteProcessRunner`, enriches each hop via `GeoIPASNEnricher`
    ///   (`OfflineCarrierClassifier` 0ms first + proxy-routed cache miss lookup), and runs optical-fiber physics
    ///   guardrail (`100 km/ms`) to produce live `.hopUpdated` snapshots and final `RouteTraceReport`.
    public func streamRouteTrace(
        targetKind: RouteTraceTargetKind,
        config: ProxyConfig,
        knownEgress: ProxyEgressProbeOutput?,
        onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void
    ) async throws -> RouteTraceReport {
        try Task.checkCancellation()
        let localHealth = await proxyProbe(config, Self.localHandshakeTimeoutMs)
        try Task.checkCancellation()
        let localIfaces = interfacesInspector()
        let sysProxy = systemProxyProvider()
        let activeRoute = resolveRoute(config: config, localHealth: localHealth)

        // GeoIP enrichment strictly obeys proxy route when external proxy is configured (never leaks direct).
        let geoRoute: HTTPProxyRoute = {
            if let activeRoute { return activeRoute }
            if config.routingMode == .direct { return .systemProxy }
            return .appProxy(config, transport: .socks5)
        }()

        var resolvedEgress = knownEgress
        var resolvedCF: (CloudflareTraceRich, Int)?
        let rawTargetInput: String
        let targetDisplay: String
        var isRestrictedRegion = false

        switch targetKind {
        case .vpnEgress:
            guard let activeRoute else {
                let offlineSnap = buildRoutePathSnapshot(
                    config: config,
                    localHealth: localHealth,
                    interfaces: localIfaces,
                    systemProxy: sysProxy,
                    egress: nil,
                    cfTrace: nil,
                    cfLatencyMs: nil
                )
                await onUpdate(.egressAnchor(routeSnapshot: offlineSnap, egress: nil, resolvedTargetIP: nil))
                return RouteTraceReport(
                    targetKind: targetKind,
                    targetDisplay: config.normalizedHost,
                    resolvedIP: nil,
                    hops: [],
                    verdict: RouteDetourVerdict(
                        status: .blocked,
                        summary: Self.formatLocalProxyFailureReason(config: config, localHealth: localHealth)
                    ),
                    earlyStoppedReason: nil,
                    isPartial: false
                )
            }

            if resolvedEgress == nil {
                async let egressFetch = probeEgressIdentity(route: activeRoute)
                async let cfFetch = probeCloudflareEdgeTrace(route: activeRoute)
                resolvedEgress = try await egressFetch
                resolvedCF = try await cfFetch
                if resolvedEgress == nil, let (cfTrace, cfMs) = resolvedCF {
                    let fallbackId = ProxyEgressIdentity(
                        maskedIP: NetworkDiagnosticsService.maskEgressIP(cfTrace.ip),
                        countryCode: cfTrace.countryCode,
                        city: cfTrace.colo.map { "POP \($0)" },
                        organization: nil,
                        timezoneID: nil,
                        latencyMs: cfMs,
                        checkedAt: Date()
                    )
                    resolvedEgress = ProxyEgressProbeOutput(identity: fallbackId, rawIPForMemoryOnly: cfTrace.ip)
                }
            }

            let anchorSnap = buildRoutePathSnapshot(
                config: config,
                localHealth: localHealth,
                interfaces: localIfaces,
                systemProxy: sysProxy,
                egress: resolvedEgress,
                cfTrace: resolvedCF?.0,
                cfLatencyMs: resolvedCF?.1
            )
            await onUpdate(.egressAnchor(
                routeSnapshot: anchorSnap,
                egress: resolvedEgress,
                resolvedTargetIP: resolvedEgress?.rawIPForMemoryOnly
            ))

            guard let egress = resolvedEgress else {
                return RouteTraceReport(
                    targetKind: targetKind,
                    targetDisplay: config.normalizedHost,
                    resolvedIP: nil,
                    hops: [],
                    verdict: RouteDetourVerdict(status: .failed, summary: "Proxy egress IP unavailable"),
                    earlyStoppedReason: nil,
                    isPartial: false
                )
            }
            rawTargetInput = egress.rawIPForMemoryOnly
            let country = egress.identity.countryCode ?? "—"
            targetDisplay = "\(country) · \(egress.identity.maskedIP)"
            isRestrictedRegion = egress.identity.countryCode.map {
                NetworkDiagnosticsService.restrictedRegionCodes.contains($0)
            } ?? false

        case .proxyHost(let rawHost):
            let anchorSnap = buildRoutePathSnapshot(
                config: config,
                localHealth: localHealth,
                interfaces: localIfaces,
                systemProxy: sysProxy,
                egress: resolvedEgress,
                cfTrace: nil,
                cfLatencyMs: nil
            )
            await onUpdate(.egressAnchor(routeSnapshot: anchorSnap, egress: resolvedEgress, resolvedTargetIP: nil))
            rawTargetInput = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            targetDisplay = rawTargetInput

        case .probeTarget(let targetSpec):
            let anchorSnap = buildRoutePathSnapshot(
                config: config,
                localHealth: localHealth,
                interfaces: localIfaces,
                systemProxy: sysProxy,
                egress: resolvedEgress,
                cfTrace: nil,
                cfLatencyMs: nil
            )
            await onUpdate(.egressAnchor(routeSnapshot: anchorSnap, egress: resolvedEgress, resolvedTargetIP: nil))
            let extractedHost: String = {
                if let url = URL(string: targetSpec), let host = url.host, !host.isEmpty {
                    return host
                }
                return targetSpec.trimmingCharacters(in: .whitespacesAndNewlines)
            }()
            rawTargetInput = extractedHost
            targetDisplay = extractedHost
        }

        // Strict target syntax gate before invoking TracerouteProcessRunner
        guard let validatedHost = OfflineCarrierClassifier.validateTracerouteTargetHost(rawTargetInput) else {
            return RouteTraceReport(
                targetKind: targetKind,
                targetDisplay: targetDisplay,
                resolvedIP: nil,
                hops: [],
                verdict: RouteDetourVerdict(status: .blocked, summary: "Invalid traceroute target"),
                earlyStoppedReason: nil,
                isPartial: false
            )
        }

        let collector = StreamingHopCollector(
            targetKind: targetKind,
            targetDisplay: targetDisplay,
            isRestrictedRegion: isRestrictedRegion,
            knownEgress: resolvedEgress,
            knownColo: resolvedCF?.0.colo
        )
        let emitter = OrderedHopUpdateEmitter(onUpdate: onUpdate)

        enum TraceLoopOutcome: Sendable {
            case traceCompleted(TracerouteExecutionSummary)
            case enrichmentFinished
            case enrichmentGraceExpired
        }

        do {
            let (enrichmentStream, enrichmentContinuation) = AsyncStream<(hop: Int, ip: String)>.makeStream()
            let runner = self.tracerouteRunner
            let enricher = self.geoEnricher
            let graceTimeout = Self.enrichmentGraceTimeout

            let summary: TracerouteExecutionSummary = try await withThrowingTaskGroup(of: TraceLoopOutcome.self) { group in
                group.addTask {
                    defer { enrichmentContinuation.finish() }
                    let execSummary = try await runner.runTrace(
                        target: validatedHost,
                        maxHops: TracerouteProcessRunner.defaultMaxHops,
                        totalTimeout: Self.routeTraceTimeout
                    ) { event in
                        switch event {
                        case .resolved(let validated):
                            await collector.setResolvedIP(validated.canonicalIP)
                        case .hop(let rawHop):
                            let (version, interimReport, publicIPToEnrich) = await collector.ingestHop(rawHop)
                            if let publicIPToEnrich {
                                enrichmentContinuation.yield((hop: rawHop.hop, ip: publicIPToEnrich))
                            }
                            await emitter.emit(version: version, report: interimReport)
                        }
                    }
                    return .traceCompleted(execSummary)
                }

                group.addTask {
                    await withTaskGroup(of: Void.self) { enrichGroup in
                        for await item in enrichmentStream {
                            if Task.isCancelled { break }
                            enrichGroup.addTask {
                                guard !Task.isCancelled else { return }
                                guard let result = await enricher.enrich(ip: item.ip, route: geoRoute) else {
                                    return
                                }
                                guard !Task.isCancelled else { return }
                                if let (version, updatedReport) = await collector.applyEnrichment(
                                    hopNumber: item.hop,
                                    ip: item.ip,
                                    enrichment: result
                                ) {
                                    await emitter.emit(version: version, report: updatedReport)
                                }
                            }
                        }
                        await enrichGroup.waitForAll()
                    }
                    return .enrichmentFinished
                }

                var capturedSummary: TracerouteExecutionSummary?
                var enrichmentsDone = false

                for try await outcome in group {
                    switch outcome {
                    case .traceCompleted(let execSummary):
                        capturedSummary = execSummary
                        if enrichmentsDone {
                            group.cancelAll()
                        } else {
                            group.addTask {
                                try? await Task.sleep(for: graceTimeout)
                                return .enrichmentGraceExpired
                            }
                        }
                    case .enrichmentFinished:
                        enrichmentsDone = true
                        if capturedSummary != nil {
                            group.cancelAll()
                        }
                    case .enrichmentGraceExpired:
                        if capturedSummary != nil {
                            group.cancelAll()
                        }
                    }
                }

                try Task.checkCancellation()
                guard let capturedSummary else {
                    throw CancellationError()
                }
                return capturedSummary
            }

            try Task.checkCancellation()
            let reachedTarget = await collector.didReachTarget()
            let mappedEarlyStop: RouteTraceEarlyStopReason? = {
                switch summary.earlyStoppedReason {
                case .consecutiveSilentHops: return .consecutiveSilentHops
                case .fakeIPFirstHop: return .fakeIPHop
                case .timeout: return .timeBudgetExceeded
                case .cancelled: return .cancelled
                case .none:
                    return reachedTarget ? .targetReached : nil
                }
            }()

            return await collector.finalizeReport(earlyStoppedReason: mappedEarlyStop)
        } catch is CancellationError {
            throw CancellationError()
        } catch let inputError as TracerouteInputError {
            let status: RouteDetourStatus
            let stopReason: RouteTraceEarlyStopReason?
            var resolvedBlockedIP: String?
            switch inputError {
            case .blockedFakeIP(let ip):
                status = .blocked
                stopReason = .fakeIPHop
                resolvedBlockedIP = ip
            case .blockedSpecialRange(let ip):
                status = .blocked
                stopReason = nil
                resolvedBlockedIP = ip
            case .emptyTarget, .invalidSyntax:
                status = .blocked
                stopReason = nil
            case .dnsResolutionFailed, .executableUnavailable, .spawnFailed:
                status = .failed
                stopReason = nil
            }
            return RouteTraceReport(
                targetKind: targetKind,
                targetDisplay: targetDisplay,
                resolvedIP: resolvedBlockedIP,
                hops: [],
                verdict: RouteDetourVerdict(status: status, summary: inputError.localizedDescription),
                earlyStoppedReason: stopReason,
                isPartial: false
            )
        }
    }

    // MARK: - Explicit User-Triggered Active Dual-Path & IPv6 Leak Audit (C1 & C2 Hardened)

    public func runActiveLeakAudit(
        config: ProxyConfig,
        knownProxyEgress: ProxyEgressProbeOutput?
    ) async throws -> ActiveLeakAuditOutput {
        try Task.checkCancellation()
        let startClock = ContinuousClock.now
        let localHealth = await proxyProbe(config, Self.localHandshakeTimeoutMs)
        try Task.checkCancellation()
        let localIfaces = interfacesInspector()

        guard let route = resolveRoute(config: config, localHealth: localHealth) else {
            let failureReason = Self.formatLocalProxyFailureReason(config: config, localHealth: localHealth)
            let truthInput = ActiveLeakAuditTruthInput(
                routingMode: config.routingMode,
                localProxyReachable: false,
                proxyEgressCountryCode: nil,
                proxyEgressResolved: false,
                hasLocalGlobalIPv6: localIfaces.hasGlobalIPv6,
                hasActiveTunnelInterface: !localIfaces.activeTunnelInterfaces.isEmpty,
                directBaseline: .unavailable(reason: failureReason),
                directIPv6: .failedOrTimedOut(reason: failureReason)
            )
            return ActiveLeakAuditOutput(
                dualPathStatus: .inconclusive(failureReason),
                ipv6Status: .unavailable,
                refreshedEgress: nil,
                directMaskedIP: nil,
                truthInput: truthInput,
                elapsedMs: Self.elapsedMilliseconds(since: startClock)
            )
        }

        async let proxyEgressTask: ProxyEgressProbeOutput? = {
            if let knownProxyEgress { return knownProxyEgress }
            async let ipInfoFetch = probeEgressIdentity(route: route)
            async let cfFetch = probeCloudflareEdgeTrace(route: route)
            if let egress = try await ipInfoFetch {
                return egress
            }
            if let (cfTrace, cfMs) = try await cfFetch {
                let fallbackIdentity = ProxyEgressIdentity(
                    maskedIP: NetworkDiagnosticsService.maskEgressIP(cfTrace.ip),
                    countryCode: cfTrace.countryCode,
                    city: cfTrace.colo.map { "POP \($0)" },
                    organization: nil,
                    timezoneID: nil,
                    latencyMs: cfMs,
                    checkedAt: Date()
                )
                return ProxyEgressProbeOutput(identity: fallbackIdentity, rawIPForMemoryOnly: cfTrace.ip)
            }
            return nil
        }()
        async let directBaselineTask: (baseline: DirectEgressBaseline?, errorReason: String?) = fetchDirectBaselineWithReason()
        async let directIPv6Task: DirectIPv6ProbeOutcome = probeDirectIPv6Outcome()

        let proxyEgress = try await proxyEgressTask
        let directResult = try await directBaselineTask
        let directIPv6Outcome = try await directIPv6Task

        let directBaselineOutcome: DirectBaselineProbeOutcome = {
            guard let baseline = directResult.baseline else {
                return .unavailable(reason: directResult.errorReason ?? "Direct baseline probe unavailable")
            }
            let maskedDirect = NetworkDiagnosticsService.maskEgressIP(baseline.ip)
            let matchesProxy: Bool = {
                guard let proxyEgress else { return false }
                let proxyIP = proxyEgress.rawIPForMemoryOnly.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let directIP = baseline.ip.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !proxyIP.isEmpty && proxyIP == directIP
            }()
            return .resolved(
                maskedIP: maskedDirect,
                countryCode: baseline.countryCode,
                matchesProxyIP: matchesProxy
            )
        }()

        let truthInput = ActiveLeakAuditTruthInput(
            routingMode: config.routingMode,
            localProxyReachable: true,
            proxyEgressCountryCode: proxyEgress?.identity.countryCode,
            proxyEgressResolved: proxyEgress != nil,
            hasLocalGlobalIPv6: localIfaces.hasGlobalIPv6,
            hasActiveTunnelInterface: !localIfaces.activeTunnelInterfaces.isEmpty,
            directBaseline: directBaselineOutcome,
            directIPv6: directIPv6Outcome
        )

        let baselinePassiveIPv6: IPv6LeakStatus = localIfaces.hasGlobalIPv6
            ? .localInterfaceExposed
            : .passiveNoLocalIPv6
        let reduced = LeakAuditTruthMachine.reduceTruth(
            input: truthInput,
            currentIPv6: baselinePassiveIPv6
        )

        let elapsedMs = Self.elapsedMilliseconds(since: startClock)
        logCenter.info(
            category: .diagnostics,
            source: "ProxySentinelProbeService",
            "Active dual-path & IPv6 leak audit finished in \(elapsedMs)ms"
        )
        return ActiveLeakAuditOutput(
            dualPathStatus: reduced.dualPath,
            ipv6Status: reduced.ipv6,
            refreshedEgress: proxyEgress,
            directMaskedIP: reduced.directMaskedIP,
            truthInput: truthInput,
            elapsedMs: elapsedMs
        )
    }

    // MARK: - Header-Only TTFB Target Probe (Invariant I1: Zero responseTooLarge)

    private func probeTargetOverRoute(
        _ target: ProbeTarget,
        route: HTTPProxyRoute
    ) async throws -> ProbeTargetSample {
        try Task.checkCancellation()
        guard let url = target.validatedHTTPSURL, let host = url.host?.lowercased() else {
            return ProbeTargetSample(
                targetID: target.id,
                status: .unreachable,
                latencyMs: nil,
                httpStatusCode: nil,
                detail: "Invalid HTTPS URL",
                timestamp: Date()
            )
        }
        let start = ContinuousClock.now
        do {
            let response = try await headerTransport(
                Self.makeProbeRequest(url: url, timeout: Self.targetProbeTimeout),
                route,
                [host],
                Self.targetProbeTimeout
            )
            try Task.checkCancellation()
            let latencyMs = Self.elapsedMilliseconds(since: start)
            let status = Self.classifyResponse(
                expectation: target.expectation,
                statusCode: response.statusCode,
                latencyMs: latencyMs
            )
            return ProbeTargetSample(
                targetID: target.id,
                status: status,
                latencyMs: latencyMs,
                httpStatusCode: response.statusCode,
                detail: "HTTP \(response.statusCode)",
                timestamp: Date()
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return ProbeTargetSample(
                targetID: target.id,
                status: .unreachable,
                latencyMs: nil,
                httpStatusCode: nil,
                detail: Self.conciseErrorSummary(error),
                timestamp: Date()
            )
        }
    }

    private func probeEgressIdentity(route: HTTPProxyRoute) async throws -> ProxyEgressProbeOutput? {
        try Task.checkCancellation()
        do {
            let start = ContinuousClock.now
            let response = try await httpTransport(
                Self.makeProbeRequest(url: Self.ipInfoURL, timeout: Self.egressProbeTimeout),
                route,
                ["ipinfo.io"],
                Self.egressMaxBytes,
                Self.egressProbeTimeout
            )
            try Task.checkCancellation()
            let latencyMs = Self.elapsedMilliseconds(since: start)
            if (200...299).contains(response.statusCode),
               let parsed = Self.parseRichIPInfoJSON(response.data)
            {
                let identity = ProxyEgressIdentity(
                    maskedIP: NetworkDiagnosticsService.maskEgressIP(parsed.ip),
                    countryCode: parsed.countryCode,
                    city: parsed.city,
                    organization: parsed.organization,
                    timezoneID: parsed.timezoneID,
                    latencyMs: latencyMs,
                    checkedAt: Date()
                )
                return ProxyEgressProbeOutput(identity: identity, rawIPForMemoryOnly: parsed.ip)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        return nil
    }

    private func probeCloudflareEdgeTrace(route: HTTPProxyRoute) async throws -> (CloudflareTraceRich, Int)? {
        try Task.checkCancellation()
        do {
            let start = ContinuousClock.now
            let response = try await httpTransport(
                Self.makeProbeRequest(url: Self.cloudflareTraceURL, timeout: Self.egressProbeTimeout),
                route,
                ["cloudflare.com"],
                Self.egressMaxBytes,
                Self.egressProbeTimeout
            )
            try Task.checkCancellation()
            let latencyMs = Self.elapsedMilliseconds(since: start)
            if (200...299).contains(response.statusCode),
               let text = String(data: response.data, encoding: .utf8),
               let parsed = Self.parseCloudflareTraceRich(text)
            {
                return (parsed, latencyMs)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
        return nil
    }

    private func fetchDirectBaselineWithReason() async throws -> (baseline: DirectEgressBaseline?, errorReason: String?) {
        try Task.checkCancellation()
        do {
            let response = try await httpTransport(
                Self.makeProbeRequest(url: Self.cloudflareTraceURL, timeout: Self.directBaselineTimeout),
                .direct,
                ["cloudflare.com"],
                Self.egressMaxBytes,
                Self.directBaselineTimeout
            )
            try Task.checkCancellation()
            guard (200...299).contains(response.statusCode) else {
                return (nil, "Direct baseline HTTP \(response.statusCode)")
            }
            guard let text = String(data: response.data, encoding: .utf8),
                  let parsed = NetworkDiagnosticsService.parseCloudflareTrace(text)
            else {
                return (nil, "Direct baseline parse failed")
            }
            return (DirectEgressBaseline(ip: parsed.ip, countryCode: parsed.countryCode), nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return (nil, Self.conciseErrorSummary(error))
        }
    }

    private func probeDirectIPv6Outcome() async throws -> DirectIPv6ProbeOutcome {
        try Task.checkCancellation()
        do {
            let response = try await httpTransport(
                Self.makeProbeRequest(url: Self.directIPv6URL, timeout: Self.directIPv6Timeout),
                .direct,
                ["api6.ipify.org"],
                2_048,
                Self.directIPv6Timeout
            )
            try Task.checkCancellation()
            guard (200...299).contains(response.statusCode) else {
                return .failedOrTimedOut(reason: "HTTP \(response.statusCode)")
            }
            if let ipv6 = Self.parseIPifyJSON(response.data), ipv6.contains(":") {
                return .escaped(maskedIPv6: NetworkDiagnosticsService.maskEgressIP(ipv6))
            }
            return .confirmedBlocked
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failedOrTimedOut(reason: Self.conciseErrorSummary(error))
        }
    }

    // MARK: - Multi-Hop Route Path Assembly

    private func buildRoutePathSnapshot(
        config: ProxyConfig,
        localHealth: ProxyHealthReport,
        interfaces: LocalNetworkInterfacesSnapshot,
        systemProxy: SystemProxySnapshot?,
        egress: ProxyEgressProbeOutput?,
        cfTrace: CloudflareTraceRich?,
        cfLatencyMs: Int?
    ) -> ProxyRoutePathSnapshot {
        let topology: ProxyLinkTopologyKind = Self.classifyLinkTopology(
            config: config,
            interfaces: interfaces,
            systemProxy: systemProxy
        )
        let proxyHandoffLabel: String = {
            if config.routingMode == .externalProxy {
                let proto = localHealth.socksReachable ? "SOCKS5h" : (localHealth.httpOnlyDetected ? "HTTP CONNECT" : "SOCKS5")
                return "\(proto) · \(config.normalizedHost):\(config.effectiveSocksPort)"
            }
            if !interfaces.activeTunnelInterfaces.isEmpty {
                return "TUN / VPN (\(interfaces.activeTunnelInterfaces.joined(separator: ", ")))"
            }
            if let systemProxy {
                let port = systemProxy.socksPort ?? systemProxy.httpPort ?? systemProxy.httpsPort ?? 0
                return "System Proxy · \(systemProxy.host):\(port)"
            }
            return "Direct / LAN Gateway"
        }()

        var hops: [RouteHopSnapshot] = []

        // Hop 1: Local macOS Network Interface & Active TUN Detection
        let nicSummary = interfaces.physicalInterfaces.isEmpty
            ? "No active physical NIC"
            : interfaces.physicalInterfaces.joined(separator: ", ")
        let tunSummary = interfaces.activeTunnelInterfaces.isEmpty
            ? "No active utun/VPN interface"
            : "TUN/VPN: \(interfaces.activeTunnelInterfaces.joined(separator: ", "))"
        hops.append(
            RouteHopSnapshot(
                id: "hop.local.nic",
                index: 1,
                role: "NIC",
                title: nicSummary,
                subtitle: tunSummary,
                latencyMs: nil,
                severity: interfaces.physicalInterfaces.isEmpty && interfaces.activeTunnelInterfaces.isEmpty ? .critical : .healthy
            )
        )

        // Hop 2: Local Proxy Handoff / TUN Entry
        let handoffHealthy = (config.routingMode == .direct) || localHealth.isHealthy
        let handoffSub: String = {
            if config.routingMode == .externalProxy {
                return handoffHealthy
                    ? "ATYP=0x03 Remote DNS · \(config.portMode.rawValue)"
                    : Self.formatLocalProxyFailureReason(config: config, localHealth: localHealth)
            }
            return topology == .transparentTUNOrVPN
                ? "Transparent OS-level TUN routing"
                : (topology == .systemProxyTransparent ? "macOS System Proxy active" : "Direct physical uplink")
        }()
        hops.append(
            RouteHopSnapshot(
                id: "hop.proxy.entry",
                index: 2,
                role: "PROXY",
                title: proxyHandoffLabel,
                subtitle: handoffSub,
                latencyMs: config.routingMode == .externalProxy ? localHealth.latencyMs : nil,
                severity: handoffHealthy ? .healthy : (localHealth.httpOnlyDetected ? .warning : .critical)
            )
        )

        // Hop 3: VPN / Proxy Egress Server (ASN + City + Masked IP)
        if let egress {
            let country = egress.identity.countryCode ?? "—"
            let org = egress.identity.organization ?? "Unknown ASN"
            let city = egress.identity.city ?? ""
            let isBlocked = egress.identity.countryCode.map { NetworkDiagnosticsService.hardBlockedRegionCodes.contains($0) } ?? false
            let isRestricted = !isBlocked && (egress.identity.countryCode.map { NetworkDiagnosticsService.restrictedRegionCodes.contains($0) } ?? false)
            let severity: ProxySentinelSeverity = isBlocked ? .critical : (isRestricted ? .warning : .healthy)
            hops.append(
                RouteHopSnapshot(
                    id: "hop.vpn.egress",
                    index: 3,
                    role: "EXIT",
                    title: "\(country) · \(egress.identity.maskedIP)",
                    subtitle: city.isEmpty ? org : "\(city) · \(org)",
                    latencyMs: egress.identity.latencyMs,
                    severity: severity
                )
            )
        } else {
            hops.append(
                RouteHopSnapshot(
                    id: "hop.vpn.egress",
                    index: 3,
                    role: "EXIT",
                    title: "Unresolved",
                    subtitle: handoffHealthy ? "Egress lookup timed out or blocked" : "Blocked by local proxy failure",
                    latencyMs: nil,
                    severity: .critical
                )
            )
        }

        // Hop 4: Upstream Edge POP (Cloudflare Colo + TLS + HTTP + WARP)
        if let cfTrace {
            let colo = cfTrace.colo ?? "—"
            var protoParts: [String] = []
            if let tls = cfTrace.tlsVersion { protoParts.append(tls) }
            if let http = cfTrace.httpProtocol { protoParts.append(http) }
            if let warp = cfTrace.warp, warp != "off" { protoParts.append("WARP:\(warp)") }
            hops.append(
                RouteHopSnapshot(
                    id: "hop.edge.pop",
                    index: 4,
                    role: "EDGE",
                    title: "Edge POP · \(colo)",
                    subtitle: protoParts.isEmpty ? "Cloudflare Anycast Edge" : protoParts.joined(separator: " · "),
                    latencyMs: cfLatencyMs,
                    severity: .healthy
                )
            )
        } else {
            hops.append(
                RouteHopSnapshot(
                    id: "hop.edge.pop",
                    index: 4,
                    role: "EDGE",
                    title: "Edge POP · —",
                    subtitle: handoffHealthy ? "Cloudflare trace unreachable" : "Skipped (proxy offline)",
                    latencyMs: nil,
                    severity: .neutral
                )
            )
        }

        return ProxyRoutePathSnapshot(
            topology: topology,
            physicalInterfaces: interfaces.physicalInterfaces,
            activeTunnelInterfaces: interfaces.activeTunnelInterfaces,
            proxyHandoffLabel: proxyHandoffLabel,
            localHandoffLatencyMs: config.routingMode == .externalProxy ? localHealth.latencyMs : nil,
            egressCountryCode: egress?.identity.countryCode ?? cfTrace?.countryCode,
            egressCity: egress?.identity.city,
            egressASNOrg: egress?.identity.organization,
            egressMaskedIP: egress?.identity.maskedIP ?? cfTrace.map { NetworkDiagnosticsService.maskEgressIP($0.ip) },
            edgeColoCode: cfTrace?.colo,
            tlsVersion: cfTrace?.tlsVersion,
            httpProtocol: cfTrace?.httpProtocol,
            warpStatus: cfTrace?.warp,
            edgeLatencyMs: cfLatencyMs,
            hops: hops,
            checkedAt: Date()
        )
    }

    // MARK: - Instance-Scoped 60s Egress Short Cache

    private struct EgressConfigFingerprint: Hashable, Sendable {
        let routingMode: ProxyRoutingMode
        let portMode: ProxyPortMode
        let normalizedHost: String
        let socksPort: Int
        let httpPort: Int
        let httpsPort: Int

        init(_ config: ProxyConfig) {
            self.routingMode = config.routingMode
            self.portMode = config.portMode
            self.normalizedHost = config.normalizedHost
            self.socksPort = config.effectiveSocksPort
            self.httpPort = config.effectiveHttpPort
            self.httpsPort = config.effectiveHttpsPort
        }
    }

    private final class EgressShortCache: Sendable {
        struct CachedValue: Sendable {
            let egress: ProxyEgressProbeOutput?
            let cfTrace: (CloudflareTraceRich, Int)?
        }

        private struct Entry: Sendable {
            let fingerprint: EgressConfigFingerprint
            let value: CachedValue
            let fetchedAt: ContinuousClock.Instant
        }

        private let ttl: Duration
        private let state = OSAllocatedUnfairLock<Entry?>(initialState: nil)

        init(ttl: Duration = .seconds(60)) {
            self.ttl = ttl
        }

        func cachedValue(
            for config: ProxyConfig,
            now: ContinuousClock.Instant = .now
        ) -> CachedValue? {
            let fingerprint = EgressConfigFingerprint(config)
            return state.withLock { entry in
                guard let entry, entry.fingerprint == fingerprint else {
                    return nil
                }
                if entry.fetchedAt.duration(to: now) <= ttl {
                    return entry.value
                }
                return nil
            }
        }

        func store(
            egress: ProxyEgressProbeOutput?,
            cfTrace: (CloudflareTraceRich, Int)?,
            for config: ProxyConfig,
            now: ContinuousClock.Instant = .now
        ) {
            let fingerprint = EgressConfigFingerprint(config)
            state.withLock {
                $0 = Entry(
                    fingerprint: fingerprint,
                    value: CachedValue(egress: egress, cfTrace: cfTrace),
                    fetchedAt: now
                )
            }
        }
    }

    // MARK: - Ordered Hop Update Emitter & Streaming Hop Collector

    private actor OrderedHopUpdateEmitter {
        private var latestVersion: UInt64 = 0
        private let onUpdate: @Sendable (RouteTraceStreamUpdate) async -> Void

        init(onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void) {
            self.onUpdate = onUpdate
        }

        func emit(version: UInt64, report: RouteTraceReport) async {
            guard version > latestVersion, !Task.isCancelled else { return }
            latestVersion = version
            await onUpdate(.hopUpdated(report))
        }
    }

    private actor StreamingHopCollector {
        private let targetKind: RouteTraceTargetKind
        private let targetDisplay: String
        private let isRestrictedRegion: Bool
        private let knownEgress: ProxyEgressProbeOutput?
        private let knownEgressCanonicalIP: String?
        private let knownColo: String?

        private var resolvedIP: String?
        private var hops: [TracerouteHop] = []
        private var lastNonSilentRttMs: Double?
        private var reportVersion: UInt64 = 0
        private var isFinalized: Bool = false

        init(
            targetKind: RouteTraceTargetKind,
            targetDisplay: String,
            isRestrictedRegion: Bool,
            knownEgress: ProxyEgressProbeOutput?,
            knownColo: String?
        ) {
            self.targetKind = targetKind
            self.targetDisplay = targetDisplay
            self.isRestrictedRegion = isRestrictedRegion
            self.knownEgress = knownEgress
            self.knownEgressCanonicalIP = knownEgress.flatMap {
                OfflineCarrierClassifier.canonicalizeIPLiteral($0.rawIPForMemoryOnly)?.canonicalString
                    ?? $0.rawIPForMemoryOnly.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            self.knownColo = knownColo
        }

        func setResolvedIP(_ ip: String) {
            resolvedIP = ip
        }

        func ingestHop(_ rawHop: TracerouteRawHop) -> (version: UInt64, report: RouteTraceReport, publicIPToEnrich: String?) {
            let deltaRttMs: Double? = {
                guard let current = rawHop.rttMs else { return nil }
                defer { lastNonSilentRttMs = current }
                guard let prev = lastNonSilentRttMs else { return current }
                return max(0.0, current - prev)
            }()

            let isBottleneck = (deltaRttMs ?? 0) >= ProxySentinelProbeService.bottleneckDeltaRttThresholdMs
                || (!rawHop.isSilent && rawHop.lossPercent >= 50)

            var asn: String?
            var org: String?
            var location: String?
            var countryCode: String?
            var latitude: Double?
            var longitude: Double?
            var carrierTag: String?
            var publicIPToEnrich: String?

            if !rawHop.isSilent && !rawHop.isPrivateOrReserved, let rawIP = rawHop.ip {
                let canonicalIP = OfflineCarrierClassifier.canonicalizeIPLiteral(rawIP)?.canonicalString
                    ?? rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
                let offline = OfflineCarrierClassifier.classify(ip: canonicalIP)
                asn = offline?.asn
                org = offline?.organization
                carrierTag = offline?.carrierTag
                location = offline?.location
                countryCode = offline?.countryCode
                latitude = offline?.latitude
                longitude = offline?.longitude

                if let knownEgress, let knownEgressCanonicalIP, canonicalIP == knownEgressCanonicalIP {
                    let egressID = knownEgress.identity
                    if let egressOrg = egressID.organization, !egressOrg.isEmpty {
                        org = egressOrg
                        if let refined = OfflineCarrierClassifier.classify(ip: canonicalIP, asn: asn, org: egressOrg) {
                            asn = asn ?? refined.asn
                            carrierTag = refined.carrierTag
                        }
                    }
                    if let egressCountry = egressID.countryCode, !egressCountry.isEmpty {
                        countryCode = egressCountry
                    }
                    if let egressCity = egressID.city, !egressCity.isEmpty {
                        location = egressCountryCodeFormatted(city: egressCity, countryCode: countryCode)
                    }
                    if latitude == nil || longitude == nil {
                        let query = egressID.city ?? knownColo ?? location ?? ""
                        if !query.isEmpty, let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: query) {
                            latitude = pop.latitude
                            longitude = pop.longitude
                            location = location ?? pop.location
                            countryCode = countryCode ?? pop.countryCode
                        }
                    }
                } else if (latitude == nil || longitude == nil), let loc = location, !loc.isEmpty {
                    if let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: loc) {
                        latitude = pop.latitude
                        longitude = pop.longitude
                        countryCode = countryCode ?? pop.countryCode
                    }
                }

                publicIPToEnrich = canonicalIP
            }

            let hop = TracerouteHop(
                hop: rawHop.hop,
                ip: rawHop.ip,
                rttMs: rawHop.rttMs,
                deltaRttMs: deltaRttMs,
                lossPercent: rawHop.lossPercent,
                asn: asn,
                org: org,
                location: location,
                countryCode: countryCode,
                latitude: latitude,
                longitude: longitude,
                carrierTag: carrierTag,
                rdns: nil,
                isDetour: false,
                isSilent: rawHop.isSilent,
                isPrivateOrFakeIP: rawHop.isPrivateOrReserved,
                isBottleneck: isBottleneck
            )

            if let idx = hops.firstIndex(where: { $0.hop == hop.hop }) {
                hops[idx] = hop
            } else {
                hops.append(hop)
            }

            let evaluated = OfflineCarrierClassifier.evaluateDetourVerdict(
                hops: hops,
                earlyStoppedReason: nil,
                isRestrictedRegion: isRestrictedRegion
            )
            hops = evaluated.hops
            reportVersion &+= 1
            let report = RouteTraceReport(
                targetKind: targetKind,
                targetDisplay: targetDisplay,
                resolvedIP: resolvedIP,
                hops: evaluated.hops,
                verdict: evaluated.verdict,
                earlyStoppedReason: nil,
                isPartial: true
            )
            return (reportVersion, report, publicIPToEnrich)
        }

        func applyEnrichment(
            hopNumber: Int,
            ip: String,
            enrichment: GeoIPEnrichmentResult
        ) -> (version: UInt64, report: RouteTraceReport)? {
            guard !isFinalized else { return nil }
            guard let idx = hops.firstIndex(where: {
                guard $0.hop == hopNumber, let hopIP = $0.ip else { return false }
                let canonicalHopIP = OfflineCarrierClassifier.canonicalizeIPLiteral(hopIP)?.canonicalString
                    ?? hopIP.trimmingCharacters(in: .whitespacesAndNewlines)
                return canonicalHopIP == ip
            }) else {
                return nil
            }

            let existing = hops[idx]
            let mergedLocation = enrichment.location ?? existing.location
            let mergedCountry = enrichment.countryCode ?? existing.countryCode
            var mergedLat = enrichment.latitude ?? existing.latitude
            var mergedLon = enrichment.longitude ?? existing.longitude

            if (mergedLat == nil || mergedLon == nil), let locQuery = mergedLocation, !locQuery.isEmpty {
                if let pop = OfflineCarrierClassifier.lookupPOPCoordinate(coloOrCity: locQuery) {
                    mergedLat = pop.latitude
                    mergedLon = pop.longitude
                }
            }

            let updatedHop = TracerouteHop(
                hop: existing.hop,
                ip: existing.ip,
                rttMs: existing.rttMs,
                deltaRttMs: existing.deltaRttMs,
                lossPercent: existing.lossPercent,
                asn: enrichment.asn ?? existing.asn,
                org: enrichment.org ?? existing.org,
                location: mergedLocation,
                countryCode: mergedCountry,
                latitude: mergedLat,
                longitude: mergedLon,
                carrierTag: enrichment.carrierTag ?? existing.carrierTag,
                rdns: enrichment.rdns ?? existing.rdns,
                isDetour: existing.isDetour,
                isSilent: existing.isSilent,
                isPrivateOrFakeIP: existing.isPrivateOrFakeIP || enrichment.isPrivateOrFakeIP,
                isBottleneck: existing.isBottleneck
            )
            hops[idx] = updatedHop

            let evaluated = OfflineCarrierClassifier.evaluateDetourVerdict(
                hops: hops,
                earlyStoppedReason: nil,
                isRestrictedRegion: isRestrictedRegion
            )
            hops = evaluated.hops
            reportVersion &+= 1
            let report = RouteTraceReport(
                targetKind: targetKind,
                targetDisplay: targetDisplay,
                resolvedIP: resolvedIP,
                hops: evaluated.hops,
                verdict: evaluated.verdict,
                earlyStoppedReason: nil,
                isPartial: true
            )
            return (reportVersion, report)
        }

        private func egressCountryCodeFormatted(city: String, countryCode: String?) -> String {
            guard let countryCode, !countryCode.isEmpty else { return city }
            if city.localizedCaseInsensitiveContains(countryCode) {
                return city
            }
            return "\(city), \(countryCode)"
        }

        func didReachTarget() -> Bool {
            guard let resolvedIP else { return false }
            return hops.last(where: { !$0.isSilent })?.ip == resolvedIP
        }

        func finalizeReport(earlyStoppedReason: RouteTraceEarlyStopReason?) -> RouteTraceReport {
            isFinalized = true
            let evaluated = OfflineCarrierClassifier.evaluateDetourVerdict(
                hops: hops,
                earlyStoppedReason: earlyStoppedReason,
                isRestrictedRegion: isRestrictedRegion
            )
            let isPartial: Bool = switch earlyStoppedReason {
            case .consecutiveSilentHops, .timeBudgetExceeded:
                true
            case .fakeIPHop, .targetReached, .cancelled, .none:
                false
            }
            return RouteTraceReport(
                targetKind: targetKind,
                targetDisplay: targetDisplay,
                resolvedIP: resolvedIP,
                hops: evaluated.hops,
                verdict: evaluated.verdict,
                earlyStoppedReason: earlyStoppedReason,
                isPartial: isPartial
            )
        }
    }

    // MARK: - Pure Semantic Classifiers, Parsers & POSIX Interface Inspector

    public static func classifyLinkTopology(
        config: ProxyConfig,
        interfaces: LocalNetworkInterfacesSnapshot,
        systemProxy: SystemProxySnapshot?
    ) -> ProxyLinkTopologyKind {
        if config.routingMode == .externalProxy {
            let host = config.normalizedHost.lowercased()
            if host == "127.0.0.1" || host == "localhost" || host == "::1" {
                return .localLoopbackProxy
            }
            return .remoteProxyServer
        }
        if !interfaces.activeTunnelInterfaces.isEmpty {
            return .transparentTUNOrVPN
        }
        if systemProxy != nil {
            return .systemProxyTransparent
        }
        return .directPhysicalNetwork
    }

    public static func classifyResponse(
        expectation: ProbeResponseExpectation,
        statusCode: Int,
        latencyMs: Int
    ) -> ProbeTargetStatus {
        if statusCode == 403 || statusCode == 451 {
            return .restricted
        }
        switch expectation {
        case .status204OrOK:
            guard statusCode == 204 || (200...399).contains(statusCode) else {
                return .unreachable
            }
        case .apiReachable:
            guard (200...399).contains(statusCode)
                || statusCode == 400
                || statusCode == 401
                || statusCode == 404
                || statusCode == 405
                || statusCode == 429
            else {
                return .unreachable
            }
        case .websiteReachable:
            guard (200...399).contains(statusCode)
                || statusCode == 401
                || statusCode == 404
                || statusCode == 405
            else {
                return .unreachable
            }
        }
        return latencyMs >= highLatencyThresholdMs ? .highLatency : .ok
    }

    public static func parseCloudflareTraceRich(_ text: String) -> CloudflareTraceRich? {
        var ip: String?
        var loc: String?
        var colo: String?
        var tls: String?
        var http: String?
        var warp: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq]
            let val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !val.isEmpty else { continue }
            switch key {
            case "ip": ip = val
            case "loc":
                let upper = val.uppercased()
                if upper.count == 2 && upper != "XX" { loc = upper }
            case "colo": colo = val.uppercased()
            case "tls": tls = val
            case "http": http = val
            case "warp": warp = val
            default: break
            }
        }
        guard let ip, !ip.isEmpty else { return nil }
        return CloudflareTraceRich(
            ip: ip,
            countryCode: loc,
            colo: colo,
            tlsVersion: tls,
            httpProtocol: http,
            warp: warp
        )
    }

    public struct RichIPInfo: Sendable, Equatable {
        public let ip: String
        public let countryCode: String?
        public let city: String?
        public let organization: String?
        public let timezoneID: String?
    }

    private struct RichIPInfoDTO: Decodable {
        let ip: String?
        let country: String?
        let city: String?
        let org: String?
        let timezone: String?
    }

    public static func parseRichIPInfoJSON(_ data: Data) -> RichIPInfo? {
        guard let dto = try? JSONDecoder().decode(RichIPInfoDTO.self, from: data),
              let rawIP = dto.ip?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawIP.isEmpty
        else {
            return nil
        }
        let country: String? = dto.country.flatMap { raw in
            let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard upper.count == 2, upper != "XX",
                  upper.unicodeScalars.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else {
                return nil
            }
            return upper
        }
        let city = dto.city?.trimmingCharacters(in: .whitespacesAndNewlines)
        let org = dto.org?.trimmingCharacters(in: .whitespacesAndNewlines)
        let tz = dto.timezone?.trimmingCharacters(in: .whitespacesAndNewlines)
        return RichIPInfo(
            ip: rawIP,
            countryCode: country,
            city: (city?.isEmpty == false) ? city : nil,
            organization: (org?.isEmpty == false) ? org : nil,
            timezoneID: (tz?.isEmpty == false) ? tz : nil
        )
    }

    private struct IPifyDTO: Decodable {
        let ip: String?
    }

    public static func parseIPifyJSON(_ data: Data) -> String? {
        guard let dto = try? JSONDecoder().decode(IPifyDTO.self, from: data),
              let ip = dto.ip?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ip.isEmpty
        else {
            return nil
        }
        return ip
    }

    /// Pure local 0ms inspection via POSIX `getifaddrs` enumerating active physical NICs (`en*`),
    /// active TUN/VPN virtual interfaces (`utun*`/`ipsec*`/`ppp*` carrying an IPv4 or global IPv6),
    /// and global unicast IPv6 exposure. Emits ZERO outbound packets and invokes ZERO subprocesses.
    public static func inspectLocalInterfaces() -> LocalNetworkInterfacesSnapshot {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return LocalNetworkInterfacesSnapshot(physicalInterfaces: [], activeTunnelInterfaces: [], hasGlobalIPv6: false)
        }
        defer { freeifaddrs(first) }

        var physical = Set<String>()
        var tunnels = Set<String>()
        var hasGlobalIPv6 = false

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUpRunning = (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUpRunning, !isLoopback, let namePtr = current.pointee.ifa_name, let addr = current.pointee.ifa_addr {
                let name = String(cString: namePtr)
                let family = addr.pointee.sa_family

                if family == UInt8(AF_INET) {
                    if name.hasPrefix("en") {
                        physical.insert(name)
                    } else if name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp") {
                        tunnels.insert(name)
                    }
                } else if family == UInt8(AF_INET6) {
                    let isGlobal = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 -> Bool in
                        let firstByte = sin6.pointee.sin6_addr.__u6_addr.__u6_addr8.0
                        return (firstByte & 0xE0) == 0x20
                    }
                    if isGlobal {
                        hasGlobalIPv6 = true
                        if name.hasPrefix("en") {
                            physical.insert(name)
                        } else if name.hasPrefix("utun") || name.hasPrefix("ipsec") {
                            tunnels.insert(name)
                        }
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }

        return LocalNetworkInterfacesSnapshot(
            physicalInterfaces: physical.sorted(),
            activeTunnelInterfaces: tunnels.sorted(),
            hasGlobalIPv6: hasGlobalIPv6
        )
    }

    // MARK: - Route, Error & Policy Helpers

    private func resolveRoute(config: ProxyConfig, localHealth: ProxyHealthReport) -> HTTPProxyRoute? {
        if config.routingMode == .direct {
            return .systemProxy
        }
        if localHealth.socksReachable {
            return .appProxy(config, transport: .socks5)
        }
        if localHealth.httpOnlyDetected && localHealth.httpReachable {
            return .appProxy(config, transport: .httpConnect)
        }
        return nil
    }

    private static func formatLocalProxyFailureReason(config: ProxyConfig, localHealth: ProxyHealthReport) -> String {
        if localHealth.httpOnlyDetected {
            return "HTTP-only port :\(config.effectiveSocksPort)"
        }
        if localHealth.authRequired {
            return "SOCKS5 auth required"
        }
        return "Proxy :\(config.effectiveSocksPort) refused"
    }

    private static func conciseErrorSummary(_ error: any Error) -> String {
        if let httpErr = error as? HTTPClientError {
            switch httpErr {
            case .invalidProxyConfiguration(let detail): return detail
            case .insecureURL: return "Non-HTTPS URL"
            case .responseTooLarge: return "Response too large"
            case .invalidHTTPResponse: return "Invalid HTTP reply"
            case .networkFailed(let detail):
                let lower = detail.lowercased()
                if lower.contains("timed out") { return "Timed out" }
                if lower.contains("connection refused") { return "Connection refused" }
                if lower.contains("tls") { return "TLS handshake failed" }
                if lower.contains("socks5") { return detail }
                return String(detail.prefix(48))
            }
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut: return "Timed out"
            case .cannotConnectToHost: return "Connection refused"
            case .notConnectedToInternet: return "No internet"
            case .secureConnectionFailed: return "TLS handshake failed"
            case .cannotFindHost: return "DNS lookup failed"
            default: return "URLError \(urlErr.errorCode)"
            }
        }
        return String(error.localizedDescription.prefix(48))
    }

    private func evaluateLocalPolicy(config: ProxyConfig, localHealth: ProxyHealthReport) -> ProxyPolicyCheckSnapshot {
        guard let params = try? DirectOriginalEngine.buildLaunchParameters(config: config) else {
            let total = config.routingMode == .direct ? 2 : 4
            return ProxyPolicyCheckSnapshot(passedCount: 0, totalCount: total, issues: ["Invalid proxy configuration"])
        }

        if config.routingMode == .direct {
            var passed = 0
            var issues: [String] = []

            if config.blockUDP
                && params.arguments.contains("--disable-quic")
                && params.arguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
            {
                passed += 1
            } else {
                issues.append("QUIC/WebRTC UDP leak block disabled")
            }

            let hasNoProxyOverride = params.environment.isEmpty
                && !params.arguments.contains(where: { $0.hasPrefix("--proxy-server=") })
            if hasNoProxyOverride {
                passed += 1
            } else {
                issues.append("Transparent channel isolation incomplete")
            }

            return ProxyPolicyCheckSnapshot(passedCount: passed, totalCount: 2, issues: issues)
        }

        var passed = 0
        var issues: [String] = []

        let matcher = NoProxyMatcher(raw: config.noProxy)
        let allProxy = params.environment["ALL_PROXY"] ?? ""
        let expectedResolverValue = DirectOriginalEngine.buildHostResolverRules(
            proxyHost: config.normalizedHost,
            matcher: matcher
        )
        let expectedResolverArg = "--host-resolver-rules=\(expectedResolverValue)"
        let matchingResolverArgs = params.arguments.filter { $0.hasPrefix("--host-resolver-rules=") }
        let resolverRuleValid = matchingResolverArgs.count == 1
            && matchingResolverArgs[0] == expectedResolverArg
            && DirectOriginalEngine.isValidHostResolverRules(expectedResolverValue, proxyHost: config.normalizedHost)
        if allProxy.hasPrefix("socks5h://") && resolverRuleValid && localHealth.socksReachable {
            passed += 1
        } else {
            issues.append("SOCKS5h remote DNS isolation incomplete")
        }

        if config.blockUDP
            && params.arguments.contains("--disable-quic")
            && params.arguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        {
            passed += 1
        } else {
            issues.append("QUIC/WebRTC UDP leak block disabled")
        }

        let criticalHosts = ["googleapis.com", "gstatic.com", "google.com", "antigravity.google", "api.openai.com", "api.anthropic.com"]
        let leakedHosts = criticalHosts.filter { matcher.matches(host: $0) }
        if DirectOriginalEngine.firstProtectedNoProxyViolation(matcher: matcher) == nil && leakedHosts.isEmpty {
            passed += 1
        } else {
            issues.append("NO_PROXY bypasses protected domains")
        }

        let nodeOK = config.supportsHTTPProxy
            ? (params.environment["NODE_USE_ENV_PROXY"] == "1")
            : (params.environment["NODE_USE_ENV_PROXY"] == nil && params.environment["HTTP_PROXY"] == nil)
        if nodeOK {
            passed += 1
        } else {
            issues.append("HTTP/Node proxy env mismatch")
        }

        return ProxyPolicyCheckSnapshot(passedCount: passed, totalCount: 4, issues: issues)
    }

    private static func makeProbeRequest(url: URL, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("Himalaya-Sentinel", forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = start.duration(to: ContinuousClock.now)
        let secMs = max(0, elapsed.components.seconds) * 1_000
        let subMs = max(0, elapsed.components.attoseconds) / 1_000_000_000_000_000
        return max(1, Int(secMs + subMs))
    }
}
