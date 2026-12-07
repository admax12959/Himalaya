import Foundation
import os
import Testing
import HimalayaCore
import HimalayaInfra
import HimalayaDesign
@testable import HimalayaFeatures

@Suite("Leak Security Open Sanctuary ViewModel Behavior & Property Tests", .serialized)
struct LeakSecurityUITests {

    // MARK: - Deterministic Probe Stubs

    private enum SyntheticLeakError: Error, LocalizedError {
        case diskWriteFailed(String)
        case auditTransportError(String)

        var errorDescription: String? {
            switch self {
            case .diskWriteFailed(let msg): return msg
            case .auditTransportError(let msg): return msg
            }
        }
    }

    private struct ScriptedLeakProbeService: ProxySentinelProbing {
        let auditHandler: @Sendable (ProxyConfig, ProxyEgressProbeOutput?) async throws -> ActiveLeakAuditOutput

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
            let policy = ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
            await onPolicyCompleted(policy, .passiveNoLocalIPv6)
            return ProxySentinelSweepOutput(
                localHealth: health,
                samples: [],
                egress: nil,
                routePath: ProxyRoutePathSnapshot(
                    topology: .localLoopbackProxy,
                    physicalInterfaces: ["en0"],
                    activeTunnelInterfaces: [],
                    proxyHandoffLabel: "127.0.0.1:7897",
                    localHandoffLatencyMs: 2,
                    egressCountryCode: "US",
                    egressCity: "Los Angeles",
                    egressASNOrg: "AS13335",
                    egressMaskedIP: "203.0.•••.•••",
                    edgeColoCode: "LAX",
                    tlsVersion: "TLSv1.3",
                    httpProtocol: "h2",
                    warpStatus: "off",
                    edgeLatencyMs: 80,
                    hops: []
                ),
                policy: policy,
                passiveIPv6Status: .passiveNoLocalIPv6,
                elapsedMs: 12
            )
        }

        func probeSingleTarget(_ target: ProbeTarget, config: ProxyConfig) async throws -> ProbeTargetSample {
            ProbeTargetSample(targetID: target.id, status: .ok, latencyMs: 42, httpStatusCode: 200, detail: "HTTP 200")
        }

        func preflightCustomTarget(url: URL, config: ProxyConfig) async throws -> ProbeTargetSample {
            ProbeTargetSample(targetID: "preflight", status: .ok, latencyMs: 42, httpStatusCode: 200, detail: "HTTP 200")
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
            try await auditHandler(config, knownProxyEgress)
        }
    }

    private static func makeCleanAuditOutput(rawIP: String = "203.0.113.77") -> ActiveLeakAuditOutput {
        let egressIdentity = ProxyEgressIdentity(
            maskedIP: "203.0.•••.•••",
            countryCode: "US",
            city: "Los Angeles",
            organization: "AS13335",
            timezoneID: "America/Los_Angeles",
            latencyMs: 65
        )
        let truthInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "US",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: false,
            directBaseline: .resolved(maskedIP: "198.51.•••.•••", countryCode: "CN", matchesProxyIP: false),
            directIPv6: .confirmedBlocked
        )
        return ActiveLeakAuditOutput(
            dualPathStatus: .isolated(proxyCountry: "US", directCountry: "CN"),
            ipv6Status: .verifiedClean,
            refreshedEgress: ProxyEgressProbeOutput(identity: egressIdentity, rawIPForMemoryOnly: rawIP),
            directMaskedIP: "198.51.•••.•••",
            truthInput: truthInput,
            elapsedMs: 25
        )
    }

    private static func makeTempPaths(_ label: String) -> AppSupportPaths {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-leak-ui-\(label)-\(UUID().uuidString)", isDirectory: true)
        return AppSupportPaths(rootURL: dir)
    }

    // MARK: - 1. 150ms Perceived Latency Gate (Fast <150ms Never Reveals Spinner; Slow Reveals + Cancels Cleanly)

    @Test("Perceived latency 150ms gate: fast <150ms audit never reveals spinner; slow audit reveals spinner + cancel and settles to idle")
    @MainActor
    func perceivedLatency150msGateAndCancelLiveness() async throws {
        let paths = Self.makeTempPaths("latency-gate")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )

        // Phase A: Fast audit (<revealDelay) must NEVER reveal spinner
        let fastInvocations = OSAllocatedUnfairLock<Int>(initialState: 0)
        let fastService = ScriptedLeakProbeService { _, _ in
            fastInvocations.withLock { $0 += 1 }
            return Self.makeCleanAuditOutput()
        }
        let seededPolicy = ProxySentinelPersistedState(
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
        )
        let fastVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: fastService,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seededPolicy,
            leakAuditRevealDelayMs: 1_500,
            hitstopDurationMs: 2_000
        )

        fastVM.runActiveLeakAudit()
        var sawSpinnerDuringFastAudit = false
        let fastDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while fastVM.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < fastDeadline {
            if fastVM.leakSecuritySnapshot.showAuditSpinner || fastVM.leakSecuritySnapshot.isAuditRevealed {
                sawSpinnerDuringFastAudit = true
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(fastInvocations.withLock { $0 } == 1, "Anti-false-green: fast audit service must actually run")
        #expect(!sawSpinnerDuringFastAudit, "Fast <150ms audit must NEVER reveal spinner or cancel button")
        #expect(!fastVM.leakSecuritySnapshot.isAuditBusy)
        #expect(fastVM.leakSecuritySnapshot.verdict.isAllGreen, "Clean fast audit + 4/4 policy must reach allGreen")
        #expect(fastVM.leakSecuritySnapshot.isAuditConfirmed, "Settled audit must enter non-blocking hitstop confirmation")
        fastVM.shutdown()

        // Phase B: Slow audit (>150ms) reveals spinner + cancel after gate, and cancel settles to .idle
        let slowInvocations = OSAllocatedUnfairLock<Int>(initialState: 0)
        let slowCancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
        let slowService = ScriptedLeakProbeService { _, _ in
            slowInvocations.withLock { $0 += 1 }
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                slowCancelled.withLock { $0 = true }
                throw CancellationError()
            }
            return Self.makeCleanAuditOutput()
        }
        let slowVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: slowService,
            enableIO: false,
            autoStartTasks: false,
            leakAuditRevealDelayMs: 60,
            leakAuditCancelWatchdogMs: 200
        )

        slowVM.runActiveLeakAudit()
        // Immediately on start: busy, but NOT yet revealed
        #expect(slowVM.leakSecuritySnapshot.isAuditing)
        #expect(!slowVM.leakSecuritySnapshot.isAuditRevealed, "Spinner must be hidden before 150ms reveal gate elapses")
        #expect(!slowVM.leakSecuritySnapshot.showAuditSpinner)

        // Wait for reveal gate (60ms) to elapse
        let revealDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !slowVM.leakSecuritySnapshot.isAuditRevealed && ContinuousClock.now < revealDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(slowVM.leakSecuritySnapshot.isAuditRevealed, "Slow audit must reveal spinner + Cancel once gate elapses")
        #expect(slowVM.leakSecuritySnapshot.showAuditSpinner)

        // Cancel -> must transition to .canceling and settle cleanly to .idle
        slowVM.cancelActiveLeakAudit()
        let cancelDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while slowVM.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(slowInvocations.withLock { $0 } == 1)
        #expect(slowCancelled.withLock { $0 }, "Anti-false-green: underlying audit task must observe cancellation")
        #expect(!slowVM.leakSecuritySnapshot.isAuditBusy, "Cancelled audit must settle cleanly to .idle")
        #expect(!slowVM.leakSecuritySnapshot.showAuditSpinner, "Settled cancel must hide spinner")
        #expect(!slowVM.leakSecuritySnapshot.isAuditRevealed)
        slowVM.shutdown()
    }

    // MARK: - 2. Stale Generation Drop + C6 Config-Change Clears Leak Snapshot AND Auto-Masks Plaintext IP

    @Test("C6 config change atomically clears leak snapshot + revealed plaintext IP and drops late stale-generation audit completion")
    @MainActor
    func c6ConfigChangeAutoMasksIPAndDropsStaleAuditCompletion() async throws {
        let paths = Self.makeTempPaths("c6-stale-drop")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )

        let lateAuditReturned = OSAllocatedUnfairLock<Bool>(initialState: false)
        let runCounter = OSAllocatedUnfairLock<Int>(initialState: 0)

        let service = ScriptedLeakProbeService { _, _ in
            let idx = runCounter.withLock { count -> Int in
                count += 1
                return count
            }
            if idx == 1 {
                // First fast run seeds verified egress + inMemoryRawEgressIP
                return Self.makeCleanAuditOutput(rawIP: "203.0.113.77")
            }
            // Second run deliberately ignores cancellation to simulate a stale late callback
            try? await Task.sleep(for: .milliseconds(90))
            lateAuditReturned.withLock { $0 = true }
            return Self.makeCleanAuditOutput(rawIP: "198.51.100.44")
        }

        let seeded = ProxySentinelPersistedState(
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
        )
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: service,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            leakAuditRevealDelayMs: 40
        )
        defer { vm.shutdown() }

        // Run 1: populate verified leak posture and raw IP, then reveal plaintext IP
        vm.runActiveLeakAudit()
        let run1Deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < run1Deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.inMemoryRawEgressIP == "203.0.113.77")
        #expect(vm.leakSecuritySnapshot.verdict.isAllGreen)

        vm.toggleEgressIPMask()
        #expect(vm.egressMaskPhase.isRevealed)
        #expect(vm.leakSecuritySnapshot.isEgressIPRevealed)
        #expect(vm.leakSecuritySnapshot.displayEgressIPText == "203.0.113.77")

        // Run 2: start slow audit, then immediately switch proxy config (C6)
        vm.runActiveLeakAudit()
        try await Task.sleep(for: .milliseconds(15))
        vm.handleProxyConfigChanged()

        // Immediate C6 assertions: BOTH leak snapshot AND revealed plaintext IP are atomically cleared
        #expect(vm.leakTruthState == .initial, "C6 must atomically clear leak snapshot")
        #expect(!vm.egressMaskPhase.isRevealed, "C6 must auto-mask revealed plaintext IP")
        #expect(!vm.leakSecuritySnapshot.isEgressIPRevealed)
        #expect(vm.inMemoryRawEgressIP == nil, "C6 must purge in-memory plaintext IP")
        #expect(vm.leakSecuritySnapshot.displayEgressIPText == "—")
        #expect(!vm.leakSecuritySnapshot.verdict.isAllGreen)
        #expect(vm.leakSecuritySnapshot.verdict.tone != .green)

        // Wait until the uncooperative stale Run 2 actually returns (anti-false-green!)
        let lateDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !lateAuditReturned.withLock({ $0 }) && ContinuousClock.now < lateDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))

        #expect(lateAuditReturned.withLock { $0 }, "Anti-false-green: late stale audit callback must have executed")
        #expect(vm.leakTruthState == .initial, "Stale generation audit completion MUST be dropped after C6 config change")
        #expect(vm.inMemoryRawEgressIP == nil, "Stale generation audit MUST NOT repopulate plaintext IP")
        #expect(!vm.leakSecuritySnapshot.verdict.isAllGreen)
    }

    // MARK: - 3. Optimistic toggleTimezoneAlert Immediate Flip + Real Disk-Failure Rollback + Rapid Double-Tap Race

    @Test("Optimistic toggleTimezoneAlert flips immediately, rolls back on real write failure, and resists stale failure on rapid double-tap")
    @MainActor
    func optimisticTimezoneToggleRollbackAndDoubleTapLinearizability() async throws {
        let paths = Self.makeTempPaths("tz-optimistic")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        // Case A: Single toggle with real async disk failure -> immediate optimistic flip, then rollback to false
        let failCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let failingVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            timezoneAlertPersister: { _ in
                failCalls.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(30))
                throw SyntheticLeakError.diskWriteFailed("ENOSPC simulated write failure")
            }
        )
        defer { failingVM.shutdown() }

        #expect(!failingVM.alertOnTimezoneMismatch)
        failingVM.toggleTimezoneAlert(true)

        // Immediate optimistic UI update (zero wait)
        #expect(failingVM.alertOnTimezoneMismatch == true)
        #expect(failingVM.leakSecuritySnapshot.alertOnTimezoneMismatch == true)
        if case .saving(let rev) = failingVM.leakSecuritySnapshot.timezoneSyncStatus {
            #expect(rev == 1)
        } else {
            Issue.record("Expected .saving(revision: 1), got \(failingVM.leakSecuritySnapshot.timezoneSyncStatus)")
        }

        // Wait for async failure rollback
        let rollbackDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while failingVM.alertOnTimezoneMismatch && ContinuousClock.now < rollbackDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(failCalls.withLock { $0 } == 1, "Anti-false-green: persister must be invoked once")
        #expect(failingVM.alertOnTimezoneMismatch == false, "Failed persist must roll back displayed toggle to persisted truth")
        #expect(failingVM.leakSecuritySnapshot.alertOnTimezoneMismatch == false)
        if case .rolledBack(let reason) = failingVM.leakSecuritySnapshot.timezoneSyncStatus {
            #expect(reason.contains("ENOSPC"))
        } else {
            Issue.record("Expected .rolledBack status after persist failure, got \(failingVM.leakSecuritySnapshot.timezoneSyncStatus)")
        }

        // Case B: Rapid double-tap out-of-order race:
        // Tap 1 (true, rev 1) sleeps 90ms and FAILS; Tap 2 (false, rev 2) succeeds at 15ms; Tap 3 (true, rev 3) succeeds at 25ms.
        // When Tap 1 fails late at 90ms, it MUST NOT roll back Tap 3!
        let callIndex = OSAllocatedUnfairLock<Int>(initialState: 0)
        let staleFailureCompleted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let raceVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            timezoneAlertPersister: { _ in
                let idx = callIndex.withLock { c -> Int in
                    c += 1
                    return c
                }
                if idx == 1 {
                    try await Task.sleep(for: .milliseconds(90))
                    staleFailureCompleted.withLock { $0 = true }
                    throw SyntheticLeakError.diskWriteFailed("stale rev 1 failure")
                }
                try await Task.sleep(for: .milliseconds(15))
            }
        )
        defer { raceVM.shutdown() }

        raceVM.toggleTimezoneAlert(true)  // rev 1 (slow fail)
        raceVM.toggleTimezoneAlert(false) // rev 2 (fast ok)
        raceVM.toggleTimezoneAlert(true)  // rev 3 (fast ok)

        #expect(raceVM.alertOnTimezoneMismatch == true)

        let raceDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !staleFailureCompleted.withLock({ $0 }) && ContinuousClock.now < raceDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))

        #expect(callIndex.withLock { $0 } == 3, "Anti-false-green: all 3 async writes must execute")
        #expect(staleFailureCompleted.withLock { $0 }, "Anti-false-green: stale rev 1 failure must have fired after rev 3 succeeded")
        #expect(raceVM.alertOnTimezoneMismatch == true, "Stale rev 1 failure MUST NEVER roll back newer rev 3 toggle")
        #expect(raceVM.leakSecuritySnapshot.alertOnTimezoneMismatch == true)
        #expect(raceVM.leakSecuritySnapshot.timezoneSyncStatus == .saved(revision: 3))

        // Case C: Real isolated disk persistence & rehydration via AtomicFileStore
        let diskTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-tz-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: diskTempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: diskTempDir) }

        let diskPaths = AppSupportPaths(rootURL: diskTempDir)
        let diskVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: diskPaths,
            enableIO: true,
            autoStartTasks: false
        )
        diskVM.toggleTimezoneAlert(true)
        let diskDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while diskVM.leakSecuritySnapshot.timezoneSyncStatus != .saved(revision: 1) && ContinuousClock.now < diskDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        await diskVM.flushPersistence()
        diskVM.shutdown()

        let reloadedVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: diskPaths,
            enableIO: true,
            autoStartTasks: false
        )
        defer { reloadedVM.shutdown() }
        #expect(reloadedVM.alertOnTimezoneMismatch == true, "Persisted timezone alert toggle must rehydrate from disk")
    }

    // MARK: - 4. Pessimistic 2-Step clearHistory + Real metricsEngine Commit + Failure Recovery

    @Test("Pessimistic 2-step clearHistory: arming preserves events & metricsEngine, auto-disarms cleanly, confirm commits real clear, and failure recovers without deadlock")
    @MainActor
    func pessimisticTwoStepClearHistoryAndMetricsEngineCommit() async throws {
        let paths = Self.makeTempPaths("pessimistic-clear")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let engine = SentinelMetricsEngine()
        let sampleTarget = try #require(ProbeTargetPresets.builtInTargets.first)
        let now = Date()
        let seededSample = ProbeTargetSample(
            targetID: sampleTarget.id,
            status: .ok,
            latencyMs: 88,
            httpStatusCode: 200,
            detail: "HTTP 200",
            timestamp: now
        )
        _ = await engine.recordSample(seededSample, target: sampleTarget, range: .recent, now: now)
        let preClearMetrics = await engine.snapshot(for: sampleTarget, range: .recent, now: now)
        #expect(preClearMetrics.sampleCount == 1, "Anti-false-green: metricsEngine must start with 1 real sample")

        var seeded = ProxySentinelPersistedState(
            events: [
                ProxySentinelEvent(kind: .activeLeakAuditPassed),
                ProxySentinelEvent(kind: .leakAuditFailed(reason: "Full untruncated error detail line for sheet inspection"))
            ]
        )
        seeded.appendSample(seededSample, now: now)

        let commitCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            metricsEngine: engine,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            clearHistoryPersister: {
                commitCalls.withLock { $0 += 1 }
                try await Task.sleep(for: .milliseconds(20))
            },
            clearHistoryArmTimeoutMs: 70
        )
        defer { vm.shutdown() }

        #expect(vm.events.count == 2)
        #expect(vm.leakSecuritySnapshot.clearHistoryPhase == .idle)

        // Step 1: Arming must NOT delete events or clear metricsEngine
        vm.armClearHistory()
        #expect(vm.leakSecuritySnapshot.clearHistoryPhase == .armed(generation: 1))
        #expect(vm.events.count == 2, "Pessimistic arm must NOT delete events")
        #expect(commitCalls.withLock { $0 } == 0)
        let duringArmMetrics = await engine.snapshot(for: sampleTarget, range: .recent, now: now)
        #expect(duringArmMetrics.sampleCount == 1, "Pessimistic arm must NOT clear metricsEngine")

        // Step 2: Explicit cancelArm disarms without deleting
        vm.cancelClearHistory()
        #expect(vm.leakSecuritySnapshot.clearHistoryPhase == .idle)
        #expect(vm.events.count == 2)

        // Step 3: Auto-disarm after timeout (70ms) disarms cleanly without deleting
        vm.armClearHistory()
        #expect(vm.leakSecuritySnapshot.clearHistoryPhase == .armed(generation: 2))
        let disarmDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.clearHistoryPhase != .idle && ContinuousClock.now < disarmDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.leakSecuritySnapshot.clearHistoryPhase == .idle, "Armed clear gate must auto-disarm after timeout")
        #expect(vm.events.count == 2, "Auto-disarm must NOT delete events")

        // Step 4: Arm -> Confirm commits real clear to persister AND metricsEngine
        vm.armClearHistory()
        vm.confirmClearHistory()
        let clearDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.clearHistoryPhase != .idle && ContinuousClock.now < clearDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(commitCalls.withLock { $0 } == 1, "Anti-false-green: clearHistoryPersister must execute once on confirm")
        #expect(vm.events.isEmpty, "Confirmed clear must empty events")
        #expect(vm.leakSecuritySnapshot.events.isEmpty)
        let postClearMetrics = await engine.snapshot(for: sampleTarget, range: .recent, now: now)
        #expect(postClearMetrics.sampleCount == 0, "Confirmed clear must commit real clear to SentinelMetricsEngine")

        // Step 5: Failure recovery (pessimistic clear error preserves events and settles back to .idle)
        let failingClearVM = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            clearHistoryPersister: {
                throw SyntheticLeakError.diskWriteFailed("Read-only filesystem")
            }
        )
        defer { failingClearVM.shutdown() }

        failingClearVM.armClearHistory()
        failingClearVM.confirmClearHistory()
        let failClearDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while failingClearVM.leakSecuritySnapshot.clearHistoryPhase != .idle && ContinuousClock.now < failClearDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(failingClearVM.events.count == 2, "Failed pessimistic clear must preserve events")
        #expect(failingClearVM.leakSecuritySnapshot.clearHistoryFailure?.contains("Read-only") == true)
    }

    // MARK: - 5. Hitstop Monotonic Token Isolation & View Snapshot Isolation

    @Test("LeakSecurityViewSnapshot isolates Leak Security from unrelated Connectivity selection changes and enforces monotonic hitstop expiry")
    @MainActor
    func snapshotIsolationAndHitstopTokenExpiry() async throws {
        let paths = Self.makeTempPaths("snapshot-isolation")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let ev = ProxySentinelEvent(kind: .leakAuditFailed(reason: "Detailed TLS handshake error beyond 120 characters for diagnostics copy verification: socket closed unexpectedly at hop 3"))
        let seeded = ProxySentinelPersistedState(
            lastEgress: ProxyEgressIdentity(
                maskedIP: "203.0.•••.•••",
                countryCode: "US",
                city: "Los Angeles",
                organization: "AS13335",
                timezoneID: "America/Los_Angeles",
                latencyMs: 65
            ),
            events: [ev]
        )
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            hitstopDurationMs: 60
        )
        defer { vm.shutdown() }

        let baselineSnapshot = vm.leakSecuritySnapshot
        // Unrelated Connectivity filter/selection mutations must NOT alter leakSecuritySnapshot
        vm.selectedCategory = .ai
        vm.selectedTargetID = vm.visibleEnabledTargets.last?.id
        vm.routeTargetKind = .proxyHost("192.0.2.10")
        #expect(vm.leakSecuritySnapshot == baselineSnapshot, "Unrelated Connectivity/Route mutations must never invalidate LeakSecurityViewSnapshot")

        // Overlapping hitstop: copyIP (token 1) immediately superseded by copyEvent (token 2)
        let l10n = L10n(.en)
        vm.copyEgressIP(l10n: l10n)
        #expect(vm.leakSecuritySnapshot.isCopyIPConfirmed)
        vm.copySentinelEventDetail(ev, text: "full error copy payload", l10n: l10n)
        #expect(vm.leakSecuritySnapshot.isCopyEventConfirmed(ev.id))
        #expect(!vm.leakSecuritySnapshot.isCopyIPConfirmed)

        // Bounded expiry returns hitstop to nil
        let expiryDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.activeHitstop != nil && ContinuousClock.now < expiryDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.leakSecuritySnapshot.activeHitstop == nil, "Hitstop confirmation must auto-expire cleanly")
    }

    // MARK: - 6. Phase 2 Adversarial Regressions (P0-1, P0-2, P0-3, P1-1, P2-2)

    @Test("P0-1 Regression: concurrent target & timezone mutations landing during confirmClearHistory() survive commit while history is cleared")
    @MainActor
    func p01ConcurrentMutationSurvivesConfirmClearHistory() async throws {
        let paths = Self.makeTempPaths("p01-clear-race")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let seeded = ProxySentinelPersistedState(
            events: [
                ProxySentinelEvent(kind: .activeLeakAuditPassed),
                ProxySentinelEvent(kind: .leakAuditFailed(reason: "Old failure to be cleared"))
            ]
        )

        let clearStarted = OSAllocatedUnfairLock<Bool>(initialState: false)
        let clearFinished = OSAllocatedUnfairLock<Bool>(initialState: false)
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            clearHistoryPersister: {
                clearStarted.withLock { $0 = true }
                try await Task.sleep(for: .milliseconds(80))
                clearFinished.withLock { $0 = true }
            }
        )
        defer { vm.shutdown() }

        vm.armClearHistory()
        vm.confirmClearHistory()

        // Wait until clear is genuinely in-flight
        let startDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !clearStarted.withLock({ $0 }) && ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(clearStarted.withLock { $0 }, "Anti-false-green: clear persister must be in-flight before concurrent mutations")

        // Mutate non-history state concurrently while clearHistory is awaiting async disk write
        let added = vm.addCustomTarget(name: "Surviving Target", urlString: "https://survive.example.com/health", category: .custom)
        #expect(added)
        vm.toggleTimezoneAlert(true)

        // Wait for clear to settle
        let finishDeadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.clearHistoryPhase != .idle && ContinuousClock.now < finishDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(clearFinished.withLock { $0 }, "Anti-false-green: clear persister must finish")
        #expect(vm.events.isEmpty, "History events must still be cleared")
        #expect(
            vm.persisted.targets.contains(where: { $0.name == "Surviving Target" }),
            "P0-1 violated: concurrent custom target addition was wiped out by stale snapshot overwrite in confirmClearHistory"
        )
        #expect(
            vm.persisted.alertOnTimezoneMismatch == true && vm.alertOnTimezoneMismatch == true,
            "P0-1 violated: concurrent timezone alert mutation was wiped out by confirmClearHistory"
        )
    }

    @Test("P0-2 Regression: uncommitted or failed optimistic toggleTimezoneAlert never leaks to persistedState, preferencesController, or disk")
    @MainActor
    func p02UncommittedOptimisticToggleNeverLeaksToDisk() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-p02-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let paths = AppSupportPaths(rootURL: tempDir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(paths: paths, enableIO: false, autoStartTasks: false)

        let persistInvoked = OSAllocatedUnfairLock<Bool>(initialState: false)
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            autoStartTasks: false,
            timezoneAlertPersister: { _ in
                persistInvoked.withLock { $0 = true }
                try await Task.sleep(for: .milliseconds(60))
                throw SyntheticLeakError.diskWriteFailed("Simulated EROFS")
            }
        )
        defer { vm.shutdown() }

        let initialMutePref = prefs.muteTimezoneMismatchAlert
        vm.toggleTimezoneAlert(true)

        // While optimistic write is still in-flight (.saving):
        // UI reflects optimistic `true`, BUT persistedState & preferencesController MUST NOT leak uncommitted `true`!
        #expect(vm.alertOnTimezoneMismatch == true)
        #expect(vm.leakSecuritySnapshot.alertOnTimezoneMismatch == true)
        #expect(!vm.persisted.alertOnTimezoneMismatch, "P0-2 violated: uncommitted optimistic toggle leaked into persistedState before persist succeeded")
        #expect(prefs.muteTimezoneMismatchAlert == initialMutePref, "P0-2 violated: uncommitted optimistic toggle mutated preferencesController before persist succeeded")

        // Trigger a concurrent disk flush while optimistic toggle is in-flight
        await vm.flushPersistence()
        if FileManager.default.fileExists(atPath: paths.proxySentinelHistoryURL.path) {
            let onDisk = try AtomicFileStore.readJSON(ProxySentinelPersistedState.self, from: paths.proxySentinelHistoryURL)
            #expect(!onDisk.alertOnTimezoneMismatch, "P0-2 violated: concurrent flush wrote uncommitted optimistic toggle to disk")
        }

        // Wait for async failure rollback
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.alertOnTimezoneMismatch && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(persistInvoked.withLock { $0 }, "Anti-false-green: failing persister must have executed")
        #expect(!vm.alertOnTimezoneMismatch)
        #expect(!vm.persisted.alertOnTimezoneMismatch)
        #expect(prefs.muteTimezoneMismatchAlert == initialMutePref)
    }

    @Test("P0-3 Regression: successful runActiveLeakAudit recovers Sanctuary from .proxyOffline to .allGreen")
    @MainActor
    func p03ActiveLeakAuditRecoversFromProxyOffline() async throws {
        let paths = Self.makeTempPaths("p03-offline-recovery")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)

        var cfg = ProxyConfig()
        cfg.routingMode = .externalProxy
        cfg.host = "127.0.0.1"
        cfg.mixedPort = 7897

        let offlineHealth = ProxyHealthReport(
            isHealthy: false,
            latencyMs: nil,
            socksReachable: false,
            httpReachable: false,
            httpsReachable: false,
            errorSummary: "Connection refused"
        )
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideConfig: cfg,
            overrideHealth: offlineHealth,
            autoStartTasks: false
        )
        #expect(proxyHub.hasExplicitConfig)
        #expect(proxyHub.probeState.displayReport?.isHealthy == false)

        let seeded = ProxySentinelPersistedState(
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
        )
        let auditCalls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let service = ScriptedLeakProbeService { _, _ in
            auditCalls.withLock { $0 += 1 }
            return Self.makeCleanAuditOutput()
        }

        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: service,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded
        )
        defer { vm.shutdown() }

        // Starts in .proxyOffline
        #expect(vm.leakSecuritySnapshot.verdict.proxyOffline, "Anti-false-green: initial state must be .proxyOffline")
        #expect(vm.leakSecuritySnapshot.verdict.kind == .proxyOffline)

        // Proxy recovers and user runs active leak audit
        vm.runActiveLeakAudit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(auditCalls.withLock { $0 } == 1, "Anti-false-green: audit service must execute")
        #expect(proxyHub.probeState.displayReport?.isHealthy == true, "P0-3 violated: proxyHub health report stayed stale offline after successful leak audit")
        #expect(!vm.leakSecuritySnapshot.verdict.proxyOffline, "P0-3 violated: Sanctuary verdict stayed trapped in .proxyOffline")
        #expect(vm.leakSecuritySnapshot.verdict.kind == .allGreen)
        #expect(vm.leakSecuritySnapshot.verdict.isAllGreen)
    }

    @Test("P1-1 & P2-2 Regression: copyEgressIP and runActiveLeakAudit never mutate legacy confirmBadge; L10n singular & copiedShort clean")
    @MainActor
    func p11NoLegacyConfirmBadgeAndL10nPolish() async throws {
        let paths = Self.makeTempPaths("p11-no-legacy-confirm")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )

        let seeded = ProxySentinelPersistedState(
            lastEgress: ProxyEgressIdentity(
                maskedIP: "203.0.•••.•••",
                countryCode: "US",
                city: "Los Angeles",
                organization: "AS13335",
                timezoneID: "America/Los_Angeles",
                latencyMs: 55
            ),
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
        )
        let service = ScriptedLeakProbeService { _, _ in
            Self.makeCleanAuditOutput()
        }
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: service,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded,
            hitstopDurationMs: 2_000
        )
        defer { vm.shutdown() }

        #expect(vm.confirmBadge == .none)
        vm.copyEgressIP(l10n: L10n(.en))
        #expect(vm.leakSecuritySnapshot.isCopyIPConfirmed, "copyEgressIP must drive LeakHitstopSlotMachine")
        #expect(vm.confirmBadge == .none, "P1-1 violated: copyEgressIP must not mutate legacy confirmBadge")

        vm.runActiveLeakAudit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.leakSecuritySnapshot.isAuditConfirmed, "Settled leak audit must drive LeakHitstopSlotMachine")
        #expect(vm.confirmBadge == .none, "P1-1 violated: runActiveLeakAudit must not mutate legacy confirmBadge")

        // P2-2 L10n checks
        let en = L10n(.en)
        let zh = L10n(.zhHans)
        #expect(en.sentinelWhisperViewRecords(count: 1) == "View 1 record")
        #expect(en.sentinelWhisperViewRecords(count: 2) == "View 2 records")
        #expect(!en.sentinelCopiedShort.hasPrefix("✓"))
        #expect(!zh.sentinelCopiedShort.hasPrefix("✓"))
    }

    @Test("TUN Regression: shared overseas exit under active TUN renders neutral .transparentGatewayManaged (zero red false positive, zero false green)")
    @MainActor
    func tunSharedOverseasExitRendersNeutralGatewayManaged() async throws {
        let paths = Self.makeTempPaths("tun-shared-overseas-exit")
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 2, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )

        let seeded = ProxySentinelPersistedState(
            lastEgress: ProxyEgressIdentity(
                maskedIP: "203.0.•••.•••",
                countryCode: "US",
                city: "Los Angeles",
                organization: "AS13335",
                timezoneID: "America/Los_Angeles",
                latencyMs: 42
            ),
            lastPolicy: ProxyPolicyCheckSnapshot(passedCount: 4, totalCount: 4)
        )
        let tunInput = ActiveLeakAuditTruthInput(
            routingMode: .externalProxy,
            localProxyReachable: true,
            proxyEgressCountryCode: "US",
            proxyEgressResolved: true,
            hasLocalGlobalIPv6: false,
            hasActiveTunnelInterface: true,
            directBaseline: .resolved(maskedIP: "203.0.•••.•••", countryCode: "US", matchesProxyIP: true),
            directIPv6: .confirmedBlocked
        )
        let service = ScriptedLeakProbeService { _, _ in
            ActiveLeakAuditOutput(
                dualPathStatus: .gatewayManaged(country: "US"),
                ipv6Status: .verifiedClean,
                refreshedEgress: ProxyEgressProbeOutput(
                    identity: ProxyEgressIdentity(
                        maskedIP: "203.0.•••.•••",
                        countryCode: "US",
                        city: "Los Angeles",
                        organization: "AS13335",
                        timezoneID: "America/Los_Angeles",
                        latencyMs: 42
                    ),
                    rawIPForMemoryOnly: "203.0.113.20"
                ),
                directMaskedIP: "203.0.•••.•••",
                truthInput: tunInput,
                elapsedMs: 18
            )
        }
        let vm = ProxySentinelViewModel(
            proxyHub: proxyHub,
            preferencesController: prefs,
            paths: paths,
            probeService: service,
            enableIO: false,
            autoStartTasks: false,
            overridePersisted: seeded
        )
        defer { vm.shutdown() }

        vm.runActiveLeakAudit()
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while vm.leakSecuritySnapshot.isAuditBusy && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        let snap = vm.leakSecuritySnapshot
        #expect(snap.leakSnapshot.dualPath == .gatewayManaged(country: "US"))
        #expect(snap.leakSnapshot.directMaskedIP == "203.0.•••.•••")
        #expect(snap.verdict.kind == .transparentGatewayManaged(country: "US"))
        #expect(snap.verdict.tone == .neutral)
        #expect(!snap.verdict.isAllGreen, "Anti-false-green: TUN shared exit must stay neutral, never green")
        #expect(!snap.verdict.autoExpandRows.contains(.dualPath), "Non-fault TUN takeover must not auto-expand as a leak")
        #expect(!vm.alertSnapshot.activeCauses.contains(.dualPathLeak), "TUN takeover must not trigger dualPathLeak alert")

        let zh = L10n(.zhHans)
        let en = L10n(.en)
        #expect(zh.sentinelLeakDualPathReadout(.gatewayManaged(country: "US")) == "TUN 透明接管 · US")
        #expect(en.sentinelLeakDualPathReadout(.gatewayManaged(country: "US")) == "TUN Managed · US")
        #expect(zh.sentinelSanctuaryVerdictTitle(.transparentGatewayManaged(country: "US")) == "TUN / 透明网关接管（US）")
    }
}
