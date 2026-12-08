import Foundation
import os
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

@Suite("Proxy Sentinel Formal Invariants, Counterexample Proofs, Route Tracing & Customizable Catalog", .serialized)
struct ProxySentinelTests {

    // MARK: - 1. Invariant I1 Proof: Header-Only TTFB Transport Eliminates responseTooLarge on Large Pages

    @Test("Invariant I1: Socks5hHTTPSClient.parseHTTPResponseHead & ProxySentinelProbeService never fail on >64KB HTML bodies")
    func invariantI1HeaderOnlyNeverFailsOnLargeBody() async throws {
        // Simulate a 64 KB HTML page like https://antigravity.google/ or https://github.com/
        let rawHead = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 65536\r\n\r\n<html>..."
        let parsed = try #require(try Socks5hHTTPSClient.parseHTTPResponseHead(from: Data(rawHead.utf8)))
        #expect(parsed.statusCode == 200)
        #expect(parsed.contentLength == 65_536)

        // Verify ProxySentinelProbeService routes target connectivity probes strictly via headerTransport (NOT fetchBytesLimited)
        let headerCallCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let bodyCallCount = OSAllocatedUnfairLock<Int>(initialState: 0)

        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 1, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { _, _, _, _, _ in
                bodyCallCount.withLock { $0 += 1 }
                throw HTTPClientError.responseTooLarge(limit: 4096)
            },
            headerTransport: { _, _, _, _ in
                headerCallCount.withLock { $0 += 1 }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let target = ProbeTarget(
            id: "test.largepage",
            name: "Antigravity",
            urlString: "https://antigravity.google/",
            category: .ai,
            expectation: .websiteReachable
        )
        let sample = try await service.probeSingleTarget(target, config: cfg)
        #expect(sample.status == .ok, "Header-only TTFB probe must succeed even when full-body transport would throw responseTooLarge")
        #expect(sample.httpStatusCode == 200)
        #expect(sample.detail == "HTTP 200")
        #expect(headerCallCount.withLock { $0 } == 1)
        #expect(bodyCallCount.withLock { $0 } == 0)
    }

    // MARK: - 2. Invariant I2 Proof: Concurrent Independent Single-Target Re-Probes Never Cancel Each Other

    @Test("Invariant I2: Re-probing target B while target A is in-flight never cancels or drops target A")
    @MainActor
    func invariantI2PerTargetNonInterference() async throws {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-i2-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 1, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            headerTransport: { req, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "www.googleapis.com" {
                    try await Task.sleep(for: .milliseconds(90))
                    return HTTPByteResponse(statusCode: 204, etag: nil, data: Data())
                }
                try await Task.sleep(for: .milliseconds(25))
                return HTTPByteResponse(statusCode: 401, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: service,
            enableIO: false,
            autoStartTasks: false
        )

        // Start slow target A (Google) then immediately start fast target B (GPT)
        vm.reprobeSingleTarget("builtin.google")
        vm.reprobeSingleTarget("builtin.gpt")

        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !vm.inFlightTargetIDs.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        let googleSample = vm.persisted.latestSample(for: "builtin.google")
        let gptSample = vm.persisted.latestSample(for: "builtin.gpt")
        #expect(
            googleSample?.status == .ok || googleSample?.status == .highLatency,
            "Target A must NOT be cancelled or dropped when target B is re-probed concurrently (got \(String(describing: googleSample?.status)))"
        )
        #expect(googleSample?.httpStatusCode == 204)
        #expect(gptSample?.status == .ok || gptSample?.status == .highLatency)
        #expect(gptSample?.httpStatusCode == 401)
    }

    // MARK: - 3. Invariant I5 Proof: Customizable Categorized Target Catalog & Safe Selection Fallback

    @Test("Invariant I5: Custom target validation, category filtering, toggle, delete, and selectedTargetID safe fallback")
    @MainActor
    func invariantI5DynamicTargetCatalog() {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-i5-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false
        )

        // Reject insecure HTTP or invalid URLs
        #expect(!vm.addCustomTarget(name: "Bad", urlString: "http://example.com", category: .custom))
        #expect(!vm.addCustomTarget(name: "Bad2", urlString: "not a url", category: .custom))

        // Add valid custom HTTPS target
        #expect(vm.addCustomTarget(name: "My VPN Check", urlString: "https://status.example.com/health", category: .custom))
        let added = vm.allTargets.first(where: { $0.name == "My VPN Check" })
        #expect(added != nil)
        #expect(vm.selectedTargetID == added?.id)

        // Filter to `.custom` shows only the custom target
        vm.selectedCategory = .custom
        #expect(vm.visibleEnabledTargets.count == 1)
        #expect(vm.selectedTarget?.id == added?.id)

        // Deleting currently selected target safely clears selection without crashing
        if let id = added?.id {
            vm.deleteCustomTarget(id: id)
        }
        #expect(vm.visibleEnabledTargets.isEmpty)
        #expect(vm.selectedTarget == nil)

        // Switching filter back to `.ai` immediately restores valid selection
        vm.selectedCategory = .ai
        #expect(vm.selectedTarget != nil)
        #expect(vm.selectedTarget?.category == .ai)
    }

    // MARK: - 4. Route Path Topology & Cloudflare Rich Trace Parsing

    @Test("Route path classifier accurately identifies loopback proxy, remote proxy, TUN/VPN, system proxy, and direct NIC")
    func routePathTopologyAndCloudflareRichTrace() throws {
        let cfText = """
        fl=21f104
        h=cloudflare.com
        ip=203.0.113.55
        ts=1765000000.123
        http=http/2
        loc=JP
        tls=TLSv1.3
        colo=NRT
        warp=off
        """
        let cf = try #require(ProxySentinelProbeService.parseCloudflareTraceRich(cfText))
        #expect(cf.ip == "203.0.113.55")
        #expect(cf.countryCode == "JP")
        #expect(cf.colo == "NRT")
        #expect(cf.tlsVersion == "TLSv1.3")
        #expect(cf.httpProtocol == "http/2")
        #expect(cf.warp == "off")

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        let noTun = LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false)
        let withTun = LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: ["utun4"], hasGlobalIPv6: false)

        #expect(ProxySentinelProbeService.classifyLinkTopology(config: cfg, interfaces: noTun, systemProxy: nil) == .localLoopbackProxy)

        cfg.host = "198.51.100.1"
        #expect(ProxySentinelProbeService.classifyLinkTopology(config: cfg, interfaces: noTun, systemProxy: nil) == .remoteProxyServer)

        cfg.routingMode = .direct
        #expect(ProxySentinelProbeService.classifyLinkTopology(config: cfg, interfaces: withTun, systemProxy: nil) == .transparentTUNOrVPN)
        #expect(ProxySentinelProbeService.classifyLinkTopology(config: cfg, interfaces: noTun, systemProxy: nil) == .directPhysicalNetwork)
    }

    // MARK: - 5. Timezone Alignment (Anti-Vacuous-Truth) & Fail-Closed Sweep

    @Test("TimezoneAlignmentReport never treats untested or missing egress timezone as aligned")
    func timezoneAlignmentAntiVacuousTruth() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = Date(timeIntervalSince1970: 1_765_000_000)

        let untested = TimezoneAlignmentReport.evaluate(localTimeZone: shanghai, egressTimezoneID: nil, hasVerifiedEgress: false, at: now)
        #expect(untested.status == .untested)

        let unavailable = TimezoneAlignmentReport.evaluate(localTimeZone: shanghai, egressTimezoneID: nil, hasVerifiedEgress: true, at: now)
        #expect(unavailable.status == .unavailable)

        let aligned = TimezoneAlignmentReport.evaluate(localTimeZone: shanghai, egressTimezoneID: "Asia/Hong_Kong", hasVerifiedEgress: true, at: now)
        #expect(aligned.status == .aligned)

        let mismatched = TimezoneAlignmentReport.evaluate(localTimeZone: shanghai, egressTimezoneID: "America/Los_Angeles", hasVerifiedEgress: true, at: now)
        #expect(mismatched.status.isMismatched)
    }

    @Test("Concurrent sweep fails closed with zero remote calls when local proxy is unreachable and surfaces exact error detail")
    func concurrentSweepFailClosedWithExactDetail() async throws {
        let remoteCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: false, latencyMs: nil, socksReachable: false, httpReachable: false, httpsReachable: false, errorSummary: "Refused")
            },
            httpTransport: { _, _, _, _, _ in
                remoteCalls.withLock { $0 += 1 }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            headerTransport: { _, _, _, _ in
                remoteCalls.withLock { $0 += 1 }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let enabled = ProbeTargetPresets.builtInTargets.filter(\.isEnabled)
        let output = try await service.runConcurrentSweep(
            config: cfg,
            targets: enabled,
            onLocalHealthCompleted: { _ in },
            onTargetCompleted: { _ in },
            onEgressCompleted: { _ in },
            onRouteCompleted: { _ in },
            onPolicyCompleted: { _, _ in }
        )

        #expect(remoteCalls.withLock { $0 } == 0)
        #expect(output.samples.count == enabled.count)
        #expect(output.samples.allSatisfy { $0.status == .unreachable && ($0.detail?.contains("7897") == true) })
        #expect(output.routePath.hops.count == 4)
    }

    @Test("Active dual-path and IPv6 audit detects direct IP leak and direct IPv6 bypass")
    func activeDualPathAndIPv6LeakAudit() async throws {
        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"2001:db8:85a3::1"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.9\nloc=CN\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"198.51.100.9","country":"CN","timezone":"Asia/Shanghai"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: true) },
            systemProxyProvider: { nil }
        )

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let audit = try await service.runActiveLeakAudit(config: cfg, knownProxyEgress: nil)
        if case .leaked(let shared) = audit.dualPathStatus {
            #expect(shared == "198.51.•••.•••")
        } else {
            Issue.record("Expected dual-path leak verdict, got \(audit.dualPathStatus)")
        }
        if case .leaked(let maskedV6) = audit.ipv6Status {
            #expect(maskedV6 == "2001:db8:••••:••••")
        } else {
            Issue.record("Expected IPv6 bypass leak verdict, got \(audit.ipv6Status)")
        }
    }

    @Test("ProxySentinelViewModel persists custom targets & history without ever writing plaintext egress IP to disk")
    @MainActor
    func viewModelPersistencePrivacyAndHydration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sentinel-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppSupportPaths(rootURL: tempDir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let rawPublicIP = "203.0.113.77"
        let mockService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 3, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, _, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "ipinfo.io" {
                    return HTTPByteResponse(
                        statusCode: 200,
                        etag: nil,
                        data: Data(#"{"ip":"203.0.113.77","city":"Los Angeles","country":"US","org":"AS13335","timezone":"America/Los_Angeles"}"#.utf8)
                    )
                }
                return HTTPByteResponse(
                    statusCode: 200,
                    etag: nil,
                    data: Data("ip=203.0.113.77\nloc=US\ncolo=LAX\ntls=TLSv1.3\nhttp=http/2\nwarp=off\n".utf8)
                )
            },
            headerTransport: { req, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                return HTTPByteResponse(statusCode: host == "www.googleapis.com" ? 204 : 200, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: ["utun4"], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: mockService,
            enableIO: true,
            autoStartTasks: false
        )
        vm.runConcurrentSweep(trigger: .manual)

        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.isSweeping && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        await vm.flushPersistence()

        #expect(vm.inMemoryRawEgressIP == rawPublicIP)
        #expect(vm.persisted.lastEgress?.maskedIP == "203.0.•••.•••")
        #expect(vm.persisted.lastRoutePath?.edgeColoCode == "LAX")
        #expect(vm.persisted.samples(for: "builtin.google").count == 1)

        let diskRaw = try String(contentsOf: paths.proxySentinelHistoryURL, encoding: .utf8)
        #expect(!diskRaw.contains(rawPublicIP), "Plaintext egress IP must NEVER be written to disk")
        #expect(diskRaw.contains("203.0.•••.•••"))
        #expect(diskRaw.contains("LAX"))
    }

    // MARK: - 6. IncrementalMetricsEquivalenceTests (1,000-Step Randomized Stream vs Pure Aggregator)

    private struct DeterministicPRNG {
        var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func nextUInt64() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(nextUInt64() % span)
        }
    }

    @Test("IncrementalMetricsEquivalenceTests: 1,000-step random sample stream matches pure ProxySentinelAggregator bit-for-bit across all ranges")
    func incrementalMetricsEquivalence1000Steps() async throws {
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0) ?? .current

        let engine = SentinelMetricsEngine(
            maxSamplesPerTarget: ProxySentinelPersistedState.maxSamplesPerTarget,
            retentionSeconds: ProxySentinelPersistedState.retentionSeconds,
            calendar: utcCal
        )
        let target = ProbeTarget(
            id: "equiv.target",
            name: "Equivalence Endpoint",
            urlString: "https://api.example.com/v1",
            category: .ai,
            expectation: .websiteReachable
        )

        var prng = DeterministicPRNG(seed: 0xA3_2026_1205)
        var referenceSamples: [ProbeTargetSample] = []
        var cursor = Date(timeIntervalSince1970: 1_765_000_000)

        // Single-point cold start check
        let firstSample = ProbeTargetSample(
            targetID: target.id,
            status: .ok,
            latencyMs: 128,
            httpStatusCode: 200,
            detail: "HTTP 200",
            timestamp: cursor
        )
        referenceSamples.append(firstSample)
        let coldSnap = await engine.recordSample(firstSample, target: target, range: .recent, now: cursor)
        let coldRef = ProxySentinelAggregator.metrics(for: target, samples: referenceSamples, range: .recent, now: cursor, calendar: utcCal)
        #expect(coldSnap == coldRef, "Single-point cold-start snapshot must match pure aggregator")
        #expect(coldSnap.sampleCount == 1)
        #expect(coldSnap.coverageSeconds == 0)

        var verifiedComparisons = 1

        // 1,000-step randomized stream with occasional outage bands and varying time gaps
        for step in 1...1_000 {
            let gapSeconds: TimeInterval = switch step % 25 {
            case 0: TimeInterval(prng.nextInt(in: 1_800...7_200)) // multi-hour gap
            case 1...3: TimeInterval(prng.nextInt(in: 120...600))
            default: TimeInterval(prng.nextInt(in: 5...60))
            }
            cursor = cursor.addingTimeInterval(gapSeconds)

            let roll = prng.nextInt(in: 0...99)
            let sample: ProbeTargetSample
            if roll < 12 {
                // Outage band sample (nil latency)
                sample = ProbeTargetSample(
                    targetID: target.id,
                    status: .unreachable,
                    latencyMs: nil,
                    httpStatusCode: nil,
                    detail: "Timeout",
                    timestamp: cursor
                )
            } else if roll < 20 {
                sample = ProbeTargetSample(
                    targetID: target.id,
                    status: .restricted,
                    latencyMs: prng.nextInt(in: 60...400),
                    httpStatusCode: 403,
                    detail: "HTTP 403",
                    timestamp: cursor
                )
            } else {
                sample = ProbeTargetSample(
                    targetID: target.id,
                    status: .ok,
                    latencyMs: prng.nextInt(in: 18...850),
                    httpStatusCode: 200,
                    detail: "HTTP 200",
                    timestamp: cursor
                )
            }

            // Mirror engine retention/cap on referenceSamples
            referenceSamples.append(sample)
            let cutoff = cursor.addingTimeInterval(-ProxySentinelPersistedState.retentionSeconds)
            referenceSamples.removeAll { $0.timestamp < cutoff }
            if referenceSamples.count > ProxySentinelPersistedState.maxSamplesPerTarget {
                referenceSamples.removeFirst(referenceSamples.count - ProxySentinelPersistedState.maxSamplesPerTarget)
            }

            _ = await engine.recordSample(sample, target: target, range: .recent, now: cursor)

            // Periodically assert bit-for-bit equality across ALL 4 time ranges
            if step % 25 == 0 || step == 1_000 {
                for range in ProxyMonitorTimeRange.allCases {
                    let inc = await engine.snapshot(for: target, range: range, now: cursor)
                    let pure = ProxySentinelAggregator.metrics(
                        for: target,
                        samples: referenceSamples,
                        range: range,
                        now: cursor,
                        calendar: utcCal
                    )
                    #expect(inc.p50Ms == pure.p50Ms, "Step \(step) \(range): P50 mismatch")
                    #expect(inc.p95Ms == pure.p95Ms, "Step \(step) \(range): P95 mismatch")
                    #expect(inc.jitterMs == pure.jitterMs, "Step \(step) \(range): jitter mismatch")
                    #expect(inc.uptimePercent == pure.uptimePercent, "Step \(step) \(range): uptime mismatch")
                    #expect(inc.sampleCount == pure.sampleCount, "Step \(step) \(range): sampleCount mismatch")
                    #expect(inc.coverageSeconds == pure.coverageSeconds, "Step \(step) \(range): coverageSeconds mismatch")
                    #expect(inc.chartMaxMs == pure.chartMaxMs, "Step \(step) \(range): chartMaxMs mismatch")
                    #expect(inc.chartPoints == pure.chartPoints, "Step \(step) \(range): chartPoints mismatch")
                    #expect(inc.heatStrip == pure.heatStrip, "Step \(step) \(range): heatStrip mismatch")
                    verifiedComparisons += 1
                }
            }
        }

        #expect(verifiedComparisons >= 160, "Anti-false-green: expected >= 160 full range equivalence checks")
    }

    // MARK: - 7. TracerouteInputAndParserFuzzTests

    private static func ipv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> String {
        "\(a).\(b).\(c).\(d)"
    }

    private struct StubTracerouteRunner: TracerouteProcessRunning {
        let scriptedHops: [TracerouteRawHop]
        let earlyStopReason: TracerouteEarlyStopReason?

        func runTrace(
            target: String,
            maxHops: Int,
            totalTimeout: Duration,
            onEvent: @escaping @Sendable (TracerouteStreamEvent) async -> Void
        ) async throws -> TracerouteExecutionSummary {
            let validated = TracerouteValidatedTarget(
                originalTarget: target,
                canonicalIP: "203.0.113.8",
                family: .ipv4,
                executablePath: "/usr/sbin/traceroute",
                arguments: TracerouteProcessRunner.buildArguments(canonicalIP: "203.0.113.8", maxHops: maxHops)
            )
            await onEvent(.resolved(validated))
            for hop in scriptedHops {
                await onEvent(.hop(hop))
            }
            return TracerouteExecutionSummary(
                target: validated,
                hops: scriptedHops,
                exitCode: 0,
                earlyStoppedReason: earlyStopReason
            )
        }
    }

    @Test("TracerouteInputAndParserFuzzTests: blocks flag injection, special/Fake-IP ranges, parses streaming lines, classifies carriers, and enforces speed-of-light guardrail")
    func tracerouteInputParserCarrierAndPhysicsGuardrail() async throws {
        // 1. Flag injection & invalid syntax blocked
        let maliciousInputs = [
            "",
            "   ",
            "-m 1 203.0.113.8",
            "--help",
            "-I 192.0.2.1",
            "203.0.113.8; id",
            "192.0.2.1\n-m 1",
            "example.com\t--evil",
            "example.com/path",
            "host with spaces"
        ]
        for bad in maliciousInputs {
            do {
                _ = try TracerouteProcessRunner.validateTargetSyntax(bad)
                Issue.record("Expected syntax rejection for malicious input: \(bad.debugDescription)")
            } catch {
                // Expected fail-closed rejection
            }
            #expect(
                OfflineCarrierClassifier.validateTracerouteTargetHost(bad) == nil,
                "OfflineCarrierClassifier must also reject \(bad.debugDescription)"
            )
        }

        // Verify safe argument builder uses ICMP (-I), single probe (-q 1), and always inserts "--" before IP
        let builtArgs = TracerouteProcessRunner.buildArguments(canonicalIP: "203.0.113.8", maxHops: 24)
        #expect(builtArgs.first == "-I")
        #expect(builtArgs.contains("-q"))
        #expect(builtArgs.contains("--"))
        #expect(builtArgs.last == "203.0.113.8")
        #expect(builtArgs[builtArgs.count - 2] == "--")

        // 2. Fail-Closed RFC1918 / CGNAT / Loopback / Fake-IP (198.18/15) blocking
        let fakeIP1 = Self.ipv4(198, 18, 0, 1)
        let fakeIP2 = Self.ipv4(198, 18, 12, 34)
        let fakeIP3 = Self.ipv4(198, 19, 255, 254)
        let fakeIPs = [fakeIP1, fakeIP2, fakeIP3]
        for ip in fakeIPs {
            let info = try #require(TracerouteProcessRunner.classifyIPString(ip))
            #expect(info.special == .fakeIP, "Expected Fake-IP classification for \(ip)")
            #expect(OfflineCarrierClassifier.isFakeIP(ip), "Expected OfflineCarrierClassifier.isFakeIP(\(ip)) == true")
            if case .blocked(scope: .fakeIP) = OfflineCarrierClassifier.evaluateTraceTargetGate(ip) {
                // Expected
            } else {
                Issue.record("Expected .blocked(scope: .fakeIP) gate for \(ip)")
            }
        }

        let privateAndReservedIPs = [
            Self.ipv4(10, 0, 0, 1),
            Self.ipv4(172, 16, 5, 1),
            Self.ipv4(192, 168, 1, 1),
            Self.ipv4(100, 64, 0, 1),
            "127.0.0.1",
            "::1",
            "fc00::1"
        ]
        for ip in privateAndReservedIPs {
            let info = try #require(TracerouteProcessRunner.classifyIPString(ip))
            #expect(info.special == .privateOrReserved, "Expected privateOrReserved classification for \(ip)")
            #expect(!OfflineCarrierClassifier.isPublicRoutableTarget(ip))
        }

        // Public documentation IP passes gate
        if case .allowed(let canonicalIP, _) = OfflineCarrierClassifier.evaluateTraceTargetGate("192.0.2.1") {
            #expect(canonicalIP == "192.0.2.1")
        } else {
            Issue.record("Expected public IP 192.0.2.1 to pass trace target gate")
        }

        // 3. Streaming hop line parser fuzz cases
        #expect(TracerouteProcessRunner.parseHopLine("traceroute to 203.0.113.8 (203.0.113.8), 24 hops max, 52 byte packets") == nil)
        #expect(TracerouteProcessRunner.parseHopLine("   ") == nil)

        let hop1 = try #require(TracerouteProcessRunner.parseHopLine(" 1  \(fakeIP1)  0.412 ms  0.398 ms"))
        #expect(hop1.hop == 1)
        #expect(hop1.ip == fakeIP1)
        #expect(hop1.isFakeIP)
        #expect(hop1.lossPercent == 0)

        let hop2 = try #require(TracerouteProcessRunner.parseHopLine(" 2  198.51.100.1  14.200 ms  *"))
        #expect(hop2.hop == 2)
        #expect(hop2.ip == "198.51.100.1")
        #expect(hop2.lossPercent == 50)
        #expect(!hop2.isSilent)

        let hop3 = try #require(TracerouteProcessRunner.parseHopLine(" 3  * *"))
        #expect(hop3.hop == 3)
        #expect(hop3.ip == nil)
        #expect(hop3.isSilent)
        #expect(hop3.lossPercent == 100)

        let hop4 = try #require(TracerouteProcessRunner.parseHopLine(" 4  203.0.113.33  24.5 ms !H  26.1 ms !N"))
        #expect(hop4.hop == 4)
        #expect(hop4.ip == "203.0.113.33")
        #expect(hop4.lossPercent == 0)

        // 4. Streaming 4 consecutive silent hops early-stop via ProxySentinelProbeService
        let cn2TestIP = Self.ipv4(59, 43, 187, 1)
        let silentStub = StubTracerouteRunner(
            scriptedHops: [
                TracerouteRawHop(hop: 1, ip: cn2TestIP, rttMs: 12.0, lossPercent: 0, isSilent: false, isFakeIP: false, isPrivateOrReserved: false),
                TracerouteRawHop(hop: 2, ip: nil, rttMs: nil, lossPercent: 100, isSilent: true, isFakeIP: false, isPrivateOrReserved: false),
                TracerouteRawHop(hop: 3, ip: nil, rttMs: nil, lossPercent: 100, isSilent: true, isFakeIP: false, isPrivateOrReserved: false),
                TracerouteRawHop(hop: 4, ip: nil, rttMs: nil, lossPercent: 100, isSilent: true, isFakeIP: false, isPrivateOrReserved: false),
                TracerouteRawHop(hop: 5, ip: nil, rttMs: nil, lossPercent: 100, isSilent: true, isFakeIP: false, isPrivateOrReserved: false)
            ],
            earlyStopReason: .consecutiveSilentHops
        )
        let stubService = ProxySentinelProbeService(
            proxyProbe: { _, _ in ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true) },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil },
            tracerouteRunner: silentStub,
            geoEnricher: GeoIPASNEnricher(remoteFetcher: { _, _ in nil })
        )
        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let streamedUpdates = OSAllocatedUnfairLock<Int>(initialState: 0)
        let traceReport = try await stubService.streamRouteTrace(
            targetKind: .proxyHost("203.0.113.8"),
            config: cfg,
            knownEgress: nil,
            onUpdate: { _ in
                streamedUpdates.withLock { $0 += 1 }
            }
        )
        #expect(streamedUpdates.withLock { $0 } >= 2, "Expected two-phase streaming updates (egressAnchor + hopUpdated)")
        #expect(traceReport.earlyStoppedReason == .consecutiveSilentHops)
        #expect(traceReport.hops.count == 5)
        #expect(traceReport.hops.first?.carrierTag == "CN2 GIA")

        // 5. Offline CIDR/ASN carrier classification
        let cfTestIP = Self.ipv4(104, 16, 1, 1)
        #expect(OfflineCarrierClassifier.classify(ip: cn2TestIP, asn: nil, org: nil)?.carrier == .cn2GIA)
        #expect(OfflineCarrierClassifier.classify(ip: nil, asn: "AS9929", org: nil)?.carrier == .cu9929)
        #expect(OfflineCarrierClassifier.classify(ip: nil, asn: "AS58807", org: nil)?.carrier == .cmin2)
        #expect(OfflineCarrierClassifier.classify(ip: cfTestIP, asn: nil, org: nil)?.carrier == .cloudflare)
        #expect(OfflineCarrierClassifier.classify(ip: nil, asn: "AS2914", org: "NTT")?.carrier == .ntt)

        // 6. Haversine + Fiber Speed-of-Light Physics Guardrail (100 km/ms)
        #expect(OfflineCarrierClassifier.fiberSpeedKmPerMsRTT == 100.0)
        #expect(OfflineCarrierClassifier.violatesSpeedOfLight(distanceKm: 10_000, rttMs: 40))
        #expect(!OfflineCarrierClassifier.violatesSpeedOfLight(distanceKm: 1_800, rttMs: 40))

        // Real detour PEK(22ms) -> LAX(174ms) -> SJC(177ms) -> TYO(289ms) must NOT be falsely suppressed
        let detourHops = [
            TracerouteHop(hop: 1, ip: "192.0.2.1", rttMs: 22, deltaRttMs: 22, asn: "AS4134", countryCode: "CN", latitude: 39.9042, longitude: 116.4074, carrierTag: "163"),
            TracerouteHop(hop: 2, ip: "198.51.100.2", rttMs: 174, deltaRttMs: 152, asn: "AS2914", countryCode: "US", latitude: 34.0522, longitude: -118.2437, carrierTag: "NTT"),
            TracerouteHop(hop: 3, ip: "198.51.100.3", rttMs: 177, deltaRttMs: 3, asn: "AS2914", countryCode: "US", latitude: 37.3382, longitude: -121.8863, carrierTag: "NTT"),
            TracerouteHop(hop: 4, ip: "203.0.113.4", rttMs: 289, deltaRttMs: 112, asn: "AS2914", countryCode: "JP", latitude: 35.6762, longitude: 139.6503, carrierTag: "NTT")
        ]
        let detourEval = OfflineCarrierClassifier.evaluateDetourVerdict(hops: detourHops, earlyStoppedReason: nil, isRestrictedRegion: false)
        #expect(detourEval.verdict.status == .detourDetected)
        #expect(!detourEval.verdict.physicsGuarded)

        // Anycast GeoIP anomaly SHA(6ms) -> US_Anycast(110ms) -> TYO(44ms) must trigger physicsGuarded == true
        let anycastHops = [
            TracerouteHop(hop: 1, ip: "192.0.2.11", rttMs: 6, deltaRttMs: 6, asn: "AS4809", countryCode: "CN", latitude: 31.2304, longitude: 121.4737, carrierTag: "CN2 GIA"),
            TracerouteHop(hop: 2, ip: "198.51.100.12", rttMs: 110, deltaRttMs: 104, asn: "AS13335", countryCode: "US", latitude: 37.7749, longitude: -122.4194, carrierTag: "Cloudflare"),
            TracerouteHop(hop: 3, ip: "203.0.113.13", rttMs: 44, deltaRttMs: 0, asn: "AS2914", countryCode: "JP", latitude: 35.6762, longitude: 139.6503, carrierTag: "NTT")
        ]
        let anycastEval = OfflineCarrierClassifier.evaluateDetourVerdict(hops: anycastHops, earlyStoppedReason: nil, isRestrictedRegion: false)
        #expect(anycastEval.verdict.physicsGuarded)
        #expect(anycastEval.verdict.status == .inconclusive)

        // Optimal direct CN2 GIA SHA(11ms) -> TYO(41ms)
        let directHops = [
            TracerouteHop(hop: 1, ip: "192.0.2.21", rttMs: 11, deltaRttMs: 11, asn: "AS4809", countryCode: "CN", latitude: 31.2304, longitude: 121.4737, carrierTag: "CN2 GIA"),
            TracerouteHop(hop: 2, ip: "203.0.113.22", rttMs: 41, deltaRttMs: 30, asn: "AS4809", countryCode: "JP", latitude: 35.6762, longitude: 139.6503, carrierTag: "CN2 GIA")
        ]
        let directEval = OfflineCarrierClassifier.evaluateDetourVerdict(hops: directHops, earlyStoppedReason: .targetReached, isRestrictedRegion: false)
        #expect(directEval.verdict.status == .directOptimal)
    }

    // MARK: - 8. Counterexample Regression Tests C1–C8

    @Test("C1 Regression: directBaseline == nil in active dual-path audit must return .inconclusive (NEVER .isolated)")
    func regressionC1DirectBaselineMissingIsInconclusive() async throws {
        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    throw URLError(.cannotConnectToHost)
                }
                if case .direct = route {
                    // Direct baseline probe fails / times out
                    throw URLError(.timedOut)
                }
                return HTTPByteResponse(
                    statusCode: 200,
                    etag: nil,
                    data: Data(#"{"ip":"203.0.113.88","country":"US","timezone":"America/Los_Angeles"}"#.utf8)
                )
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let audit = try await service.runActiveLeakAudit(config: cfg, knownProxyEgress: nil)
        if case .inconclusive = audit.dualPathStatus {
            // Expected fail-closed verdict
        } else {
            Issue.record("C1 violated: expected .inconclusive when directBaseline is nil, got \(audit.dualPathStatus)")
        }
        #expect(!audit.dualPathStatus.isVerifiedIsolated)
    }

    @Test("C2 Regression: IPv6 probe timeout/error must keep .localInterfaceExposed or return .inconclusive (NEVER .verifiedClean)")
    func regressionC2IPv6TimeoutNeverVerifiedClean() async throws {
        // Case A: local interface has global IPv6 and probe times out -> must remain .localInterfaceExposed (or .inconclusive), NEVER .verifiedClean
        let exposedService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    throw URLError(.timedOut)
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.9\nloc=CN\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.10","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: true) },
            systemProxyProvider: { nil }
        )

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let exposedAudit = try await exposedService.runActiveLeakAudit(config: cfg, knownProxyEgress: nil)
        #expect(!exposedAudit.ipv6Status.isVerifiedClean, "C2 violated: timed-out IPv6 probe with global IPv6 must NEVER be .verifiedClean")
        let exposedAllowed: Bool = switch exposedAudit.ipv6Status {
        case .localInterfaceExposed, .inconclusive: true
        default: false
        }
        #expect(exposedAllowed, "C2 violated: expected .localInterfaceExposed or .inconclusive, got \(exposedAudit.ipv6Status)")

        // Case B: no global IPv6 interface and probe fails with generic timeout -> NEVER .verifiedClean
        let noV6TimeoutService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    throw URLError(.timedOut)
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.9\nloc=CN\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.10","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )
        let noV6Audit = try await noV6TimeoutService.runActiveLeakAudit(config: cfg, knownProxyEgress: nil)
        #expect(!noV6Audit.ipv6Status.isVerifiedClean, "C2 violated: timed-out IPv6 probe must NEVER be .verifiedClean")
    }

    @Test("C3 Regression: cold start with proxyHealthKnown == false must NEVER emit .healthy even with cached samples")
    func regressionC3ColdStartNeverHealthy() {
        var machine = ProxySentinelAlertMachine()
        let obs = ProxySentinelObservation(
            trigger: .manual,
            proxyHealthKnown: false,
            proxyReachable: true,
            proxyHTTPOnly: false,
            ipv6Leaked: false,
            dualPathLeaked: false,
            egressBlockedRegion: false,
            egressRestrictedRegion: false,
            unreachableServiceCount: 0,
            evaluatedServiceCount: 4,
            totalServiceCount: 4,
            restrictedServiceCount: 0,
            highLatencyServiceCount: 0,
            timezoneMismatch: false,
            alertOnTimezoneMismatch: false
        )
        let snap = machine.transition(.observed(obs))
        #expect(snap.severity != .healthy, "C3 violated: cold start with proxyHealthKnown == false must NEVER emit .healthy")
        #expect(snap.severity == .neutral)
    }

    @Test("C4 Regression: late-arriving samples after cancelSweep must NEVER pollute persisted state or metrics")
    @MainActor
    func regressionC4CancelSweepDropsLateSamples() async throws {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-c4-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let lateCallbackDispatched = OSAllocatedUnfairLock<Bool>(initialState: false)

        struct LateSampleProbeService: ProxySentinelProbing {
            let lateCallbackDispatched: OSAllocatedUnfairLock<Bool>

            func runConcurrentSweep(
                config: ProxyConfig,
                targets: [ProbeTarget],
                onLocalHealthCompleted: @escaping @Sendable (ProxyHealthReport) async -> Void,
                onTargetCompleted: @escaping @Sendable (ProbeTargetSample) async -> Void,
                onEgressCompleted: @escaping @Sendable (ProxyEgressProbeOutput?) async -> Void,
                onRouteCompleted: @escaping @Sendable (ProxyRoutePathSnapshot) async -> Void,
                onPolicyCompleted: @escaping @Sendable (ProxyPolicyCheckSnapshot, IPv6LeakStatus) async -> Void
            ) async throws -> ProxySentinelSweepOutput {
                let health = ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
                await onLocalHealthCompleted(health)
                // Sleep briefly so cancelSweep fires while sweep is in-flight
                try? await Task.sleep(for: .milliseconds(120))
                // Intentionally emit a late sample AFTER cancellation (ignoring cancellation)
                if let first = targets.first {
                    let staleSample = ProbeTargetSample(
                        targetID: first.id,
                        status: .ok,
                        latencyMs: 999,
                        httpStatusCode: 200,
                        detail: "STALE_LATE_SAMPLE"
                    )
                    await onTargetCompleted(staleSample)
                    lateCallbackDispatched.withLock { $0 = true }
                }
                throw CancellationError()
            }

            func probeSingleTarget(_ target: ProbeTarget, config: ProxyConfig) async throws -> ProbeTargetSample {
                ProbeTargetSample(targetID: target.id, status: .ok, latencyMs: 50, httpStatusCode: 200, detail: "HTTP 200")
            }

            func preflightCustomTarget(url: URL, config: ProxyConfig) async throws -> ProbeTargetSample {
                ProbeTargetSample(targetID: "preflight", status: .ok, latencyMs: 50, httpStatusCode: 200, detail: "HTTP 200")
            }

            func inspectRoutePath(config: ProxyConfig) async throws -> (route: ProxyRoutePathSnapshot, egress: ProxyEgressProbeOutput?) {
                (
                    ProxyRoutePathSnapshot(
                        topology: .localLoopbackProxy,
                        physicalInterfaces: ["en0"],
                        activeTunnelInterfaces: [],
                        proxyHandoffLabel: "127.0.0.1:7897",
                        localHandoffLatencyMs: 2,
                        egressCountryCode: "US",
                        egressCity: nil,
                        egressASNOrg: nil,
                        egressMaskedIP: nil,
                        edgeColoCode: "LAX",
                        tlsVersion: nil,
                        httpProtocol: nil,
                        warpStatus: nil,
                        edgeLatencyMs: nil,
                        hops: []
                    ),
                    nil
                )
            }

            func streamRouteTrace(
                targetKind: RouteTraceTargetKind,
                config: ProxyConfig,
                knownEgress: ProxyEgressProbeOutput?,
                onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void
            ) async throws -> RouteTraceReport {
                RouteTraceReport(targetKind: targetKind, targetDisplay: "192.0.2.1", hops: [], verdict: RouteDetourVerdict(status: .inconclusive))
            }

            func runActiveLeakAudit(config: ProxyConfig, knownProxyEgress: ProxyEgressProbeOutput?) async throws -> ActiveLeakAuditOutput {
                ActiveLeakAuditOutput(dualPathStatus: .inconclusive("stub"), ipv6Status: .inconclusive("stub"), refreshedEgress: nil, elapsedMs: 1)
            }
        }

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: LateSampleProbeService(lateCallbackDispatched: lateCallbackDispatched),
            enableIO: false,
            autoStartTasks: false
        )

        vm.runConcurrentSweep(trigger: .manual)
        try await Task.sleep(for: .milliseconds(30))
        vm.cancelSweep()

        // Wait for late callback to fire AND any 40ms batch window to flush
        let lateDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !lateCallbackDispatched.withLock({ $0 }) && ContinuousClock.now < lateDeadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(100))

        #expect(lateCallbackDispatched.withLock { $0 }, "Anti-false-green: late sample callback must have actually fired")
        for target in vm.enabledTargets {
            #expect(
                vm.persisted.samples(for: target.id).isEmpty,
                "C4 violated: cancelled sweep late sample polluted persisted history for \(target.id)"
            )
            #expect(
                vm.latestSampleByTargetID[target.id] == nil,
                "C4 violated: cancelled sweep late sample polluted latestSampleByTargetID for \(target.id)"
            )
        }
    }

    @Test("C5 Regression: ingestSentinelHealthReport(_:forConfig:) discards stale report from previous proxy port")
    @MainActor
    func regressionC5DiscardStalePortHealthReport() {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-c5-\(UUID().uuidString)"))
        var initialCfg = ProxyConfig()
        initialCfg.routingMode = .externalProxy
        initialCfg.host = "127.0.0.1"
        initialCfg.portMode = .mixed
        initialCfg.mixedPort = 7897

        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideConfig: initialCfg,
            overrideHealth: nil,
            autoStartTasks: false
        )

        // Mutate current config to a different port (10808)
        var oldPortCfg = initialCfg
        oldPortCfg.mixedPort = 7897
        proxyHub.config.mixedPort = 10808

        let staleReport = ProxyHealthReport(
            isHealthy: true,
            latencyMs: 5,
            socksReachable: true,
            httpReachable: true,
            httpsReachable: true
        )
        proxyHub.ingestSentinelHealthReport(staleReport, forConfig: oldPortCfg)
        #expect(proxyHub.lastHealthReport == nil, "C5 violated: stale health report for port 7897 must be discarded when active port is 10808")

        // Matching config IS accepted
        let currentCfg = proxyHub.config
        proxyHub.ingestSentinelHealthReport(staleReport, forConfig: currentCfg)
        #expect(proxyHub.lastHealthReport == staleReport, "Matching config health report must be accepted")
    }

    @Test("C6 Regression: handleProxyConfigChanged atomically resets stale egress, route, IPv6, dual-path, policy, and drift state")
    @MainActor
    func regressionC6ConfigChangeAtomicReset() {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-c6-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let seeded = ProxySentinelPersistedState(
            lastEgress: ProxyEgressIdentity(
                maskedIP: "203.0.•••.•••",
                countryCode: "US",
                city: "Los Angeles",
                organization: "AS13335",
                timezoneID: "America/Los_Angeles",
                latencyMs: 90
            ),
            lastRoutePath: ProxyRoutePathSnapshot(
                topology: .localLoopbackProxy,
                physicalInterfaces: ["en0"],
                activeTunnelInterfaces: [],
                proxyHandoffLabel: "127.0.0.1:7897",
                localHandoffLatencyMs: 2,
                egressCountryCode: "US",
                egressCity: nil,
                egressASNOrg: nil,
                egressMaskedIP: nil,
                edgeColoCode: "LAX",
                tlsVersion: nil,
                httpProtocol: nil,
                warpStatus: nil,
                edgeLatencyMs: nil,
                hops: []
            ),
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4),
            lastIPv6Status: .verifiedClean,
            lastDualPathStatus: .isolated(proxyCountry: "US", directCountry: "CN"),
            lastDirectMaskedIP: "198.51.•••.•••",
            lastSweepDurationMs: 120,
            lastSweepAt: Date()
        )

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded
        )

        #expect(vm.lastEgress != nil)
        #expect(vm.lastRoutePath != nil)
        #expect(vm.leakTruthState.dualPath.isVerifiedIsolated)
        #expect(vm.leakTruthState.ipv6.isVerifiedClean)

        vm.handleProxyConfigChanged()

        #expect(vm.lastEgress == nil, "C6 violated: lastEgress must be cleared on proxy config change")
        #expect(vm.inMemoryRawEgressIP == nil, "C6 violated: inMemoryRawEgressIP must be cleared")
        #expect(vm.lastRoutePath == nil, "C6 violated: lastRoutePath must be cleared")
        #expect(vm.routeReport == nil, "C6 violated: routeReport must be cleared")
        #expect(vm.lastDriftSummary == nil, "C6 violated: lastDriftSummary must be cleared")
        #expect(vm.leakTruthState.dualPath == .untested, "C6 violated: dualPath must reset to .untested")
        #expect(vm.leakTruthState.ipv6 == .untested, "C6 violated: ipv6 must reset to .untested")
        #expect(vm.persisted.lastDirectMaskedIP == nil, "C6 violated: lastDirectMaskedIP must be cleared")
        #expect(vm.persisted.lastPolicy == nil, "C6 violated: lastPolicy must be cleared")
    }

    @Test("C7 Regression: wakeGraceExpired recalculates state, partial coverage never emits .healthy, and offline&&leak priority matches menu bar")
    func regressionC7WakeGraceCoverageAndOfflineLeakPriority() throws {
        // 1. Wake grace expiry recalculates last observation
        var wakeMachine = ProxySentinelAlertMachine()
        _ = wakeMachine.transition(.systemDidWake)
        let outageObs = ProxySentinelObservation(
            trigger: .scheduled,
            proxyHealthKnown: true,
            proxyReachable: false,
            proxyHTTPOnly: false,
            ipv6Leaked: false,
            dualPathLeaked: false,
            egressBlockedRegion: false,
            egressRestrictedRegion: false,
            unreachableServiceCount: 4,
            evaluatedServiceCount: 4,
            totalServiceCount: 4,
            restrictedServiceCount: 0,
            highLatencyServiceCount: 0,
            timezoneMismatch: false,
            alertOnTimezoneMismatch: false
        )
        let duringGrace = wakeMachine.transition(.observed(outageObs))
        #expect(duringGrace.isWakeGraceActive)
        #expect(duringGrace.severity != .critical, "During wake grace, background transient outage must not escalate to .critical")

        let afterGrace = wakeMachine.transition(.wakeGraceExpired)
        #expect(!afterGrace.isWakeGraceActive)
        #expect(afterGrace.primaryCause == .proxyUnreachable, "C7 violated: wakeGraceExpired must recalculate pending outage")
        #expect(afterGrace.severity == .warning || afterGrace.severity == .critical)

        // 2. Partial target coverage (evaluated < totalEnabled) must NEVER emit .healthy
        var coverageMachine = ProxySentinelAlertMachine()
        let partialObs = ProxySentinelObservation(
            trigger: .manual,
            proxyHealthKnown: true,
            proxyReachable: true,
            proxyHTTPOnly: false,
            ipv6Leaked: false,
            dualPathLeaked: false,
            egressBlockedRegion: false,
            egressRestrictedRegion: false,
            unreachableServiceCount: 0,
            evaluatedServiceCount: 2,
            totalServiceCount: 4,
            restrictedServiceCount: 0,
            highLatencyServiceCount: 0,
            timezoneMismatch: false,
            alertOnTimezoneMismatch: false
        )
        let partialSnap = coverageMachine.transition(.observed(partialObs))
        #expect(partialSnap.severity != .healthy, "C7 violated: partial coverage (2/4) must NEVER emit .healthy")

        // 3. offline && leak priority consistency between alert primaryCause and menuBarShortTag
        var leakOfflineMachine = ProxySentinelAlertMachine()
        let offlineAndLeakObs = ProxySentinelObservation(
            trigger: .manual,
            proxyHealthKnown: true,
            proxyReachable: false,
            proxyHTTPOnly: false,
            ipv6Leaked: true,
            dualPathLeaked: false,
            egressBlockedRegion: false,
            egressRestrictedRegion: false,
            unreachableServiceCount: 4,
            evaluatedServiceCount: 4,
            totalServiceCount: 4,
            restrictedServiceCount: 0,
            highLatencyServiceCount: 0,
            timezoneMismatch: false,
            alertOnTimezoneMismatch: false
        )
        let offlineLeakSnap = leakOfflineMachine.transition(.observed(offlineAndLeakObs))
        #expect(offlineLeakSnap.severity == .critical)
        let cause = try #require(offlineLeakSnap.primaryCause)
        #expect(cause.isLeakCause, "C7 violated: confirmed hard leak must take top priority over outage")
        #expect(offlineLeakSnap.menuBarShortTag == .leak, "C7 violated: leak primaryCause must match .leak menuBarShortTag")
    }

    @Test("C8 Regression: non-cancellation sweep error explicitly records structured event and error state instead of silent drop")
    @MainActor
    func regressionC8NonCancellationErrorRecordedExplicitly() async throws {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-c8-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        enum SyntheticSweepFailure: Error, LocalizedError {
            case brokenTransport
            var errorDescription: String? { "Synthetic transport failure C8" }
        }

        struct FailingProbeService: ProxySentinelProbing {
            func runConcurrentSweep(
                config: ProxyConfig,
                targets: [ProbeTarget],
                onLocalHealthCompleted: @escaping @Sendable (ProxyHealthReport) async -> Void,
                onTargetCompleted: @escaping @Sendable (ProbeTargetSample) async -> Void,
                onEgressCompleted: @escaping @Sendable (ProxyEgressProbeOutput?) async -> Void,
                onRouteCompleted: @escaping @Sendable (ProxyRoutePathSnapshot) async -> Void,
                onPolicyCompleted: @escaping @Sendable (ProxyPolicyCheckSnapshot, IPv6LeakStatus) async -> Void
            ) async throws -> ProxySentinelSweepOutput {
                throw SyntheticSweepFailure.brokenTransport
            }

            func probeSingleTarget(_ target: ProbeTarget, config: ProxyConfig) async throws -> ProbeTargetSample {
                throw SyntheticSweepFailure.brokenTransport
            }

            func preflightCustomTarget(url: URL, config: ProxyConfig) async throws -> ProbeTargetSample {
                throw SyntheticSweepFailure.brokenTransport
            }

            func inspectRoutePath(config: ProxyConfig) async throws -> (route: ProxyRoutePathSnapshot, egress: ProxyEgressProbeOutput?) {
                throw SyntheticSweepFailure.brokenTransport
            }

            func streamRouteTrace(
                targetKind: RouteTraceTargetKind,
                config: ProxyConfig,
                knownEgress: ProxyEgressProbeOutput?,
                onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void
            ) async throws -> RouteTraceReport {
                throw SyntheticSweepFailure.brokenTransport
            }

            func runActiveLeakAudit(config: ProxyConfig, knownProxyEgress: ProxyEgressProbeOutput?) async throws -> ActiveLeakAuditOutput {
                throw SyntheticSweepFailure.brokenTransport
            }
        }

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: FailingProbeService(),
            enableIO: false,
            autoStartTasks: false
        )

        vm.runConcurrentSweep(trigger: .manual)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.isSweeping && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.lastErrorMessage != nil, "C8 violated: non-cancellation sweep error must populate lastErrorMessage")
        let hasSweepFailedEvent = vm.events.contains { event in
            if case .sweepFailed(let reason) = event.kind {
                return !reason.isEmpty
            }
            return false
        }
        #expect(hasSweepFailedEvent, "C8 violated: non-cancellation sweep error must record a .sweepFailed structured event")
    }

    @Test("Leak Audit Failure preserves full untruncated diagnostic reason (>120 chars) and transitions posture fail-closed")
    @MainActor
    func leakAuditFailurePreservesFullDiagnosticReason() async throws {
        let paths = AppSupportPaths(rootURL: FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-leak-err-\(UUID().uuidString)"))
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let fullReason = "SOCKS5h handshake timeout while probing direct IPv6 endpoint api6.ipify.org via 127.0.0.1:7897 — upstream TLS EOF after 4200ms with zero bytes received (diagnostic tail marker: UNTRUNCATED_OK)"
        #expect(fullReason.count > 140)

        enum LongLeakFailure: Error, LocalizedError {
            case detail(String)
            var errorDescription: String? {
                if case .detail(let s) = self { return s }
                return nil
            }
        }

        struct FailingLeakAuditService: ProxySentinelProbing {
            let reason: String
            func runConcurrentSweep(
                config: ProxyConfig,
                targets: [ProbeTarget],
                onLocalHealthCompleted: @escaping @Sendable (ProxyHealthReport) async -> Void,
                onTargetCompleted: @escaping @Sendable (ProbeTargetSample) async -> Void,
                onEgressCompleted: @escaping @Sendable (ProxyEgressProbeOutput?) async -> Void,
                onRouteCompleted: @escaping @Sendable (ProxyRoutePathSnapshot) async -> Void,
                onPolicyCompleted: @escaping @Sendable (ProxyPolicyCheckSnapshot, IPv6LeakStatus) async -> Void
            ) async throws -> ProxySentinelSweepOutput {
                throw LongLeakFailure.detail(reason)
            }
            func probeSingleTarget(_ target: ProbeTarget, config: ProxyConfig) async throws -> ProbeTargetSample {
                throw LongLeakFailure.detail(reason)
            }
            func preflightCustomTarget(url: URL, config: ProxyConfig) async throws -> ProbeTargetSample {
                throw LongLeakFailure.detail(reason)
            }
            func inspectRoutePath(config: ProxyConfig) async throws -> (route: ProxyRoutePathSnapshot, egress: ProxyEgressProbeOutput?) {
                throw LongLeakFailure.detail(reason)
            }
            func streamRouteTrace(
                targetKind: RouteTraceTargetKind,
                config: ProxyConfig,
                knownEgress: ProxyEgressProbeOutput?,
                onUpdate: @escaping @Sendable (RouteTraceStreamUpdate) async -> Void
            ) async throws -> RouteTraceReport {
                throw LongLeakFailure.detail(reason)
            }
            func runActiveLeakAudit(config: ProxyConfig, knownProxyEgress: ProxyEgressProbeOutput?) async throws -> ActiveLeakAuditOutput {
                throw LongLeakFailure.detail(reason)
            }
        }

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: FailingLeakAuditService(reason: fullReason),
            enableIO: false,
            autoStartTasks: false
        )
        defer { vm.shutdown() }

        vm.runActiveLeakAudit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while vm.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(!vm.leakSecuritySnapshot.verdict.isAllGreen)
        #expect(vm.leakSecuritySnapshot.verdict.tone == .amber)
        let recordedReason: String? = vm.events.compactMap { event in
            if case .leakAuditFailed(let r) = event.kind { return r }
            return nil
        }.first
        let actual = try #require(recordedReason, "Leak audit failure must record a .leakAuditFailed event")
        #expect(actual.contains("UNTRUNCATED_OK"), "Diagnostics Sheet event trail must preserve full untruncated error reason (got: \(actual))")
    }

    @Test("Staggered endpoint sweep guarantees non-overlapping probes (maxInFlight == 1), real stagger gap, and instant mid-gap cancellation")
    func staggeredEndpointSweepNonOverlappingAndCancelable() async throws {
        struct Telemetry: Sendable {
            var inFlight: Int = 0
            var maxInFlight: Int = 0
            var starts: [ContinuousClock.Instant] = []
            var endpoints: [String] = []
        }

        let telemetry = OSAllocatedUnfairLock<Telemetry>(initialState: Telemetry())
        let gap: Duration = .milliseconds(35)

        let service = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, _, _, _, _ in
                let host = req.url?.host?.lowercased() ?? "unknown"
                telemetry.withLock {
                    $0.inFlight += 1
                    $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
                    $0.starts.append(.now)
                    $0.endpoints.append(host)
                }
                defer { telemetry.withLock { $0.inFlight -= 1 } }
                try await Task.sleep(for: .milliseconds(10))
                if host == "ipinfo.io" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.10","country":"US"}"#.utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.10\nloc=US\ncolo=SJC\n".utf8))
            },
            headerTransport: { req, _, _, _ in
                let host = req.url?.host?.lowercased() ?? "unknown"
                telemetry.withLock {
                    $0.inFlight += 1
                    $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
                    $0.starts.append(.now)
                    $0.endpoints.append(host)
                }
                defer { telemetry.withLock { $0.inFlight -= 1 } }
                try await Task.sleep(for: .milliseconds(10))
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil },
            endpointStaggerGap: gap
        )

        let targets: [ProbeTarget] = [
            ProbeTarget(id: "t1", name: "Target 1", urlString: "https://one.example.com/", category: .ai, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false),
            ProbeTarget(id: "t2", name: "Target 2", urlString: "https://two.example.com/", category: .general, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false),
            ProbeTarget(id: "t3", name: "Target 3", urlString: "https://three.example.com/", category: .dev, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false)
        ]

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let output = try await service.runConcurrentSweep(
            config: cfg,
            targets: targets,
            onLocalHealthCompleted: { _ in },
            onTargetCompleted: { _ in },
            onEgressCompleted: { _ in },
            onRouteCompleted: { _ in },
            onPolicyCompleted: { _, _ in }
        )

        let snap = telemetry.withLock { $0 }
        #expect(output.samples.count == 3)
        // 3 targets + ipinfo + cloudflare trace = 5 remote calls, strictly serialized
        #expect(snap.endpoints.count == 5, "Anti-false-green: expected 5 staggered remote endpoint probes, got \(snap.endpoints.count)")
        #expect(snap.maxInFlight == 1, "Endpoints must NEVER overlap during staggered sweep (maxInFlight=\(snap.maxInFlight))")

        for idx in 1..<snap.starts.count {
            let delta = snap.starts[idx - 1].duration(to: snap.starts[idx])
            #expect(delta >= .milliseconds(25), "Expected staggered spacing >=25ms between endpoint \(idx - 1) and \(idx), got \(delta)")
        }

        // Liveness: cancel immediately during stagger breather between endpoint 1 and endpoint 2
        let cancelCounter = OSAllocatedUnfairLock<Int>(initialState: 0)
        let cancelService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 1, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { _, _, _, _, _ in
                HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            headerTransport: { _, _, _, _ in
                cancelCounter.withLock { $0 += 1 }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data())
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil },
            endpointStaggerGap: .milliseconds(250)
        )

        let task = Task {
            try await cancelService.runConcurrentSweep(
                config: cfg,
                targets: targets,
                onLocalHealthCompleted: { _ in },
                onTargetCompleted: { _ in },
                onEgressCompleted: { _ in },
                onRouteCompleted: { _ in },
                onPolicyCompleted: { _, _ in }
            )
        }
        try await Task.sleep(for: .milliseconds(45))
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError when cancelled during stagger breather")
        } catch is CancellationError {
            // Expected
        }
        let launched = cancelCounter.withLock { $0 }
        #expect(launched >= 1 && launched < targets.count, "Mid-stagger cancel must stop remaining endpoints (launched=\(launched)/\(targets.count))")
    }

    @Test("ConnectivityWorkspaceSnapshot hides empty filters below 6 targets, omits 0-count chips, and isolates unrelated ViewModel state")
    @MainActor
    func connectivitySnapshotProgressiveDisclosureAndIsolation() {
        let twoTargets: [ProbeTarget] = [
            ProbeTarget(id: "a", name: "Antigravity", urlString: "https://antigravity.google/", category: .ai, expectation: .websiteReachable, isEnabled: true, isBuiltIn: true),
            ProbeTarget(id: "b", name: "Cloudflare", urlString: "https://cloudflare.com/", category: .general, expectation: .websiteReachable, isEnabled: true, isBuiltIn: true)
        ]

        // < 6 targets: category filters hidden, and stale category never hides targets (fail-closed)
        let smallSnap = ConnectivityWorkspaceSnapshot.build(
            enabledTargets: twoTargets,
            metricsByTargetID: [:],
            selectedTargetID: "a",
            selectedCategory: .dev,
            selectedRange: .recent,
            probingTargetIDs: [],
            isSweeping: false,
            activeSweepRunID: 0
        )
        #expect(!smallSnap.showCategoryFilters)
        #expect(smallSnap.categoryChips.isEmpty)
        #expect(smallSnap.rows.count == 2)
        #expect(smallSnap.selectedCategory == .all)

        // >= 6 targets across 2 categories (0 dev): show filters, omit empty dev chip
        let sixTargets: [ProbeTarget] = twoTargets + [
            ProbeTarget(id: "c", name: "OpenAI", urlString: "https://api.openai.com/", category: .ai, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false),
            ProbeTarget(id: "d", name: "Claude", urlString: "https://api.anthropic.com/", category: .ai, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false),
            ProbeTarget(id: "e", name: "Gemini", urlString: "https://generativelanguage.googleapis.com/", category: .ai, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false),
            ProbeTarget(id: "f", name: "Google", urlString: "https://www.google.com/", category: .general, expectation: .websiteReachable, isEnabled: true, isBuiltIn: false)
        ]
        let largeSnap = ConnectivityWorkspaceSnapshot.build(
            enabledTargets: sixTargets,
            metricsByTargetID: [:],
            selectedTargetID: "a",
            selectedCategory: .all,
            selectedRange: .recent,
            probingTargetIDs: [],
            isSweeping: false,
            activeSweepRunID: 0
        )
        #expect(largeSnap.showCategoryFilters)
        #expect(largeSnap.categoryChips.map(\.id) == [.all, .ai, .general])
        #expect(!largeSnap.categoryChips.contains { $0.id == .dev })

        // Unrelated ViewModel mutations must NOT mutate connectivitySnapshot
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-conn-iso-\(UUID().uuidString)", isDirectory: true)
        let paths = AppSupportPaths(rootURL: tempDir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false
        )
        defer { vm.shutdown() }

        let before = vm.connectivitySnapshot
        vm.egressMaskPhase = .revealed
        vm.routeTargetKind = .vpnEgress
        vm.configSheetPhase = .presented
        vm.configSheetPhase = .hidden
        #expect(vm.connectivitySnapshot == before, "Unrelated tab/sheet state must not churn connectivitySnapshot")
    }

    @Test("TUN / Transparent gateway same-exit overseas IP is classified as .gatewayManaged (never false-positive .leaked), while restricted/non-TUN fail closed as .leaked")
    func activeLeakAuditTUNTransparentTakeoverVsRealLeak() async throws {
        // 1. User scenario: .externalProxy + active utun4 + both paths exit at 203.0.113.20 (US) -> .gatewayManaged("US")
        let tunOverseasService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.20\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: ["utun4"], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )

        var extCfg = ProxyConfig()
        extCfg.routingMode = .externalProxy
        extCfg.host = "127.0.0.1"
        extCfg.mixedPort = 7897

        let tunAudit = try await tunOverseasService.runActiveLeakAudit(config: extCfg, knownProxyEgress: nil)
        #expect(tunAudit.dualPathStatus == .gatewayManaged(country: "US"))
        #expect(!tunAudit.dualPathStatus.isLeaked)
        #expect(!tunAudit.dualPathStatus.isVerifiedIsolated)
        #expect(tunAudit.directMaskedIP == "203.0.•••.•••")
        #expect(tunAudit.truthInput?.hasActiveTunnelInterface == true)

        // 2. Direct / bypass-router mode with no local utun + shared overseas exit -> .gatewayManaged("US")
        let bypassRouterService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 1, socksReachable: false, httpReachable: false, httpsReachable: false)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.20\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )
        var directCfg = ProxyConfig()
        directCfg.routingMode = .direct
        let bypassAudit = try await bypassRouterService.runActiveLeakAudit(config: directCfg, knownProxyEgress: nil)
        #expect(bypassAudit.dualPathStatus == .gatewayManaged(country: "US"))

        // 3. Negative control A: active utun4 present, but shared exit is restricted (CN) -> MUST fail closed as .leaked
        let tunRestrictedService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"198.51.100.9"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=198.51.100.9\nloc=CN\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"198.51.100.9","country":"CN","timezone":"Asia/Shanghai"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: ["utun4"], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )
        let tunRestrictedAudit = try await tunRestrictedService.runActiveLeakAudit(config: extCfg, knownProxyEgress: nil)
        #expect(tunRestrictedAudit.dualPathStatus == .leaked(sharedMaskedIP: "198.51.•••.•••"))

        // 4. Negative control B: NO utun interface in .externalProxy mode + shared US IP -> MUST fail closed as .leaked
        let noTUNService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.20\nloc=US\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: [], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )
        let noTUNAudit = try await noTUNService.runActiveLeakAudit(config: extCfg, knownProxyEgress: nil)
        #expect(noTUNAudit.dualPathStatus == .leaked(sharedMaskedIP: "203.0.•••.•••"))

        // 5. Negative control C: active utun4, but GeoIP disagreement where direct reports restricted CN -> MUST fail closed as .leaked
        let tunDisagreeService = ProxySentinelProbeService(
            proxyProbe: { _, _ in
                ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true)
            },
            httpTransport: { req, route, _, _, _ in
                let host = req.url?.host?.lowercased() ?? ""
                if host == "api6.ipify.org" {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20"}"#.utf8))
                }
                if case .direct = route {
                    return HTTPByteResponse(statusCode: 200, etag: nil, data: Data("ip=203.0.113.20\nloc=CN\n".utf8))
                }
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(#"{"ip":"203.0.113.20","country":"US","timezone":"America/Los_Angeles"}"#.utf8))
            },
            interfacesInspector: { LocalNetworkInterfacesSnapshot(physicalInterfaces: ["en0"], activeTunnelInterfaces: ["utun4"], hasGlobalIPv6: false) },
            systemProxyProvider: { nil }
        )
        let tunDisagreeAudit = try await tunDisagreeService.runActiveLeakAudit(config: extCfg, knownProxyEgress: nil)
        #expect(tunDisagreeAudit.dualPathStatus == .leaked(sharedMaskedIP: "203.0.•••.•••"))
    }
}
