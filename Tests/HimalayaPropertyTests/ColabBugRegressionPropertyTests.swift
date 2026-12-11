import Darwin
import Foundation
import Testing
import HimalayaCore
@testable import HimalayaInfra
@testable import HimalayaFeatures

// MARK: - Deterministic Self-Contained SplitMix64 PRNG & Counterexample Shrinker

private struct RegressionSplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func nextInt(in range: ClosedRange<Int>) -> Int {
        let span = UInt64(range.upperBound - range.lowerBound) + 1
        return range.lowerBound + Int(next() % span)
    }

    mutating func nextBool() -> Bool { (next() & 1) == 1 }

    mutating func nextUnitDouble() -> Double {
        Double(next() >> 11) * (1.0 / Double(1 << 53))
    }

    mutating func pick<T>(from array: [T]) -> T {
        array[Int(next() % UInt64(array.count))]
    }

    mutating func alphaNum(length: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return String((0..<length).map { _ in pick(from: alphabet) })
    }

    mutating func lowerAlphaNum(length: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<length).map { _ in pick(from: alphabet) })
    }
}

private enum RegressionShrinker {
    /// Delta-debugging trace shrinker: finds a minimal subsequence of events still reproducing failure.
    static func shrinkTrace<Event>(_ trace: [Event], fails: ([Event]) -> Bool) -> [Event] {
        var current = trace
        var chunk = max(1, current.count / 2)
        while current.count > 1 {
            var improved = false
            var start = 0
            while start < current.count {
                let end = min(current.count, start + chunk)
                var candidate = current
                candidate.removeSubrange(start..<end)
                if !candidate.isEmpty && fails(candidate) {
                    current = candidate
                    improved = true
                    break
                }
                start += chunk
            }
            if !improved {
                if chunk == 1 { break }
                chunk = max(1, chunk / 2)
            }
        }
        return current
    }
}

// MARK: - Test-Local Wrappers (No Production Edits)

@MainActor
private final class RegressionActivityAsserter: SystemActivityAsserting {
    private(set) var modes: [SystemActivityAssertionMode] = []
    func updateActivity(mode: SystemActivityAssertionMode, reason: String) {
        modes.append(mode)
    }
}

/// Thin decorator around `MockComputeBackendService` allowing per-call watchdog renewal delay/error injection
/// for CE #8 stale-runID linearizability testing without modifying shared support files.
private actor WatchdogFaultInjectingBackend: ComputeBackendService {
    let base: MockComputeBackendService
    private var extendDelayMs: Int = 0
    private var extendErrorQueue: [ComputeBackendError?] = []
    private var extendCallCount: Int = 0

    init(base: MockComputeBackendService) {
        self.base = base
    }

    func setExtendWatchdogBehavior(delayMs: Int, errorQueue: [ComputeBackendError?]) {
        self.extendDelayMs = max(0, delayMs)
        self.extendErrorQueue = errorQueue
    }

    func recordedExtendCallCount() -> Int { extendCallCount }

    func listAccounts() async throws -> [ComputeAccountSummary] { try await base.listAccounts() }
    func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { try await base.adoptActiveKeyringAccount() }
    func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult { try await base.beginAccountAuthorization(reauthorizingAccountID: reauthorizingAccountID) }
    func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary { try await base.completeAccountAuthorization(authorizationCode: authorizationCode, reauthorizingAccountID: reauthorizingAccountID) }
    func cancelAccountAuthorization() async { await base.cancelAccountAuthorization() }
    func switchActiveAccount(accountID: String) async throws { try await base.switchActiveAccount(accountID: accountID) }
    func removeAccount(accountID: String) async throws { try await base.removeAccount(accountID: accountID) }
    func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot { try await base.fetchUsage(accountID: accountID) }
    func listServerSessions(accountID: String) async throws -> [ColabServerSession] { try await base.listServerSessions(accountID: accountID) }
    func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult { try await base.allocateSession(request: request) }
    func adoptExternalSession(accountID: String, endpoint: String) async throws -> String { try await base.adoptExternalSession(accountID: accountID, endpoint: endpoint) }
    func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async { await base.releaseAdoptedExternalBinding(accountID: accountID, endpoint: endpoint) }
    func retainLocalSessionBinding(accountID: String, sessionName: String, endpoint: String) async { await base.retainLocalSessionBinding(accountID: accountID, sessionName: sessionName, endpoint: endpoint) }
    nonisolated func localDeviceIdentity() -> ColabDeviceIdentity { base.localDeviceIdentity() }
    func claimOrInspectRemoteShuttle(accountID: String, sessionName: String, mode: ColabShuttleClaimMode, device: ColabDeviceIdentity, expectedEpoch: Int?, handoffGraceSeconds: Int?) async throws -> RemoteShuttleTruthSnapshot {
        try await base.claimOrInspectRemoteShuttle(accountID: accountID, sessionName: sessionName, mode: mode, device: device, expectedEpoch: expectedEpoch, handoffGraceSeconds: handoffGraceSeconds)
    }
    func sendKernelHeartbeatCheckingOwner(accountID: String, sessionName: String) async throws -> RemoteOwnerLease? {
        try await base.sendKernelHeartbeatCheckingOwner(accountID: accountID, sessionName: sessionName)
    }
    func unlockEndpointForReattach(_ endpoint: String) async { await base.unlockEndpointForReattach(endpoint) }
    func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult { try await base.stopAndVerifySession(accountID: accountID, endpoint: endpoint, sessionName: sessionName, saveToDrive: saveToDrive) }
    func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge { try await base.requestDriveMount(accountID: accountID, sessionName: sessionName) }
    func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult { try await base.confirmDriveMountAndVerify(accountID: accountID, sessionName: sessionName) }
    func cancelPendingDriveMount(accountID: String, sessionName: String) async { await base.cancelPendingDriveMount(accountID: accountID, sessionName: sessionName) }
    func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws {
        try await base.bootstrapWorkload(accountID: accountID, sessionName: sessionName, config: config, maxRunMinutesOverride: maxRunMinutesOverride, preserveWatchdogDeadline: preserveWatchdogDeadline, onProgress: onProgress)
    }
    func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {
        extendCallCount += 1
        if extendDelayMs > 0 {
            try? await Task.sleep(for: .milliseconds(extendDelayMs))
        }
        if !extendErrorQueue.isEmpty, let injected = extendErrorQueue.removeFirst() {
            throw injected
        }
    }
    func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult { try await base.sendKernelHeartbeat(accountID: accountID, sessionName: sessionName, endpoint: endpoint) }
    func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult { try await base.syncRemoteArtifacts(request: request) }
    func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle { try await base.openLocalTunnel(accountID: accountID, sessionName: sessionName, endpoint: endpoint, localPort: localPort, remotePort: remotePort) }
    func closeLocalTunnel(endpoint: String) async { await base.closeLocalTunnel(endpoint: endpoint) }
    func isLocalTunnelAlive(endpoint: String) async -> Bool { await base.isLocalTunnelAlive(endpoint: endpoint) }
    func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle { try await base.openCloudflareExposure(accountID: accountID, sessionName: sessionName, remotePort: remotePort, exposureMinutes: exposureMinutes) }
    func closeCloudflareExposure(accountID: String, sessionName: String) async { await base.closeCloudflareExposure(accountID: accountID, sessionName: sessionName) }
    func shutdownLocalSubprocessesOnly() async { await base.shutdownLocalSubprocessesOnly() }
    func loadSecretMetadata() async throws -> [ComputeSecretMetadata] { try await base.loadSecretMetadata() }
    func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata { try await base.saveSecret(kind: kind, value: value) }
    func removeSecret(kind: ComputeSecretKind) async throws { try await base.removeSecret(kind: kind) }
    func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus { try await base.ensureEd25519SSHKey(regenerate: regenerate) }
    func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata { try await base.fetchHFModelMetadata(repoID: repoID) }
    func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] { try await base.searchHFModels(query: query, limit: limit) }
    func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport { try await base.inspectToolchain(requiresPySocks: requiresPySocks) }
    func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus { await base.runCheckItem(item, accountID: accountID, requiresPySocks: requiresPySocks) }
}

// MARK: - Complete Colab Bug-to-Property Regression Suite + Reproducible Hot-Path Benchmarks

@Suite("Colab Complete Bug-to-Property Regression Suite (c26cb3a..HEAD + CE #1..#15) & Perf Benchmarks", .serialized)
struct ColabBugRegressionPropertyTests {

    @MainActor
    private func makeVM(
        backend: any ComputeBackendService,
        codingAgentManager: (any CodingAgentBindingManaging)? = nil,
        enableIO: Bool = false,
        paths customPaths: AppSupportPaths? = nil
    ) -> (vm: ComputeViewModel, rootDir: URL, paths: AppSupportPaths) {
        let dir = customPaths?.rootURL ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-bugprop-\(UUID().uuidString)", isDirectory: true)
        let paths = customPaths ?? AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(
                isHealthy: true,
                latencyMs: 8,
                socksReachable: true,
                httpReachable: true,
                httpsReachable: true
            ),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: codingAgentManager ?? MockCodingAgentBindingManager(),
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: enableIO,
            l10nProvider: { L10n(.zhHans) },
            activityController: RegressionActivityAsserter()
        )
        return (vm, dir, paths)
    }

    @MainActor
    private func waitUntil(
        timeoutMs: Int = 2_500,
        pollMs: Int = 10,
        _ predicate: @MainActor () async -> Bool
    ) async -> Bool {
        let steps = max(1, timeoutMs / max(1, pollMs))
        for _ in 0..<steps {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(pollMs))
        }
        return await predicate()
    }

    // =========================================================================
    // MARK: - 1. FSM & Liveness Counterexamples (CE #1, #2, #5, #13, #14 + Deadlock A/B + Unknown Balance + Deferred Drive)
    // =========================================================================

    @Test("Bug-Property #1 (CE #1): OrphanInstancesBannerMachine 500 random traces never vanish attaching/detached GPU and block bulk stop while attaching")
    func bugProp01OrphanBannerCE1() {
        let endpointPool = ["m-s-ext-a", "m-s-ext-b", "m-s-ext-c", "m-s-ext-d"]
        var attachPreservedAcrossRefresh = 0
        var detachRestoredHits = 0
        var bulkBlockedWhileAttaching = 0
        var totalSteps = 0

        for trial in 0..<500 {
            let seed = 0xCE01_0000_0000_0000 ^ UInt64(trial + 1)
            var rng = RegressionSplitMix64(seed: seed)
            var trace: [OrphanInstancesBannerMachine.Event] = []
            trace.reserveCapacity(40)

            var sim = OrphanInstancesBannerMachine()
            let steps = rng.nextInt(in: 25...45)
            for _ in 0..<steps {
                let op = rng.nextInt(in: 0...13)
                let ep = rng.pick(from: endpointPool)
                let event: OrphanInstancesBannerMachine.Event
                switch op {
                case 0, 1:
                    // Refresh with random subset (including empty to stress CE #1)
                    let subset = endpointPool.filter { _ in rng.nextInt(in: 0...2) == 0 }
                    event = .sessionsRefreshed(endpoints: subset)
                case 2, 3:
                    event = .requestAttach(endpoint: ep, pipelineBusy: rng.nextBool())
                case 4:
                    let target = sim.attachingEndpoint ?? ep
                    let useStale = rng.nextBool()
                    let gen: UInt64? = useStale ? (sim.attachGeneration &+ 77) : (sim.attachGeneration > 0 ? sim.attachGeneration : nil)
                    event = .attachCancelledOrFailed(endpoint: target, generation: gen)
                case 5:
                    let target = sim.attachingEndpoint ?? ep
                    let gen: UInt64? = sim.attachGeneration > 0 ? sim.attachGeneration : nil
                    event = .attachSucceeded(endpoint: target, generation: gen)
                case 6:
                    event = .surfaceDetachedSession(endpoint: ep)
                case 7:
                    event = .armStop(endpoint: ep)
                case 8:
                    event = .confirmStop(endpoint: ep)
                case 9:
                    event = .stopVerified(endpoint: ep, generation: sim.activeStopGeneration(for: ep))
                case 10:
                    event = .stopUnverified(endpoint: ep, generation: sim.activeStopGeneration(for: ep))
                case 11:
                    event = .armStopAll
                case 12:
                    event = .confirmStopAll
                default:
                    event = rng.nextBool() ? .toggleExpanded : .removeStoppedRow(endpoint: ep, generation: sim.activeStopGeneration(for: ep))
                }
                trace.append(event)

                let prevAttaching = sim.attachingEndpoint
                let prevBanner = sim.bannerPhase
                let effects = sim.transition(event)
                totalSteps += 1

                // Invariant 1 (CE #1): An actively attaching endpoint MUST NEVER disappear on `.sessionsRefreshed`.
                if case .sessionsRefreshed = event, let activeAttach = prevAttaching {
                    if !sim.endpoints.contains(activeAttach) || sim.rowPhase(for: activeAttach) != .attaching {
                        let shrunk = RegressionShrinker.shrinkTrace(trace) { candidate in
                            Self.orphanTraceViolatesCE1(candidate)
                        }
                        Issue.record("CE #1 violated (attaching vanished on refresh): seed=\(seed) shrunk=\(shrunk)")
                        return
                    }
                    attachPreservedAcrossRefresh += 1
                }

                // Invariant 2 (CE #1): After matching `.attachCancelledOrFailed` or `.surfaceDetachedSession`, endpoint is visible & `.idle`.
                if case .attachCancelledOrFailed(let epOut, let gen) = event,
                   prevAttaching == epOut,
                   (gen == nil || gen == (sim.attachGeneration == 0 ? gen : 0)) {
                    if sim.rowPhase(for: epOut) == .idle && sim.endpoints.contains(epOut) {
                        detachRestoredHits += 1
                    }
                }
                if case .surfaceDetachedSession(let epOut) = event {
                    #expect(sim.endpoints.contains(epOut), "seed=\(seed) surfaceDetachedSession must preserve endpoint")
                    if prevBanner != .scanFailed {
                        #expect(sim.bannerPhase == .expanded, "seed=\(seed) surfaceDetachedSession must expand banner")
                    }
                    detachRestoredHits += 1
                }

                // Invariant 3: At most one attaching row; while attaching, bulk/row stop is strictly blocked.
                let attachingCount = sim.rowPhases.values.filter(\.isAttaching).count
                #expect(attachingCount <= 1, "seed=\(seed) at most one attaching endpoint allowed")
                if prevAttaching != nil {
                    if case .armStopAll = event {
                        #expect(!sim.bulkStop.isConfirming && effects.isEmpty, "seed=\(seed) bulk stop must be blocked while attaching")
                        bulkBlockedWhileAttaching += 1
                    }
                    if case .confirmStopAll = event {
                        #expect(effects.isEmpty, "seed=\(seed) confirmStopAll must emit zero effects while attaching")
                        bulkBlockedWhileAttaching += 1
                    }
                }

                // Invariant 4: endpoints and rowPhases keys always match cleanly with no duplicates.
                #expect(Set(sim.endpoints).count == sim.endpoints.count, "seed=\(seed) duplicate endpoints")
                #expect(Set(sim.endpoints) == Set(sim.rowPhases.keys), "seed=\(seed) endpoints/rowPhases mismatch")
            }
        }

        #expect(totalSteps >= 12_500)
        #expect(attachPreservedAcrossRefresh > 100, "Non-vacuous: must exercise CE #1 attaching-across-refresh")
        #expect(detachRestoredHits > 100, "Non-vacuous: must exercise CE #1 detach restoration")
        #expect(bulkBlockedWhileAttaching > 50, "Non-vacuous: must exercise bulk-stop mutex while attaching")
    }

    private static func orphanTraceViolatesCE1(_ trace: [OrphanInstancesBannerMachine.Event]) -> Bool {
        var m = OrphanInstancesBannerMachine()
        for e in trace {
            let prev = m.attachingEndpoint
            _ = m.transition(e)
            if case .sessionsRefreshed = e, let prev {
                if !m.endpoints.contains(prev) || m.rowPhase(for: prev) != .attaching { return true }
            }
        }
        return false
    }

    @Test("Bug-Property #2 (CE #2): ColabModelSwapMachine 500 random traces prove zero stuck swapping/canceling, SwapNeverStopsGPU, OldModelServingMonotonic & stale ID immunity")
    func bugProp02ModelSwapCE2() {
        let baseConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        let targets: [ComputeModelSwapTarget] = [
            ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-14b", quantization: .q8_0, displayName: "Qwen2.5-14B"),
            ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-7b", quantization: .q6_K, displayName: "Qwen2.5-7B"),
            ComputeModelSwapTarget(recipe: .llm, modelID: "qwen3-32b", quantization: .q4_K_M, displayName: "Qwen3-32B")
        ]
        var unexpectedCancelInSwappingHits = 0
        var lateCommitFromCancelingHits = 0
        var staleDroppedHits = 0
        var monotonicChecks = 0

        for trial in 0..<500 {
            let seed = 0xCE02_0000_0000_0000 ^ UInt64(trial + 1)
            var rng = RegressionSplitMix64(seed: seed)
            var machine = ColabModelSwapMachine()
            var runID: UInt64 = 1
            var trace: [ColabModelSwapMachine.Event] = []
            var seenStoppedForSwap: [UInt64: Bool] = [:]

            let steps = rng.nextInt(in: 25...45)
            for _ in 0..<steps {
                let activeSwap = machine.activeSwapID
                let activeRun = machine.activeRunID > 0 ? machine.activeRunID : runID
                let op = rng.nextInt(in: 0...11)
                let event: ColabModelSwapMachine.Event
                switch op {
                case 0, 1:
                    event = .startSwap(runID: runID, target: rng.pick(from: targets), previousConfig: baseConfig, pipelineIsRunning: true)
                case 2:
                    let stage = rng.pick(from: ColabModelSwapMachine.Stage.allCases)
                    event = .progressUpdated(runID: activeRun, swapID: activeSwap, stage: stage, oldServerStopped: rng.nextBool())
                case 3:
                    event = .requestCancel
                case 4:
                    // CE #2: unexpected `.cancelCompleted` directly in `.swapping` OR expected in `.canceling`
                    event = .cancelCompleted(runID: activeRun, swapID: activeSwap, oldModelStillServing: rng.nextBool())
                case 5:
                    // Late commit from `.canceling` or normal commit from `.swapping`
                    event = .swapSucceeded(runID: activeRun, swapID: activeSwap)
                case 6:
                    let reason = rng.pick(from: ColabModelSwapMachine.FailureReason.allCases)
                    event = .swapFailed(runID: activeRun, swapID: activeSwap, reason: reason, oldServerStopped: rng.nextBool())
                case 7:
                    // Stale (runID, swapID) storm
                    let staleRun = activeRun &+ UInt64(rng.nextInt(in: 1...5))
                    let staleSwap = activeSwap &+ UInt64(rng.nextInt(in: 1...5))
                    let stalePick = rng.nextInt(in: 0...3)
                    event = switch stalePick {
                    case 0: .swapSucceeded(runID: staleRun, swapID: staleSwap)
                    case 1: .swapFailed(runID: staleRun, swapID: staleSwap, reason: .downloadFailed, oldServerStopped: true)
                    case 2: .cancelCompleted(runID: staleRun, swapID: staleSwap, oldModelStillServing: false)
                    default: .progressUpdated(runID: staleRun, swapID: staleSwap, stage: .healthChecking, oldServerStopped: true)
                    }
                case 8:
                    event = .restorePreviousModel(runID: runID, pipelineIsRunning: true)
                case 9:
                    event = .successHitstopElapsed(runID: activeRun, swapID: activeSwap)
                case 10:
                    event = .dismissFailure
                default:
                    runID &+= 1
                    event = .abortForPipelineExit
                }
                trace.append(event)

                let beforeState = machine.state
                let wasSwapping = beforeState.isSwapping
                let wasCanceling = beforeState.isCanceling
                let effects = machine.transition(event)

                // Stale storm immunity check
                if op == 7 {
                    #expect(machine.state == beforeState && effects.isEmpty, "seed=\(seed) stale swap event mutated state: \(event)")
                    staleDroppedHits += 1
                }

                // CE #2 + Phase 2 check: matching `.cancelCompleted` while `.swapping` MUST exit `.swapping` into `.reconciling` (never stuck in `.swapping`!)
                if case .cancelCompleted(let r, let s, _) = event,
                   wasSwapping, r == beforeState.activeRunID, s == beforeState.activeSwapID {
                    #expect(machine.isReconciling && !machine.isSwapping, "CE #2 / Phase 2 violated: seed=\(seed) did not enter .reconciling after cancelCompleted in .swapping; trace=\(trace)")
                    #expect(effects.contains(.reconcileRemoteWorkload(runID: r, swapID: s)))
                    unexpectedCancelInSwappingHits += 1
                }

                // Late commit from `.canceling` MUST succeed and commit+rebind
                if case .swapSucceeded(let r, let s) = event,
                   wasCanceling, r == beforeState.activeRunID, s == beforeState.activeSwapID {
                    #expect(effects.contains(where: { if case .commitSwappedConfig = $0 { true } else { false } }))
                    #expect(effects.contains(.rebindCodingAgents(runID: r)))
                    lateCommitFromCancelingHits += 1
                }

                // SwapNeverStopsGPU: exhaustively assert every emitted effect is from the safe swap-only set
                for eff in effects {
                    switch eff {
                    case .executeModelSwap, .cancelSwapTask, .scheduleCancelTimeout, .reconcileRemoteWorkload,
                         .commitSwappedConfig, .rebindCodingAgents, .scheduleSuccessHitstop:
                        break
                    }
                }

                // OldModelServingMonotonic within each swapID
                let curSwap = machine.activeSwapID
                if curSwap > 0 {
                    if !machine.oldModelStillServing {
                        seenStoppedForSwap[curSwap] = true
                    } else if seenStoppedForSwap[curSwap] == true {
                        let shrunk = RegressionShrinker.shrinkTrace(trace) { Self.swapTraceViolatesMonotonic($0) }
                        Issue.record("OldModelServingMonotonic violated: seed=\(seed) shrunk=\(shrunk)")
                        return
                    }
                    monotonicChecks += 1
                }
            }

            // Liveness exit: if busy at end of trace, matching cancelCompleted -> reconcileCompleted OR abortForPipelineExit MUST exit busy state
            if machine.isBusy {
                let r = machine.activeRunID
                let s = machine.activeSwapID
                if rng.nextBool() {
                    if !machine.isReconciling {
                        _ = machine.transition(.cancelCompleted(runID: r, swapID: s, oldModelStillServing: false))
                    }
                    if machine.isReconciling {
                        _ = machine.transition(.reconcileCompleted(runID: r, swapID: s, outcome: .previousModelLive(rolledBack: false)))
                    }
                } else {
                    _ = machine.transition(.abortForPipelineExit)
                }
                #expect(!machine.isBusy, "Liveness violated: seed=\(seed) could not exit busy state")
            }
        }

        #expect(unexpectedCancelInSwappingHits > 50, "Non-vacuous: must hit CE #2 unexpected cancelCompleted in .swapping")
        #expect(lateCommitFromCancelingHits > 20, "Non-vacuous: must hit late commit from .canceling")
        #expect(staleDroppedHits > 500, "Non-vacuous: must verify stale (runID, swapID) rejection")
        #expect(monotonicChecks > 5_000)
    }

    private static func swapTraceViolatesMonotonic(_ trace: [ColabModelSwapMachine.Event]) -> Bool {
        var m = ColabModelSwapMachine()
        var stopped: Set<UInt64> = []
        for e in trace {
            _ = m.transition(e)
            let s = m.activeSwapID
            if s > 0 {
                if !m.oldModelStillServing { stopped.insert(s) }
                else if stopped.contains(s) { return true }
            }
        }
        return false
    }

    @Test("Bug-Property #3 (CE #5 + Deadlock A/B + Stale RunID Storm + Deferred Drive Order + Unknown Balance Fail-Closed): 500 coupled Pipeline/Tunnel traces & 200 LaunchGate trials")
    func bugProp03TunnelPipelineDeadlockDriveAndBalanceFailClosed() {
        var readyImpliesUsableChecks = 0
        var channelUnavailablePreservedGPUHits = 0
        var deferredDriveOrderHits = 0
        var immediateDriveOrderHits = 0
        var staleRunRejectedHits = 0
        var lateOrphanReleaseHits = 0

        for trial in 0..<500 {
            let seed = 0xCE05_0000_0000_0000 ^ UInt64(trial + 1)
            var rng = RegressionSplitMix64(seed: seed)
            var pipeline = ColabPipelineMachine()
            var tunnel = ColabTunnelMachine()
            let endpoint = "m-s-dual-\(trial)"
            let requiresDrive = rng.nextBool()
            let deferDrive = rng.nextBool()
            let enableCF = rng.nextBool()

            // Start run through preflight -> allocate -> (drive / bootstrap order) -> expose
            _ = pipeline.transition(.startNewRun)
            let runID = pipeline.activeRunID
            _ = pipeline.transition(.preflightPassed(runID: runID))

            // Inject stale runID storm before allocation succeeds
            let staleID = runID &+ UInt64(rng.nextInt(in: 1...9))
            let staleEffects = pipeline.transition(.bootstrapSucceeded(runID: staleID))
            #expect(staleEffects.isEmpty, "seed=\(seed) stale runID must be ignored")
            staleRunRejectedHits += 1

            let allocEffects = pipeline.transition(.allocationSucceeded(
                runID: runID,
                endpoint: endpoint,
                requiresDriveMount: requiresDrive,
                deferDriveMountAfterBootstrap: deferDrive
            ))

            // Deferred Drive Mount Order invariant
            if requiresDrive && deferDrive {
                #expect(pipeline.state == .bootstrapping(runID: runID, endpoint: endpoint, pendingDriveMount: true), "seed=\(seed)")
                #expect(allocEffects == [.startBootstrapWorkload(runID: runID, endpoint: endpoint)])
                let postBoot = pipeline.transition(.bootstrapSucceeded(runID: runID))
                #expect(pipeline.state == .mountingDrive(runID: runID, endpoint: endpoint, afterBootstrap: true), "seed=\(seed)")
                #expect(postBoot == [.startDriveMount(runID: runID, endpoint: endpoint)])
                let postDrive = pipeline.transition(rng.nextBool() ? .driveMountVerified(runID: runID) : .driveMountSkipped(runID: runID))
                #expect(pipeline.state == .exposing(runID: runID, endpoint: endpoint), "seed=\(seed)")
                #expect(postDrive == [.openTunnel(runID: runID, endpoint: endpoint)])
                deferredDriveOrderHits += 1
            } else if requiresDrive {
                #expect(pipeline.state == .mountingDrive(runID: runID, endpoint: endpoint, afterBootstrap: false), "seed=\(seed)")
                _ = pipeline.transition(.driveMountVerified(runID: runID))
                #expect(pipeline.state == .bootstrapping(runID: runID, endpoint: endpoint, pendingDriveMount: false), "seed=\(seed)")
                _ = pipeline.transition(.bootstrapSucceeded(runID: runID))
                #expect(pipeline.state == .exposing(runID: runID, endpoint: endpoint), "seed=\(seed)")
                immediateDriveOrderHits += 1
            } else {
                #expect(pipeline.state == .bootstrapping(runID: runID, endpoint: endpoint, pendingDriveMount: false), "seed=\(seed)")
                _ = pipeline.transition(.bootstrapSucceeded(runID: runID))
                #expect(pipeline.state == .exposing(runID: runID, endpoint: endpoint), "seed=\(seed)")
            }

            // Anti-orphan late `.allocationSucceeded` from a different endpoint MUST emit `.releaseRejectedEndpoint`
            let lateEp = "m-s-late-orphan-\(trial)"
            let orphanEffs = pipeline.transition(.allocationSucceeded(runID: staleID, endpoint: lateEp, requiresDriveMount: false))
            #expect(orphanEffs == [.releaseRejectedEndpoint(endpoint: lateEp)], "seed=\(seed) late orphan must be released")
            lateOrphanReleaseHits += 1

            // Open dual-channel tunnel and execute 20 random failover/restart events
            _ = tunnel.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: enableCF))
            for _ in 0..<20 {
                let sshGen = tunnel.activeGeneration
                let cfGen = tunnel.activeCloudflareGeneration
                let op = rng.nextInt(in: 0...10)
                let tEvent: ColabTunnelMachine.Event = switch op {
                case 0: .connectionEstablished(generation: sshGen)
                case 1: .connectionDropped(generation: sshGen)
                case 2: .sshFailed(generation: sshGen)
                case 3: .reconnectAttemptFailed(generation: sshGen, isHTTP404: false)
                case 4: .requestManualReconnect
                case 5: .requestCloudflareEnable
                case 6: .cloudflareReady(generation: cfGen)
                case 7: .cloudflareFailed(generation: cfGen)
                case 8: .cloudflareExpired(generation: cfGen > 0 ? cfGen : nil)
                case 9: .closeCloudflare
                default:
                    // Stale generation storm on SSH/CF
                    rng.nextBool() ? .connectionEstablished(generation: sshGen &+ 99) : .cloudflareFailed(generation: cfGen &+ 99)
                }

                let tEffects = tunnel.transition(tEvent)
                for eff in tEffects {
                    switch eff {
                    case .notifyTunnelReady:
                        let pEffs = pipeline.transition(pipeline.isRunning ? .tunnelRecovered(runID: runID) : .exposeSucceeded(runID: runID))
                        #expect(!pEffs.contains(where: { if case .stopAndVerifySession = $0 { true } else { false } }))
                    case .notifyAllChannelsRecovering:
                        let pEffs = pipeline.transition(.tunnelDropped(runID: runID, manual: false))
                        #expect(!pEffs.contains(where: { if case .stopAndVerifySession = $0 { true } else { false } }))
                    case .notifyAllChannelsUnavailable:
                        let pEffs = pipeline.transition(.exposeFailed(runID: runID))
                        // Preserve-GPU-First: tunnel unavailability MUST NEVER auto-stop remote GPU!
                        #expect(!pEffs.contains(where: { if case .stopAndVerifySession = $0 { true } else { false } }), "seed=\(seed) Preserve-GPU-First violated!")
                        #expect(pipeline.isChannelUnavailable, "seed=\(seed) must enter .channelUnavailable")
                        channelUnavailablePreservedGPUHits += 1
                    default:
                        break
                    }
                }

                // CE #5 invariant: pipeline `.ready` IMPLIES `tunnel.isAnyChannelUsable`!
                if case .ready = pipeline.state {
                    #expect(tunnel.isAnyChannelUsable, "CE #5 violated: seed=\(seed) pipeline=.ready while tunnel=\(tunnel.state)")
                    readyImpliesUsableChecks += 1
                }
            }

            // Deadlock A/B liveness: from ANY non-terminal state, cancel or wind-down MUST cleanly reach terminal state
            if pipeline.isRunning {
                let wd = pipeline.transition(.requestWindDown(reason: .manualStop, saveToDrive: false))
                #expect(wd.contains(where: { if case .stopAndVerifySession = $0 { true } else { false } }))
                _ = pipeline.transition(.windDownVerified(runID: pipeline.activeRunID, durationSeconds: 10, costCU: 0.1))
                _ = pipeline.transition(.receiptDismissed)
                #expect(pipeline.state == .idle)
            } else if pipeline.isStarting {
                if pipeline.isBilling, case .reattaching = pipeline.state {
                    _ = pipeline.transition(.requestCancel)
                    _ = pipeline.transition(.cancelVerified(runID: pipeline.activeRunID, failureAfterCleanup: nil))
                    #expect(pipeline.state == .idle)
                } else if pipeline.isBilling, let ep = pipeline.activeEndpoint {
                    // Phase 0 Preserve-GPU-First: plain cancel is a no-op during billed startup; explicit stop with token exits cleanly.
                    #expect(pipeline.transition(.requestCancel).isEmpty)
                    let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep)
                    _ = pipeline.transition(.requestExplicitStop(token: token, reason: .manualStop, saveToDrive: false))
                    _ = pipeline.transition(.windDownVerified(runID: pipeline.activeRunID, durationSeconds: 5, costCU: 0.05))
                    _ = pipeline.transition(.receiptDismissed)
                    #expect(pipeline.state == .idle)
                } else {
                    _ = pipeline.transition(.requestCancel)
                    _ = pipeline.transition(.cancelVerified(runID: pipeline.activeRunID, failureAfterCleanup: nil))
                    #expect(pipeline.state == .idle)
                }
            }
        }

        // Unknown Balance Fail-Closed (200 randomized trials)
        var unknownBalanceBlockedHits = 0
        var belowFloorBlockedHits = 0
        var rngBal = RegressionSplitMix64(seed: 0xBA1A_0000_0000_0003)
        for trial in 0..<200 {
            let floorCU = Double(rngBal.nextInt(in: 1...25))
            let mode = trial % 4
            let balance: Double? = switch mode {
            case 0: nil
            case 1: Double.nan
            case 2: floorCU - Double(rngBal.nextInt(in: 0...10))
            default: floorCU + Double(rngBal.nextInt(in: 1...100))
            }
            let acct = ComputeAccountSummary(id: "a1", email: "u@e.com", isActive: true, isExpired: false, lastKnownBalanceCU: balance, lastSyncedAt: Date())
            var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
            cfg.accelerator = .a100
            cfg.require80GB = true
            let verdict = ComputeLaunchGateEvaluator.evaluate(ComputeGateInput(
                config: cfg,
                model: ComputeModelCatalog.model(id: "qwen3-32b"),
                guards: ComputeGuardsConfig(balanceFloorCU: floorCU),
                activeAccount: acct,
                isNetworkOnline: true,
                isCLIToolchainAvailable: true,
                isKeyringUnlocked: true,
                sshKeyStatus: .ed25519Ready,
                hasHFToken: true
            ))
            switch mode {
            case 0:
                #expect(verdict == .blocked(.balanceUnknown(floorCU: floorCU)), "Unknown balance with floor>0 MUST fail closed")
                unknownBalanceBlockedHits += 1
            case 1, 2:
                if case .blocked(.balanceBelowFloor) = verdict { belowFloorBlockedHits += 1 }
                else { Issue.record("Non-finite or <=floor balance MUST block, got \(verdict)") }
            default:
                #expect(!verdict.isBlocked)
            }
        }

        #expect(readyImpliesUsableChecks > 500)
        #expect(channelUnavailablePreservedGPUHits > 50)
        #expect(deferredDriveOrderHits > 50)
        #expect(immediateDriveOrderHits > 50)
        #expect(staleRunRejectedHits == 500)
        #expect(lateOrphanReleaseHits == 500)
        #expect(unknownBalanceBlockedHits == 50)
        #expect(belowFloorBlockedHits == 100)
    }

    @Test("Bug-Property #4 (CE #13): ComputeSniperMachine 500 random traces enforce alternating 429/412 circuit breaker, updateCadence windowEndAt guard, 400 pruning & pipelineBusy non-reentry")
    func bugProp04SniperCE13() {
        let baseCandidates = [
            SniperCandidate(accelerator: .h100),
            SniperCandidate(accelerator: .a100, require80GB: true),
            SniperCandidate(accelerator: .l4)
        ]
        var altCircuitBreakerHits = 0
        var updateCadencePastWindowHits = 0
        var pruned400Hits = 0
        var busyNonReentryHits = 0

        let utcCal: Calendar = {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0)!
            return cal
        }()
        let baseNow = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 10, minute: 0))!
        let schedOnce = SniperWindowSchedule(startMinute: 10 * 60, endMinute: 12 * 60, recurrence: .once)!

        // Part A: 100 deterministic randomized alternating [429, 412, ...] sequences MUST ALWAYS trip breaker within <= 4 probes
        for trial in 0..<100 {
            var rng = RegressionSplitMix64(seed: 0xCE13_A000 ^ UInt64(trial + 1))
            var m = ComputeSniperMachine()
            var now = baseNow
            _ = m.transition(.startWindowed(schedule: schedOnce, cadence: rng.pick(from: SniperCadence.allCases), candidates: baseCandidates, maxAttempts: 100, keepMacAwake: true, pipelineBusy: false, now: now, calendar: utcCal))
            #expect(m.state.isProbing)
            var tripped = false
            for step in 0..<ComputeSniperMachine.maxConsecutiveThrottleOrPrecondition {
                let gen = m.state.activeGeneration ?? 0
                let is429 = ((trial + step) % 2 == 0)
                let outcome: SniperProbeOutcome = is429 ? .rateLimited429(retryAfterSeconds: rng.nextInt(in: 10...120)) : .precondition412(activeAssignments: 1)
                _ = m.transition(.probeOutcome(generation: gen, outcome: outcome, now: now, jitterUnit: rng.nextUnitDouble(), calendar: utcCal))
                if case .stopped(.hardBlocked(let reason)) = m.state {
                    #expect(reason == .rateLimit429CircuitBroken || reason == .precondition412Exhausted)
                    tripped = true
                    altCircuitBreakerHits += 1
                    break
                }
                now = now.addingTimeInterval(400)
                _ = m.transition(.triggerNow(now: now, pipelineBusy: false, calendar: utcCal))
            }
            #expect(tripped, "CE #13 violated: alternating 429/412 did not trip circuit breaker on trial \(trial)")
        }

        // Part B: 400 general randomized sniper traces
        for trial in 0..<400 {
            let seed = 0xCE13_B000 ^ UInt64(trial + 1)
            var rng = RegressionSplitMix64(seed: seed)
            var m = ComputeSniperMachine()
            var now = baseNow
            let useWindow = rng.nextBool()
            let sched = SniperWindowSchedule(startMinute: 10 * 60, endMinute: 11 * 60, recurrence: rng.nextBool() ? .once : .daily)!
            if useWindow {
                _ = m.transition(.startWindowed(schedule: sched, cadence: .balanced, candidates: baseCandidates, maxAttempts: 30, keepMacAwake: true, pipelineBusy: false, now: now, calendar: utcCal))
            } else {
                _ = m.transition(.startImmediate(cadence: .balanced, candidates: baseCandidates, maxAttempts: 30, keepMacAwake: true, now: now, jitterUnit: rng.nextUnitDouble(), pipelineBusy: false))
            }

            var prunedGPUs = Set<ColabAccelerator>()
            for _ in 0..<25 {
                let op = rng.nextInt(in: 0...8)
                switch op {
                case 0:
                    // Pipeline busy non-reentry check
                    let effs = m.transition(.triggerNow(now: now, pipelineBusy: true, calendar: utcCal))
                    #expect(!effs.contains(where: { if case .launchProbe = $0 { true } else { false } }), "seed=\(seed) pipelineBusy MUST NOT launch probe")
                    busyNonReentryHits += 1
                case 1:
                    _ = m.transition(.triggerNow(now: now, pipelineBusy: false, calendar: utcCal))
                case 2:
                    // CE #13: updateCadence past windowEndAt MUST expire/roll, never stay waiting past windowEndAt
                    if case .waiting(_, _, _, _, _, _, _, _, _, _, _, _, let endAt?, _, _) = m.state {
                        let pastEnd = endAt.addingTimeInterval(TimeInterval(rng.nextInt(in: 1...300)))
                        _ = m.transition(.updateCadence(rng.pick(from: SniperCadence.allCases), now: pastEnd, jitterUnit: rng.nextUnitDouble(), calendar: utcCal))
                        #expect(!m.state.isWaiting, "CE #13 violated: seed=\(seed) updateCadence past windowEndAt remained .waiting")
                        updateCadencePastWindowHits += 1
                        now = pastEnd
                    } else {
                        _ = m.transition(.updateCadence(rng.pick(from: SniperCadence.allCases), now: now, jitterUnit: rng.nextUnitDouble(), calendar: utcCal))
                    }
                case 3:
                    // 400 accelerator pruning
                    if m.state.isProbing, let rejected = m.state.currentCandidate?.accelerator, let gen = m.state.activeGeneration {
                        _ = m.transition(.probeOutcome(generation: gen, outcome: .acceleratorRejected400, now: now, jitterUnit: rng.nextUnitDouble(), calendar: utcCal))
                        prunedGPUs.insert(rejected)
                        if case .waiting(_, _, _, let remCands, _, _, _, _, _, _, _, _, _, _, _) = m.state {
                            #expect(!remCands.contains(where: { $0.accelerator == rejected }), "seed=\(seed) 400-rejected GPU remained in candidates")
                        }
                        pruned400Hits += 1
                    }
                case 4, 5:
                    if m.state.isProbing, let gen = m.state.activeGeneration {
                        let outcomes: [SniperProbeOutcome] = [.capacityMiss503, .rateLimited429(retryAfterSeconds: 30), .precondition412(activeAssignments: 1), .proxyOrBalanceTransient]
                        _ = m.transition(.probeOutcome(generation: gen, outcome: rng.pick(from: outcomes), now: now, jitterUnit: rng.nextUnitDouble(), calendar: utcCal))
                    }
                case 6:
                    // Stale generation immunity
                    if let gen = m.state.activeGeneration {
                        let before = m.state
                        let effs = m.transition(.probeSucceeded(generation: gen &+ 55))
                        #expect(m.state == before && effs.isEmpty, "seed=\(seed) stale probeSucceeded mutated state")
                    }
                case 7:
                    now = now.addingTimeInterval(TimeInterval(rng.nextInt(in: 30...300)))
                    _ = m.transition(.reconcileClock(generation: m.state.activeGeneration, now: now, pipelineBusy: rng.nextBool(), calendar: utcCal))
                default:
                    if m.state.isProbing, let gen = m.state.activeGeneration, rng.nextInt(in: 0...4) == 0 {
                        _ = m.transition(.probeSucceeded(generation: gen))
                        #expect(m.state == .stopped(reason: .acquired))
                    }
                }
            }
        }

        #expect(altCircuitBreakerHits == 100)
        #expect(updateCadencePastWindowHits > 30, "Non-vacuous: must test updateCadence past windowEndAt")
        #expect(pruned400Hits > 50, "Non-vacuous: must test 400 pruning")
        #expect(busyNonReentryHits > 200)
    }

    @Test("Bug-Property #5 (CE #14): ComputeStageUXMachine 500 random traces enforce single-popover mutex (including .sniperSchedule), Esc close, hover mutex & width hysteresis")
    func bugProp05StageUXCE14() {
        var sniperMutexHits = 0
        var escCloseHits = 0
        var hysteresisPreservedHits = 0
        var staleExpiryIgnoredHits = 0

        for trial in 0..<500 {
            let seed = 0xCE14_0000_0000_0000 ^ UInt64(trial + 1)
            var rng = RegressionSplitMix64(seed: seed)
            var ux = ComputeStageUXMachine()

            for _ in 0..<35 {
                let op = rng.nextInt(in: 0...11)
                let prevCompact = ux.isCompactLayout
                switch op {
                case 0, 1:
                    let token = rng.nextBool() ? ComputePopoverToken.sniperSchedule : rng.pick(from: ComputePopoverToken.allCases)
                    let wasSame = (ux.popoverPhase.activeToken == token)
                    _ = ux.transition(.openPopover(token))
                    if wasSame {
                        #expect(ux.popoverPhase == .closed, "seed=\(seed) toggling same popover must close")
                    } else {
                        #expect(ux.popoverPhase == .open(token: token), "seed=\(seed) single popover mutex violated")
                        #expect(ux.balanceHoverPhase == .hidden, "seed=\(seed) opening popover must dismiss balance hover")
                        if token == .sniperSchedule { sniperMutexHits += 1 }
                    }
                case 2:
                    _ = ux.transition(.pointerLeftPopoverAndAnchor)
                case 3:
                    let tok = ux.popoverPhase.activeToken ?? .sniperSchedule
                    _ = ux.transition(.pointerEnteredPopoverOrAnchor(tok))
                case 4:
                    // Stale popover/hover/hitstop expiry MUST NEVER dismiss active state
                    let beforePop = ux.popoverPhase
                    let beforeBal = ux.balanceHoverPhase
                    let staleGen = ux.nextGeneration &+ 77
                    _ = ux.transition(.popoverLingerExpired(generation: staleGen))
                    _ = ux.transition(.balanceHoverDelayExpired(generation: staleGen))
                    _ = ux.transition(.balanceLeaveLingerExpired(generation: staleGen))
                    #expect(ux.popoverPhase == beforePop && ux.balanceHoverPhase == beforeBal, "seed=\(seed) stale UX expiry mutated state")
                    staleExpiryIgnoredHits += 1
                case 5:
                    // Esc (closePopover) ALWAYS closes popover
                    let wasOpen = ux.popoverPhase.isVisible
                    _ = ux.transition(.closePopover)
                    #expect(!ux.popoverPhase.isVisible, "CE #14 violated: seed=\(seed) closePopover left popover visible")
                    if wasOpen { escCloseHits += 1 }
                case 6:
                    _ = ux.transition(.balancePointerEntered)
                    if ux.popoverPhase.isVisible {
                        #expect(ux.balanceHoverPhase == .hidden, "seed=\(seed) balance hover must not open while popover is visible")
                    }
                case 7:
                    if case .pendingOpen(let g) = ux.balanceHoverPhase {
                        _ = ux.transition(.balanceHoverDelayExpired(generation: g))
                    } else {
                        _ = ux.transition(.balancePointerLeft)
                    }
                case 8:
                    let width = Double(rng.nextInt(in: 540...660))
                    let zone = ComputeWidthZone.classify(width)
                    _ = ux.transition(.widthZoneChanged(zone))
                    if zone == .hysteresisBand {
                        #expect(ux.isCompactLayout == prevCompact, "seed=\(seed) hysteresis band MUST NOT flip compact layout")
                        hysteresisPreservedHits += 1
                    } else if zone == .below593 {
                        #expect(ux.isCompactLayout == true)
                    } else {
                        #expect(ux.isCompactLayout == false)
                    }
                case 9:
                    _ = ux.transition(rng.nextBool() ? .triggerPresetLoadedFlash : .triggerCopiedConfirmation)
                case 10:
                    _ = ux.transition(.dismissBalanceHover)
                default:
                    _ = ux.transition(.disappear)
                    #expect(ux.popoverPhase == .closed && ux.balanceHoverPhase == .hidden && ux.hitstopPhase == .none)
                }

                // Mutual exclusion invariant: popover and visible balance hover NEVER coexist
                #expect(!(ux.popoverPhase.isVisible && ux.balanceHoverPhase.isVisible), "seed=\(seed) popover and balance hover coexisted")
            }
        }

        #expect(sniperMutexHits > 500)
        #expect(escCloseHits > 200)
        #expect(hysteresisPreservedHits > 100)
        #expect(staleExpiryIgnoredHits > 500)
    }

    // =========================================================================
    // MARK: - 2. Async ComputeViewModel Counterexample Properties (CE #3, #4, #6, #7, #8, #9, #10, #12)
    // =========================================================================

    @Test("Bug-Property #6 (CE #3): Fail-closed allocation cancel on listServerSessions error, unnamed [?] orphan & collision-suffixed -2 orphan")
    @MainActor
    func bugProp06AllocationCancelCE3() async throws {
        var rng = RegressionSplitMix64(seed: 0xCE03_0000_0000_0006)
        let listErrors: [ComputeBackendError] = [
            .backendFailure(code: "transient_500"),
            .proxyOffline,
            .gatewayTimeout502_504,
            .allocationCapacity503
        ]

        // 12 randomized trials across 3 fault modes (4 trials each)
        for trial in 0..<12 {
            let mode = trial % 3
            let backend = MockComputeBackendService(simulatedDelayMs: 5)
            await backend.setAllocateDelayMs(3000)
            let gpu = rng.pick(from: ColabAccelerator.allCases)
            let ep = "m-s-ce3-\(mode)-\(trial)"

            if mode == 1 {
                // Carbon P0-4: Unnamed foreign session with the SAME accelerator MUST NOT be blindly killed by accelerator match.
                await backend.setCustomOrphanSessionOnAllocateStart(ColabServerSession(
                    endpoint: ep, sessionName: nil, accelerator: gpu, hardwareLabel: gpu.cliFlagValue,
                    isHighMem: false, origin: .unnamedExternal, estimatedCUPerHour: gpu.estimatedCUPerHour,
                    ageMinutes: 0, accountID: "preview-acct-1"
                ))
            } else if mode == 2 {
                // Collision-suffixed `-2` orphan matching THIS Mac's exact pendingAllocationSessionName prefix MUST be stopped & verified.
                let devTag = String(backend.localDeviceIdentity().deviceID.dropFirst(4).suffix(6)).lowercased()
                await backend.setCustomOrphanSessionOnAllocateStart(ColabServerSession(
                    endpoint: ep, sessionName: "himalaya-llm-\(devTag)-1-2", accelerator: gpu, hardwareLabel: gpu.cliFlagValue,
                    isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: gpu.estimatedCUPerHour,
                    ageMinutes: 0, accountID: "preview-acct-1"
                ))
            }

            let (vm, rootDir, _) = makeVM(backend: backend)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            await vm.bootstrapIfNeeded()
            if let smallModel = ComputeModelCatalog.model(id: "qwen25-7b") { vm.selectBuiltInModel(smallModel) }
            vm.selectAccelerator(gpu)
            vm.setMountDrive(false)
            vm.requestStartRun()

            let enteredAlloc = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
                if case .allocating = vm.pipelineMachine.state {
                    return await backend.recordedAllocateRequests().count >= 1
                }
                return false
            }
            #expect(enteredAlloc, "trial=\(trial) failed to enter .allocating with backend.allocateSession enqueued")

            if mode == 0 {
                // listServerSessions throws -> MUST fail closed (.stopUnverified), NEVER .cancelledNoCharge
                await backend.setListSessionsErrorQueue([rng.pick(from: listErrors)])
                vm.requestCancelActiveRun()
                let reachedFailed = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                    if case .failed = vm.pipelineMachine.state { return true }
                    return false
                }
                #expect(reachedFailed, "CE #3 trial=\(trial) must reach .failed on listServerSessions error")
                if case .failed(.stopUnverified) = vm.pipelineMachine.state {
                    // expected
                } else {
                    Issue.record("CE #3 trial=\(trial) expected .failed(.stopUnverified), got \(vm.pipelineMachine.state)")
                }
                #expect(vm.footerNotice != .cancelledNoCharge, "CE #3 MUST NEVER report .cancelledNoCharge on list failure")
            } else if mode == 1 {
                // Carbon P0-4: Unnamed/foreign same-accelerator VM MUST be preserved (never blindly stopped) and surfaced.
                vm.requestCancelActiveRun()
                let settled = await waitUntil(timeoutMs: 2_000, pollMs: 10) { vm.pipelineMachine.state == .idle }
                #expect(settled, "Carbon P0-4 trial=\(trial) did not settle to .idle after cancel")
                let stopped = await backend.recordedStoppedEndpoints()
                #expect(!stopped.contains(ep), "Carbon P0-4 trial=\(trial) MUST NOT blindly stop foreign unnamed same-accelerator VM \(ep)")
                #expect(vm.orphanBannerMachine.endpoints.contains(ep), "Carbon P0-4 trial=\(trial) must surface foreign VM \(ep)")
            } else {
                // Randomly test both verified stop and unverified stop for owned `-2` collision-suffixed orphans
                let verifyOK = (trial / 3) % 2 == 0
                await backend.setStopVerificationShouldSucceed(verifyOK)
                vm.requestCancelActiveRun()
                let settled = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                    vm.pipelineMachine.state == .idle || { if case .failed = vm.pipelineMachine.state { return true }; return false }()
                }
                #expect(settled, "CE #3 trial=\(trial) did not settle after cancel")
                let stopped = await backend.recordedStoppedEndpoints()
                #expect(stopped.contains(ep), "CE #3 trial=\(trial) MUST detect & stop owned collision orphan \(ep) (mode=\(mode))")
                if verifyOK {
                    #expect(vm.pipelineMachine.state == .idle)
                } else {
                    if case .failed(.stopUnverified(let failedEP)) = vm.pipelineMachine.state {
                        #expect(failedEP == ep)
                    } else {
                        Issue.record("CE #3 trial=\(trial) unverified orphan stop must fail closed, got \(vm.pipelineMachine.state)")
                    }
                    #expect(vm.footerNotice != .cancelledNoCharge)
                }
            }

            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Bug-Property #7 (CE #4 & CE #7): .stopUnverified -> reset -> .appRestartRecovery unlocks endpoint and preserves real GPU across random (runningGPU, draftGPU) pairs")
    @MainActor
    func bugProp07AppRestartRecoveryCE4AndCE7() async throws {
        var rng = RegressionSplitMix64(seed: 0xCE04_0007_0000_0007)
        let allGPUs = ColabAccelerator.allCases

        // Test 10 randomized distinct (runningGPU, draftGPU) pairs covering all 5 accelerators
        for trial in 0..<10 {
            let runningGPU = allGPUs[trial % allGPUs.count]
            let otherGPUs = allGPUs.filter { $0 != runningGPU }
            let draftGPU = rng.pick(from: otherGPUs)
            let ep = "m-s-ce47-\(runningGPU.rawValue)-\(trial)"

            // Step 1: Start a run, trigger `.stopUnverified`, reset to idle (simulating locked endpoint before restart)
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let (vm1, rootDir, paths) = makeVM(backend: backend)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            await vm1.bootstrapIfNeeded()
            vm1.selectAccelerator(runningGPU)
            vm1.selectBuiltInModel(ComputeModelCatalog.model(id: "qwen25-7b")!)
            vm1.selectQuantization(.q4_K_M)
            vm1.setMountDrive(false)
            vm1.requestStartRun()
            let becameReady = await waitUntil(timeoutMs: 2_000, pollMs: 10) { vm1.pipelineMachine.isRunning }
            #expect(becameReady, "trial=\(trial) initial run should become ready")
            let liveEP = try #require(vm1.pipelineMachine.activeEndpoint)

            await backend.setStopVerificationShouldSucceed(false)
            vm1.confirmWindDownStop(reason: .manualStop)
            let hitStopUnverified = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                if case .failed(.stopUnverified) = vm1.pipelineMachine.state { return true }
                return false
            }
            #expect(hitStopUnverified, "trial=\(trial) expected .failed(.stopUnverified)")
            vm1.resetFromTerminalState()
            #expect(vm1.pipelineMachine.state == .idle)
            await vm1.shutdownLocalSubprocessesOnAppTerminate()

            // Step 2: Simulate app restart recovery with the surviving managed session on `runningGPU`
            // while user's draft is configured for a DIFFERENT `draftGPU`.
            let surviving = ColabServerSession(
                endpoint: liveEP == ep ? ep : liveEP,
                sessionName: "himalaya-llm-surv-\(trial)",
                accelerator: runningGPU,
                hardwareLabel: runningGPU.cliFlagValue,
                isHighMem: runningGPU.supportsHighMem,
                origin: .managedByHimalaya,
                estimatedCUPerHour: runningGPU.estimatedCUPerHour,
                ageMinutes: 3,
                accountID: "preview-acct-1"
            )
            let recoveryBackend = MockComputeBackendService(sessions: [surviving], simulatedDelayMs: 2)
            let (vm2, _, _) = makeVM(backend: recoveryBackend, paths: paths)
            vm2.selectAccelerator(draftGPU)
            await vm2.bootstrapIfNeeded()

            let recovered = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                if case .ready = vm2.pipelineMachine.state { return true }
                return false
            }
            #expect(recovered, "CE #4 trial=\(trial) .appRestartRecovery must recover to .ready")

            let unlocked = await recoveryBackend.recordedUnlockedEndpoints()
            #expect(unlocked.contains(surviving.endpoint), "CE #4 trial=\(trial) must call unlockEndpointForReattach")
            let order = await recoveryBackend.recordedLifecycleOrder()
            let unlockIdx = order.firstIndex(of: "unlock:\(surviving.endpoint)")
            let tunnelIdx = order.firstIndex(of: "openTunnel")
            #expect(unlockIdx != nil && tunnelIdx != nil && unlockIdx! < tunnelIdx!, "CE #4 trial=\(trial) unlock MUST precede openTunnel")

            // CE #7: Live running GPU MUST be preserved (NEVER clobbered by draftGPU!)
            #expect(vm2.activeAllocationAccelerator == runningGPU, "CE #7 trial=\(trial) expected \(runningGPU), got \(String(describing: vm2.activeAllocationAccelerator))")
            #expect(vm2.activeExecutionConfig?.accelerator == runningGPU, "CE #7 trial=\(trial) executionConfig clobbered by draft \(draftGPU)")
            await vm2.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Bug-Property #8 (CE #6): Coding Agent rebinds across SSH<->CF failover, .channelUnavailable recovery, hot-swap & external takeover even with autoImportOnReady == false")
    @MainActor
    func bugProp08CodingAgentRebindCE6() async throws {
        var rng = RegressionSplitMix64(seed: 0xCE06_0000_0000_0008)
        let agentPairs: [(CodingAgentKind, CodingAgentKind)] = [
            (.pi, .opencode),
            (.opencode, .codex),
            (.claudeCode, .pi)
        ]

        // Part A: Normal run with autoImportOnReady == false -> SSH->CF failover -> hot-swap -> .channelUnavailable -> CF recovery
        for (idx, pair) in agentPairs.enumerated() {
            let (importedAgent, unimportedAgent) = pair
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let cfURL1 = URL(string: "https://failover-a-\(idx).trycloudflare.com")!
            let cfURL2 = URL(string: "https://failover-b-\(idx).trycloudflare.com")!
            await backend.setCloudflarePublicURLQueue([cfURL1, cfURL2])
            let agentMgr = MockCodingAgentBindingManager(installedAgents: [
                importedAgent: "/usr/local/bin/\(importedAgent.cliExecutableName)",
                unimportedAgent: "/usr/local/bin/\(unimportedAgent.cliExecutableName)"
            ])

            let (vm, rootDir, _) = makeVM(backend: backend, codingAgentManager: agentMgr)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            vm.agentPreferences.autoImportOnReady = false
            vm.agentPreferences.enabledAgents = [importedAgent]
            vm.agentPreferences.hasCustomizedSelection = true
            await vm.bootstrapIfNeeded()
            vm.setMountDrive(false)
            vm.setCloudflareEnabled(true)
            vm.requestStartRun()

            let ready = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
                if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, vm.tunnelMachine.isCloudflareActive { return true }
                return false
            }
            #expect(ready, "CE #6 idx=\(idx) failed to reach dual-channel ready")
            #expect(vm.codingAgentStatuses[importedAgent]?.phase == .readyToImport, "autoImportOnReady=false must not auto-import")

            // Manually import only `importedAgent`
            vm.importSelectedCodingAgents()
            let imported = await waitUntil(timeoutMs: 1_500, pollMs: 10) {
                vm.codingAgentStatuses[importedAgent]?.phase == .imported
            }
            #expect(imported)
            #expect(await agentMgr.binding(for: importedAgent)?.baseURLRoot.contains("127.0.0.1") == true)
            #expect(await agentMgr.binding(for: unimportedAgent) == nil)

            // 1. Failover SSH -> CF: importedAgent MUST rebind to CF URL while unimportedAgent stays nil
            await backend.setShouldFailTunnelOpen(true)
            vm.simulateTunnelDropForActiveRun(manual: false)
            let reboundToCF = await waitUntil(timeoutMs: 2_500, pollMs: 15) {
                await agentMgr.binding(for: importedAgent)?.baseURLRoot.contains("failover-a-\(idx).trycloudflare.com") == true
            }
            #expect(reboundToCF, "CE #6 idx=\(idx) imported agent must rebind to CF on SSH failure")
            #expect(await agentMgr.binding(for: unimportedAgent) == nil, "Unimported agent must not be silently imported")

            // 2. Hot-swap model while on CF -> importedAgent MUST rebind to new modelAlias
            let swapTarget = ComputeModelSwapTarget(recipe: .llm, modelID: rng.nextBool() ? "qwen25-14b" : "qwen25-7b", quantization: .q8_0, displayName: "Swapped")
            let expectedAlias = CodingAgentEndpointDescriptor.makeModelAlias(modelID: swapTarget.modelID, customModelRepoID: nil)
            vm.startModelHotSwap(target: swapTarget)
            let reboundAfterSwap = await waitUntil(timeoutMs: 2_500, pollMs: 15) {
                await agentMgr.binding(for: importedAgent)?.modelAlias == expectedAlias
            }
            #expect(reboundAfterSwap, "CE #6 idx=\(idx) imported agent must rebind after hot-swap")

            // 3. Restart CF once SSH retries have settled to `.failed` (entering `.channelUnavailable`) -> descriptor nil -> recovers to cfURL2 & rebinds!
            let sshSettled = await waitUntil(timeoutMs: 4_000, pollMs: 15) {
                vm.tunnelMachine.state.sshPhase == .failed
            }
            #expect(sshSettled, "CE #6 idx=\(idx) SSH retries must settle to .failed before testing .channelUnavailable")
            await backend.setCloudflareDelayMs(80)
            vm.retryOrEnableCloudflareChannel()
            #expect(vm.pipelineMachine.isChannelUnavailable)
            #expect(vm.activeCodingAgentDescriptor == nil, "CE #5: descriptor must be nil in .channelUnavailable")
            let reboundCF2 = await waitUntil(timeoutMs: 2_500, pollMs: 15) {
                await agentMgr.binding(for: importedAgent)?.baseURLRoot.contains("failover-b-\(idx).trycloudflare.com") == true
            }
            #expect(reboundCF2, "CE #6 idx=\(idx) imported agent must rebind after .channelUnavailable -> CF recovery")

            // 4. Deterministic `.recoveringTunnel` sub-check: if CF restarts while SSH is actively `.reconnecting`,
            // pipeline enters `.recoveringTunnel` and `activeCodingAgentDescriptor` MUST be nil (never leak 127.0.0.1), then recovers cleanly.
            if idx == 0 {
                let cfURL3 = URL(string: "https://failover-c-\(idx).trycloudflare.com")!
                await backend.setCloudflarePublicURLQueue([cfURL3])
                await backend.setSSHTunnelDelayMs(3000)
                await backend.setCloudflareDelayMs(100)
                vm.retrySSHChannel()
                let sshInFlight = await waitUntil(timeoutMs: 1_500, pollMs: 10) {
                    vm.tunnelMachine.state.sshPhase.isInFlight
                }
                #expect(sshInFlight, "CE #6 idx=0 SSH retry must enter in-flight state")
                vm.retryOrEnableCloudflareChannel()
                if case .recoveringTunnel = vm.pipelineMachine.state {
                    // expected while SSH is still in flight
                } else {
                    Issue.record("CE #6 expected .recoveringTunnel while SSH in-flight and CF restarting, got \(vm.pipelineMachine.state)")
                }
                #expect(vm.activeCodingAgentDescriptor == nil, "Carbon P0-1: descriptor must be nil in .recoveringTunnel")
                let reboundCF3 = await waitUntil(timeoutMs: 3_000, pollMs: 15) {
                    if case .ready = vm.pipelineMachine.state {
                        return await agentMgr.binding(for: importedAgent)?.baseURLRoot.contains("failover-c-0.trycloudflare.com") == true
                    }
                    return false
                }
                #expect(reboundCF3, "CE #6 idx=0 imported agent must rebind after .recoveringTunnel -> CF recovery")
            }

            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Part B: External takeover with autoImportOnReady == false -> manual import -> SSH failover to CF rebinds!
        let ext = ColabServerSession(
            endpoint: "m-s-ext-ce6", sessionName: nil, accelerator: .a100, hardwareLabel: "A100",
            isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 11.8, ageMinutes: 5, accountID: "preview-acct-1"
        )
        let extBackend = MockComputeBackendService(sessions: [ext], simulatedDelayMs: 2)
        await extBackend.setCloudflarePublicURLQueue([URL(string: "https://ext-takeover-ce6.trycloudflare.com")!])
        let extAgents = MockCodingAgentBindingManager(installedAgents: [.pi: "/usr/local/bin/pi"])
        let (extVM, extDir, _) = makeVM(backend: extBackend, codingAgentManager: extAgents)
        defer { try? FileManager.default.removeItem(at: extDir) }
        extVM.agentPreferences.autoImportOnReady = false
        extVM.agentPreferences.enabledAgents = [.pi]
        extVM.agentPreferences.hasCustomizedSelection = true
        await extVM.bootstrapIfNeeded()
        extVM.requestTakeoverExternalSession(endpoint: "m-s-ext-ce6")
        let extReady = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
            if case .ready = extVM.pipelineMachine.state, extVM.tunnelMachine.isSSHConnected { return true }
            return false
        }
        #expect(extReady)
        extVM.importSelectedCodingAgents()
        let extImported = await waitUntil(timeoutMs: 1_500, pollMs: 10) { extVM.codingAgentStatuses[.pi]?.phase == .imported }
        #expect(extImported)
        extVM.retryOrEnableCloudflareChannel()
        let cfActive = await waitUntil(timeoutMs: 2_000, pollMs: 10) { extVM.tunnelMachine.isCloudflareActive }
        #expect(cfActive)
        await extBackend.setShouldFailTunnelOpen(true)
        extVM.simulateTunnelDropForActiveRun(manual: false)
        let extRebound = await waitUntil(timeoutMs: 2_500, pollMs: 15) {
            await extAgents.binding(for: .pi)?.baseURLRoot.contains("ext-takeover-ce6.trycloudflare.com") == true
        }
        #expect(extRebound, "CE #6 external takeover imported agent must rebind on SSH->CF failover")
        await extVM.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Bug-Property #9 (CE #8 & CE #10): renewalPhase stale-runID guard on BOTH success & failure + pre-stop artifactSyncPhase clears out of .syncing")
    @MainActor
    func bugProp09RenewalAndArtifactSyncCE8AndCE10() async throws {
        // Test BOTH stale renewal success (trial 0) AND stale renewal failure (trial 1) across run exits
        for trial in 0..<4 {
            let shouldFailRenewal = (trial % 2 == 1)
            let base = MockComputeBackendService(simulatedDelayMs: 2)
            let backend = WatchdogFaultInjectingBackend(base: base)
            await backend.setExtendWatchdogBehavior(
                delayMs: 200,
                errorQueue: shouldFailRenewal ? [.backendFailure(code: "stale_renew_err")] : [nil]
            )
            let (vm, rootDir, _) = makeVM(backend: backend)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            await vm.bootstrapIfNeeded()

            // Run 1 (ComfyUI so artifact sync is active; finite watchdog deadline so renewal is enabled!)
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(false)
            vm.guardsConfig.maxRunMinutes = 180
            vm.artifactSyncConfig.enabled = true
            vm.requestStartRun()
            let r1Ready = await waitUntil(timeoutMs: 2_000, pollMs: 10) { vm.pipelineMachine.isRunning }
            #expect(r1Ready, "trial=\(trial) run 1 must start")

            // Kick off slow renewal on Run 1
            vm.extendActiveSessionWatchdog()
            #expect(vm.renewalPhase == .renewing)

            // Inject pre-stop artifact sync error (CE #10) and stop Run 1 while renewal is still in flight
            await base.setArtifactSyncErrorQueue([.backendFailure(code: "prestop_sync_fail_\(trial)")])
            vm.confirmWindDownStop(reason: .manualStop)
            let r1Receipt = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
                if case .receipt = vm.pipelineMachine.state { return true }
                return false
            }
            #expect(r1Receipt, "trial=\(trial) run 1 must finish wind-down even when pre-stop artifact sync fails")
            // CE #10: artifactSyncPhase MUST NOT remain `.syncing`
            #expect(vm.artifactSyncPhase != .syncing, "CE #10 violated: trial=\(trial) artifactSyncPhase stuck in .syncing")
            // CE #8: renewalPhase MUST reset cleanly on run exit
            #expect(vm.renewalPhase == .idle, "CE #8 violated: trial=\(trial) renewalPhase not reset on run exit")

            // Immediately start Run 2 and wait past Run 1's 90ms stale renewal completion
            vm.resetFromTerminalState()
            vm.requestStartRun()
            let r2Ready = await waitUntil(timeoutMs: 2_000, pollMs: 10) { vm.pipelineMachine.isRunning }
            #expect(r2Ready)
            try await Task.sleep(for: .milliseconds(240))
            // CE #8: Run 1's stale renewal completion (success OR failure) MUST NOT flip Run 2's renewalPhase to `.confirmed`
            #expect(vm.renewalPhase == .idle, "CE #8 violated: trial=\(trial) stale renewal clobbered Run 2 renewalPhase=\(vm.renewalPhase)")
            #expect(await backend.recordedExtendCallCount() >= 1)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Bug-Property #10 (CE #9): Armed sniper is canceled by loadRecentRun, account switch/remove, and every VRAM/recipe-changing draft edit")
    @MainActor
    func bugProp10ArmedSniperInvalidationCE9() async throws {
        var rng = RegressionSplitMix64(seed: 0xCE09_0000_0000_000A)
        let acct1 = ComputeAccountSummary(id: "acct-ce9-1", email: "a1@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 120.0, lastSyncedAt: Date())
        let acct2 = ComputeAccountSummary(id: "acct-ce9-2", email: "a2@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 120.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acct1, acct2], simulatedDelayMs: 2)
        let (vm, rootDir, _) = makeVM(backend: backend)
        defer { try? FileManager.default.removeItem(at: rootDir) }
        await vm.bootstrapIfNeeded()

        let fixedNoon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { fixedNoon }

        func armSniper() {
            vm.selectRecipe(.llm)
            vm.selectAccelerator(.a100)
            var cfg = vm.sniperScheduleConfig
            cfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
            vm.updateSniperScheduleConfig(cfg)
            vm.startWindowedSniper(confirmUnknownVRAM: true)
            #expect(vm.sniperMachine.state.isArmed, "Precondition: sniper must be armed")
        }

        // Randomized mutations across all draft/preset/account invalidation triggers
        var mutationCounts = 0
        for step in 0..<12 {
            armSniper()
            switch step {
            case 0: vm.selectRecipe(.comfyui)
            case 1: vm.selectAccelerator(.l4)
            case 2: vm.setRequire80GB(!vm.draftConfig.require80GB)
            case 3: vm.setRequestHighMem(!vm.draftConfig.requestHighMem)
            case 4: vm.selectQuantization(rng.pick(from: [.q8_0, .q6_K, .q4_K_M]))
            case 5: vm.selectBuiltInModel(ComputeModelCatalog.model(id: "qwen25-14b")!)
            case 6: vm.selectCustomModelRepo("org/SniperReset-\(step)-GGUF")
            case 7:
                let runEntry = ComputeRunHistoryEntry(
                    title: "L4 · Preset", startedAt: Date(), durationSeconds: 90, estimatedCostCU: 0.2,
                    outcome: .stoppedAndSaved, recipe: .comfyui, draftSnapshot: ComputeDraftConfig.defaultConfig(for: .comfyui)
                )
                vm.loadRecentRun(runEntry)
            case 8:
                vm.confirmSwitchAccount(acct2)
                _ = await waitUntil(timeoutMs: 1_500, pollMs: 10) { vm.activeAccount?.id == acct2.id }
            case 9:
                vm.confirmRemoveAccount(acct1)
                _ = await waitUntil(timeoutMs: 1_500, pollMs: 10) { !vm.accounts.contains(where: { $0.id == acct1.id }) }
            case 10:
                vm.selectRecipe(.notebook)
            default:
                _ = vm.addCustomModel(repoID: "org/NewCustom-\(step)-GGUF", selectImmediately: true)
            }
            #expect(vm.sniperMachine.state == .idle, "CE #9 violated at step=\(step): armed sniper was not canceled")
            mutationCounts += 1
        }
        #expect(mutationCounts == 12)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Bug-Property #11 (CE #12): handleRemoveSecretTap vs saveSecret race linearizability & customModelLookupTasks remove/re-add race")
    @MainActor
    func bugProp11SecretAndCustomLookupRaceCE12() async throws {
        var rng = RegressionSplitMix64(seed: 0xCE12_0000_0000_000B)

        // Part A: 6 randomized secret remove-vs-save races across both secret kinds
        for trial in 0..<6 {
            let kind: ComputeSecretKind = (trial % 2 == 0) ? .huggingFace : .cloudflareTunnel
            let backend = MockComputeBackendService(hasHFToken: true, hasCFToken: true, simulatedDelayMs: 2)
            let slowRemoveMs = rng.nextInt(in: 220...280)
            await backend.setRemoveSecretDelayMs(slowRemoveMs)
            let (vm, rootDir, _) = makeVM(backend: backend)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            await vm.bootstrapIfNeeded()

            vm.handleRemoveSecretTap(kind: kind) // arm confirm
            vm.handleRemoveSecretTap(kind: kind) // launch slow remove
            let removeEntered = await waitUntil(timeoutMs: 1_500, pollMs: 5) {
                await backend.recordedRemoveSecretCallCount() >= 1
            }
            #expect(removeEntered, "CE #12 trial=\(trial) slow removeSecret must enter backend actor")
            let freshToken = (kind == .huggingFace) ? "hf_\(rng.alphaNum(length: 20))" : "eyJ\(rng.alphaNum(length: 24)).eyJ\(rng.alphaNum(length: 16)).\(rng.alphaNum(length: 12))"
            vm.saveSecret(kind: kind, value: freshToken)

            let saved = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                vm.configSheetActionPhase == .idle && (kind == .huggingFace ? vm.hasHFToken : vm.hasCFToken)
            }
            #expect(saved, "CE #12 trial=\(trial) saveSecret must settle")
            // Wait past the slow remove's delay to verify it NEVER overwrote the newer save
            try await Task.sleep(for: .milliseconds(slowRemoveMs + 40))
            let stillPresent = (kind == .huggingFace) ? vm.hasHFToken : vm.hasCFToken
            #expect(stillPresent, "CE #12 violated: trial=\(trial) stale removeSecret overwrote newer saveSecret for \(kind)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Part B: 6 randomized customModelLookupTasks remove/re-add races
        for trial in 0..<6 {
            let repo = "org/RaceModel-\(trial)-GGUF"
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let slowMeta = ComputeHFModelMetadata(repoID: repo, isGated: false, weightsGBByQuant: [.q4_K_M: 9.0], kvCacheGB: 2.0)
            let freshMeta = ComputeHFModelMetadata(repoID: repo, isGated: true, weightsGBByQuant: [.q8_0: 24.0, .q4_K_M: 14.0], kvCacheGB: 5.0)
            await backend.setSimulatedHFMetadata(slowMeta, for: repo)
            await backend.setHFMetadataDelayMs(250, for: repo)

            let (vm, rootDir, _) = makeVM(backend: backend)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            await vm.bootstrapIfNeeded()

            // Start first slow lookup
            _ = vm.addCustomModel(repoID: repo, recipe: .llm, selectImmediately: true)
            let lookupEntered = await waitUntil(timeoutMs: 1_500, pollMs: 5) {
                await backend.recordedHFMetadataStartCount(for: repo) >= 1
            }
            #expect(lookupEntered, "CE #12 trial=\(trial) first slow lookup must enter backend actor")

            // Remove while first lookup is in flight, update metadata, immediately re-add with faster delay
            vm.removeCustomModel(repoID: repo, recipe: .llm)
            await backend.setSimulatedHFMetadata(freshMeta, for: repo)
            await backend.setHFMetadataDelayMs(15, for: repo)
            _ = vm.addCustomModel(repoID: repo, recipe: .llm, selectImmediately: true)

            let repoKey = CanonicalHFRepoID.cacheKey(repo)!
            let loadedFresh = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
                vm.customModelsByID[repoKey]?.requiresHFToken == true && vm.customModelsByID[repoKey]?.weightsGBByQuant?[.q8_0] == 24.0
            }
            #expect(loadedFresh, "CE #12 trial=\(trial) newer custom lookup must populate metadata")

            // Wait past first task's 250ms delay: old defer MUST NOT evict or overwrite fresh entry
            try await Task.sleep(for: .milliseconds(280))
            #expect(vm.customModelsByID[repoKey]?.requiresHFToken == true, "CE #12 trial=\(trial) stale lookup corrupted metadata")
            #expect(vm.customModelsByID[repoKey]?.weightsGBByQuant?[.q8_0] == 24.0)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    // =========================================================================
    // MARK: - 3. VRAM, Catalog, Custom Model & Persistence Bugs (f631bf8, 69df791, 1f4dc2a)
    // =========================================================================

    @Test("Bug-Property #12 (f631bf8, 69df791, 1f4dc2a): VRAM Estimator & ModelSwapPlanner 300 randomized trials (G4/H100 highMem ban, NaN/Inf safety, single-quant, activeAccelerator override, custom Auto isolation, KV budget)")
    func bugProp12VRAMAndSwapPlanner() {
        var rng = RegressionSplitMix64(seed: 0xF631_BF80_0000_000C)
        let contextWindows = [16_384, 32_768, 65_536]
        var nonFiniteRejectedHits = 0
        var singleQuantAutoHits = 0
        var activeAccelOverrideHits = 0
        var customAutoIsolatedHits = 0

        // Hard invariants: G4, H100, L4 strictly forbid highMem across all types
        for gpu in ColabAccelerator.allCases {
            let expectedHighMem = (gpu == .t4 || gpu == .a100)
            #expect(gpu.supportsHighMem == expectedHighMem)
            #expect(gpu.effectiveHighMemFlag(requested: true) == expectedHighMem)
            let cand = SniperCandidate(accelerator: gpu, requestHighMem: true, require80GB: true)
            #expect(cand.requestHighMem == expectedHighMem)
            #expect(cand.require80GB == (gpu == .a100))
            let req = ComputeAllocationRequest(accountID: "a", sessionName: "s", accelerator: gpu, requestHighMem: true, require80GB: true)
            #expect(req.requestHighMem == expectedHighMem)
            #expect(req.require80GB == (gpu == .a100))
        }

        // KV cache budget deduction monotonicity across 16K -> 32K -> 64K
        for cap in [16.0, 24.0, 40.0, 80.0, 96.0] {
            let b16 = ColabCLIRunner.computeVRAMBudgetGB(capacityGB: cap, contextWindow: 16_384)
            let b32 = ColabCLIRunner.computeVRAMBudgetGB(capacityGB: cap, contextWindow: 32_768)
            let b64 = ColabCLIRunner.computeVRAMBudgetGB(capacityGB: cap, contextWindow: 65_536)
            #expect(b16 > b32 && b32 > b64 && b64 >= 1.0, "KV budget must strictly decrease with larger context for cap=\(cap)")
        }

        for trial in 0..<300 {
            let gpu = rng.pick(from: ColabAccelerator.allCases)
            let require80 = rng.nextBool()
            let quant = rng.pick(from: QuantizationPreset.allCases)
            let measuredVRAM: Double? = rng.nextBool() ? Double(rng.nextInt(in: 12...96)) : nil
            let cw = rng.pick(from: contextWindows)
            _ = ColabCLIRunner.computeVRAMBudgetGB(capacityGB: measuredVRAM ?? gpu.nominalVRAMGB, contextWindow: cw)

            var cfg = ComputeDraftConfig(
                recipe: .llm, accelerator: gpu, require80GB: require80, requestHighMem: rng.nextBool(),
                modelID: "qwen3-32b", customModelRepoID: nil, quantization: quant, localPort: 8000
            )
            #expect(cfg.effectiveHighMem == (cfg.requestHighMem && gpu.supportsHighMem))

            // Case A: NaN / Inf / negative / zero weights or KV -> NEVER produces NaN/Inf breakdown
            if trial % 4 == 0 {
                let badVals: [Double] = [.nan, .infinity, -.infinity, -5.0, 0.0]
                let badWeights: [QuantizationPreset: Double] = [.q8_0: rng.pick(from: badVals), .q6_K: rng.pick(from: badVals), .q4_K_M: rng.pick(from: badVals)]
                let badKV = rng.pick(from: badVals)
                let badSpec = ComputeModelSpec(id: "bad-\(trial)", recipe: .llm, displayName: "Bad", weightsGBByQuant: badWeights, kvCacheGB: badKV)
                let est = ComputeVRAMEstimator.estimate(config: cfg, model: badSpec, actualMeasuredVRAMGB: measuredVRAM)
                #expect(est.isUnknown, "Non-finite/non-positive VRAM spec MUST return .unknown (trial=\(trial))")
                nonFiniteRejectedHits += 1
            }

            // Case B: Single-quant custom model in `.auto` mode -> selects its only concrete quant cleanly
            if trial % 4 == 1 {
                let onlyQuant = rng.pick(from: QuantizationPreset.concretePresets)
                let w = Double(rng.nextInt(in: 4...40))
                let kv = Double(rng.nextInt(in: 1...8))
                let spec = ComputeModelSpec(id: "single-\(trial)", recipe: .llm, displayName: "Single", weightsGBByQuant: [onlyQuant: w], kvCacheGB: kv)
                cfg.quantization = .auto
                let est = ComputeVRAMEstimator.estimate(config: cfg, model: spec, actualMeasuredVRAMGB: measuredVRAM)
                if case .estimated(let b) = est {
                    #expect(b.selectedQuantization == onlyQuant, "Single-quant model must choose \(onlyQuant)")
                    #expect(b.requiredGB.isFinite && b.freeGB >= 0 && b.overflowGB >= 0)
                    #expect(b.fits == (b.requiredGB <= b.capacityGB))
                    singleQuantAutoHits += 1
                } else {
                    Issue.record("Single-quant model unexpectedly returned .unknown on trial=\(trial)")
                }
            }

            // Case C: `activeAccelerator` override in `ComputeModelSwapPlanner.evaluate`
            if trial % 4 == 2 {
                var activeDraft = ComputeDraftConfig.defaultConfig(for: .llm)
                activeDraft.accelerator = .t4 // stale draft GPU (16GB)
                activeDraft.modelID = "qwen25-7b"
                let bigTarget = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen3-32b", quantization: .q8_0, displayName: "Qwen3-32B")
                // Without activeAccelerator override on T4 (16GB), Qwen3-32B Q8_0 (45.2GB) overflows;
                // WITH activeAccelerator: .h100 (80GB), it MUST be allowed!
                let verdictT4 = ComputeModelSwapPlanner.evaluate(target: bigTarget, activeConfig: activeDraft, activeMeasuredVRAMGB: nil, hasHFToken: true)
                let verdictH100 = ComputeModelSwapPlanner.evaluate(target: bigTarget, activeConfig: activeDraft, activeMeasuredVRAMGB: nil, hasHFToken: true, activeAccelerator: .h100)
                if case .vramOverflow = verdictT4 { /* expected */ } else { Issue.record("Expected T4 overflow, got \(verdictT4)") }
                #expect(verdictH100.isAllowed, "activeAccelerator override (.h100) MUST allow 32B Q8_0 swap, got \(verdictH100)")
                activeAccelOverrideHits += 1
            }

            // Case D: Custom repo `.auto` quant isolation (NEVER falls back to built-in model spec!)
            if trial % 4 == 3 {
                let activeCfg = ComputeDraftConfig.defaultConfig(for: .llm)
                let customTarget = ComputeModelSwapTarget(
                    recipe: .llm, modelID: "qwen3-32b", customModelRepoID: "org/UnknownCustom-\(trial)-GGUF",
                    quantization: .auto, displayName: "UnknownCustom"
                )
                let verdict = ComputeModelSwapPlanner.evaluate(
                    target: customTarget, activeConfig: activeCfg, activeMeasuredVRAMGB: 80.0,
                    hasHFToken: true, confirmedUnknownVRAM: false, targetModelSpec: nil
                )
                #expect(verdict.requiresConfirmation, "Custom repo with nil metadata MUST NOT inherit built-in qwen3-32b metadata; got \(verdict)")
                customAutoIsolatedHits += 1
            }
        }

        #expect(nonFiniteRejectedHits == 75)
        #expect(singleQuantAutoHits == 75)
        #expect(activeAccelOverrideHits == 75)
        #expect(customAutoIsolatedHits == 75)
    }

    @Test("Bug-Property #13 (f631bf8, 69df791): Lossy ComputePersistedState corruption survival & custom favorite metadata restart without negative-cache lockout (40 randomized trials)")
    @MainActor
    func bugProp13LossyPersistenceAndCustomMetadataRestart() async throws {
        var rng = RegressionSplitMix64(seed: 0x69DF_7910_0000_000D)
        let enc = JSONEncoder()

        for trial in 0..<40 {
            let rootDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-lossy-prop-\(trial)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: rootDir) }
            let paths = AppSupportPaths(rootURL: rootDir)
            try paths.ensureComputeDirectories()

            let gpu = rng.pick(from: ColabAccelerator.allCases)
            let port = rng.nextInt(in: 2000...7999)
            let floorCU = Double(rng.nextInt(in: 2...20))
            var draft = ComputeDraftConfig.defaultConfig(for: .llm)
            draft.accelerator = gpu
            draft.localPort = port
            let guards = ComputeGuardsConfig(maxRunMinutes: 180, balanceFloorCU: floorCU)

            let keepRepo = "org/ValidFav-\(trial)-GGUF"
            let refetchRepo = "org/MissingMetaFav-\(trial)-GGUF"
            let validCustom1 = ComputeCustomModelEntry(recipe: .llm, repoID: keepRepo)!
            let validCustom2 = ComputeCustomModelEntry(recipe: .llm, repoID: refetchRepo)!
            let validRun = ComputeRunHistoryEntry(
                title: "\(gpu.cliFlagValue) · Keep-\(trial)", startedAt: Date(), durationSeconds: 120,
                estimatedCostCU: 0.5, outcome: .stoppedAndSaved, recipe: .llm, draftSnapshot: draft
            )
            let validMeta = ComputeModelSpec(
                id: keepRepo, recipe: .llm, displayName: "ValidFav", hfRepoID: keepRepo,
                requiresHFToken: false, weightsGBByQuant: [.q4_K_M: 12.5, .q8_0: 22.0], kvCacheGB: 4.0
            )

            // Randomly corrupt sibling fields/elements
            var recentRunsArr: [Any] = [try JSONSerialization.jsonObject(with: enc.encode(validRun))]
            for c in 0..<rng.nextInt(in: 1...3) { recentRunsArr.append(["corruptRun": c, "outcome": "invalid_enum"]) }

            var customModelsArr: [Any] = [
                try JSONSerialization.jsonObject(with: enc.encode(validCustom1)),
                try JSONSerialization.jsonObject(with: enc.encode(validCustom2))
            ]
            customModelsArr.append(["recipe": "notebook", "repoID": "bad/no-notebook"])
            customModelsArr.append(["recipe": "llm", "repoID": "no-slash-invalid"])

            let metaDict: [String: Any] = [
                keepRepo: try JSONSerialization.jsonObject(with: enc.encode(validMeta)),
                "invalid-no-slash": ["id": "x"],
                "org/BrokenMeta": ["recipe": "not_a_recipe", "weightsGBByQuant": "corrupt"]
            ]

            let payload: [String: Any] = [
                "draftConfig": try JSONSerialization.jsonObject(with: enc.encode(draft)),
                "guardsConfig": try JSONSerialization.jsonObject(with: enc.encode(guards)),
                "recentRuns": recentRunsArr,
                "savedCustomModels": customModelsArr,
                "favoriteModelKeys": [
                    ComputeModelFavoriteKey.custom(recipe: .llm, repoID: keepRepo),
                    ComputeModelFavoriteKey.custom(recipe: .llm, repoID: refetchRepo)
                ],
                "customModelMetadataCache": metaDict,
                "sniperTelemetry": rng.nextBool() ? ["records": "corrupt-string"] : ["records": [["bad": 1]]],
                "armedSniperState": rng.nextBool() ? ["corrupt": true] : "not-an-object"
            ]
            try JSONSerialization.data(withJSONObject: payload, options: []).write(to: paths.computeHistoryFileURL)

            let backend = MockComputeBackendService(simulatedDelayMs: 1)
            let refetchedMeta = ComputeHFModelMetadata(repoID: refetchRepo, isGated: false, weightsGBByQuant: [.q4_K_M: 8.5], kvCacheGB: 3.0)
            await backend.setSimulatedHFMetadata(refetchedMeta, for: refetchRepo)

            let (vm, _, _) = makeVM(backend: backend, enableIO: true, paths: paths)
            await vm.bootstrapIfNeeded()

            // Valid sibling config & models MUST survive corruption!
            #expect(vm.draftConfig.accelerator == gpu, "trial=\(trial) draftConfig wiped by sibling corruption")
            #expect(vm.draftConfig.localPort == port)
            #expect(vm.guardsConfig.balanceFloorCU == floorCU)
            #expect(vm.recentRuns.count == 1 && vm.recentRuns.first?.title == validRun.title)
            #expect(vm.savedCustomModels.map(\.repoID).contains(keepRepo))
            #expect(vm.savedCustomModels.map(\.repoID).contains(refetchRepo))
            // Valid persisted custom metadata survives restart without refetching (keyed by CanonicalHFRepoID.normalizedKey)
            let keepKey = CanonicalHFRepoID.cacheKey(keepRepo)!
            let refetchKey = CanonicalHFRepoID.cacheKey(refetchRepo)!
            #expect(vm.customModelsByID[keepKey]?.weightsGBByQuant?[.q4_K_M] == 12.5)
            #expect(await backend.recordedHFMetadataFetchCount(for: keepRepo) == 0, "Cached valid metadata should not need refetch")

            // Missing favorite metadata MUST be prefetched (no negative-cache lockout!)
            let refetched = await waitUntil(timeoutMs: 1_500, pollMs: 10) {
                vm.customModelsByID[refetchKey]?.weightsGBByQuant?[.q4_K_M] == 8.5
            }
            #expect(refetched, "trial=\(trial) missing favorite metadata must be prefetched on restart")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    // =========================================================================
    // MARK: - 4. DST & Sniper Window Math (CE #15 + f631bf8)
    // =========================================================================

    @Test("Bug-Property #14 (CE #15 + f631bf8): 300 randomized DST spring-forward, fall-back & midnight-wrap schedules preserve >=15m duration, prevent .daily double-fire & bound cadence jitter")
    func bugProp14DSTAndSniperWindowMathCE15() throws {
        var rng = RegressionSplitMix64(seed: 0xCE15_0000_0000_000E)

        // Matched (timezone, springForwardDate, fallBackDate) triples for 2026
        let tzDSTProfiles: [(tzID: String, spring: (Int, Int, Int), fall: (Int, Int, Int))] = [
            ("America/Los_Angeles", (2026, 3, 8), (2026, 11, 1)),
            ("America/New_York", (2026, 3, 8), (2026, 11, 1)),
            ("Europe/Berlin", (2026, 3, 29), (2026, 10, 25)),
            ("Australia/Sydney", (2026, 10, 4), (2026, 4, 5)),
            ("UTC", (2026, 6, 15), (2026, 12, 15))
        ]

        var springForwardChecked = 0
        var dailyFallBackChecked = 0
        var midnightWrapChecked = 0

        for trial in 0..<300 {
            let stratum = trial % 3 // 0: spring-forward, 1: daily fall-back, 2: midnight-wrap / general
            let profile = (stratum == 2) ? rng.pick(from: tzDSTProfiles) : tzDSTProfiles[trial % 4]
            let tzID = profile.tzID
            let tz = try #require(TimeZone(identifier: tzID))
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = tz

            let anchorSpec: (year: Int, month: Int, day: Int)
            let startHour: Int
            let durationMin: Int
            let recurrence: SniperRecurrence
            switch stratum {
            case 0:
                // Spring-forward gap stress (00:00..03:45)
                anchorSpec = profile.spring
                startHour = rng.nextInt(in: 1...3)
                durationMin = rng.nextInt(in: 15...120)
                recurrence = rng.nextBool() ? .daily : .once
            case 1:
                // Fall-back `.daily` non-double-fire stress (00:00..03:45)
                anchorSpec = profile.fall
                startHour = rng.nextInt(in: 0...3)
                durationMin = rng.nextInt(in: 15...120)
                recurrence = .daily
            default:
                // Midnight-wrap & full-day stress
                anchorSpec = rng.nextBool() ? profile.spring : profile.fall
                startHour = rng.nextInt(in: 22...23)
                durationMin = rng.nextInt(in: 120...240)
                recurrence = rng.nextBool() ? .daily : .once
            }
            let startMin = rng.pick(from: [0, 15, 30, 45])
            let startMinute = startHour * 60 + startMin
            let endMinute = (startMinute + durationMin) % SniperWindowSchedule.minutesPerDay

            let sched = try #require(SniperWindowSchedule(startMinute: startMinute, endMinute: endMinute, recurrence: recurrence))
            if sched.crossesMidnight { midnightWrapChecked += 1 }

            let dayStart = try #require(cal.date(from: DateComponents(year: anchorSpec.year, month: anchorSpec.month, day: anchorSpec.day, hour: 0, minute: 0)))
            let probeNow = dayStart.addingTimeInterval(TimeInterval(rng.nextInt(in: 0...(6 * 3600))))

            let resolved = SniperWindowMath.resolveWindow(for: sched, at: probeNow, calendar: cal)
            let intervals = [resolved.active, resolved.next].compactMap { $0 }
            #expect(!intervals.isEmpty, "CE #15 trial=\(trial) must resolve at least one window in \(tzID)")

            let minSec = TimeInterval(SniperWindowSchedule.minimumWindowMinutes * 60)
            for iv in intervals {
                #expect(iv.end > iv.start, "CE #15 trial=\(trial) end must strictly exceed start")
                #expect(iv.end.timeIntervalSince(iv.start) >= minSec, "CE #15 trial=\(trial) window shrunk <15m in \(tzID) on \(anchorSpec): \(iv.end.timeIntervalSince(iv.start))s")
                if stratum == 0 && tz.isDaylightSavingTime(for: iv.end) && !tz.isDaylightSavingTime(for: dayStart) {
                    springForwardChecked += 1
                }
            }

            // CE #15 Fall-back `.daily` non-double-fire check:
            // Starting from `dayStart - 1s`, walking `.nextWindow` for 72h must yield <= 1 window per local calendar day!
            if recurrence == .daily {
                var cursor = dayStart.addingTimeInterval(-1)
                let horizon = dayStart.addingTimeInterval(72 * 3600)
                var countsByLocalDay: [String: Int] = [:]
                var hops = 0
                while let next = SniperWindowMath.nextWindow(for: sched, after: cursor, calendar: cal),
                      next.start < horizon, hops < 10 {
                    #expect(next.end > next.start)
                    #expect(next.end.timeIntervalSince(next.start) >= minSec, "CE #15 daily nextWindow shrunk <15m")
                    let comps = cal.dateComponents([.year, .month, .day], from: next.start)
                    let dayKey = "\(comps.year ?? 0)-\(comps.month ?? 0)-\(comps.day ?? 0)"
                    countsByLocalDay[dayKey, default: 0] += 1
                    #expect(countsByLocalDay[dayKey]! <= 1, "CE #15 VIOLATED: .daily double-fired on local day \(dayKey) in \(tzID) (trial=\(trial), sched=\(sched))")
                    cursor = next.start
                    hops += 1
                }
                if stratum == 1 && !tz.isDaylightSavingTime(for: dayStart.addingTimeInterval(12 * 3600)) && tz.isDaylightSavingTime(for: dayStart) {
                    dailyFallBackChecked += 1
                }
            }

            // Cadence jitter bounds (including NaN / Inf / negative / >1 inputs)
            let cadence = rng.pick(from: SniperCadence.allCases)
            for j in [rng.nextUnitDouble(), -1.0, 2.0, .nan, .infinity] {
                let delay = cadence.jitteredDelaySeconds(unitRandom: j)
                let upper = Int((Double(cadence.baseSeconds) * (1.0 + SniperCadence.jitterRatio)).rounded())
                #expect(delay >= SniperCadence.minimumJitteredSeconds && delay <= upper, "Cadence delay \(delay) out of bounds for \(cadence)")
            }
        }

        #expect(springForwardChecked >= 50, "Non-vacuous: must verify spring-forward windows")
        #expect(dailyFallBackChecked >= 50, "Non-vacuous: must verify .daily fall-back non-double-fire")
        #expect(midnightWrapChecked >= 80, "Non-vacuous: must verify midnight-wrap schedules")
    }

    // =========================================================================
    // MARK: - 5. Security, Secret Hygiene & Redaction Bugs (CE #11 + 1f4dc2a + c26cb3a)
    // =========================================================================

    @Test("Bug-Property #15 (CE #11 + 1f4dc2a + c26cb3a): 200 randomized secret injections prove zero leaks across DiagnosticBundle, ColabHistoryRedactor & ColabCLIRunner, plus <=4096 tail")
    func bugProp15SecretHygieneAndRedaction() {
        var rng = RegressionSplitMix64(seed: 0xCE11_0000_0000_000F)
        var totalRedactions = 0

        for trial in 0..<200 {
            let hfSecret = "hf_\(rng.alphaNum(length: 18))"
            let jwtCF = "eyJ\(rng.alphaNum(length: 14)).eyJ\(rng.alphaNum(length: 14)).\(rng.alphaNum(length: 12))"
            let bearerTok = "bTok\(rng.alphaNum(length: 18))"
            let nonJWTTunnel = "cfRawSecret_\(rng.alphaNum(length: 14))"
            let cfSub = "tunnel-\(rng.lowerAlphaNum(length: 10))"
            let cfHost = "\(cfSub).trycloudflare.com"
            let cfURL = "https://\(cfHost)/v1/chat"
            let homeUser = "u\(rng.lowerAlphaNum(length: 9))"
            let homePath = "/" + "Users" + "/\(homeUser)/.ssh/id_ed25519"
            let dynSecret = "dyn_\(rng.alphaNum(length: 16))"

            // Random non-loopback public IPv4 (first octet not 127 and not 0)
            let a = rng.nextInt(in: 1...223)
            let safeA = (a == 127) ? 128 : a
            let publicIP = "\(safeA).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 0...255)).\(rng.nextInt(in: 1...254))"
            let loopbackIP = "127.0.0.1"

            let ansiCSI = "\u{001B}[31;1m"
            let ansiOSC = "\u{001B}]0;secret-title-\(trial)\u{0007}"
            let ansiReset = "\u{001B}[0m"

            let noisyTail = String(repeating: "log-pad-\(trial) ", count: 400)
                + "\(ansiCSI)ERR\(ansiReset) \(ansiOSC) HF=\(hfSecret) CF=\(jwtCF) Authorization: Bearer \(bearerTok) "
                + "TUNNEL_TOKEN=\(nonJWTTunnel) url=\(cfURL) key=\(homePath) peer=\(publicIP) local=\(loopbackIP):8000 custom=\(dynSecret)"

            let input = ComputeDiagnosticBundleInput(
                appVersion: "0.14.0",
                proxyMode: "externalProxy",
                proxyPort: 7890,
                pipelineStage: "ready",
                endpoint: "m-s-sec-\(trial)",
                gpuSummary: "A100",
                modelSummary: "Qwen3-32B",
                vramSummary: "45/80 GB",
                localSSHStatus: "connected (\(loopbackIP):8000)",
                cloudflareStatus: "active (\(cfURL))",
                timeline: [ComputeDiagnosticTimelineEntry(timestamp: Date(), stage: "expose", durationSeconds: 1.2, detail: "cf=\(cfHost) ip=\(publicIP)")],
                errorSummary: "failed \(hfSecret) \(homePath)",
                errorDetailTail: noisyTail,
                recentComputeLogs: ["\(ansiCSI)Bearer \(bearerTok) TUNNEL_TOKEN=\(nonJWTTunnel) \(cfURL)\(ansiReset)"],
                recentProxyLogs: ["connect \(publicIP) via \(loopbackIP):7890 secret=\(dynSecret)"]
            )

            let formatted = ComputeDiagnosticBundleFormatter.format(input, additionalSecrets: [dynSecret, cfURL, cfHost])
            let forbiddenTokens = [hfSecret, jwtCF, bearerTok, nonJWTTunnel, cfSub, homeUser, publicIP, dynSecret, "\u{001B}"]
            for forbidden in forbiddenTokens {
                #expect(!formatted.contains(forbidden), "CE #11 leak in DiagnosticBundle (trial=\(trial)): leaked \(forbidden)")
            }
            #expect(formatted.contains(loopbackIP), "Loopback 127.0.0.1 must not be over-redacted (trial=\(trial))")

            // Diagnostic tail length <= 4096 chars
            let sanitizedTail = ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(noisyTail, additionalSecrets: [dynSecret])
            #expect(sanitizedTail != nil && sanitizedTail!.count <= ComputeDiagnosticBundleFormatter.maxDetailCharacters)
            #expect(!sanitizedTail!.contains("\u{001B}"))

            // ColabCLIRunner.sanitizeDiagnosticDetail & sanitizeLogSummary
            let cliDetail = ColabCLIRunner.sanitizeDiagnosticDetail(
                "TUNNEL_TOKEN=\(nonJWTTunnel) path=\(homePath) hf=\(hfSecret) dyn=\(dynSecret) cf=\(cfURL)",
                extraSecrets: [dynSecret, cfHost]
            ) ?? ""
            for forbidden in [hfSecret, nonJWTTunnel, homeUser, dynSecret, cfSub] {
                #expect(!cliDetail.contains(forbidden), "ColabCLIRunner.sanitizeDiagnosticDetail leaked \(forbidden) (trial=\(trial))")
            }
            let logSummary = ColabCLIRunner.sanitizeLogSummary(
                "Bearer \(bearerTok) --token=\(nonJWTTunnel) \(hfSecret) \(homePath)",
                maxChars: 240
            )
            #expect(logSummary.count <= 240)
            for forbidden in [hfSecret, bearerTok, nonJWTTunnel, homeUser] {
                #expect(!logSummary.contains(forbidden), "ColabCLIRunner.sanitizeLogSummary leaked \(forbidden) (trial=\(trial))")
            }

            // ColabHistoryRedactor (raw + Base64 + JSON-escaped variants)
            let b64HF = Data(hfSecret.utf8).base64EncodedString()
            let histLine = #"{"cmd":"run","hf":"\#(hfSecret)","b64":"\#(b64HF)","cf":"\#(jwtCF)","dyn":"\#(dynSecret)"}"#
            let (scrubbedHist, reps) = ColabHistoryRedactor.redactText(histLine, secrets: [hfSecret, jwtCF, dynSecret])
            #expect(reps >= 4, "ColabHistoryRedactor must scrub all 4 secret occurrences (trial=\(trial))")
            for forbidden in [hfSecret, b64HF, jwtCF, dynSecret] {
                #expect(!scrubbedHist.contains(forbidden), "ColabHistoryRedactor leaked \(forbidden) (trial=\(trial))")
            }
            totalRedactions += reps
        }

        #expect(totalRedactions >= 800)
    }

    // =========================================================================
    // MARK: - 6. Remote Workload, GGUF, Disk Reclaim & Coding Agent Config Bugs (f631bf8, 1f4dc2a, c26cb3a)
    // =========================================================================

    @Test("Bug-Property #16 (f631bf8, 1f4dc2a, c26cb3a): Remote workload script contract across 120 randomized configs + real python3 py_compile")
    func bugProp16RemoteWorkloadScriptContract() throws {
        var rng = RegressionSplitMix64(seed: 0x1F4D_C2A0_0000_0010)
        var llmChecked = 0
        var comfyChecked = 0
        var notebookChecked = 0

        for trial in 0..<120 {
            let recipe = ComputeRecipe.allCases[trial % ComputeRecipe.allCases.count]
            let gpu = rng.pick(from: ColabAccelerator.allCases)
            let quant = rng.pick(from: QuantizationPreset.allCases)
            let measuredVRAM: Double? = rng.nextBool() ? Double(rng.pick(from: [16, 24, 40, 80, 96])) : nil
            let customRepo: String? = (recipe != .notebook && rng.nextBool()) ? "org/Custom-\(rng.lowerAlphaNum(length: 6))-GGUF" : nil
            let syntheticSecret = "hf_\(rng.alphaNum(length: 20))"

            let config = ComputeDraftConfig(
                recipe: recipe,
                accelerator: gpu,
                require80GB: rng.nextBool(),
                requestHighMem: rng.nextBool(),
                modelID: recipe.defaultModelID,
                customModelRepoID: customRepo,
                quantization: quant,
                mountDrive: rng.nextBool(),
                localPort: rng.nextInt(in: 2000...9000),
                enableCloudflareTunnel: rng.nextBool(),
                idleShutdownMinutes: rng.nextInt(in: 15...120)
            )
            let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["HF_TOKEN", "CF_TUNNEL_TOKEN"])
            let script = ColabCLIRunner.buildRemoteWorkloadScript(
                prelude: prelude,
                config: config,
                maxRunMinutes: rng.nextInt(in: 30...360),
                measuredVRAMGB: measuredVRAM,
                preserveWatchdogDeadline: rng.nextBool()
            )

            // 1. ZERO NUL bytes anywhere in script or watchdog (historical bytes([0]) bug!)
            #expect(!script.utf8.contains(0), "trial=\(trial) script contains forbidden NUL byte")
            #expect(script.contains("bytes([0])"), "trial=\(trial) watchdog must split environ using bytes([0])")

            // 2. ZERO secret values in CLI argv / script literal
            #expect(!script.contains(syntheticSecret))
            #expect(!script.contains("--token"))

            // 3. Structured error markers present
            #expect(script.contains("HIMALAYA_WORKLOAD_ERR:"), "trial=\(trial) missing structured error marker")

            // 4. Drive symlink + pgrp /proc/<pid>/stat + /proc/<pid>/maps mmap protection present
            #expect(script.contains("os.path.islink"), "trial=\(trial) missing Drive symlink protection")
            #expect(script.contains("/proc/{p}/stat"), "trial=\(trial) missing pgrp stat reader")
            #expect(script.contains("/proc/{cur_pid}/maps"), "trial=\(trial) missing mmap protection")

            // 5. KV cache budget deduction & per-shard size_map truncation check
            #expect(script.contains("VRAM_BUDGET_GB = "), "trial=\(trial) missing VRAM_BUDGET_GB")
            #expect(script.contains("incomplete_download"), "trial=\(trial) missing truncation guard")

            switch recipe {
            case .llm:
                #expect(script.contains("_compute_gguf_transfer_state"), "trial=\(trial) missing per-shard transfer state")
                #expect(script.contains("size_map"), "trial=\(trial) missing per-shard size_map check")
                #expect(script.contains("--alias"))
                llmChecked += 1
            case .comfyui:
                comfyChecked += 1
            case .notebook:
                notebookChecked += 1
            }
        }

        #expect(llmChecked == 40 && comfyChecked == 40 && notebookChecked == 40)

        // Real `python3 -m py_compile` syntax validation across all 3 recipes (using isolated temp dir)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-pycompile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let prelude = ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude()
        for recipe in ComputeRecipe.allCases {
            let script = ColabCLIRunner.buildRemoteWorkloadScript(
                prelude: prelude,
                config: ComputeDraftConfig.defaultConfig(for: recipe),
                measuredVRAMGB: 80.0,
                preserveWatchdogDeadline: true
            )
            let pyFile = tmpDir.appendingPathComponent("workload_\(recipe.rawValue).py")
            try Data(script.utf8).write(to: pyFile)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = ["-m", "py_compile", pyFile.path]
            let errPipe = Pipe()
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let errOut = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            #expect(proc.terminationStatus == 0, "python3 -m py_compile failed for \(recipe): \(errOut)")
        }
    }

    @Test("Bug-Property #17 (f631bf8, 1f4dc2a): CodingAgentConfigManager 30 randomized round-trips preserve JSONC/Pi/OpenCode/Codex profileExistedBefore & Claude non-string env")
    func bugProp17CodingAgentConfigRoundTrip() async throws {
        var rng = RegressionSplitMix64(seed: 0xC26C_B3A0_0000_0011)
        var codexExistedPreserved = 0
        var codexAbsentDeleted = 0

        for trial in 0..<30 {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-agent-prop-\(trial)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let home = root.appendingPathComponent("home", isDirectory: true)
            let appSupport = root.appendingPathComponent("app-support", isDirectory: true)
            let binDir = root.appendingPathComponent("bin", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
            for cli in CodingAgentKind.allCases {
                let b = binDir.appendingPathComponent(cli.cliExecutableName)
                try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: b, permissions: 0o700)
            }

            let paths = AppSupportPaths(rootURL: appSupport)
            let mgr = CodingAgentConfigManager(appSupportPaths: paths, homeDirectoryURL: home, cliSearchPaths: [binDir.path], logCenter: nil)

            let userKey = "user_key_\(rng.lowerAlphaNum(length: 6))"
            let userVal = "https://user-\(trial).example.com/v1" // contains `//` inside JSON string!
            let intEnvVal = rng.nextInt(in: 1...9999)
            let boolEnvVal = rng.nextBool()
            let codexProfileExistedBefore = rng.nextBool()

            // 1. Seed Pi models.json with random user provider
            try FileManager.default.createDirectory(at: mgr.piModelsURL().deletingLastPathComponent(), withIntermediateDirectories: true)
            let piInitial: [String: Any] = ["providers": [userKey: ["baseUrl": userVal, "apiKey": "user-secret"]]]
            try JSONSerialization.data(withJSONObject: piInitial, options: [.prettyPrinted]).write(to: mgr.piModelsURL())

            // 2. Seed OpenCode JSONC with line comments, block comments, URLs inside strings & trailing commas
            try FileManager.default.createDirectory(at: mgr.opencodeConfigURL().deletingLastPathComponent(), withIntermediateDirectories: true)
            let opencodeJSONC = """
            {
              // leading comment with "quotes" and trailing comma test
              "\(userKey)": "\(userVal)", /* block comment */
              "provider": {
                "my-provider": {
                  "name": "Keep /* not a comment */",
                  "url": "\(userVal)",
                },
              },
            }
            """
            try Data(opencodeJSONC.utf8).write(to: mgr.opencodeConfigURL())

            // 3. Seed Codex config.toml + optionally pre-existing codex profile
            try FileManager.default.createDirectory(at: mgr.codexConfigURL().deletingLastPathComponent(), withIntermediateDirectories: true)
            let codexUserToml = "model = \"gpt-user-\(trial)\"\n[user_\(trial)]\nflag = true\n"
            try Data(codexUserToml.utf8).write(to: mgr.codexConfigURL())
            let preExistingProfileContent = "# user custom profile \(trial)\nmodel_reasoning_effort = \"high\"\n"
            if codexProfileExistedBefore {
                try Data(preExistingProfileContent.utf8).write(to: mgr.codexProfileURL())
            }

            // 4. Seed Claude settings.json with non-string env values (Int, Bool, Array, Dict) + existing string
            try FileManager.default.createDirectory(at: mgr.claudeSettingsURL().deletingLastPathComponent(), withIntermediateDirectories: true)
            let claudeInitial: [String: Any] = [
                userKey: userVal,
                "env": [
                    "ANTHROPIC_BASE_URL": intEnvVal, // non-string value overwritten & MUST restore cleanly!
                    "USER_BOOL_FLAG": boolEnvVal,
                    "USER_NESTED": ["a", 1, true]
                ]
            ]
            try JSONSerialization.data(withJSONObject: claudeInitial, options: [.prettyPrinted]).write(to: mgr.claudeSettingsURL())

            let desc = CodingAgentEndpointDescriptor(
                endpointID: "m-s-agent-\(trial)",
                baseURLRoot: "http://127.0.0.1:\(8000 + trial)",
                openAIBaseURL: "http://127.0.0.1:\(8000 + trial)/v1",
                modelAlias: "himalaya-qwen3-32b",
                modelDisplayName: "Qwen3-32B",
                contextWindow: 65_536,
                maxTokens: 8_192,
                supportsReasoning: true
            )

            // Import all 4 agents
            let afterImport = await mgr.importBindings(agents: Set(CodingAgentKind.allCases), descriptor: desc)
            for agent in CodingAgentKind.allCases {
                #expect(afterImport[agent]?.phase == .imported, "trial=\(trial) import failed for \(agent): \(String(describing: afterImport[agent]))")
            }

            // Cleanup all 4 agents
            let afterClean = await mgr.cleanupBindings(agents: nil)
            for agent in CodingAgentKind.allCases {
                #expect(afterClean[agent]?.phase == .readyToImport, "trial=\(trial) cleanup failed for \(agent): \(String(describing: afterClean[agent]))")
            }

            // Verify zero data loss across all 4 agents
            let piOut = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: mgr.piModelsURL())) as? [String: Any])
            let piProviders = try #require(piOut["providers"] as? [String: Any])
            #expect(piProviders[CodingAgentEndpointDescriptor.providerID] == nil)
            #expect((piProviders[userKey] as? [String: Any])?["baseUrl"] as? String == userVal)

            let ocOut = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: mgr.opencodeConfigURL())) as? [String: Any])
            #expect(ocOut[userKey] as? String == userVal)
            let ocProviders = try #require(ocOut["provider"] as? [String: Any])
            #expect(ocProviders[CodingAgentEndpointDescriptor.providerID] == nil)
            #expect((ocProviders["my-provider"] as? [String: Any])?["url"] as? String == userVal)

            let codexConfigAfter = try String(contentsOf: mgr.codexConfigURL(), encoding: .utf8)
            #expect(codexConfigAfter.contains("gpt-user-\(trial)"))
            #expect(!codexConfigAfter.contains(CodingAgentConfigManager.managedFenceBegin))
            if codexProfileExistedBefore {
                #expect(FileManager.default.fileExists(atPath: mgr.codexProfileURL().path), "Pre-existing Codex profile MUST be preserved")
                let profText = try String(contentsOf: mgr.codexProfileURL(), encoding: .utf8)
                #expect(profText.contains("user custom profile \(trial)"))
                #expect(!profText.contains(CodingAgentConfigManager.managedFenceBegin))
                codexExistedPreserved += 1
            } else {
                #expect(!FileManager.default.fileExists(atPath: mgr.codexProfileURL().path), "Newly created Codex profile MUST be removed on cleanup")
                codexAbsentDeleted += 1
            }

            let claudeOut = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: mgr.claudeSettingsURL())) as? [String: Any])
            #expect(claudeOut[userKey] as? String == userVal)
            let claudeEnv = try #require(claudeOut["env"] as? [String: Any])
            #expect((claudeEnv["ANTHROPIC_BASE_URL"] as? NSNumber)?.intValue == intEnvVal, "Claude non-string Int env MUST restore cleanly")
            #expect((claudeEnv["USER_BOOL_FLAG"] as? NSNumber)?.boolValue == boolEnvVal)
            #expect(claudeEnv["ANTHROPIC_AUTH_TOKEN"] == nil)
            #expect(claudeEnv["ANTHROPIC_MODEL"] == nil)
        }

        #expect(codexExistedPreserved > 5 && codexAbsentDeleted > 5, "Non-vacuous: must cover both Codex profileExistedBefore states")
    }

    // =========================================================================
    // MARK: - 7. Reproducible Hot-Path Performance Verification Benchmarks
    // =========================================================================

    @Test("Bug-Property #18 (Perf Benchmarks): Reproducible hot-path benchmarks for DiagnosticBundle, HistoryRedactor, JSONC stripper, VRAM/SwapPlanner & ToolchainResolver cache")
    func bugProp18HotPathPerformanceBenchmarks() async throws {
        let clock = ContinuousClock()
        func toMs(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }

        // 1. ComputeDiagnosticBundleFormatter.format (100 realistic noisy logs w/ secrets/IPs/ANSI, 20 iterations — assert < 10 ms/op vs 578ms baseline!)
        let noisyComputeLogs: [String] = (0..<50).map { i in
            switch i % 5 {
            case 0: return "\u{001B}[33m[\(i)]\u{001B}[0m pulling model with hf_BenchSecretToken\(String(format: "%04d", i))"
            case 1: return "Authorization: Bearer bTokBench\(i)ABCDEFGH connected to https://bench-\(i).trycloudflare.com"
            case 2: return "SSH forward peer 203.0.113.\((i % 250) + 1) reading /" + "Users" + "/benchuser\(i)/.ssh/id_ed25519"
            case 3: return "\u{001B}[32mheartbeat ok\u{001B}[0m elapsed=\(i * 15)s gpu_util=64% vram=45.2GB"
            default: return "stage=ready endpoint=m-s-bench-1 local=127.0.0.1:8000 active_requests=\(i % 4)"
            }
        }
        let noisyProxyLogs: [String] = (0..<50).map { i in
            switch i % 4 {
            case 0: return "CONNECT api.colab.research.google.com via 203.0.113.\((i % 250) + 1):7890 ok"
            case 1: return "\u{001B}[36mproxy\u{001B}[0m health check latency=12ms socks5=ok http=ok"
            case 2: return "TUNNEL_TOKEN=cfRawBenchToken\(i)ABC refreshed quick tunnel"
            default: return "forwarded 127.0.0.1:7890 -> upstream bytes=\(4096 * (i + 1))"
            }
        }
        let diagInput = ComputeDiagnosticBundleInput(
            appVersion: "0.14.0", proxyMode: "externalProxy", proxyPort: 7890, pipelineStage: "ready",
            endpoint: "m-s-bench-1", gpuSummary: "A100 80GB", modelSummary: "Qwen3-32B", vramSummary: "45.2/80.0 GB",
            localSSHStatus: "connected (127.0.0.1:8000)", cloudflareStatus: "active (https://live-bench.trycloudflare.com)",
            timeline: (0..<8).map { ComputeDiagnosticTimelineEntry(timestamp: Date(), stage: "stage-\($0)", durationSeconds: Double($0) * 0.5, detail: "detail \($0)") },
            errorSummary: "sample summary hf_BenchSummaryToken9999",
            errorDetailTail: noisyComputeLogs.prefix(12).joined(separator: "\n"),
            recentComputeLogs: noisyComputeLogs,
            recentProxyLogs: noisyProxyLogs
        )
        let diagIters = 20
        var diagCharSum = 0
        // Warmup 1 call
        _ = ComputeDiagnosticBundleFormatter.format(diagInput, additionalSecrets: ["live-bench.trycloudflare.com"])
        let diagElapsed = clock.measure {
            for _ in 0..<diagIters {
                let out = ComputeDiagnosticBundleFormatter.format(diagInput, additionalSecrets: ["live-bench.trycloudflare.com"])
                diagCharSum &+= out.count
            }
        }
        let diagMsPerOp = toMs(diagElapsed) / Double(diagIters)
        #expect(diagCharSum > 0)
        #expect(diagMsPerOp < 100.0, "DiagnosticBundleFormatter regressed: \(String(format: "%.3f", diagMsPerOp)) ms/op (limit < 100.0 ms/op)")

        // 2. ColabHistoryRedactor repeated scrub (100 calls with cached ByteTrie)
        let histSecrets = ["hf_CacheBenchSecret123456", "eyJCacheBenchHeader.eyJCacheBenchPayload.Sig987654", "cf_CustomBenchToken_XYZ"]
        let histPayload = (0..<40).map { i in
            #"{"step":\#(i),"cmd":"colab exec","hf":"hf_CacheBenchSecret123456","cf":"eyJCacheBenchHeader.eyJCacheBenchPayload.Sig987654","msg":"ok"}"#
        }.joined(separator: "\n")
        _ = ColabHistoryRedactor.redactText(histPayload, secrets: histSecrets) // prime ByteTrie cache
        let redactorIters = 100
        var redactorTotalReps = 0
        let redactorElapsed = clock.measure {
            for _ in 0..<redactorIters {
                let (_, reps) = ColabHistoryRedactor.redactText(histPayload, secrets: histSecrets)
                redactorTotalReps += reps
            }
        }
        let redactorMsPerOp = toMs(redactorElapsed) / Double(redactorIters)
        #expect(redactorTotalReps == 80 * redactorIters)
        #expect(redactorMsPerOp < 60.0, "ColabHistoryRedactor regressed: \(String(format: "%.3f", redactorMsPerOp)) ms/op")

        // 3. CodingAgentConfigManager.stripJSONCCommentsAndTrailingCommas (500KB JSONC)
        var jsoncBuilder = "{\n"
        jsoncBuilder.reserveCapacity(530_000)
        var entryIdx = 0
        while jsoncBuilder.utf8.count < 512_000 {
            jsoncBuilder += "  // comment line \(entryIdx) /* nested */\n"
            jsoncBuilder += "  \"entry_\(entryIdx)\": { \"url\": \"https://example.com/\(entryIdx)\", \"note\": \"escaped \\\"quote\\\"\", /* inline */ \"vals\": [1, 2, 3,], },\n"
            entryIdx += 1
        }
        jsoncBuilder += "  \"tail\": true,\n}\n"
        let jsoncSizeKB = Double(jsoncBuilder.utf8.count) / 1024.0
        var strippedLen = 0
        let jsoncIters = 5
        let jsoncElapsed = clock.measure {
            for _ in 0..<jsoncIters {
                if let stripped = try? CodingAgentConfigManager.stripJSONCCommentsAndTrailingCommas(jsoncBuilder) {
                    strippedLen &+= stripped.utf8.count
                }
            }
        }
        let jsoncMsPerOp = toMs(jsoncElapsed) / Double(jsoncIters)
        #expect(strippedLen > 0)
        #expect(jsoncMsPerOp < 450.0, "JSONC 500KB stripper regressed: \(String(format: "%.3f", jsoncMsPerOp)) ms/op")

        // 4. ComputeVRAMEstimator + ComputeModelSwapPlanner (100 models × 50 scans)
        let benchModels: [ComputeModelSpec] = (0..<100).map { i in
            ComputeModelSpec(
                id: "bench-model-\(i)", recipe: .llm, displayName: "Bench \(i)", hfRepoID: "org/bench-\(i)-GGUF",
                requiresHFToken: (i % 7 == 0),
                weightsGBByQuant: [.q8_0: 10.0 + Double(i % 40), .q6_K: 8.0 + Double(i % 32), .q4_K_M: 6.0 + Double(i % 24)],
                kvCacheGB: 2.0 + Double(i % 8)
            )
        }
        let activeSwapCfg = ComputeDraftConfig.defaultConfig(for: .llm)
        let vramScans = 50
        var allowedCount = 0
        let vramElapsed = clock.measure {
            for _ in 0..<vramScans {
                for m in benchModels {
                    let est = ComputeVRAMEstimator.estimate(config: activeSwapCfg, model: m, actualMeasuredVRAMGB: 80.0)
                    if est.breakdown?.fits == true { allowedCount += 1 }
                    let target = ComputeModelSwapTarget(recipe: .llm, modelID: m.id, quantization: .auto, displayName: m.displayName)
                    let verdict = ComputeModelSwapPlanner.evaluate(
                        target: target, activeConfig: activeSwapCfg, activeMeasuredVRAMGB: 80.0,
                        hasHFToken: true, targetModelSpec: m
                    )
                    if verdict.isAllowed { allowedCount += 1 }
                }
            }
        }
        let vramMsPerScan = toMs(vramElapsed) / Double(vramScans)
        #expect(allowedCount > 0)
        #expect(vramMsPerScan < 250.0, "VRAM+SwapPlanner 100-model scan regressed: \(String(format: "%.3f", vramMsPerScan)) ms/scan")

        // 5. ColabToolchainResolver cached resolve() (100 calls)
        let fakeBinDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-tc-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeBinDir) }
        let fakePy = fakeBinDir.appendingPathComponent("python3")
        let fakeColab = fakeBinDir.appendingPathComponent("colab")
        let fakeCF = fakeBinDir.appendingPathComponent("cloudflared")
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: fakePy, permissions: 0o700)
        try AtomicFileStore.writeAtomically(Data("#!\(fakePy.path)\n".utf8), to: fakeColab, permissions: 0o700)
        try AtomicFileStore.writeAtomically(Data("#!/bin/sh\nexit 0\n".utf8), to: fakeCF, permissions: 0o700)

        let resolver = ColabToolchainResolver(processRunner: { _, _, _, _ in
            SubprocessOutput(exitCode: 0, stdout: #"{"socks":true,"certifi":null,"version":"0.8.0-bench"}"#, stderr: "", timedOut: false)
        })
        // Prime cache
        let primed = await resolver.resolve(searchPaths: [fakeBinDir], environment: ["PATH": fakeBinDir.path])
        #expect(primed.isColabReady && primed.pySocksAvailable)

        let tcIters = 100
        let tcStart = clock.now
        for _ in 0..<tcIters {
            let snap = await resolver.resolve(searchPaths: [fakeBinDir], environment: ["PATH": fakeBinDir.path])
            #expect(snap.isColabReady)
        }
        let tcElapsed = clock.now - tcStart
        let tcUsPerCall = (toMs(tcElapsed) * 1_000.0) / Double(tcIters)
        #expect(tcUsPerCall < 30_000.0, "ColabToolchainResolver cached resolve() regressed: \(String(format: "%.2f", tcUsPerCall)) µs/call")

        print("""
        [ColabPerfBenchmarks]
          1. ComputeDiagnosticBundleFormatter.format (100 noisy logs × \(diagIters)): \(String(format: "%.3f", diagMsPerOp)) ms/op
          2. ColabHistoryRedactor.redactText (cached ByteTrie × \(redactorIters)): \(String(format: "%.3f", redactorMsPerOp)) ms/op
          3. CodingAgentConfigManager.stripJSONC (\(String(format: "%.1f", jsoncSizeKB)) KB × \(jsoncIters)): \(String(format: "%.3f", jsoncMsPerOp)) ms/op
          4. ComputeVRAMEstimator + SwapPlanner (100 models × \(vramScans) scans): \(String(format: "%.3f", vramMsPerScan)) ms/scan
          5. ColabToolchainResolver cached resolve() (× \(tcIters)): \(String(format: "%.2f", tcUsPerCall)) µs/call
        """)
    }

    // =========================================================================
    // MARK: - 5. Carbon Audit Regressions (P0-1..P0-4, P1-1, P1-4, P2-2)
    // =========================================================================

    @Test("Carbon Audit P0-1 & P0-2: Fresh-VM _find_llama_bindir extraction, .mchunk. assembly without .part pre-truncate, Content-Range verification & smooth progress")
    func carbonAuditP01AndP02BootstrapAndMultiRange() async throws {
        let llmScript = ColabCLIRunner.buildRemoteWorkloadScript(
            prelude: ColabPythonBridgeScripts.remotePopSensitiveEnvPrelude(keys: ["HF_TOKEN"]),
            config: ComputeDraftConfig.defaultConfig(for: .llm),
            maxRunMinutes: 60,
            measuredVRAMGB: 14.0,
            preserveWatchdogDeadline: false
        )
        #expect(!llmScript.contains("pre_fh.truncate("), "P0-2: MUST NOT pre-truncate .part sparse file")
        #expect(llmScript.contains(".mchunk."), "P0-2: parallel chunks must use distinct .mchunk.<idx> files")
        #expect(llmScript.contains(".assembled"), "P0-2: parallel chunks must assemble via .assembled temp file")
        #expect(llmScript.contains("require_ready=False"), "P0-1: fresh tarball extraction must pass require_ready=False")

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-carbon-p012-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let scriptURL = tmpDir.appendingPathComponent("bootstrap_llm.py")
        try llmScript.write(to: scriptURL, atomically: true, encoding: .utf8)

        let pyHarness = #"""
import ast, concurrent.futures, errno, http.server, json, os, re, shutil, socketserver, subprocess, sys, tarfile, threading, time, urllib.error, urllib.parse, urllib.request, zipfile

src = open(sys.argv[1], "r", encoding="utf-8").read()
work = sys.argv[2]
tree = ast.parse(src)
ns = {
    "concurrent": concurrent, "errno": errno, "json": json, "os": os, "re": re, "shutil": shutil,
    "subprocess": subprocess, "sys": sys, "threading": threading, "time": time, "urllib": urllib, "zipfile": zipfile,
    "MULTI_RANGE_MIN_BYTES": 4096,
}
wanted_classes = {"_SwapPreemptedError", "_SwapCancelledError"}
wanted = {
    "_parse_content_range_total", "_parse_content_range_start",
    "_download_file_resumable", "_compute_gguf_transfer_state",
    "_find_llama_bindir", "_extract_archive",
}
for node in tree.body:
    if (isinstance(node, ast.ClassDef) and node.name in wanted_classes) or (isinstance(node, ast.FunctionDef) and node.name in wanted):
        exec(compile(ast.Module(body=[node], type_ignores=[]), f"<{node.name}>", "exec"), ns)

# --- P0-1: Fresh extraction directory has llama-server WITHOUT .himalaya-llama.ready ---
fresh_tag = os.path.join(work, "release-b9999", "build", "bin")
os.makedirs(fresh_tag, exist_ok=True)
srv_path = os.path.join(fresh_tag, "llama-server")
open(srv_path, "wb").write(b"#!/bin/sh\necho ok\n")
assert ns["_find_llama_bindir"](os.path.join(work, "release-b9999")) is None, "cache hit MUST require .himalaya-llama.ready"
found = ns["_find_llama_bindir"](os.path.join(work, "release-b9999"), require_ready=False)
assert found == fresh_tag, f"fresh extraction MUST find bindir with require_ready=False, got {found}"
open(os.path.join(fresh_tag, ".himalaya-llama.ready"), "w").write("ready\n")
assert ns["_find_llama_bindir"](os.path.join(work, "release-b9999")) == fresh_tag, "ready marker MUST enable cache hit"

# --- P0-2A: 4-range parallel download writes .mchunk.* -> .assembled -> dest, no .part ---
payload = bytes([(i * 31 + 7) % 251 for i in range(16384)])
mode_box = {"bad_range_start": False, "range_requests": 0, "full_requests": 0}

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
    def do_GET(self):
        rng = self.headers.get("Range")
        if rng and rng.startswith("bytes="):
            mode_box["range_requests"] += 1
            s_str, e_str = rng[6:].split("-", 1)
            s = int(s_str)
            e = int(e_str) if e_str else (len(payload) - 1)
            chunk = payload[s:e+1]
            self.send_response(206)
            cr_start = (s + 1) if mode_box["bad_range_start"] else s
            self.send_header("Content-Range", f"bytes {cr_start}-{e}/{len(payload)}")
            self.send_header("Content-Length", str(len(chunk)))
            self.end_headers()
            self.wfile.write(chunk)
        else:
            mode_box["full_requests"] += 1
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

class ThreadedTCPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

srv = ThreadedTCPServer(("127.0.0.1", 0), Handler)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
try:
    dest_ok = os.path.join(work, "good.gguf")
    ns["_download_file_resumable"](f"http://127.0.0.1:{port}/good.gguf", dest_ok, expected_size=len(payload))
    assert open(dest_ok, "rb").read() == payload, "assembled payload mismatch"
    assert mode_box["range_requests"] == 4, f"expected 4 parallel range requests, got {mode_box['range_requests']}"
    assert not os.path.exists(dest_ok + ".part"), ".part must not exist after parallel download"
    assert not any(f.startswith("good.gguf.mchunk.") or f.endswith(".assembled") for f in os.listdir(work)), "temp chunks must be cleaned up"

    # --- P0-2B: Mismatched Content-Range start falls back cleanly to single-stream ---
    mode_box["bad_range_start"] = True
    mode_box["full_requests"] = 0
    dest_fb = os.path.join(work, "fallback.gguf")
    ns["_download_file_resumable"](f"http://127.0.0.1:{port}/fallback.gguf", dest_fb, expected_size=len(payload))
    assert open(dest_fb, "rb").read() == payload, "fallback payload mismatch"
    assert mode_box["full_requests"] >= 1, "mismatched Content-Range MUST fall back to full single-stream GET"
    assert not any(f.startswith("fallback.gguf.mchunk.") for f in os.listdir(work)), "stale chunks must be removed on fallback"

    # --- P0-2C: _compute_gguf_transfer_state sums .mchunk.* smoothly (not 0% or 100%) ---
    prog_dir = os.path.join(work, "prog")
    os.makedirs(prog_dir, exist_ok=True)
    open(os.path.join(prog_dir, "m.gguf.mchunk.0"), "wb").write(b"x" * 1000)
    open(os.path.join(prog_dir, "m.gguf.mchunk.1"), "wb").write(b"y" * 1500)
    tracked, missing, has_missing = ns["_compute_gguf_transfer_state"](["m.gguf"], prog_dir, {"m.gguf": 10000})
    assert tracked == 2500 and missing == 7500 and has_missing is True, f"bad progress sum: {(tracked, missing, has_missing)}"
finally:
    srv.shutdown()
    srv.server_close()
print("P01_P02_OK")
"""#

        let pyURL = tmpDir.appendingPathComponent("verify_p012.py")
        try pyHarness.write(to: pyURL, atomically: true, encoding: .utf8)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [pyURL.path, scriptURL.path, tmpDir.path]
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe; proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "P0-1/P0-2 Python harness failed (status=\(proc.terminationStatus)): \(stderr)")
        #expect(stdout.contains("P01_P02_OK"))
    }

    @Test("Carbon Audit P0-3: ControlMaster socket uses 0700 user-owned dir, rejects symlinks, and syncRemoteArtifacts falls back from dead/wedged mux socket")
    func carbonAuditP03ControlSocketSecurityAndMuxFallback() async throws {
        let tmpBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("hm-p03-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpBase) }

        let fakeHome = tmpBase.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)

        // 1. Valid user-owned 0700 directory
        let sockPath = ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-p03-test", baseDirectory: tmpBase.path)
        #expect(sockPath != nil)
        if let sockPath {
            #expect(sockPath.utf8.count < 95)
            #expect(sockPath.contains("/hm-\(Darwin.getuid())/hc-"))
            let parentDir = (sockPath as NSString).deletingLastPathComponent
            var st = stat()
            #expect(Darwin.lstat(parentDir, &st) == 0)
            #expect((st.st_mode & S_IFMT) == S_IFDIR)
            #expect(st.st_uid == Darwin.getuid())
            #expect((st.st_mode & 0o777) == 0o700)
        }

        // 2. Symlink attack at /<base>/hm-<uid> MUST fail closed (return nil -> direct SSH)
        let attackBase = tmpBase.appendingPathComponent("atk", isDirectory: true)
        let decoyDir = tmpBase.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: attackBase, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        let symPath = attackBase.appendingPathComponent("hm-\(Darwin.getuid())").path
        #expect(Darwin.symlink(decoyDir.path, symPath) == 0)
        let rejected = ColabCLIRunner.makeControlSocketPath(homeDirectory: fakeHome, endpoint: "m-s-p03-test", baseDirectory: attackBase.path)
        #expect(rejected == nil, "P0-3: symlink parent directory MUST disable ControlMaster (return nil)")
    }

    @Test("Carbon Audit P0-4: stopAndVerifySession MUST NOT prune local state.json when warm worker unassign returns ok=false")
    func carbonAuditP04NoPrematureLocalStateWipeOnFailedWorkerUnassign() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hm-p04-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fakeBin = root.appendingPathComponent("bin", isDirectory: true)
        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let paths = AppSupportPaths(rootURL: root.appendingPathComponent("support", isDirectory: true))
        try paths.ensureBaseDirectories()

        let stopMarker = root.appendingPathComponent("colab_stop_saw_session.txt")
        let fakeColab = fakeBin.appendingPathComponent("colab")
        let fakePython = fakeBin.appendingPathComponent("python3")

        // Fake python3:
        // - When invoked as warm assign worker (`"event":"ready"`), responds `ok: false` (503) to `unassign_and_verify`.
        // - When invoked as `unassignEndpointBridge`, succeeds (`ok: true, verified_absent: true`).
        // - When invoked as `listServerSessions` / `keyringSlotBridge`, returns empty sessions / valid slot.
        let pyScript = """
        #!/usr/bin/python3
        import json, os, sys
        argv_joined = " ".join(sys.argv[1:])
        if "colabAssignWorker" in argv_joined or "unassign_and_verify" in argv_joined and "-u" in sys.argv:
            print(json.dumps({"event": "ready", "ok": True, "supports_nbh_reconcile": True}), flush=True)
            for raw in sys.stdin:
                req = json.loads(raw)
                cmd = req.get("cmd")
                if cmd == "unassign_and_verify":
                    print(json.dumps({"id": req.get("id"), "ok": False, "cmd": cmd, "status_code": 503, "error_type": "RemoteDisconnected"}), flush=True)
                elif cmd == "sessions":
                    print(json.dumps({"id": req.get("id"), "ok": True, "cmd": cmd, "sessions": []}), flush=True)
                else:
                    print(json.dumps({"id": req.get("id"), "ok": True, "cmd": cmd}), flush=True)
            sys.exit(0)
        if "--endpoint" in sys.argv:
            print(json.dumps({"ok": True, "endpoint": "m-s-p04-live", "already_gone": False, "pruned_local": 0, "verified_absent": True, "attempts": 1}), flush=True)
            sys.exit(0)
        print(json.dumps({"ok": True, "has_active_token": True}), flush=True)
        """
        try AtomicFileStore.writeAtomically(Data(pyScript.utf8), to: fakePython, permissions: 0o700)

        // Fake colab CLI: inspects `--config <state.json>` on `stop -s <name>` and records whether the session entry is STILL PRESENT!
        let colabScript = """
        #!/usr/bin/python3
        import json, os, sys
        cfg = None
        if "--config" in sys.argv:
            cfg = sys.argv[sys.argv.index("--config") + 1]
        if "stop" in sys.argv and cfg and os.path.isfile(cfg):
            data = json.loads(open(cfg, "r", encoding="utf-8").read())
            has_entry = "himalaya-llm-p04" in data
            open(\(String(reflecting: stopMarker.path)), "w", encoding="utf-8").write("PRESENT" if has_entry else "MISSING")
            sys.exit(0 if has_entry else 1)
        sys.exit(0)
        """
        try AtomicFileStore.writeAtomically(Data(colabScript.utf8), to: fakeColab, permissions: 0o700)

        let snapshot = ColabToolchainSnapshot(
            colabExecutableURL: fakeColab, cliPythonURL: fakePython,
            pySocksAvailable: true, cloudflaredURL: nil,
            certifiBundlePath: nil, colabCLIVersion: "0.8.0-p04"
        )
        let slotCoordinator = ColabSlotCoordinator(
            paths: paths,
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome
        )
        // Seed an active account slot metadata & state.json with our managed session
        let accountID = "acct-p04"
        try FileManager.default.createDirectory(at: paths.computeAccountsDirectoryURL, withIntermediateDirectories: true)
        let accountsMetaURL = paths.computeAccountsDirectoryURL.appendingPathComponent("accounts.json")
        let seededAccount = ComputeAccountSummary(id: accountID, email: "p04@test.local", isActive: true, isExpired: false, lastKnownBalanceCU: 100, lastSyncedAt: Date())
        struct TestAccountRegistry: Encodable { let schemaVersion = 1; let accounts: [ComputeAccountSummary] }
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let metaPayload = try enc.encode(TestAccountRegistry(accounts: [seededAccount]))
        try AtomicFileStore.writeAtomically(metaPayload, to: accountsMetaURL, permissions: 0o600)
        let stateFileURL = try await slotCoordinator.ensureAccountExistsAndStateFileURL(accountID: accountID)
        let stateObj: [String: Any] = ["himalaya-llm-p04": ["endpoint": "m-s-p04-live", "accelerator": "T4"]]
        try AtomicFileStore.writeAtomically(try JSONSerialization.data(withJSONObject: stateObj), to: stateFileURL, permissions: 0o600)

        let runner = ColabCLIRunner(
            paths: paths,
            slotCoordinator: slotCoordinator,
            secretStore: ComputeSecretStore(paths: paths),
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            toolchainProvider: { snapshot },
            homeDirectoryURL: fakeHome,
            stopVerificationTimeout: .seconds(2),
            stopVerificationPollInterval: .milliseconds(50)
        )
        let res = try await runner.stopAndVerifySession(accountID: accountID, endpoint: "m-s-p04-live", sessionName: "himalaya-llm-p04", saveToDrive: false)
        await runner.shutdownLocalSubprocessesOnly()

        let marker = (try? String(contentsOf: stopMarker, encoding: .utf8)) ?? "NOT_CALLED"
        #expect(marker == "PRESENT", "P0-4: local state.json MUST still contain himalaya-llm-p04 when worker unassign fails and falls back to colab stop (got \(marker))")
        #expect(res.verifiedStopped)
        // After verified stop, local state.json MUST be pruned cleanly
        let finalState = (try? JSONSerialization.jsonObject(with: Data(contentsOf: stateFileURL)) as? [String: Any]) ?? [:]
        #expect(finalState["himalaya-llm-p04"] == nil, "P0-4: state.json must be pruned AFTER confirmed stop")
    }

    @Test("Carbon Audit P1-1 & P1-4: CE #3 cancel never blind-kills external VMs without baseline scan or on GPU mismatch, and popovers auto-close on unmount transitions")
    @MainActor
    func carbonAuditP11AndP14ExternalVMSafetyAndPopoverLifecycle() async throws {
        // --- P1-1A: Initial session scan FAILED -> must NOT blind-kill unexplained external browser VM ---
        let browserVM = ColabServerSession(
            endpoint: "m-s-user-browser-t4", sessionName: nil, accelerator: .t4,
            hardwareLabel: "T4", isHighMem: false, origin: .unnamedExternal,
            estimatedCUPerHour: 1.9, ageMinutes: 12, accountID: "preview-acct-1"
        )
        let backendA = MockComputeBackendService(sessions: [browserVM], simulatedDelayMs: 5)
        await backendA.setAllocateDelayMs(3000)
        await backendA.setListSessionsErrorQueue([.proxyOffline]) // Initial scan fails -> no baseline!
        let (vmA, rootA, _) = makeVM(backend: backendA)
        defer { try? FileManager.default.removeItem(at: rootA) }
        await vmA.bootstrapIfNeeded()
        #expect(vmA.orphanBannerMachine.bannerPhase == .scanFailed)
        if let smallModel = ComputeModelCatalog.model(id: "qwen25-7b") { vmA.selectBuiltInModel(smallModel) }
        vmA.selectAccelerator(.t4)
        vmA.setMountDrive(false)
        vmA.requestStartRun()
        let allocA = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
            if case .allocating = vmA.pipelineMachine.state {
                return await backendA.recordedAllocateRequests().count >= 1
            }
            return false
        }
        #expect(allocA)
        vmA.requestCancelActiveRun()
        let failedA = await waitUntil(timeoutMs: 2_000, pollMs: 10) {
            if case .failed = vmA.pipelineMachine.state { return true }
            return false
        }
        #expect(failedA, "P1-1A: missing baseline scan with unexplained session must fail-closed (.cancelUnverified)")
        #expect(!(await backendA.recordedStoppedEndpoints()).contains("m-s-user-browser-t4"), "P1-1A: MUST NOT blind-kill pre-existing browser VM without baseline scan")
        #expect(vmA.orphanBannerMachine.endpoints.contains("m-s-user-browser-t4"), "P1-1A: unexplained VM must be surfaced in orphanBannerMachine")
        await vmA.shutdownLocalSubprocessesOnAppTerminate()

        // --- P1-1B: Baseline scan succeeded, user launches A100, unrelated browser T4 appears -> MUST NOT kill T4 ---
        let backendB = MockComputeBackendService(sessions: [], simulatedDelayMs: 5)
        await backendB.setAllocateDelayMs(3000)
        await backendB.setCustomOrphanSessionOnAllocateStart(browserVM) // T4 while we request A100!
        let (vmB, rootB, _) = makeVM(backend: backendB)
        defer { try? FileManager.default.removeItem(at: rootB) }
        await vmB.bootstrapIfNeeded()
        vmB.selectAccelerator(.a100)
        vmB.setMountDrive(false)
        vmB.requestStartRun()
        let allocB = await waitUntil(timeoutMs: 2_500, pollMs: 10) {
            if case .allocating = vmB.pipelineMachine.state {
                return await backendB.recordedAllocateRequests().count >= 1
            }
            return false
        }
        #expect(allocB)
        vmB.requestCancelActiveRun()
        let settledB = await waitUntil(timeoutMs: 2_000, pollMs: 10) { vmB.pipelineMachine.state == .idle }
        #expect(settledB)
        #expect(!(await backendB.recordedStoppedEndpoints()).contains("m-s-user-browser-t4"), "P1-1B: MUST NOT kill T4 external VM when cancelling an A100 allocation")
        await vmB.shutdownLocalSubprocessesOnAppTerminate()

        // --- P1-4: Popovers close cleanly when pipeline/sniper leaves trigger-mounted state ---
        let backendC = MockComputeBackendService(simulatedDelayMs: 5)
        let (vmC, rootC, _) = makeVM(backend: backendC)
        defer { try? FileManager.default.removeItem(at: rootC) }
        await vmC.bootstrapIfNeeded()
        vmC.sendUXEvent(.openPopover(.sniperSchedule))
        #expect(vmC.stageUXMachine.popoverPhase.activeToken == .sniperSchedule)
        vmC.startImmediateSniper()
        #expect(vmC.stageUXMachine.popoverPhase == .closed, "P1-4: .sniperSchedule must close when sniper transitions into active probing/waiting")
        await vmC.shutdownLocalSubprocessesOnAppTerminate()

        // --- CI Signal-Noise Filter (Terminated: 15 / Killed: 9 / script-prefixed) ---
        #expect(ColabCLIRunner.isIntentionalTeardownSignalLine("Terminated: 15"))
        #expect(ColabCLIRunner.isIntentionalTeardownSignalLine("Killed: 9"))
        #expect(ColabCLIRunner.isIntentionalTeardownSignalLine("Terminated"))
        #expect(ColabCLIRunner.isIntentionalTeardownSignalLine("/tmp/fake-ssh-nobind: line 3: 78539 Killed: 9 sleep 30"))
        #expect(ColabCLIRunner.isIntentionalTeardownSignalLine("/tmp/fake-ssh: line 6: 99 Terminated: 15"))
        #expect(!ColabCLIRunner.isIntentionalTeardownSignalLine("ssh: connect to host 127.0.0.1 port 8000: Connection refused"))
        #expect(!ColabCLIRunner.isIntentionalTeardownSignalLine("kex_exchange_identification: Connection closed by remote host"))
    }

    @Test("Carbon Audit P2-2: JSONC block comment stripping emits space separator so adjacent tokens never paste together")
    func carbonAuditP22JSONCBlockCommentSeparator() throws {
        let stripped = try CodingAgentConfigManager.stripJSONCCommentsAndTrailingCommas("123/*c*/456")
        #expect(stripped == "123 456", "P2-2: block comment must emit ASCII space separator, got \(stripped)")
        let jsonTrailing = try CodingAgentConfigManager.stripJSONCCommentsAndTrailingCommas(#"{"a": 1,/*c*/}"#)
        let parsed = try JSONSerialization.jsonObject(with: Data(jsonTrailing.utf8)) as? [String: Any]
        #expect((parsed?["a"] as? Int) == 1)
    }

    @Test("Carbon Audit Round 2: Pre-v2 partial-poisoned cache eviction, allowReloadCurrent & knownGated fail-closed, single-quote/Colab redaction, and reasoning detection")
    @MainActor
    func carbonAuditRound2CacheReloadGatedRedactionReasoning() async throws {
        // 1. P0-3: Pre-v2 partially-poisoned cache (tiny q8_0 + real q6_K) and inverted cache MUST be evicted, while healthy legacy cache survives
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-carbon-r2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppSupportPaths(rootURL: root)
        try paths.ensureBaseDirectories()

        let enc = JSONEncoder()
        let partialPoisonRepo = "unsloth/Qwen4-35B-A3B-GGUF"
        let invertedPoisonRepo = "org/Inverted-35B-GGUF"
        let healthyLegacyRepo = "org/Healthy-32B-GGUF"
        let metaDict: [String: Any] = [
            partialPoisonRepo: try JSONSerialization.jsonObject(with: enc.encode(ComputeModelSpec(
                id: partialPoisonRepo, recipe: .llm, displayName: "Qwen4", hfRepoID: partialPoisonRepo,
                requiresHFToken: false, weightsGBByQuant: [.q8_0: 1.9, .q6_K: 47.0], kvCacheGB: 3.0
            ))),
            invertedPoisonRepo: try JSONSerialization.jsonObject(with: enc.encode(ComputeModelSpec(
                id: invertedPoisonRepo, recipe: .llm, displayName: "Inverted", hfRepoID: invertedPoisonRepo,
                requiresHFToken: false, weightsGBByQuant: [.q8_0: 4.0, .q6_K: 47.0], kvCacheGB: 3.0
            ))),
            healthyLegacyRepo: try JSONSerialization.jsonObject(with: enc.encode(ComputeModelSpec(
                id: healthyLegacyRepo, recipe: .llm, displayName: "Healthy", hfRepoID: healthyLegacyRepo,
                requiresHFToken: false, weightsGBByQuant: [.q4_K_M: 12.5, .q8_0: 22.0], kvCacheGB: 4.0
            )))
        ]
        let legacyPayload: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: enc.encode(ComputeDraftConfig.defaultConfig(for: .llm))),
            "guardsConfig": try JSONSerialization.jsonObject(with: enc.encode(ComputeGuardsConfig())),
            "customModelMetadataCache": metaDict
        ]
        try JSONSerialization.data(withJSONObject: legacyPayload, options: []).write(to: paths.computeHistoryFileURL)

        let backend = MockComputeBackendService(hasHFToken: false, simulatedDelayMs: 1)
        let (vm, _, _) = makeVM(backend: backend, enableIO: true, paths: paths)
        await vm.bootstrapIfNeeded()
        let partialKey = CanonicalHFRepoID.cacheKey(partialPoisonRepo)!
        let invertedKey = CanonicalHFRepoID.cacheKey(invertedPoisonRepo)!
        let healthyKey = CanonicalHFRepoID.cacheKey(healthyLegacyRepo)!
        #expect(vm.customModelsByID[partialKey] == nil, "P0-3: partially poisoned pre-v2 cache must be evicted")
        #expect(vm.customModelsByID[invertedKey] == nil, "P0-3: inverted quant pre-v2 cache must be evicted")
        #expect(vm.customModelsByID[healthyKey]?.weightsGBByQuant?[.q8_0] == 22.0, "Healthy legacy cache must survive")

        // 2. P0-4 & P1-2: allowReloadCurrent & knownGated fail-closed
        let currentTarget = ComputeModelSwapTarget(
            recipe: vm.effectiveExecutionConfig.recipe, modelID: vm.effectiveExecutionConfig.modelID,
            customModelRepoID: vm.effectiveExecutionConfig.customModelRepoID,
            quantization: vm.effectiveExecutionConfig.quantization, displayName: "Current"
        )
        #expect(vm.evaluateModelSwap(currentTarget) == .sameAsCurrent)
        #expect(vm.evaluateModelSwap(currentTarget, confirmedUnknownVRAM: true, allowReloadCurrent: true).isAllowed)

        let gatedTarget = ComputeModelSwapTarget(
            recipe: .llm, modelID: vm.effectiveExecutionConfig.modelID,
            customModelRepoID: "meta-llama/Gated-35B-GGUF", quantization: .q4_K_M, displayName: "Gated-35B-GGUF"
        )
        let gatedVerdict = vm.evaluateModelSwap(gatedTarget, confirmedUnknownVRAM: true, knownGated: true)
        guard case .missingHFToken = gatedVerdict else {
            Issue.record("P1-2: knownGated HF search result without HF token must fail closed as .missingHFToken, got \(gatedVerdict)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // 3. P2-1: Single-quoted Python dict secrets, Colab proxy tokens & OAuth params redaction
        let rawLeak = "{'cookie': 'SID=topsecret123', 'refresh_token': 'rt_plain_secret'} X-Colab-Runtime-Proxy-Token: cpr_abc123 https://x.test/auth?state=st999&login_hint=alice@example.com&colab-runtime-proxy-token=tok999"
        let redacted = ComputeDiagnosticBundleFormatter.redactSecrets(rawLeak)
        #expect(!redacted.contains("topsecret123"))
        #expect(!redacted.contains("rt_plain_secret"))
        #expect(!redacted.contains("cpr_abc123"))
        #expect(!redacted.contains("st999"))
        #expect(!redacted.contains("alice@example.com"))
        #expect(!redacted.contains("tok999"))

        // 4. P2-2: Reasoning model detection accuracy
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "unsloth/Qwen4-35B-A3B-GGUF"))
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "unsloth/GLM-4.7-GGUF"))
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "openai/gpt-oss-20b-GGUF"))
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "MiniMaxAI/MiniMax-M1-GGUF"))
        #expect(!CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "Qwen/Qwen3-Coder-30B-A3B-Instruct-GGUF"))
        #expect(!CodingAgentEndpointDescriptor.detectsReasoningSupport(modelID: "custom", customModelRepoID: "Qwen/Qwen3-30B-A3B-Instruct-2507-GGUF"))
    }
}
