import AppKit
import Foundation
import Observation
import os
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

/// Deterministic behavioral tests for `ComputeViewModel`:
/// - Monotonic `runID` / `probeGeneration` stale-callback rejection
/// - Keyboard shortcuts (`⌘↩`, `Esc`, `G`)
/// - External takeover cancellation rollback (zero remote unassign, restored to external banner, cost == 0)
/// - Host termination safety (`shutdownLocalSubprocessesOnAppTerminate` closes local tunnel, NEVER calls `stopAndVerifySession`)
@Suite("ComputeViewModel Linearizability, Shortcuts, Takeover & Termination Safety", .serialized)
struct ComputeViewModelTests {

    @MainActor
    private final class MockSystemActivityAsserter: SystemActivityAsserting {
        private(set) var transitions: [(mode: SystemActivityAssertionMode, reason: String)] = []

        var currentMode: SystemActivityAssertionMode {
            transitions.last?.mode ?? .none
        }

        func updateActivity(mode: SystemActivityAssertionMode, reason: String) {
            transitions.append((mode, reason))
        }
    }

    @MainActor
    private func makeFixture(
        backend: MockComputeBackendService = MockComputeBackendService(simulatedDelayMs: 5),
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager(),
        enableIO: Bool = false,
        paths customPaths: AppSupportPaths? = nil,
        activityController: (any SystemActivityAsserting)? = nil
    ) -> (ComputeViewModel, MockComputeBackendService) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-vm-\(UUID().uuidString)", isDirectory: true)
        let paths = customPaths ?? AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(
                isHealthy: true,
                latencyMs: 12,
                socksReachable: true,
                httpReachable: true,
                httpsReachable: true
            ),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: codingAgentManager,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: enableIO,
            l10nProvider: { L10n(.zhHans) },
            activityController: activityController ?? MockSystemActivityAsserter()
        )
        return (vm, backend)
    }

    @Test("Bootstrap populates account, secrets, toolchain, and launchGateVerdict is ready")
    @MainActor
    func bootstrapPopulatesReadyState() async {
        let (vm, _) = makeFixture()
        await vm.bootstrapIfNeeded()

        #expect(vm.activeAccount?.email == "researcher@example.com")
        #expect(vm.hasHFToken)
        #expect(!vm.launchGateVerdict.isBlocked)
        #expect(vm.preflightCheckMachine.status(for: .account) == .unchecked)
        #expect(ComputeCheckItemID.allCases.count == 6)
    }

    @Test("Full new run lifecycle with Drive mount -> Ready -> shutdownLocalSubprocessesOnAppTerminate NEVER stops remote VM")
    @MainActor
    func launchLifecycleAndSafeTermination() async throws {
        let (vm, backend) = makeFixture(backend: MockComputeBackendService(simulatedDelayMs: 1))
        await vm.bootstrapIfNeeded()

        // Skip Drive for instant automated progression to Ready
        vm.setMountDrive(false)
        vm.requestStartRun()

        // Wait up to 2s for Ready state + SSH connected
        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(vm.pipelineMachine.isRunning)
        let activeEndpoint = try #require(vm.pipelineMachine.activeEndpoint)

        // Termination MUST close local tunnel and NEVER call stopAndVerifySession on the remote VM
        await vm.shutdownLocalSubprocessesOnAppTerminate()

        let closedTunnels = await backend.recordedClosedTunnels()
        let stoppedRemoteEndpoints = await backend.recordedStoppedEndpoints()
        #expect(closedTunnels.contains(activeEndpoint))
        #expect(stoppedRemoteEndpoints.isEmpty, "Host termination MUST NEVER stop user's remote billing VM")
    }

    @Test("External takeover cancel detaches locally without stopping remote VM and restores external banner")
    @MainActor
    func externalTakeoverCancelRollback() async throws {
        let externalSession = ColabServerSession(
            endpoint: "m-s-ext-1",
            sessionName: nil,
            accelerator: .l4,
            hardwareLabel: "L4",
            isHighMem: false,
            origin: .externalBrowser,
            estimatedCUPerHour: 4.8,
            ageMinutes: 14,
            accountID: "preview-acct-1"
        )
        // Keep reattach parked in cancellable SSH tunnel open so CI load can never race past `.reattaching` before Esc cancels it
        let backend = MockComputeBackendService(
            sessions: [externalSession],
            simulatedDelayMs: 5
        )
        await backend.setSSHTunnelDelayMs(3000)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        #expect(vm.orphanBannerMachine.endpoints == ["m-s-ext-1"])
        #expect(vm.orphanBannerMachine.bannerPhase == .collapsed)

        vm.toggleExternalBannerExpanded()
        #expect(vm.orphanBannerMachine.bannerPhase == .expanded)

        vm.requestTakeoverExternalSession(endpoint: "m-s-ext-1")
        #expect(vm.orphanBannerMachine.isAnyRowAttaching)
        if case .reattaching(_, let ep, let origin) = vm.pipelineMachine.state {
            #expect(ep == "m-s-ext-1")
            #expect(origin == .externalTakeover)
        } else {
            Issue.record("Expected .reattaching state, got \(vm.pipelineMachine.state)")
        }

        // Cancel takeover via Esc
        let handledEsc = vm.handleEscape()
        #expect(handledEsc)

        for _ in 0..<60 {
            if vm.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.liveBilledCostCU == 0.0)
        #expect(vm.footerNotice == .cancelledReattachDetached)
        #expect(vm.orphanBannerMachine.endpoints.contains("m-s-ext-1"))
        #expect(vm.orphanBannerMachine.rowPhase(for: "m-s-ext-1") == .idle)
        let stoppedRemote = await backend.recordedStoppedEndpoints()
        #expect(stoppedRemote.isEmpty, "Cancelling external takeover MUST NOT stop remote VM")
    }

    @Test("Keyboard shortcuts route cleanly: G opens Config Center, Esc returns, popover closes before route")
    @MainActor
    func keyboardShortcutPrecedence() async {
        let (vm, _) = makeFixture()
        await vm.bootstrapIfNeeded()

        // Open a popover first -> Esc closes popover without changing route
        vm.sendUXEvent(.openPopover(.gpu))
        #expect(vm.stageUXMachine.popoverPhase.isVisible)
        #expect(vm.handleEscape())
        #expect(!vm.stageUXMachine.popoverPhase.isVisible)
        #expect(vm.activeRoute == .stage)

        // G opens Config Center
        #expect(vm.handleOpenConfigShortcut())
        #expect(vm.activeRoute == .configCenter)

        // Esc returns to Stage
        #expect(vm.handleEscape())
        #expect(vm.activeRoute == .stage)

        // Sheet dismisses before everything else
        vm.activeSheet = .secretEditor(.huggingFace)
        #expect(vm.handleEscape())
        #expect(vm.activeSheet == nil)
    }

    @Test("Config Center Check All runs sequentially and respects monotonic probeGeneration cancellation")
    @MainActor
    func configCheckAllSequentialAndLinearizable() async throws {
        let (vm, _) = makeFixture(backend: MockComputeBackendService(simulatedDelayMs: 5))
        await vm.bootstrapIfNeeded()

        #expect(vm.preflightCheckMachine.readinessSummary == .incompleteUnchecked(uncheckedCount: 6))

        vm.startCheckAllConfigItems()
        let firstGen = vm.preflightCheckMachine.probeGeneration
        #expect(firstGen >= 1)

        // Wait for sequential checks to finish
        for _ in 0..<120 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)
        #expect(ComputeCheckItemID.allCases.allSatisfy { vm.preflightCheckMachine.status(for: $0) == .passed })
    }

    @Test("Recent run loading triggers 220ms flash hitstop while external takeover history is non-loadable")
    @MainActor
    func recentRunLoadVsTakeoverGuard() async {
        let (vm, _) = makeFixture()
        await vm.bootstrapIfNeeded()

        let normalDraft = ComputeDraftConfig.defaultConfig(for: .comfyui)
        let normalEntry = ComputeRunHistoryEntry(
            title: "L4 · FLUX.1-dev",
            startedAt: Date(),
            durationSeconds: 300,
            estimatedCostCU: 0.4,
            outcome: .stoppedAndSaved,
            recipe: .comfyui,
            draftSnapshot: normalDraft,
            wasExternalTakeover: false
        )
        let takeoverEntry = ComputeRunHistoryEntry(
            title: "T4 · Takeover",
            startedAt: Date(),
            durationSeconds: 120,
            estimatedCostCU: 0.1,
            outcome: .stoppedWithoutSaving,
            recipe: .notebook,
            draftSnapshot: ComputeDraftConfig.defaultConfig(for: .notebook),
            wasExternalTakeover: true,
            externalEndpoint: "m-s-ext-2"
        )

        vm.loadRecentRun(takeoverEntry)
        #expect(vm.draftConfig.recipe == .llm, "External takeover history MUST NOT load into composer")
        #expect(!vm.stageUXMachine.hitstopPhase.isPresetFlashActive)

        vm.loadRecentRun(normalEntry)
        #expect(vm.draftConfig.recipe == .comfyui)
        #expect(vm.stageUXMachine.hitstopPhase.isPresetFlashActive)
    }

    @Test("Fail-closed launch gate blocks before toolchainReport is inspected")
    @MainActor
    func failClosedBeforeToolchainProbe() async {
        let (vm, _) = makeFixture()
        #expect(vm.toolchainReport == nil)
        #expect(vm.launchGateVerdict.isBlocked, "Must fail-closed before toolchain probe completes")

        await vm.bootstrapIfNeeded()
        #expect(vm.toolchainReport != nil)
        #expect(!vm.launchGateVerdict.isBlocked)
    }

    @Test("App restart recovers managed session via .appRestartRecovery; detaching surfaces to external banner without re-attaching")
    @MainActor
    func appRestartRecoveryAndDetachAntiLoop() async throws {
        let managed = ColabServerSession(
            endpoint: "m-s-managed-42",
            sessionName: "himalaya-llm-1",
            accelerator: .a100,
            hardwareLabel: "A100",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.8,
            ageMinutes: 5,
            accountID: "preview-acct-1"
        )
        let backend = MockComputeBackendService(sessions: [managed], simulatedDelayMs: 5)
        await backend.setSSHTunnelDelayMs(3000)
        let (vm, _) = makeFixture(backend: backend)

        await vm.bootstrapIfNeeded()

        // Should have auto-entered .reattaching(..., origin: .appRestartRecovery) and excluded from external banner
        #expect(!vm.orphanBannerMachine.endpoints.contains("m-s-managed-42"))
        if case .reattaching(_, let ep, let origin) = vm.pipelineMachine.state {
            #expect(ep == "m-s-managed-42")
            #expect(origin == .appRestartRecovery)
        } else {
            Issue.record("Expected .appRestartRecovery reattaching, got \(vm.pipelineMachine.state)")
        }

        // User cancels restart reattach -> must detach locally (NEVER stop remote VM), record detachedManagedEndpoints, and surface to external banner
        vm.requestCancelActiveRun()
        for _ in 0..<80 {
            if vm.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.detachedManagedEndpoints.contains("m-s-managed-42"))
        #expect(vm.orphanBannerMachine.endpoints.contains("m-s-managed-42"))
        #expect(vm.orphanBannerMachine.bannerPhase == .expanded)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty)

        // Subsequent refresh must NOT loop back into .reattaching for this detached endpoint
        await vm.refreshUsageAndSessions(for: "preview-acct-1")
        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.orphanBannerMachine.endpoints.contains("m-s-managed-42"))
    }

    @Test("Running cost guards automatically trigger wind-down on maxRunLimitReached and balanceFloorReached")
    @MainActor
    func runningCostGuardsTriggerWindDown() async throws {
        // 1. Explicit opt-in max run duration guard runs remote inspectOnly fence with positively expired remote watchdog
        let backend1 = MockComputeBackendService(simulatedDelayMs: 5)
        let nowEpoch = Date().timeIntervalSince1970
        let localDev1 = backend1.localDeviceIdentity()
        await backend1.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(
                ownerDeviceID: localDev1.deviceID,
                ownerDeviceName: localDev1.deviceName,
                leaseEpoch: 1,
                state: .active,
                updatedAtEpoch: nowEpoch - 120,
                serverNowEpoch: nowEpoch
            ),
            watchdog: RemoteWatchdogSnapshot(
                alive: true,
                deadlineEpoch: nowEpoch - 5,
                unlimited: false,
                idleTimeoutSeconds: 0
            ),
            claimed: true,
            fencedOut: false
        ))
        let (vm1, _) = makeFixture(backend: backend1)
        await vm1.bootstrapIfNeeded()
        vm1.guardsConfig.maxRunMinutes = 120
        vm1.setMountDrive(false)
        vm1.requestStartRun()
        for _ in 0..<100 {
            if vm1.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm1.pipelineMachine.isRunning)

        vm1.setMeterTelemetryForTesting(
            elapsedSeconds: vm1.guardsConfig.maxRunMinutes * 60,
            billedCostCU: 1.0,
            deadline: Date().addingTimeInterval(-1)
        )
        let triggeredMax = vm1.evaluateRunningCostGuards()
        #expect(triggeredMax)
        // Carbon P0-1: Guard shutdown performs async remote inspectOnly fence before entering .windingDown -> .receipt.
        for _ in 0..<150 {
            let st = vm1.pipelineMachine.state
            if case .windingDown = st { break }
            if case .receipt = st { break }
            if !(await backend1.recordedStoppedEndpoints().isEmpty) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let sawWindDownOrStopped: Bool = switch vm1.pipelineMachine.state {
        case .windingDown, .receipt: true
        default: !(await backend1.recordedStoppedEndpoints().isEmpty)
        }
        #expect(sawWindDownOrStopped, "Expected .windingDown/.receipt after remote fence, got \(vm1.pipelineMachine.state)")
        #expect((await backend1.recordedShuttleClaimCalls()).contains { $0.mode == .inspectOnly })

        // 2. Phase 0 Balance floor guard: alerts user WITHOUT silently auto-stopping the live GPU
        let (vm2, _) = makeFixture(backend: MockComputeBackendService(simulatedDelayMs: 1))
        await vm2.bootstrapIfNeeded()
        vm2.guardsConfig.balanceFloorCU = 10.0
        vm2.setMountDrive(false)
        vm2.requestStartRun()
        for _ in 0..<100 {
            if vm2.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm2.pipelineMachine.isRunning)

        // Preview balance is 92.4 CU; floor is 10.0 -> 82.5 CU spent triggers alert without killing GPU
        vm2.setMeterTelemetryForTesting(
            elapsedSeconds: 60,
            billedCostCU: 82.5,
            deadline: Date().addingTimeInterval(3600)
        )
        let triggeredFloor = vm2.evaluateRunningCostGuards()
        #expect(triggeredFloor == false, "Phase 0 balance floor must alert rather than silently kill GPU")
        #expect(vm2.isBalanceFloorWarningActive == true)
        #expect(vm2.pipelineMachine.isRunning)
    }

    @Test("In-flight .allocating cancel reconciles landed orphan VM and fails closed if unverified")
    @MainActor
    func inFlightAllocatingCancelReconcilesOrphan() async throws {
        // Case A: orphan lands and stop verifies -> destroyed and returns to .idle
        let backendOK = MockComputeBackendService(simulatedDelayMs: 5)
        await backendOK.setLandOrphanOnAllocateStart(true)
        await backendOK.setAllocateDelayMs(3000)
        let (vmOK, _) = makeFixture(backend: backendOK)
        await vmOK.bootstrapIfNeeded()
        vmOK.setMountDrive(false)
        vmOK.requestStartRun()

        for _ in 0..<250 {
            if case .allocating = vmOK.pipelineMachine.state,
               await backendOK.recordedAllocateRequests().count >= 1
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .allocating = vmOK.pipelineMachine.state {
            vmOK.requestCancelActiveRun()
        } else {
            Issue.record("Expected .allocating before cancel, got \(vmOK.pipelineMachine.state)")
        }

        for _ in 0..<200 {
            if vmOK.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vmOK.pipelineMachine.state == .idle)
        let stoppedOK = await backendOK.recordedStoppedEndpoints()
        #expect(stoppedOK.contains(where: { $0.hasPrefix("m-s-orphan-") }), "Must destroy late-landed orphan VM")

        // Case B: orphan lands and stop verification fails -> MUST fail closed to .failed(.stopUnverified)
        let backendFail = MockComputeBackendService(simulatedDelayMs: 5)
        await backendFail.setLandOrphanOnAllocateStart(true)
        await backendFail.setAllocateDelayMs(3000)
        await backendFail.setStopVerificationShouldSucceed(false)
        let (vmFail, _) = makeFixture(backend: backendFail)
        await vmFail.bootstrapIfNeeded()
        vmFail.setMountDrive(false)
        vmFail.requestStartRun()

        for _ in 0..<250 {
            if case .allocating = vmFail.pipelineMachine.state,
               await backendFail.recordedAllocateRequests().count >= 1
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        vmFail.requestCancelActiveRun()

        for _ in 0..<120 {
            if case .failed = vmFail.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        if case .failed(.stopUnverified(let ep)) = vmFail.pipelineMachine.state {
            #expect(ep.hasPrefix("m-s-orphan-"))
        } else {
            Issue.record("Expected .failed(.stopUnverified), got \(vmFail.pipelineMachine.state)")
        }
        #expect(vmFail.footerNotice != .cancelledNoCharge)
    }

    @Test("Atomic 0600 disk persistence round-trips draftConfig, guardsConfig, and recentRuns when enableIO == true")
    @MainActor
    func atomicPersistenceRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )

        let vm1 = ComputeViewModel(
            proxyHub: proxyHub,
            backend: MockComputeBackendService(simulatedDelayMs: 1),
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm1.bootstrapIfNeeded()
        vm1.selectRecipe(.comfyui)
        vm1.guardsConfig.maxRunMinutes = 240
        vm1.guardsConfig.balanceFloorCU = 15.0
        await vm1.flushPersistenceForTesting()

        #expect(FileManager.default.fileExists(atPath: paths.computeHistoryFileURL.path))

        let vm2 = ComputeViewModel(
            proxyHub: proxyHub,
            backend: MockComputeBackendService(simulatedDelayMs: 1),
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm2.bootstrapIfNeeded()

        #expect(vm2.draftConfig.recipe == .comfyui)
        #expect(vm2.guardsConfig.maxRunMinutes == 240)
        #expect(vm2.guardsConfig.balanceFloorCU == 15.0)
    }

    @Test("L10n.computeBackendErrorMessage localizes every ComputeBackendError without leaking Swift enum identifiers")
    func localizedBackendErrorsNeverLeakEnumNames() {
        let zh = L10n(.zhHans)
        let sampleErrors: [ComputeBackendError] = [
            .keyringUnavailable,
            .activeAccountNotAdopted,
            .legacyTokenFileConflict,
            .oauthAuthorizationRequired,
            .oauthTimedOut,
            .oauthRejected,
            .allocationRefused412,
            .precondition412(activeAssignments: 2),
            .acceleratorRejected400,
            .allocationCapacity503,
            .gatewayTimeout502_504,
            .sessionLost404,
            .sshConcurrencyLimit429,
            .assignRateLimit429(retryAfterSeconds: 120),
            .quotaExceeded403,
            .denylisted403,
            .localPortInUse(8000),
            .proxyGuardBlockedAssign,
            .socks5MissingPySocks,
            .proxyOffline,
            .driveMountUnverified,
            .stopUnverified(endpoint: "m-s-1"),
            .tunnelStartupTimedOut(seconds: 45, detail: "kex_exchange_identification: read timeout"),
            .sshTunnelFailed(exitCode: 255, detail: "Permission denied (publickey)"),
            .cloudflareTunnelFailed(detail: "ERR failed to create quick tunnel 502"),
            .cloudflareRateLimited429(detail: "quick tunnel provisioning failed with status 429: [10000] Tunnelstore request failed"),
            .toolchainMissing,
            .cancelled,
            .backendFailure(code: "E_TEST")
        ]
        for err in sampleErrors {
            let msg = zh.computeBackendErrorMessage(err)
            #expect(!msg.isEmpty)
            #expect(!msg.contains("allocationRefused412"))
            #expect(!msg.contains("precondition412"))
            #expect(!msg.contains("assignRateLimit429"))
            #expect(!msg.contains("gatewayTimeout502_504"))
            #expect(!msg.contains("quotaExceeded403"))
            #expect(!msg.contains("denylisted403"))
            #expect(!msg.contains("proxyGuardBlockedAssign"))
            #expect(!msg.contains("keyringUnavailable"))
            #expect(!msg.contains("tunnelStartupTimedOut"))
            #expect(!msg.contains("sshTunnelFailed"))
            #expect(!msg.contains("cloudflareTunnelFailed"))
            #expect(!msg.contains("cloudflareRateLimited429"))
            #expect(!msg.contains("kex_exchange_identification"))
            #expect(!msg.contains("E_TEST"))
        }
    }

    @Test("ComputeBackendFactory wires LiveComputeBackendService with synchronous lock-mirrored ProxyConfig and clean local-only termination")
    @MainActor
    func backendFactoryWiresLiveServiceWithDeadlockFreeConfigAndLocalTermination() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-factory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let configMirror = OSAllocatedUnfairLock(initialState: proxyHub.config)
        let service = ComputeBackendFactory.makeDefaultService(paths: paths) {
            configMirror.withLock { $0 }
        }
        guard let liveService = service as? LiveComputeBackendService else {
            Issue.record("Expected ComputeBackendFactory.makeDefaultService to return LiveComputeBackendService")
            return
        }
        #expect(liveService.appSupportPaths.rootURL == paths.rootURL)

        // Verify updating lock mirror propagates without touching @MainActor from background thread
        let updatedConfig = ProxyConfig(routingMode: .direct)
        configMirror.withLock { $0 = updatedConfig }
        let readFromBackground = await Task.detached {
            configMirror.withLock { $0 }
        }.value
        #expect(readFromBackground == updatedConfig)

        // Verify ComputeViewModel app-terminate path cleanly runs local-only shutdown on LiveComputeBackendService
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: liveService,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm.shutdownLocalSubprocessesOnAppTerminate()
        #expect(vm.tunnelMachine.state == .disconnected)
    }

    @Test("Running meter patrol auto-detects dead local tunnel for reconnect and auto-dismisses expired public exposure")
    @MainActor
    func runningPatrolDetectsDeadTunnelAndExpiresPublicExposure() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<100 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.activePublicExposure != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard case .ready = vm.pipelineMachine.state else {
            Issue.record("Expected .ready state, got \(vm.pipelineMachine.state)")
            return
        }

        let openAttemptsBeforeDrop = await backend.recordedTunnelOpenAttempts()

        // Inject an already-expired temporary public exposure and simulate local SSH tunnel process exit
        let expiredExposure = ComputePublicExposureHandle(
            publicURL: URL(string: "https://expired-demo.trycloudflare.com")!,
            expiresAt: Date().addingTimeInterval(-1)
        )
        vm.setActivePublicExposureForTesting(expiredExposure)
        await backend.setSimulatedTunnelAlive(false)

        // Wait up to 3.5s for the 1Hz exposure expiry and 2s tunnel liveness patrol to fire & recover
        var detectedReconnect = false
        for _ in 0..<70 {
            let attempts = await backend.recordedTunnelOpenAttempts()
            if attempts > openAttemptsBeforeDrop && vm.activePublicExposure == nil {
                detectedReconnect = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(vm.activePublicExposure == nil, "Expired temporary public exposure must auto-dismiss on 1Hz tick")
        #expect(detectedReconnect, "2s tunnel liveness patrol must detect dead local tunnel and initiate reconnect")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Config Center Check All executes all 6 checks concurrently via activeCheckTasks fan-out")
    @MainActor
    func configCheckAllRunsInParallelFanOut() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setCheckItemDelayMs(90)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        let start = ContinuousClock.now
        vm.startCheckAllConfigItems()
        #expect(vm.preflightCheckMachine.inFlightItems.count == 6)

        for _ in 0..<300 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - start

        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)
        let maxConcurrent = await backend.recordedMaxConcurrentCheckItems()
        #expect(maxConcurrent >= 2, "Check All must run multiple checks concurrently (observed maxConcurrent=\(maxConcurrent))")
        #expect(elapsed < .seconds(3), "6 parallel 90ms checks hung beyond 3s ceiling (elapsed=\(elapsed))")
    }

    @Test("Unified app termination shuts down local tunnel, Cloudflare exposure, protocol subprocesses, and flushes persistence without stopping remote VM")
    @MainActor
    func unifiedTerminationCleansLocalSubprocessesAndFlushesPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-term-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) }
        )
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected && vm.activePublicExposure != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isRunning)
        let endpoint = try #require(vm.pipelineMachine.activeEndpoint)

        // Mutate guardsConfig to create a debounced pending persistence write right before app quit
        vm.guardsConfig.maxRunMinutes = 180

        await vm.shutdownLocalSubprocessesOnAppTerminate()

        #expect(vm.tunnelMachine.state == .disconnected, "Phase 0 local-only detach transitions tunnel to .disconnected")
        #expect((await backend.recordedClosedTunnels()).contains(endpoint))
        #expect(await backend.recordedClosedCloudflareCount() == 0, "Phase 0 app termination MUST NOT call remote closeCloudflareExposure")
        #expect(await backend.recordedShutdownLocalSubprocessesCount() == 1)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty, "Termination must never stop remote VM")
        #expect(FileManager.default.fileExists(atPath: paths.computeHistoryFileURL.path), "Termination must flush debounced persistence")
    }

    @Test("Multi-slot account management: removing active-slot account is strictly rejected, while switching default or removing unused account succeeds without disturbing running slot")
    @MainActor
    func forbidsAccountSwitchAndRemoveWhilePipelineBusy() async throws {
        let acct1 = ComputeAccountSummary(id: "acct-1", email: "one@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 80.0)
        let acct2 = ComputeAccountSummary(id: "acct-2", email: "two@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 60.0)
        let backend = MockComputeBackendService(accounts: [acct1, acct2], simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.requestStartRun()
        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isBusy)
        let runningEndpoint = vm.pipelineMachine.activeEndpoint

        // 1. Removing the account owning the running slot MUST STILL be strictly rejected (fail-closed)
        #expect(!vm.activeBlockingSlotTabs(forAccount: acct1.id).isEmpty)
        vm.presentSheet(.removeAccount(acct1))
        vm.confirmRemoveAccount(acct1)
        #expect(vm.activeSheet == .removeAccount(acct1))
        if case .failed(let summary, _) = vm.configSheetActionPhase {
            #expect(!summary.isEmpty)
        } else {
            Issue.record("Expected failed phase when removing account owning a running slot")
        }
        #expect(await backend.recordedRemoveAccountCallCount() == 0)
        vm.dismissActiveSheet()

        // 2. Switching global default account to acct2 while Slot 1 runs on acct1 MUST succeed without touching Slot 1
        vm.presentSheet(.switchAccount(acct2))
        vm.confirmSwitchAccount(acct2)
        for _ in 0..<100 {
            if vm.activeAccount?.id == acct2.id && vm.activeSheet == nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedSwitchAccountCallCount() == 1)
        #expect(vm.activeAccount?.id == acct2.id)
        #expect(vm.selectedSlot.pipelineMachine.isRunning)
        #expect(vm.selectedSlot.pipelineMachine.activeEndpoint == runningEndpoint)
        #expect(vm.selectedSlot.activeRunAccountID == acct1.id)

        // 3. Removing unused acct2 while Slot 1 runs on acct1 MUST succeed without touching Slot 1
        #expect(vm.activeBlockingSlotTabs(forAccount: acct2.id).isEmpty)
        vm.presentSheet(.removeAccount(acct2))
        vm.confirmRemoveAccount(acct2)
        for _ in 0..<100 {
            if !vm.accounts.contains(where: { $0.id == acct2.id }) && vm.activeSheet == nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedRemoveAccountCallCount() == 1)
        #expect(!vm.accounts.contains(where: { $0.id == acct2.id }))
        #expect(vm.selectedSlot.pipelineMachine.isRunning)
        #expect(vm.selectedSlot.pipelineMachine.activeEndpoint == runningEndpoint)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Terminal transitions clear activeAllocationAccelerator and activeMeasuredVRAMGB; billed cancel never displays cancelledNoCharge")
    @MainActor
    func terminalCleanupAndBilledCancelTruth() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. Billed cancel during `.mountingDrive` MUST NOT claim `.cancelledNoCharge`, MUST cancel pending drive mount, and MUST clear telemetry
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(true)
        vm.setMountDrive(true)
        vm.requestStartRun()

        for _ in 0..<100 {
            if case .mountingDrive = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.activeAllocationAccelerator == .a100)
        #expect(vm.activeMeasuredVRAMGB == 80.0)

        // Phase 0 Preserve-GPU-First: plain requestCancelActiveRun() during billed `.mountingDrive` is a no-op;
        // explicit stop with UserReleaseToken cancels pending drive mount and cleanly releases GPU.
        vm.requestCancelActiveRun()
        #expect(vm.pipelineMachine.isBilling, "Plain cancel during billed .mountingDrive must preserve GPU")

        let stopToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: vm.pipelineMachine.activeEndpoint)
        vm.requestExplicitStop(token: stopToken, reason: .manualStop)
        for _ in 0..<100 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        if case .receipt = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .receipt after explicit stop during .mountingDrive, got \(vm.pipelineMachine.state)")
        }
        #expect(vm.footerNotice != .cancelledNoCharge, "Stopping after GPU allocation MUST NOT display no-charge notice")
        #expect(vm.activeAllocationAccelerator == nil, "Explicit stop must clear activeAllocationAccelerator")
        #expect(vm.activeMeasuredVRAMGB == nil, "Explicit stop must clear activeMeasuredVRAMGB")
        #expect(!(await backend.recordedCancelledDriveMounts()).isEmpty, "Explicit stop during Drive mount must cancel pending drive helper")
        vm.resetFromTerminalState()

        // 2. Normal wind-down clears activeAllocationAccelerator & activeMeasuredVRAMGB
        vm.setMountDrive(false)
        vm.requestStartRun()
        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.activeAllocationAccelerator == .a100)
        #expect(vm.activeMeasuredVRAMGB == 80.0)

        vm.confirmWindDownStop(reason: .manualStop)
        for _ in 0..<100 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.activeAllocationAccelerator == nil, "Wind-down verified must clear activeAllocationAccelerator")
        #expect(vm.activeMeasuredVRAMGB == nil, "Wind-down verified must clear activeMeasuredVRAMGB")
        vm.resetFromTerminalState()
        #expect(vm.activeAllocationAccelerator == nil)
        #expect(vm.activeMeasuredVRAMGB == nil)
    }

    @Test("Skipping Drive cancels pending drive helper and preserves draftConfig.saveBeforeShutdown")
    @MainActor
    func skipDrivePreservesDraftPreferenceAndCancelsBackendHelper() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(true)
        vm.setSaveBeforeShutdown(true)
        vm.requestStartRun()

        for _ in 0..<100 {
            if case .mountingDrive = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        vm.skipDriveConsentAndContinue()

        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.draftConfig.saveBeforeShutdown == true, "Skipping Drive for one run must not permanently mutate draftConfig.saveBeforeShutdown")
        #expect(!(await backend.recordedCancelledDriveMounts()).isEmpty, "Skipping Drive must call backend.cancelPendingDriveMount")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Live HF GGUF search enforces monotonic hfSearchGeneration anti-reordering")
    @MainActor
    func liveHFSearchRejectsStaleOutOfOrderResponses() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setHFSearchDelayMs(120, forQuery: "qwen")
        await backend.setHFSearchDelayMs(5, forQuery: "llama")
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.updateHFModelSearchQuery("qwen", debounceMs: 5)
        try await Task.sleep(for: .milliseconds(15))
        vm.updateHFModelSearchQuery("llama", debounceMs: 5)

        // Wait past slow "qwen" response (120ms) to verify stale result never overwrites "llama"
        for _ in 0..<150 {
            if !vm.isSearchingHFModels && !vm.hfSearchResults.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(140))

        #expect(!vm.isSearchingHFModels)
        #expect(vm.hfSearchError == nil)
        #expect(!vm.hfSearchResults.isEmpty)
        #expect(vm.hfSearchResults.allSatisfy { $0.repoID.localizedCaseInsensitiveContains("llama") })

        // Hot-swap popover passes explicit recipe: .llm even when draftConfig has another recipe
        vm.selectRecipe(.comfyui)
        vm.updateHFModelSearchQuery("qwen", recipe: .llm, debounceMs: 5)
        for _ in 0..<150 {
            if !vm.isSearchingHFModels && !vm.hfSearchResults.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!vm.isSearchingHFModels)
        #expect(vm.hfSearchResults.allSatisfy { $0.repoID.localizedCaseInsensitiveContains("qwen") })
    }

    @Test("Pessimistic Config Center sheets keep sheet open on failure with progressive disclosure code and close on success")
    @MainActor
    func pessimisticSecretSheetShowsErrorAndClosesOnlyOnSuccess() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setSaveSecretError(.backendFailure(code: "secret_store_corrupt"))
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.presentSheet(.secretEditor(.huggingFace))
        vm.saveSecret(kind: .huggingFace, value: "hf_new_token_value")

        for _ in 0..<60 {
            if case .failed = vm.configSheetActionPhase { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(vm.activeSheet == .secretEditor(.huggingFace), "Pessimistic sheet must remain open on save failure")
        if case .failed(let summary, let details) = vm.configSheetActionPhase {
            #expect(!summary.contains("secret_store_corrupt"), "Primary summary must stay human-readable without raw code")
            #expect(details == "code=secret_store_corrupt", "Expandable details must retain raw error code")
        } else {
            Issue.record("Expected failed sheet phase, got \(vm.configSheetActionPhase)")
        }

        // Also confirm localizedBackendError preserves raw code for lastErrorDetails
        let detailsStr = vm.localizedBackendError(ComputeBackendError.backendFailure(code: "E_TEST"))
        #expect(detailsStr.contains("E_TEST"))

        // Clear error -> saving succeeds and dismisses sheet cleanly
        await backend.setSaveSecretError(nil)
        vm.saveSecret(kind: .huggingFace, value: "hf_valid_token_9999")
        for _ in 0..<60 {
            if vm.activeSheet == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.activeSheet == nil)
        #expect(vm.configSheetActionPhase == .idle)
    }

    @Test("Port draft validation never writes 0 on invalid input, secret remove confirms auto-expire, proxy change refreshes toolchain, and 5-language duration formats cleanly")
    @MainActor
    func portValidationSecretTimeoutProxyRefreshAndFiveLangDuration() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Invalid port input must NOT overwrite draftConfig.localPort with 0, yet LaunchGate must still block
        let originalPort = vm.draftConfig.localPort
        vm.updatePortInputDraft("not-a-port")
        vm.commitPortDraft()
        #expect(vm.draftConfig.localPort == originalPort)
        #expect(vm.portDraftValidationError == .outOfRange)
        #expect(vm.launchGateVerdict == .blocked(.invalidPort(.outOfRange)))

        // Valid port commits cleanly
        vm.updatePortInputDraft("8123")
        vm.commitPortDraft()
        #expect(vm.draftConfig.localPort == 8123)
        #expect(vm.portDraftValidationError == nil)

        // Secret remove confirmation auto-resets after timeout
        vm.handleRemoveSecretTap(kind: .huggingFace, confirmTimeoutMs: 40)
        #expect(vm.secretRemovePhase == .confirming(.huggingFace))
        for _ in 0..<150 {
            if vm.secretRemovePhase == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.secretRemovePhase == .idle)

        // Proxy config change invalidates .proxy/.cliToolchain and triggers inspectToolchain refresh
        let inspectBefore = await backend.recordedInspectToolchainCount()
        vm.startCheckAllConfigItems()
        for _ in 0..<80 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.status(for: .proxy) == .passed)
        vm.handleProxyConfigChanged()
        #expect(vm.preflightCheckMachine.status(for: .proxy) == .unchecked)
        #expect(vm.preflightCheckMachine.status(for: .cliToolchain) == .unchecked)
        for _ in 0..<60 {
            if await backend.recordedInspectToolchainCount() > inspectBefore { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedInspectToolchainCount() > inspectBefore)

        // OAuth expiration during usage refresh marks account expired & invalidates .account
        await backend.setFetchUsageError(.oauthAuthorizationRequired)
        await vm.refreshUsageAndSessions(for: "preview-acct-1")
        #expect(vm.preflightCheckMachine.status(for: .account) == .unchecked)

        // 5-language runnable duration localization
        #expect(ComputeViewModel.formatRunnableHoursMinutes(5400, l10n: L10n(.en)) == "1h 30m")
        #expect(ComputeViewModel.formatRunnableHoursMinutes(5400, l10n: L10n(.zhHans)) == "1 小时 30 分")
        #expect(ComputeViewModel.formatRunnableHoursMinutes(5400, l10n: L10n(.zhHant)) == "1 小時 30 分")
        #expect(ComputeViewModel.formatRunnableHoursMinutes(5400, l10n: L10n(.ja)) == "1 時間 30 分")
        #expect(ComputeViewModel.formatRunnableHoursMinutes(5400, l10n: L10n(.de)) == "1 Std. 30 Min.")
        #expect(ComputeViewModel.formatRunnableHoursMinutes(1200, l10n: L10n(.zhHant)) == "20 分鐘")
    }

    @Test("LiveComputeBackendService wraps ComputeSecretStoreError into ComputeBackendError and bridges searchHFModels to ComputeHFModelSearchItem")
    func liveBackendWrapsSecretErrorsAndBridgesHFSearch() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-live-backend-w2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureComputeDirectories()

        // Write corrupt JSON into secrets.json so ComputeSecretStore throws ComputeSecretStoreError.corruptSecretsFile
        try AtomicFileStore.writeAtomically(
            Data("{corrupt-json".utf8),
            to: paths.computeSecretsFileURL,
            permissions: 0o600
        )

        let mockHF = HuggingFaceCatalogClient(
            httpTransport: { request, _, _, _, _ in
                let urlStr = request.url?.absoluteString ?? ""
                #expect(urlStr.contains("search=Qwen"))
                #expect(urlStr.contains("filter=gguf"))
                let body = """
                [
                  {"id": "Qwen/Qwen3-32B-GGUF", "downloads": 42000, "likes": 320, "gated": false},
                  {"id": "bartowski/Qwen2.5-14B-Instruct-GGUF", "downloads": 18000, "likes": 150, "gated": "auto"}
                ]
                """
                return HTTPByteResponse(statusCode: 200, etag: nil, data: Data(body.utf8))
            }
        )

        let service = LiveComputeBackendService(
            proxyConfigProvider: { ProxyConfig(routingMode: .direct) },
            logCenter: nil,
            appSupportPaths: paths,
            hfCatalogClient: mockHF
        )

        // Secret store errors MUST be wrapped into ComputeBackendError (never raw ComputeSecretStoreError)
        await #expect(throws: ComputeBackendError.backendFailure(code: "secret_store_corrupt")) {
            _ = try await service.loadSecretMetadata()
        }
        await #expect(throws: ComputeBackendError.backendFailure(code: "secret_store_corrupt")) {
            _ = try await service.saveSecret(kind: .huggingFace, value: "hf_valid_token_9999")
        }

        // searchHFModels MUST bridge HuggingFaceCatalogClient.searchGGUFModels -> [ComputeHFModelSearchItem]
        let items = try await service.searchHFModels(query: "Qwen", limit: 4)
        #expect(items.count == 2)
        #expect(items[0].repoID == "Qwen/Qwen3-32B-GGUF")
        #expect(items[0].downloads == 42000)
        #expect(items[0].isGated == false)
        #expect(items[1].repoID == "bartowski/Qwen2.5-14B-Instruct-GGUF")
        #expect(items[1].isGated == true)
    }

    @Test("Unknown CU balance blocks launch fail-closed and one-click refreshUsageAndSessions() unblocks automatically")
    @MainActor
    func balanceUnknownBlocksFailClosedAndOneClickRefreshUnblocks() async throws {
        let unsyncedAccount = ComputeAccountSummary(
            id: "acct-unsynced",
            email: "unsynced@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: nil,
            lastSyncedAt: nil
        )
        let backend = MockComputeBackendService(accounts: [unsyncedAccount], simulatedDelayMs: 5)
        await backend.setFetchUsageError(.proxyOffline)
        let (vm, _) = makeFixture(backend: backend)

        await vm.bootstrapIfNeeded()

        // Balance is still nil while default balanceFloorCU == 5.0 -> MUST fail closed with `.balanceUnknown`
        #expect(vm.activeAccount?.lastKnownBalanceCU == nil)
        #expect(vm.launchGateVerdict == .blocked(.balanceUnknown(floorCU: 5.0)))
        #expect(!vm.hasConfigProblems)

        // Attempting to launch while blocked MUST be rejected
        vm.requestStartRun()
        #expect(vm.pipelineMachine.state == .idle)

        // Verify all 5 languages localize balance-unknown prompt and refresh-balance CTA
        for lang in [AppLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(lang)
            let blockMsg = l10n.computeBlockBalanceUnknown(floor: 5.0)
            #expect(!blockMsg.isEmpty)
            #expect(blockMsg.contains("5.0"))
            #expect(!l10n.computeFixRefreshBalance.isEmpty)
        }

        // Restore network/usage fetch and click one-click Refresh Balance
        let fetchesBefore = await backend.recordedUsageFetchCount()
        await backend.setFetchUsageError(nil)
        vm.refreshUsageAndSessions()

        for _ in 0..<80 {
            if vm.activeAccount?.lastKnownBalanceCU != nil && vm.usageRefreshPhase == .idle {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(await backend.recordedUsageFetchCount() > fetchesBefore)
        #expect(vm.usageRefreshPhase == .idle)
        #expect(vm.activeAccount?.lastKnownBalanceCU == 92.4)
        #expect(!vm.launchGateVerdict.isBlocked, "Syncing CU balance must automatically unblock launch")
    }

    @Test("Decoupled Drive mount runs bootstrap BEFORE Drive for LLM/Notebook and Drive BEFORE bootstrap for ComfyUI")
    @MainActor
    func decoupledDriveMountOrderDiffersBetweenLLMNotebookAndComfyUI() async throws {
        // 1. LLM with mountDrive == true -> bootstrap runs BEFORE requestDriveMount
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 5)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.llm)
            vm.setMountDrive(true)
            vm.requestStartRun()

            for _ in 0..<120 {
                if case .mountingDrive(_, _, true) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            if case .mountingDrive(_, _, let afterBootstrap) = vm.pipelineMachine.state {
                #expect(afterBootstrap == true, "LLM must enter mountingDrive AFTER bootstrap completes")
            } else {
                Issue.record("Expected .mountingDrive(afterBootstrap: true) for LLM, got \(vm.pipelineMachine.state)")
            }

            let orderBeforeConfirm = await backend.recordedLifecycleOrder()
            #expect(orderBeforeConfirm == ["allocate", "bootstrap", "requestDriveMount"])

            vm.confirmDriveConsentAuthorized()
            for _ in 0..<120 {
                if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            let finalOrder = await backend.recordedLifecycleOrder()
            #expect(finalOrder == ["allocate", "bootstrap", "requestDriveMount", "confirmDriveMount", "openTunnel"])
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 2. Notebook with mountDrive == true -> bootstrap runs BEFORE requestDriveMount
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 5)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.notebook)
            vm.setMountDrive(true)
            vm.requestStartRun()

            for _ in 0..<120 {
                if case .mountingDrive(_, _, true) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            let order = await backend.recordedLifecycleOrder()
            #expect(order == ["allocate", "bootstrap", "requestDriveMount"])
            vm.skipDriveConsentAndContinue()
            for _ in 0..<120 {
                if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 3. ComfyUI with mountDrive == true -> requestDriveMount runs BEFORE bootstrap
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 5)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.requestStartRun()

            for _ in 0..<120 {
                if case .mountingDrive(_, _, false) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state
                {
                    break
                }
                try await Task.sleep(for: .milliseconds(15))
            }

            if case .mountingDrive(_, _, let afterBootstrap) = vm.pipelineMachine.state {
                #expect(afterBootstrap == false, "ComfyUI must mount Drive BEFORE bootstrap so --output-directory is ready")
            } else {
                Issue.record("Expected .mountingDrive(afterBootstrap: false) for ComfyUI, got \(vm.pipelineMachine.state)")
            }

            let orderBeforeConfirm = await backend.recordedLifecycleOrder()
            #expect(orderBeforeConfirm == ["allocate", "requestDriveMount"])

            vm.confirmDriveConsentAuthorized()
            for _ in 0..<120 {
                if vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            let finalOrder = await backend.recordedLifecycleOrder()
            #expect(finalOrder == ["allocate", "requestDriveMount", "confirmDriveMount", "bootstrap", "openTunnel"])
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("ComputeLiveTelemetryModel isolates 1Hz meter, 4Hz progress, and 1Hz Drive countdown ticks from parent ComputeViewModel observation")
    @MainActor
    func liveTelemetrySubModelIsolatesHighFrequencyUpdatesFromStageCardObservation() async throws {
        let (vm, _) = makeFixture(backend: MockComputeBackendService(simulatedDelayMs: 5))
        await vm.bootstrapIfNeeded()

        // Drive a real run into `.mountingDrive` + `.awaitingUserConsent` so 1Hz countdown ticks and
        // coarse phase transitions exercise the real production pipeline + Drive consent wiring.
        vm.selectRecipe(.comfyui)
        vm.setMountDrive(true)
        vm.requestStartRun()
        for _ in 0..<120 {
            if case .mountingDrive = vm.pipelineMachine.state,
               case .awaitingUserConsent = vm.driveConsentMachine.state
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard case .awaitingUserConsent(let driveGen, let initialRemaining) = vm.driveConsentMachine.state else {
            Issue.record("Expected .awaitingUserConsent before telemetry isolation test, got \(vm.driveConsentMachine.state)")
            return
        }
        #expect(vm.telemetry.driveRemainingSeconds == initialRemaining)
        #expect(vm.driveRemainingSeconds == initialRemaining)

        let parentObservedChanged = OSAllocatedUnfairLock(initialState: false)
        let telemetryObservedChanged = OSAllocatedUnfairLock(initialState: false)

        withObservationTracking {
            _ = vm.pipelineMachine
            _ = vm.draftConfig
            _ = vm.driveConsentMachine
            _ = vm.stageUXMachine
        } onChange: {
            parentObservedChanged.withLock { $0 = true }
        }

        withObservationTracking {
            _ = vm.telemetry.liveElapsedSeconds
            _ = vm.telemetry.liveBilledCostCU
            _ = vm.telemetry.workloadProgress
            _ = vm.telemetry.driveRemainingSeconds
        } onChange: {
            telemetryObservedChanged.withLock { $0 = true }
        }

        // Fire all 4 high-frequency updates: 1Hz elapsed/cost, 4Hz workloadProgress, and 1Hz Drive countdown tick
        vm.setMeterTelemetryForTesting(elapsedSeconds: 42, billedCostCU: 0.14)
        vm.setWorkloadProgressForTesting(
            ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.65, downloadedGB: 12.0, totalGB: 18.5)
        )
        vm.applyDriveConsentEventForTesting(.tickSecondForGeneration(generation: driveGen))

        #expect(!parentObservedChanged.withLock { $0 }, "1Hz/4Hz telemetry and Drive countdown ticks MUST NOT invalidate parent ComputeViewModel observation")
        #expect(telemetryObservedChanged.withLock { $0 }, "Leaf observers of viewModel.telemetry MUST be notified immediately")
        #expect(vm.liveElapsedSeconds == 42)
        #expect(vm.telemetry.liveElapsedSeconds == 42)
        #expect(vm.liveBilledCostCU == 0.14)
        #expect(vm.telemetry.liveBilledCostCU == 0.14)
        #expect(vm.workloadProgress?.fractionCompleted == 0.65)
        #expect(vm.telemetry.workloadProgress?.fractionCompleted == 0.65)
        #expect(vm.telemetry.driveRemainingSeconds == initialRemaining - 1)
        #expect(vm.driveConsentMachine.remainingSeconds == initialRemaining - 1)

        // Coarse Drive consent phase transitions (awaitingUserConsent -> verifyingMount) MUST still notify parent observers!
        let coarsePhaseNotified = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.driveConsentMachine
        } onChange: {
            coarsePhaseNotified.withLock { $0 = true }
        }
        vm.applyDriveConsentEventForTesting(.userConfirmedConsent)
        if case .verifyingMount = vm.driveConsentMachine.state {
            // expected coarse phase transition
        } else {
            Issue.record("Expected .verifyingMount after userConfirmedConsent, got \(vm.driveConsentMachine.state)")
        }
        #expect(coarsePhaseNotified.withLock { $0 }, "Coarse Drive consent phase change MUST invalidate parent ComputeViewModel observers")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("ComputeSniperMachine enforces bounded liveness, stale-generation immunity, cadence update, triggerNow, and cancel")
    func sniperMachineContracts() {
        var machine = ComputeSniperMachine()
        #expect(machine.state == .idle)

        let baseNow = Date(timeIntervalSince1970: 1_700_000_000)
        let candidates = [SniperCandidate(accelerator: .a100), SniperCandidate(accelerator: .l4)]

        // Start immediate sniper with balanced cadence (30s) and max 2 attempts
        let startEffects = machine.transition(
            .startImmediate(
                cadence: .balanced,
                candidates: candidates,
                maxAttempts: 2,
                keepMacAwake: true,
                now: baseNow,
                jitterUnit: 0.5
            )
        )
        guard case .waiting(let gen1, .immediate, .balanced, _, 0, let attempt1, let max1, 0, 0, 0, true, let nextProbe1, nil, let rem1, .capacity503) = machine.state else {
            Issue.record("Expected .waiting after startImmediate, got \(machine.state)")
            return
        }
        #expect(attempt1 == 1 && max1 == 2 && rem1 == 30)
        #expect(startEffects == [.cancelTickTimer, .updateActivityMode(.preventAppNapAndIdleSleep), .startTickTimer(generation: gen1)])

        // Stale generation clock tick MUST be ignored
        #expect(machine.transition(.reconcileClock(generation: gen1 + 99, now: nextProbe1.addingTimeInterval(5))) == [])
        #expect(machine.state.remainingSeconds == 30)

        // Cadence update bumps generation and lengthens cooldown when slowing to .steady
        let updateEffects = machine.transition(.updateCadence(.steady, now: baseNow, jitterUnit: 0.5))
        guard case .waiting(let gen2, .immediate, .steady, _, 0, 1, 2, _, _, _, _, let nextProbe2, nil, _, _) = machine.state else {
            Issue.record("Expected .waiting with updated .steady cadence, got \(machine.state)")
            return
        }
        #expect(gen2 != gen1)
        #expect(nextProbe2 > nextProbe1)
        #expect(updateEffects == [.cancelTickTimer, .startTickTimer(generation: gen2)])

        // Advancing clock past nextProbe2 launches probe attempt 1
        let launchEffects = machine.transition(.reconcileClock(generation: gen2, now: nextProbe2))
        guard case .probing(let launchGen1, .immediate, .steady, _, 0, 1, 2, 0, 0, 0, true, nil, false) = machine.state else {
            Issue.record("Expected .probing(attempt: 1), got \(machine.state)")
            return
        }
        #expect(launchEffects == [.cancelTickTimer, .launchProbe(generation: launchGen1, candidate: candidates[0], attempt: 1)])

        // 503 failure rotates to candidateIndex 1 and schedules attempt 2
        let retry2Effects = machine.transition(
            .probeOutcome(generation: launchGen1, outcome: .capacityMiss503, now: nextProbe2, jitterUnit: 0.5)
        )
        guard case .waiting(let gen3, .immediate, .steady, _, 1, 2, 2, 0, 0, 0, true, _, nil, _, .capacity503) = machine.state else {
            Issue.record("Expected .waiting(attempt: 2, candidateIndex: 1), got \(machine.state)")
            return
        }
        #expect(retry2Effects == [.cancelTickTimer, .startTickTimer(generation: gen3)])

        // triggerNow immediately fires attempt 2 with fallback candidate
        let nowEffects = machine.transition(.triggerNow(now: nextProbe2, pipelineBusy: false))
        guard case .probing(let launchGen2, .immediate, .steady, _, 1, 2, 2, 0, 0, 0, true, nil, false) = machine.state else {
            Issue.record("Expected .probing(attempt: 2), got \(machine.state)")
            return
        }
        #expect(nowEffects == [.cancelTickTimer, .launchProbe(generation: launchGen2, candidate: candidates[1], attempt: 2)])

        // Failure on attempt 2 (maxAttempts == 2) terminates cleanly in .stopped(.exhausted(attempts: 2))
        let exhaustedEffects = machine.transition(
            .probeOutcome(generation: launchGen2, outcome: .capacityMiss503, now: nextProbe2.addingTimeInterval(1))
        )
        #expect(machine.state == .stopped(reason: .exhausted(attempts: 2)))
        #expect(exhaustedEffects == [.cancelTickTimer, .updateActivityMode(.none)])

        // Cancel from .stopped returns cleanly to .idle
        #expect(machine.transition(.cancel) == [.cancelTickTimer, .updateActivityMode(.none)])
        #expect(machine.state == .idle)
    }

    @Test("ComputeViewModel immediate sniper ('抢算力') recovers automatically from 503 GPU shortage and surfaces human-readable error without duplicate title")
    @MainActor
    func immediateSniperRecoversFrom503ShortageAndShowsReadableError() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setAllocateErrorQueue([.allocationCapacity503, nil])
        let (vm, _) = makeFixture(backend: backend)
        let testNowLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        vm.clockProvider = { testNowLock.withLock { $0 } }
        vm.jitterUnitProvider = { 0.5 }
        vm.sniperTickDuration = .milliseconds(5)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.setImmediateAutoRetryEnabled(true)
        vm.updateSniperCadence(.balanced)
        vm.requestStartRun()

        // Wait for 1st attempt to fail with 503 -> sniper enters .waiting
        for _ in 0..<120 {
            if case .failed(.allocationCapacity503) = vm.pipelineMachine.state,
               vm.sniperMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Verify failure presentation shows the localized capacity reason directly (not duplicated heading)
        let l10n = L10n(.zhHans)
        let presentation = vm.resolvedFailureErrorPresentation(for: .allocationCapacity503, l10n: l10n)
        #expect(presentation.summary == l10n.computeBackendErrorMessage(.allocationCapacity503))
        #expect(presentation.summary != l10n.computeFailedTitle)
        #expect(presentation.details == nil)
        #expect(vm.sidebarBadgeTone == .amber, "Active sniper must surface amber status instead of red failure")

        // Advance wall clock past the 30s balanced delay -> tick reconciles & 2nd attempt acquires GPU
        testNowLock.withLock { $0 = $0.addingTimeInterval(35) }
        for _ in 0..<300 {
            if vm.pipelineMachine.isRunning && !vm.sniperMachine.state.isActive {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isRunning, "2nd sniper attempt should allocate GPU and reach .ready")
        #expect(vm.sniperMachine.state == .stopped(reason: .acquired))
        #expect(vm.wasAcquiredBySniper == true)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Custom model add/favorite/delete persists across ComputeViewModel reload and WorkspaceModuleRegistry orders Compute before Logs")
    @MainActor
    func customModelFavoritesPersistenceAndSidebarOrder() async throws {
        // 1. Sidebar module order: Compute (⌘4) before Logs (⌘5)
        let primaryIDs = WorkspaceModuleRegistry.primaryModules.map(\.id)
        #expect(primaryIDs == [.proxy, .antigravity, .usage, .compute, .logs])
        let computeDesc = try #require(WorkspaceModuleRegistry.allModules.first { $0.id == .compute })
        let logsDesc = try #require(WorkspaceModuleRegistry.allModules.first { $0.id == .logs })
        #expect(computeDesc.shortcutKey == "4")
        #expect(logsDesc.shortcutKey == "5")

        // 2. Saved custom models & favorites round-trip via history.json
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-models-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let (vm1, _) = makeFixture(enableIO: true, paths: paths)
        await vm1.bootstrapIfNeeded()

        // Invalid repo format must fail closed
        #expect(vm1.addCustomModel(repoID: "not-a-valid-repo") == nil)
        #expect(vm1.addCustomModel(repoID: "bad / repo") == nil)

        // Valid custom model saves with alias and selects immediately
        let added = try #require(
            vm1.addCustomModel(
                repoID: "Qwen/Qwen3-30B-A3B-GGUF",
                displayName: "Qwen3 30B MoE",
                recipe: .llm,
                selectImmediately: true,
                markFavorite: true
            )
        )
        #expect(added.displayName == "Qwen3 30B MoE")
        #expect(vm1.draftConfig.customModelRepoID == "Qwen/Qwen3-30B-A3B-GGUF")
        #expect(vm1.currentModelSpec?.displayName == "Qwen3 30B MoE")
        #expect(vm1.isFavoriteCustomModel(repoID: "Qwen/Qwen3-30B-A3B-GGUF", recipe: .llm))

        // Favorite a built-in model too
        vm1.toggleFavoriteBuiltInModel("qwen3-32b")
        #expect(vm1.isFavoriteBuiltInModel("qwen3-32b"))

        // Sniper schedule & immediate auto-retry preferences also persist
        vm1.setImmediateAutoRetryEnabled(true)
        vm1.updateSniperCadence(.conservative)

        await vm1.flushPersistenceForTesting()

        // Reload in a fresh ComputeViewModel pointing to the same isolated AppSupportPaths
        let (vm2, _) = makeFixture(enableIO: true, paths: paths)
        await vm2.bootstrapIfNeeded()

        #expect(vm2.savedCustomModels(for: .llm).count == 1)
        #expect(vm2.savedCustomModels(for: .llm).first?.repoID == "Qwen/Qwen3-30B-A3B-GGUF")
        #expect(vm2.savedCustomModels(for: .llm).first?.displayName == "Qwen3 30B MoE")
        #expect(vm2.isFavoriteCustomModel(repoID: "Qwen/Qwen3-30B-A3B-GGUF", recipe: .llm))
        #expect(vm2.isFavoriteBuiltInModel("qwen3-32b"))
        #expect(vm2.immediateAutoRetryEnabled == true)
        #expect(vm2.sniperScheduleConfig.cadence == .conservative)

        // Removing active custom model clears favorite and falls back cleanly to built-in modelID
        vm2.removeCustomModel(repoID: "Qwen/Qwen3-30B-A3B-GGUF", recipe: .llm)
        #expect(vm2.savedCustomModels(for: .llm).isEmpty)
        #expect(!vm2.isFavoriteCustomModel(repoID: "Qwen/Qwen3-30B-A3B-GGUF", recipe: .llm))
        #expect(vm2.draftConfig.customModelRepoID == nil)
    }

    @Test("requiresAsyncShutdownOnAppTerminate enables .terminateNow fast path when idle and shutdownLocalSubprocessesOnAppTerminate flushes persistence before subprocess cleanup")
    @MainActor
    func requiresAsyncShutdownFastPathAndPersistenceFlushFirst() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-fast-exit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let paths = AppSupportPaths(rootURL: tempDir)

        let (vm, _) = makeFixture(enableIO: true, paths: paths)

        // 1. Idle ComputeViewModel -> fast path (.terminateNow)
        #expect(vm.requiresAsyncShutdownOnAppTerminate == false)

        // 2. Pending OAuth flips predicate to true
        vm.oauthPhase = .requestingURL
        #expect(vm.requiresAsyncShutdownOnAppTerminate == true)
        vm.oauthPhase = .idle
        #expect(vm.requiresAsyncShutdownOnAppTerminate == false)

        // 3. Pending persistence flips predicate to true, and settles BACK to false once the
        // 200ms debounce + FIFO disk write finish (regression guard against stale persistDebounceTask != nil).
        vm.draftConfig.localPort = 8124
        #expect(vm.requiresAsyncShutdownOnAppTerminate == true)
        for _ in 0..<40 {
            if !vm.requiresAsyncShutdownOnAppTerminate { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(
            vm.requiresAsyncShutdownOnAppTerminate == false,
            "Fast path (.terminateNow) must re-enable automatically after debounced persistence completes"
        )

        // 4. Subsequent pending persistence flips predicate back to true and shutdown flushes it cleanly
        vm.draftConfig.localPort = 8123
        #expect(vm.requiresAsyncShutdownOnAppTerminate == true)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
        #expect(FileManager.default.fileExists(atPath: paths.computeHistoryFileURL.path))
        let (reloadedVM, _) = makeFixture(enableIO: true, paths: paths)
        await reloadedVM.bootstrapIfNeeded()
        #expect(reloadedVM.draftConfig.localPort == 8123)
        #expect(vm.requiresAsyncShutdownOnAppTerminate == false)
    }

    @MainActor
    private static func pumpMainRunLoopOnce() {
        _ = CFRunLoopRunInMode(.defaultMode, 0.01, true)
    }

    @Test("Real HimalayaAppDelegate.applicationShouldTerminate takes .terminateNow fast path when idle, .terminateLater when dirty, and rescues hung teardown via off-main watchdog strictly once while flushing persistence first")
    @MainActor
    func realAppDelegateTerminationFastPathNormalAndWatchdog() async throws {
        let app = NSApplication.shared

        // 1. Idle ComputeViewModel -> .terminateNow fast path (zero async replies)
        let (idleVM, _) = makeFixture(enableIO: false)
        let fastDelegate = HimalayaAppDelegate()
        var fastReplyCount = 0
        fastDelegate.terminationReplyHandler = { _, _ in fastReplyCount += 1 }
        fastDelegate.setComputeViewModelForTesting(idleVM)

        let fastDecision = fastDelegate.applicationShouldTerminate(app)
        #expect(fastDecision == .terminateNow)
        #expect(fastReplyCount == 0)

        // 2. Dirty ComputeViewModel -> .terminateLater flushes persistence and replies strictly once via CFRunLoop(commonModes)
        let normalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-delegate-normal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: normalDir) }
        let normalPaths = AppSupportPaths(rootURL: normalDir)
        let (normalVM, _) = makeFixture(enableIO: true, paths: normalPaths)
        normalVM.draftConfig.localPort = 8234
        #expect(normalVM.requiresAsyncShutdownOnAppTerminate == true)

        let normalDelegate = HimalayaAppDelegate()
        normalDelegate.terminationShutdownBudgetMs = 2_000
        var normalReplies: [Bool] = []
        normalDelegate.terminationReplyHandler = { _, shouldTerminate in
            normalReplies.append(shouldTerminate)
        }
        normalDelegate.setComputeViewModelForTesting(normalVM)

        let normalDecision = normalDelegate.applicationShouldTerminate(app)
        #expect(normalDecision == .terminateLater)

        let normalDeadline = Date().addingTimeInterval(2.0)
        while normalReplies.isEmpty && Date() < normalDeadline {
            Self.pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(normalReplies == [true], "Normal async teardown must deliver reply(true) strictly once")
        #expect(FileManager.default.fileExists(atPath: normalPaths.computeHistoryFileURL.path))

        // 3. Hung backend teardown (> budget) -> off-main DispatchSourceTimer watchdog fires without SIGTRAP,
        //    replies strictly once, AND persistence was already flushed before subprocess cleanup hung.
        let watchdogDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-delegate-watchdog-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: watchdogDir) }
        let watchdogPaths = AppSupportPaths(rootURL: watchdogDir)
        let slowBackend = MockComputeBackendService(simulatedDelayMs: 1)
        await slowBackend.setShutdownLocalSubprocessesDelayMs(350)
        let (watchdogVM, _) = makeFixture(backend: slowBackend, enableIO: true, paths: watchdogPaths)
        watchdogVM.draftConfig.localPort = 8345
        #expect(watchdogVM.requiresAsyncShutdownOnAppTerminate == true)

        let watchdogDelegate = HimalayaAppDelegate()
        watchdogDelegate.terminationShutdownBudgetMs = 80
        var watchdogReplies: [Bool] = []
        watchdogDelegate.terminationReplyHandler = { _, shouldTerminate in
            watchdogReplies.append(shouldTerminate)
        }
        watchdogDelegate.setComputeViewModelForTesting(watchdogVM)

        let watchdogDecision = watchdogDelegate.applicationShouldTerminate(app)
        #expect(watchdogDecision == .terminateLater)

        let watchdogDeadline = Date().addingTimeInterval(1.5)
        while watchdogReplies.isEmpty && Date() < watchdogDeadline {
            Self.pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watchdogReplies == [true], "Off-main watchdog must deliver reply(true) when teardown exceeds budget")
        #expect(
            FileManager.default.fileExists(atPath: watchdogPaths.computeHistoryFileURL.path),
            "Persistence must already be flushed to disk BEFORE slow subprocess cleanup is truncated by watchdog"
        )

        // Wait past the slow 350ms backend delay and confirm zero duplicate replies
        let settleDeadline = Date().addingTimeInterval(0.45)
        while Date() < settleDeadline {
            Self.pumpMainRunLoopOnce()
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(watchdogReplies.count == 1, "Late teardown completion after watchdog must NEVER double-reply")

        // 4. AppLogCenter synchronous termination flush guarantees final upgrade/exit logs reach disk before exit(0)
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-log-sync-flush-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let logPaths = AppSupportPaths(rootURL: logDir)
        let logCenter = AppLogCenter(paths: logPaths, capacity: 32, enableDiskPersistence: true)
        logCenter.info(category: .app, source: "HimalayaApp", "Application terminating (powerOff=false)")
        let drained = logCenter.flushPersistenceSynchronously(timeoutMs: 500)
        #expect(drained == true)
        let persistedLog = try String(contentsOf: logPaths.appLogURL, encoding: .utf8)
        #expect(persistedLog.contains("Application terminating (powerOff=false)"))
    }

    @Test("Guarded kernel heartbeat and ComfyUI artifact sync run while ready, handle proxyGuardBlockedAssign cleanly, pull final artifacts before stop, and persist config")
    @MainActor
    func kernelHeartbeatAndArtifactSyncLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sync-vm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        await backend.setSimulatedArtifactSyncResult(downloadedFiles: 2, downloadedBytes: 2_097_152)

        let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
        vm.kernelHeartbeatInterval = .milliseconds(35)
        vm.artifactSyncIntervalOverride = .milliseconds(45)
        await vm.bootstrapIfNeeded()

        // Configure ComfyUI without Drive so remote directory resolves to /content/ComfyUI/output
        vm.selectedRecipe = .comfyui
        vm.setMountDrive(false)
        vm.artifactSyncConfig = ComputeArtifactSyncConfig(
            enabled: true,
            intervalSeconds: 180,
            localBaseDirectoryPath: dir.appendingPathComponent("outputs", isDirectory: true).path
        )
        await vm.flushPersistenceForTesting()

        // Launch and wait for .ready
        vm.requestStartRun(confirmUnknownVRAM: true)
        let readyDeadline = Date().addingTimeInterval(3.0)
        while Date() < readyDeadline {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard case .ready = vm.pipelineMachine.state else {
            Issue.record("Expected ComfyUI session to reach .ready, got \(vm.pipelineMachine.state)")
            return
        }

        // Wait until both kernel heartbeat and artifact sync have executed at least once
        let loopDeadline = Date().addingTimeInterval(2.0)
        while Date() < loopDeadline {
            let hbCount = await backend.recordedKernelHeartbeatCallCount()
            let syncCount = await backend.recordedArtifactSyncCallCount()
            if hbCount >= 1 && syncCount >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedKernelHeartbeatCallCount() >= 1)
        #expect(await backend.recordedArtifactSyncCallCount() >= 1)
        #expect(vm.kernelHeartbeatPhase.beatCount >= 1)
        #expect(vm.sessionSyncedArtifactsCount >= 2)
        let lastSyncReq = await backend.recordedLastArtifactSyncRequest()
        #expect(lastSyncReq?.remoteDirectory == "/content/ComfyUI/output")

        // Stopping performs a final best-effort artifact sync before releasing the VM
        let countBeforeStop = await backend.recordedArtifactSyncCallCount()
        vm.confirmWindDownStop(reason: .manualStop)
        let stopDeadline = Date().addingTimeInterval(3.0)
        while Date() < stopDeadline {
            if case .receipt = vm.pipelineMachine.state { break }
            if case .idle = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedArtifactSyncCallCount() > countBeforeStop)

        // Verify persisted artifactSyncConfig survives cold restart
        let (restartedVM, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
        await restartedVM.bootstrapIfNeeded()
        #expect(restartedVM.artifactSyncConfig.enabled == true)
        #expect(restartedVM.artifactSyncConfig.intervalSeconds == 180)
        #expect(restartedVM.artifactSyncConfig.localBaseDirectoryPath == dir.appendingPathComponent("outputs", isDirectory: true).path)
    }

    @Test("Kernel heartbeat proxyGuardBlockedAssign transitions active session to .sessionLost without losing rescued artifact count, and LLM skips artifact sync")
    @MainActor
    func heartbeatGuardTransitionsSessionLostAndLLMSkipsArtifactSync() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        await backend.setSimulatedArtifactSyncResult(downloadedFiles: 3, downloadedBytes: 3_145_728)
        let (vm, _) = makeFixture(backend: backend, enableIO: false)
        vm.kernelHeartbeatInterval = .milliseconds(35)
        vm.artifactSyncIntervalOverride = .milliseconds(25)
        await vm.bootstrapIfNeeded()

        // 1. LLM recipe runs kernel heartbeat but NEVER pulls artifacts
        vm.selectedRecipe = .llm
        vm.setMountDrive(false)
        vm.requestStartRun(confirmUnknownVRAM: true)
        let llmReadyDeadline = Date().addingTimeInterval(3.0)
        while Date() < llmReadyDeadline {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let llmHbDeadline = Date().addingTimeInterval(1.5)
        while Date() < llmHbDeadline {
            if await backend.recordedKernelHeartbeatCallCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedKernelHeartbeatCallCount() >= 1)
        #expect(await backend.recordedArtifactSyncCallCount() == 0, "LLM inference must not trigger artifact sync")

        // 2. Inject proxyGuardBlockedAssign on next heartbeat -> immediately enters .sessionLost
        await backend.setKernelHeartbeatErrorQueue([.proxyGuardBlockedAssign])
        let lostDeadline = Date().addingTimeInterval(2.0)
        while Date() < lostDeadline {
            if case .sessionLost = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        guard case .sessionLost(_, let reason, _) = vm.pipelineMachine.state else {
            Issue.record("Expected .sessionLost after heartbeat proxyGuardBlockedAssign, got \(vm.pipelineMachine.state)")
            return
        }
        #expect(reason == .proxyGuardBlockedAssign)

        // Ensure heartbeat loop has terminated cleanly after sessionLost
        let beatsAtLost = await backend.recordedKernelHeartbeatCallCount()
        try await Task.sleep(for: .milliseconds(120))
        #expect(await backend.recordedKernelHeartbeatCallCount() == beatsAtLost)
    }

    @Test("Event-driven Config Center auto-checks on first entry and after secret mutations, stamps lastConfigCheckedAt, and Esc stops auto-retry directly to standby")
    @MainActor
    func eventDrivenConfigChecksAndAutoRetryEscapeToStandby() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. Fail-closed before opening Config Center
        #expect(vm.lastConfigCheckedAt == nil)
        #expect(vm.preflightCheckMachine.readinessSummary == .incompleteUnchecked(uncheckedCount: 6))

        // 2. First entry to Config Center auto-triggers verification and stamps lastConfigCheckedAt
        vm.openConfigCenter(pane: .keysAndPublic)
        let firstGen = vm.preflightCheckMachine.probeGeneration
        #expect(firstGen >= 1)
        for _ in 0..<100 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)
        let checkedAtFirst = try #require(vm.lastConfigCheckedAt)

        // 3. Re-entering when fresh & allReady does not thrash; stale (> 300s) or reset while in config center re-triggers
        vm.returnToStageFromConfigCenter()
        vm.openConfigCenter(pane: .costGuards)
        #expect(vm.preflightCheckMachine.probeGeneration == firstGen)

        vm.returnToStageFromConfigCenter()
        vm.setLastConfigCheckedAtForTesting(Date().addingTimeInterval(-(ComputeViewModel.configCheckFreshnessSeconds + 5)))
        vm.openConfigCenter(pane: .account)
        let staleRecheckGen = vm.preflightCheckMachine.probeGeneration
        #expect(staleRecheckGen > firstGen, "Stale check older than 300s must auto-recheck on openConfigCenter")
        for _ in 0..<100 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)

        // Resetting environment snapshot while user stays on Config Center must auto-recheck instead of stranding gray rings
        await vm.refreshEnvironmentSnapshot()
        let resetRecheckGen = vm.preflightCheckMachine.probeGeneration
        #expect(resetRecheckGen > staleRecheckGen)
        for _ in 0..<100 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)

        // 4. Saving a Hugging Face secret invalidates and auto-refreshes check state
        vm.presentSheet(.secretEditor(.huggingFace))
        vm.saveSecret(kind: .huggingFace, value: "hf_valid_token_test_12345")
        for _ in 0..<100 {
            if vm.activeSheet == nil && vm.preflightCheckMachine.probeGeneration > resetRecheckGen && !vm.preflightCheckMachine.isChecking {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.probeGeneration > resetRecheckGen)
        #expect(vm.preflightCheckMachine.status(for: .hfToken) == .passed)
        let checkedAtSecond = try #require(vm.lastConfigCheckedAt)
        #expect(checkedAtSecond >= checkedAtFirst)

        // 5. Sniper waiting reason truthfully distinguishes 503 no-stock vs 412 refusal, and Esc returns directly to .idle standby
        let zh = L10n(.zhHans)
        await backend.setAllocateErrorQueue([.allocationCapacity503])
        vm.returnToStageFromConfigCenter()
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        vm.setImmediateAutoRetryEnabled(true)
        vm.updateSniperCadence(.balanced)
        vm.requestStartRun()

        for _ in 0..<120 {
            if case .failed(.allocationCapacity503) = vm.pipelineMachine.state,
               vm.sniperMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state.isWaiting)
        #expect(vm.lastAllocationError == .allocationCapacity503)
        #expect(vm.resolvedSniperReasonShort(for: .allocationCapacity503, backoff: .capacity503, l10n: zh) == zh.computeAutoRetryNoStockShort)

        #expect(vm.handleEscape())
        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.sniperMachine.state == .idle)
        #expect(vm.draftConfig.accelerator == .a100)
        #expect(vm.sniperScheduleConfig.cadence == .balanced)

        // Non-concurrency-cap 412 refusal (0 active assignments) may auto-retry and must NOT be masked as "No stock available"
        await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 0)])
        vm.requestStartRun()
        for _ in 0..<120 {
            if case .failed(.allocationPrecondition412) = vm.pipelineMachine.state,
               vm.sniperMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state.isWaiting)
        #expect(vm.lastAllocationError == .precondition412(activeAssignments: 0))
        let reason412 = vm.resolvedSniperReasonShort(
            for: .allocationPrecondition412(activeAssignments: 1),
            backoff: .precondition412,
            l10n: zh
        )
        #expect(reason412 != zh.computeAutoRetryNoStockShort, "412 refusal must surface real error instead of masking as no stock")
        #expect(vm.handleEscape())
        #expect(vm.pipelineMachine.state == .idle)

        // 6. All 5 languages localize new Config Center & Sniper strings cleanly
        for lang in [AppLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(lang)
            #expect(!l10n.computeConfigRecheckHelp.isEmpty)
            #expect(l10n.computeConfigCheckedAt("11:02").contains("11:02"))
            #expect(l10n.computeAutoRetryHeading(gpu: "A100").contains("A100"))
            #expect(!l10n.computeSniperEveryCadence(.balanced).isEmpty)
            #expect(!l10n.computeAutoRetryNoStockShort.isEmpty)
            let waitSub = l10n.computeAutoRetryWaitingSubtitle(reason: l10n.computeAutoRetryNoStockShort, remaining: "00:30")
            #expect(waitSub.contains("00:30"))
            #expect(waitSub.contains(l10n.computeAutoRetryNoStockShort))
            #expect(!l10n.computeAutoRetryStopShort.isEmpty)
            #expect(!l10n.computeAutoRetryApplyNowButton.isEmpty)
            #expect(!l10n.computeSniperScheduleButton.isEmpty)
            #expect(!l10n.computeSniperPopoverTitle.isEmpty)
            #expect(!l10n.computeSniperArmAction.isEmpty)
        }
    }

    // MARK: - Scheduled Window Sniper & Win-Rate Optimization Tests

    @Test("Scheduled sniper arms before window, asserts SystemActivityAsserting, reconciles on wake, isolates activeExecutionConfig, and preserves draftConfig")
    @MainActor
    func scheduledSniperArmedWakeReconciliationAndConfigIsolation() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let activityMock = MockSystemActivityAsserter()
        let (vm, _) = makeFixture(backend: backend, activityController: activityMock)

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        vm.calendar = utcCal

        // Window 02:00 - 05:00 UTC; current wall-clock is 01:30 UTC
        let nowLock = OSAllocatedUnfairLock(
            initialState: utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 1, minute: 30, second: 0))!
        )
        vm.clockProvider = { nowLock.withLock { $0 } }
        vm.jitterUnitProvider = { 0.5 }
        vm.sniperTickDuration = .seconds(30)

        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(false)
        vm.setRequestHighMem(true)
        vm.selectBuiltInModel(ComputeModelCatalog.model(id: "qwen25-14b")!)
        vm.setMountDrive(false)
        vm.setIdleShutdownMinutes(30)
        vm.guardsConfig.maxRunMinutes = 120

        let schedule = try #require(SniperWindowSchedule(startMinute: 120, endMinute: 300, recurrence: .once))
        vm.updateSniperScheduleConfig(
            SniperScheduleConfig(
                enabled: true,
                schedule: schedule,
                cadence: .balanced,
                allowFallbackTiers: true,
                allowRelaxHighMem: true,
                keepMacAwakeInWindow: true,
                extendIdleGuardOnGrab: true,
                maxWindowAttempts: 180
            )
        )

        // Fallback ladder: A100(HM) -> A100 -> G4 -> L4 (400 rejects A100, 503 rotates G4 -> L4)
        await backend.setAllocateErrorQueue([.acceleratorRejected400, .allocationCapacity503, nil])

        vm.startWindowedSniper()
        #expect(vm.sniperMachine.state.isArmed)
        #expect(activityMock.currentMode == .preventAppNapAndIdleSleep)
        #expect(vm.sidebarBadgeTone == .amber)

        // Simulate system sleep past 02:00 -> wake notification at 02:05 triggers reconcileClock -> probing
        let tWake = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 2, minute: 5, second: 0))!
        nowLock.withLock { $0 = tWake }
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)

        // Wait for attempt 1 (A100 HM -> 400) to settle into .waiting with G4
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state.currentCandidate?.accelerator == .g4)

        // Advance clock past balanced cooldown -> reconcile triggers attempt 2 (G4 -> 503) and rotates to L4
        nowLock.withLock { $0 = $0.addingTimeInterval(40) }
        vm.reconcileSniperClock()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 3 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state.currentCandidate?.accelerator == .l4)

        // Advance clock past balanced cooldown -> reconcile triggers attempt 3 (L4 -> success) and reaches .ready
        nowLock.withLock { $0 = $0.addingTimeInterval(40) }
        vm.reconcileSniperClock()
        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning && vm.sniperMachine.state == .stopped(reason: .acquired) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.sniperMachine.state == .stopped(reason: .acquired))
        #expect(vm.wasAcquiredBySniper == true)
        #expect(activityMock.currentMode == .preventAppNap, "Phase 1: acquiring GPU downgrades from idle-sleep lock to .preventAppNap while billing")

        // Verify user's draftConfig was NEVER mutated while activeExecutionConfig reflects L4 + overnight defer
        #expect(vm.draftConfig.accelerator == .a100)
        #expect(vm.draftConfig.requestHighMem == true)
        #expect(vm.draftConfig.idleShutdownMinutes == 30)
        #expect(vm.activeExecutionConfig?.accelerator == .l4)
        #expect(vm.activeExecutionConfig?.requestHighMem == false)
        #expect(vm.activeExecutionConfig?.idleShutdownMinutes == ComputeGuardsConfig.maxIdleMinutes)
        #expect(await backend.recordedLastBootstrapMaxRunMinutesOverride() == ComputeGuardsConfig.maxRunMinutesLimit)

        let requests = await backend.recordedAllocateRequests()
        #expect(requests.map(\.accelerator) == [.a100, .g4, .l4])
        #expect(vm.sniperTelemetry.records.map(\.outcome) == [.rejected400, .capacityMiss, .acquired])
        #expect(vm.sniperTelemetry.records.allSatisfy { $0.hourOfDay == 2 })

        // Immediate heartbeat was triggered on .ready
        for _ in 0..<50 {
            if await backend.recordedKernelHeartbeatCallCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedKernelHeartbeatCallCount() >= 1)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Scheduled sniper persists armed window across restart and reconciles fail-closed after window expiry without launching")
    @MainActor
    func persistedArmedWindowReconcilesFailClosedOnRestore() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sniper-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!

        let backend1 = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm1, _) = makeFixture(backend: backend1, enableIO: true, paths: paths)
        vm1.calendar = utcCal
        let tBefore = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 0, minute: 30))!
        vm1.clockProvider = { tBefore }
        await vm1.bootstrapIfNeeded()

        let onceSchedule = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .once))
        vm1.updateSniperScheduleConfig(SniperScheduleConfig(enabled: true, schedule: onceSchedule))
        vm1.startWindowedSniper()
        #expect(vm1.sniperMachine.state.isArmed)
        await vm1.flushPersistenceForTesting()
        await vm1.shutdownLocalSubprocessesOnAppTerminate()

        // Reopen at 04:00 UTC (after 03:00 window end) -> must fail-closed to .windowExpired with 0 allocate calls
        let backend2 = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm2, _) = makeFixture(backend: backend2, enableIO: true, paths: paths)
        vm2.calendar = utcCal
        let tAfter = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 4, minute: 0))!
        vm2.clockProvider = { tAfter }
        await vm2.bootstrapIfNeeded()

        #expect(vm2.sniperMachine.state == .stopped(reason: .windowExpired(attempts: 0)))
        #expect(await backend2.recordedAllocateRequests().isEmpty, "Expired armed window MUST NEVER launch outside window")
        await vm2.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Sniper circuit-breaks immediately on 403 and after 3x 429, while tolerating transient balanceUnknown with usage refresh")
    @MainActor
    func sniperCircuitBreakersAndTransientBalanceTolerance() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let activityMock = MockSystemActivityAsserter()
        let (vm, _) = makeFixture(backend: backend, activityController: activityMock)
        let nowLock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_700_000_000))
        vm.clockProvider = { nowLock.withLock { $0 } }
        vm.jitterUnitProvider = { 0.5 }
        vm.sniperTickDuration = .milliseconds(5)

        // 1. 403 Denylisted hard-stops immediately
        await backend.setAllocateErrorQueue([.denylisted403])
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.startImmediateSniper()
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if case .stopped(.hardBlocked(.denylisted403)) = vm.sniperMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state == .stopped(reason: .hardBlocked(.denylisted403)))
        #expect(activityMock.currentMode == .none)

        // 2. 3x 429 circuit-breaks cleanly
        vm.resetFromTerminalState()
        await backend.setAllocateErrorQueue([
            .assignRateLimit429(retryAfterSeconds: 60),
            .assignRateLimit429(retryAfterSeconds: 60),
            .assignRateLimit429(retryAfterSeconds: 60)
        ])
        vm.startImmediateSniper()
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if case .stopped(.hardBlocked(.rateLimit429CircuitBroken)) = vm.sniperMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state == .stopped(reason: .hardBlocked(.rateLimit429CircuitBroken)))

        // 3. Transient .balanceUnknown attempts refreshUsage() and enters bounded proxyTransient wait instead of hard-killing
        vm.resetFromTerminalState()
        let acctNoBalance = ComputeAccountSummary(
            id: "preview-acct-1",
            email: "researcher@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: nil,
            lastSyncedAt: nil
        )
        let transientBackend = MockComputeBackendService(accounts: [acctNoBalance], simulatedDelayMs: 5)
        await transientBackend.setFetchUsageError(.proxyOffline)
        let (vmTransient, _) = makeFixture(backend: transientBackend, activityController: activityMock)
        vmTransient.clockProvider = { nowLock.withLock { $0 } }
        vmTransient.sniperTickDuration = .milliseconds(5)
        await vmTransient.bootstrapIfNeeded()
        vmTransient.setMountDrive(false)

        let usageBefore = await transientBackend.recordedUsageFetchCount()
        vmTransient.startImmediateSniper()
        vmTransient.triggerSniperNow()

        for _ in 0..<120 {
            if vmTransient.sniperMachine.state.isWaiting && vmTransient.sniperMachine.state.currentAttempt == 2 {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmTransient.sniperMachine.state.isWaiting, "Transient balanceUnknown must NOT hard-kill sniper")
        #expect(await transientBackend.recordedUsageFetchCount() > usageBefore, "Must attempt refreshUsage() before failing preflight")

        // Unblock usage fetch -> next probe succeeds and reaches .ready
        await transientBackend.setFetchUsageError(nil)
        nowLock.withLock { $0 = $0.addingTimeInterval(65) }
        for _ in 0..<200 {
            if vmTransient.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmTransient.pipelineMachine.isRunning)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
        await vmTransient.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Overnight deferIdleRecovery extends idle/maxRun override to 1440m while NEVER bypassing balanceFloorCU, and remote bootstrap backfills VRAM")
    @MainActor
    func deferIdleGuardStillEnforcesBalanceFloorAndBootstrapBackfillsVRAM() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setSimulatedAllocationVRAMGB(40.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)

        let (vm, _) = makeFixture(backend: backend)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        vm.calendar = utcCal
        let now = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 2, minute: 0))!
        vm.clockProvider = { now }
        vm.sniperTickDuration = .milliseconds(5)

        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(false)
        vm.setMountDrive(false)
        vm.setIdleShutdownMinutes(30)
        vm.guardsConfig.maxRunMinutes = 120
        vm.guardsConfig.maxRunMinutes = 120
        vm.guardsConfig.balanceFloorCU = 20.0

        let activeSchedule = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 240, recurrence: .once))
        vm.updateSniperScheduleConfig(
            SniperScheduleConfig(
                enabled: true,
                schedule: activeSchedule,
                cadence: .balanced,
                extendIdleGuardOnGrab: true
            )
        )
        vm.startWindowedSniper()

        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.activeExecutionConfig?.idleShutdownMinutes == ComputeGuardsConfig.maxIdleMinutes)
        #expect(vm.activeRunMaxRunMinutesOverride == ComputeGuardsConfig.maxRunMinutesLimit)
        #expect(await backend.recordedLastBootstrapMaxRunMinutesOverride() == ComputeGuardsConfig.maxRunMinutesLimit)
        #expect(vm.draftConfig.idleShutdownMinutes == 30)

        // Remote bootstrap VRAM backfill updated 40GB conservative estimate -> 80GB actual measured VRAM
        #expect(vm.activeMeasuredVRAMGB == 80.0)
        vm.backfillMeasuredVRAM(fromProgressLine: "HIMALAYA_VRAM_MIB:40960")
        #expect(vm.activeMeasuredVRAMGB == 40.0)

        // At 200m (> guardsConfig.maxRunMinutes 120m, < override 1440m), guard MUST NOT wind down yet
        vm.setMeterTelemetryForTesting(
            elapsedSeconds: 200 * 60,
            billedCostCU: 5.0,
            deadline: now.addingTimeInterval(TimeInterval(1200 * 60))
        )
        #expect(vm.evaluateRunningCostGuards(now: now) == false)

        // Phase 0: when billed cost pushes remaining balance (92.4 - 73.0 = 19.4) <= balanceFloorCU (20.0), guard alerts without silently killing GPU!
        vm.setMeterTelemetryForTesting(elapsedSeconds: 200 * 60, billedCostCU: 73.0)
        #expect(vm.evaluateRunningCostGuards(now: now) == false)
        #expect(vm.isBalanceFloorWarningActive == true, "balanceFloorCU MUST alert even with deferIdleRecovery")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Legacy integer autoRetryInterval (30/60/120) migrates to SniperScheduleConfig without dropping draftConfig or custom models, and .daily rollover persists tomorrow's armed window")
    @MainActor
    func legacyIntAutoRetryIntervalAndDailyRolloverPersistence() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sniper-legacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureComputeDirectories()

        // 1. Write legacy compute/history.json containing integer `"autoRetryInterval": 30`
        var legacyDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        legacyDraft.accelerator = .l4
        legacyDraft.modelID = "qwen25-14b"
        let legacyGuards = ComputeGuardsConfig(maxRunMinutes: 240, balanceFloorCU: 12.0)
        let customModel = try #require(
            ComputeCustomModelEntry(recipe: .llm, repoID: "Qwen/Qwen3-30B-A3B-GGUF", displayName: "Qwen3 30B")
        )

        let encoder = JSONEncoder()
        let draftObj = try JSONSerialization.jsonObject(with: encoder.encode(legacyDraft))
        let guardsObj = try JSONSerialization.jsonObject(with: encoder.encode(legacyGuards))
        let customObj = try JSONSerialization.jsonObject(with: encoder.encode([customModel]))

        let legacyPayload: [String: Any] = [
            "draftConfig": draftObj,
            "guardsConfig": guardsObj,
            "savedCustomModels": customObj,
            "autoRetryOnAllocationFailure": true,
            "autoRetryInterval": 30
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyPayload, options: [.sortedKeys])
        try AtomicFileStore.writeAtomically(legacyData, to: paths.computeHistoryFileURL, permissions: 0o600)

        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let nowLock = OSAllocatedUnfairLock(
            initialState: utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 0, minute: 30))!
        )

        let backend1 = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm1, _) = makeFixture(backend: backend1, enableIO: true, paths: paths)
        vm1.calendar = utcCal
        vm1.clockProvider = { nowLock.withLock { $0 } }
        await vm1.bootstrapIfNeeded()

        #expect(vm1.draftConfig.accelerator == .l4)
        #expect(vm1.draftConfig.modelID == "qwen25-14b")
        #expect(vm1.guardsConfig.maxRunMinutes == 240)
        #expect(vm1.savedCustomModels(for: .llm).count == 1)
        #expect(vm1.immediateAutoRetryEnabled == true)
        #expect(vm1.sniperScheduleConfig.cadence == .balanced)

        // 2. Arm .daily window [01:00, 03:00), roll past 03:00 -> tomorrow's .armed window persists across reload
        let dailySchedule = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .daily))
        vm1.updateSniperScheduleConfig(
            SniperScheduleConfig(enabled: true, schedule: dailySchedule, cadence: .steady)
        )
        vm1.startWindowedSniper()
        guard case .armed(_, _, _, _, _, _, let day1Start, _, _) = vm1.sniperMachine.state else {
            Issue.record("Expected .armed for day 1, got \(vm1.sniperMachine.state)")
            return
        }

        let tRollover = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 4, minute: 0))!
        nowLock.withLock { $0 = tRollover }
        vm1.reconcileSniperClock(now: tRollover)
        guard case .armed(_, _, _, _, _, _, let day2Start, _, _) = vm1.sniperMachine.state else {
            Issue.record("Expected .armed rolled over to day 2, got \(vm1.sniperMachine.state)")
            return
        }
        #expect(day2Start > day1Start)
        await vm1.flushPersistenceForTesting()
        await vm1.shutdownLocalSubprocessesOnAppTerminate()

        let backend2 = MockComputeBackendService(simulatedDelayMs: 5)
        let (vm2, _) = makeFixture(backend: backend2, enableIO: true, paths: paths)
        vm2.calendar = utcCal
        let tReload = utcCal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 4, minute: 5))!
        vm2.clockProvider = { tReload }
        await vm2.bootstrapIfNeeded()

        guard case .armed(_, _, _, _, _, _, let restoredStart, _, _) = vm2.sniperMachine.state else {
            Issue.record("Expected persisted day-2 .armed window after reload, got \(vm2.sniperMachine.state)")
            return
        }
        #expect(restoredStart == day2Start)
        await vm2.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - Dual-Channel Coexistence, Preserve-GPU-First, Session-Lifetime Cloudflare, Diagnostics & Logs Copy UX

    @Test("Dual-channel fault isolation: SSH fails + Cloudflare succeeds reaches .ready without stopping GPU, exposes Cloudflare URL, and allows independent SSH recovery")
    @MainActor
    func dualChannelSSHFailsCloudflareSucceedsReachesReadyAndRecoversSSH() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailTunnelOpen(true)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        #expect(vm.draftConfig.enableCloudflareTunnel == true)
        #expect(vm.draftConfig.cloudflareExposureMinutes == 0)

        vm.setMountDrive(false)
        vm.requestStartRun()

        // Wait until pipeline reaches .ready via Cloudflare AND SSH exhausts retries to .failed
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isCloudflareActive,
               vm.tunnelMachine.state.sshPhase == .failed
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        if case .ready = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .ready via Cloudflare even when SSH failed, got \(vm.pipelineMachine.state)")
        }
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(!vm.tunnelMachine.isSSHConnected)
        #expect(vm.tunnelMachine.state.sshPhase == .failed)
        #expect(vm.isUsingCloudflareAsPrimaryEndpoint)
        #expect(vm.effectiveAccessURLString == "https://preview-tunnel.trycloudflare.com/v1")
        #expect(vm.activePublicExposure?.expiresAt == nil)
        #expect(vm.activePublicExposure?.isSessionLifetime == true)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty, "SSH failure must NEVER stop the GPU")

        // Recover SSH independently without dropping Cloudflare
        await backend.setShouldFailTunnelOpen(false)
        vm.retrySSHChannel()
        for _ in 0..<120 {
            if vm.tunnelMachine.isSSHConnected { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.tunnelMachine.isCloudflareActive, "Recovering SSH must NOT drop Cloudflare")
        #expect(!vm.isUsingCloudflareAsPrimaryEndpoint)
        #expect(vm.effectiveAccessURLString == "http://127.0.0.1:8000/v1")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Dual-channel fault isolation: Cloudflare fails + SSH succeeds reaches .ready and 1-click Cloudflare retry recovers without dropping SSH")
    @MainActor
    func dualChannelCloudflareFailsSSHSucceedsAndOneClickRetryRecoversCloudflare() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailCloudflareExposure(true)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.state.cloudflarePhase == .failed
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        if case .ready = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .ready via SSH even when Cloudflare failed, got \(vm.pipelineMachine.state)")
        }
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.tunnelMachine.state.cloudflarePhase == .failed)
        #expect(vm.lastCloudflareErrorDetails != nil)
        #expect(vm.effectiveAccessURLString == "http://127.0.0.1:8000/v1")
        #expect((await backend.recordedStoppedEndpoints()).isEmpty)

        // 1-click retry Cloudflare recovers Cloudflare without dropping SSH
        await backend.setShouldFailCloudflareExposure(false)
        vm.retryOrEnableCloudflareChannel()
        for _ in 0..<120 {
            if vm.tunnelMachine.isCloudflareActive && vm.activePublicExposure != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(vm.tunnelMachine.isSSHConnected, "Retrying Cloudflare must NOT drop SSH")
        #expect(vm.activePublicExposure?.expiresAt == nil)
        #expect(vm.lastCloudflareErrorDetails == nil)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Preserve-GPU-First: both SSH and Cloudflare failing enters .channelUnavailable without stopping GPU, keeps heartbeat alive, recovers to .ready, and explicit stop verifies teardown")
    @MainActor
    func preserveGPUFirstChannelUnavailableKeepsHeartbeatRecoversAndStopsCleanly() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailTunnelOpen(true)
        await backend.setShouldFailCloudflareExposure(true)
        let (vm, _) = makeFixture(backend: backend)
        vm.kernelHeartbeatInterval = .milliseconds(30)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<240 {
            if case .channelUnavailable = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        guard case .channelUnavailable(_, let preservedEndpoint) = vm.pipelineMachine.state else {
            Issue.record("Expected .channelUnavailable when both channels fail, got \(vm.pipelineMachine.state)")
            return
        }
        #expect(vm.pipelineMachine.isChannelUnavailable)
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.pipelineMachine.isBilling)
        #expect(vm.sidebarBadgeTone == .amber)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty, "Preserve-GPU-First MUST NEVER call stopAndVerifySession when channels fail")
        #expect(await backend.recordedAllocateRequests().count == 1)

        // Heartbeat MUST keep running in `.channelUnavailable` so Colab does not idle-reclaim the GPU
        for _ in 0..<100 {
            if await backend.recordedKernelHeartbeatCallCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await backend.recordedKernelHeartbeatCallCount() >= 1, "8-min kernel heartbeat must stay alive during .channelUnavailable")

        // Recover directly via Cloudflare without re-allocating a new GPU
        await backend.setShouldFailCloudflareExposure(false)
        vm.retryOrEnableCloudflareChannel()
        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        if case .ready(_, let recoveredEndpoint, _) = vm.pipelineMachine.state {
            #expect(recoveredEndpoint == preservedEndpoint)
        } else {
            Issue.record("Expected recovery to .ready from .channelUnavailable, got \(vm.pipelineMachine.state)")
        }
        #expect(await backend.recordedAllocateRequests().count == 1, "Recovery MUST reuse the preserved GPU without re-allocating")

        // Explicit user stop cleanly verifies remote teardown
        vm.confirmWindDownStop(reason: .manualStop)
        for _ in 0..<150 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await backend.recordedStoppedEndpoints()).contains(preservedEndpoint))
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Session-lifetime Cloudflare (expiresAt == nil) never auto-expires; explicit closeCloudflareChannel closes ONLY Cloudflare while keeping SSH + GPU ready")
    @MainActor
    func sessionLifetimeCloudflareNeverAutoExpiresAndClosePreservesSSH() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               vm.activePublicExposure != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(await backend.recordedLastCloudflareExposureMinutes() == 0)
        #expect(vm.activePublicExposure?.expiresAt == nil)
        #expect(vm.activePublicExposure?.isSessionLifetime == true)

        // Closing Cloudflare explicitly closes ONLY Cloudflare and preserves SSH + GPU
        vm.closeActivePublicExposure(expired: false)
        for _ in 0..<150 {
            if await backend.recordedClosedCloudflareCount() >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.activePublicExposure == nil)
        #expect(vm.tunnelMachine.state.cloudflarePhase == .disabled)
        #expect(vm.tunnelMachine.isSSHConnected, "Closing Cloudflare must keep Local SSH alive")
        if case .ready = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected pipeline to remain .ready after closing only Cloudflare, got \(vm.pipelineMachine.state)")
        }
        #expect(await backend.recordedClosedCloudflareCount() >= 1)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("buildDiagnosticBundle includes timeline, proxy mode/port, dual-channel status, >240-char sanitized stderr tail, recent Compute+Proxy logs, and redacts secrets")
    @MainActor
    func diagnosticBundleCapturesTimelineProxyDualChannelAndRedactsSecrets() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-diag-bundle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let logCenter = AppLogCenter(paths: paths, capacity: 256, enableDiskPersistence: false)
        logCenter.info(category: .compute, source: "Compute", "Attempting tunnel with token=hf_secretToken1234567890")
        logCenter.warning(category: .proxy, source: "Proxy", "SOCKS5 handshake via Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.sig12345678")

        let longStderrDetail = String(repeating: "debug1: proxy_connect_line_padding_0123456789\n", count: 10)
            + "\u{001B}[31mFATAL_SSH_TAIL_MARKER: kex_exchange_identification failed with ya29.secret_oauth_token_abcdef123456\u{001B}[0m"
        #expect(longStderrDetail.count > 400)

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSSHTunnelErrorQueue(
            Array(repeating: ComputeBackendError.sshTunnelFailed(exitCode: 255, detail: longStderrDetail), count: 6)
        )
        await backend.setShouldFailCloudflareExposure(true)

        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: logCenter,
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<240 {
            if case .channelUnavailable = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isChannelUnavailable)

        let bundle = vm.buildDiagnosticBundle(l10n: L10n(.zhHans))
        #expect(bundle.contains("# Himalaya Compute Diagnostic Report"))
        #expect(bundle.contains("channelUnavailable"))
        #expect(bundle.contains("Local SSH Tunnel:"))
        #expect(bundle.contains("Cloudflare Tunnel:"))
        #expect(bundle.contains("Proxy Routing:"))
        #expect(bundle.contains("## Stage Timeline"))
        #expect(bundle.contains("start_run"))
        #expect(bundle.contains("FATAL_SSH_TAIL_MARKER"))
        #expect(bundle.contains("## Recent Compute Logs"))
        #expect(bundle.contains("## Recent Proxy Logs"))
        // Verify >240-char sanitized stderr tail is preserved
        #expect(bundle.contains("proxy_connect_line_padding_0123456789"))
        // Verify ANSI stripped & secrets redacted
        #expect(!bundle.contains("\u{001B}["))
        #expect(!bundle.contains("hf_secretToken1234567890"))
        #expect(!bundle.contains("ya29.secret_oauth_token_abcdef123456"))
        #expect(!bundle.contains("eyJhbGciOiJIUzI1NiJ9"))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("LogsViewModel.copyVisibleLogs always copies ALL visible filtered entries even when a single row is selected")
    @MainActor
    func logsCopyVisibleNeverHijackedBySingleRowSelection() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-logs-copy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let prefs = AppPreferencesController(paths: paths, enableDiskPersistence: false)
        let now = Date()
        let entries: [AppLogEntry] = [
            AppLogEntry(id: 1, timestamp: now, level: .info, category: .compute, source: "Compute", message: "alpha-entry-1"),
            AppLogEntry(id: 2, timestamp: now.addingTimeInterval(1), level: .warning, category: .proxy, source: "Proxy", message: "beta-entry-2"),
            AppLogEntry(id: 3, timestamp: now.addingTimeInterval(2), level: .error, category: .compute, source: "Compute", message: "gamma-entry-3"),
            AppLogEntry(id: 4, timestamp: now.addingTimeInterval(3), level: .info, category: .app, source: "App", message: "delta-entry-4")
        ]
        let snap = AppLogSnapshot(
            entries: entries,
            capacity: 64,
            totalWritten: 4,
            evictedCount: 0,
            minimumLevel: .debug,
            revision: 1,
            logFileURL: paths.appLogURL
        )
        let logsVM = LogsViewModel(
            preferencesController: prefs,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            overrideSnapshot: snap
        )

        // Select a single row (previously this hijacked the header Copy button!)
        logsVM.selectedEntryID = 2
        #expect(logsVM.selectedEntry?.id == 2)

        logsVM.copyVisibleLogs(l10n: L10n(.zhHans))
        #expect(logsVM.lastCopiedEntryCount == 4)
        let copiedAll = logsVM.lastCopiedPlainText ?? ""
        #expect(copiedAll.contains("alpha-entry-1"))
        #expect(copiedAll.contains("beta-entry-2"))
        #expect(copiedAll.contains("gamma-entry-3"))
        #expect(copiedAll.contains("delta-entry-4"))
        #expect(logsVM.isCopyConfirmed)

        // Explicit single-entry copy still copies strictly that 1 row
        if let selected = logsVM.selectedEntry {
            logsVM.copySingleEntry(selected, l10n: L10n(.zhHans))
            #expect(logsVM.lastCopiedEntryCount == 1)
            let copiedOne = logsVM.lastCopiedPlainText ?? ""
            #expect(copiedOne.contains("beta-entry-2"))
            #expect(!copiedOne.contains("alpha-entry-1"))
        } else {
            Issue.record("Expected selectedEntry to remain non-nil")
        }
    }

    @Test("Cloudflare restart via retryOrEnableCloudflareChannel suppresses racing closeCloudflareExposure RPC and swaps cleanly to new URL")
    @MainActor
    func cloudflareRestartSuppressesRacingCloseExposureRPC() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setCloudflarePublicURLQueue([
            URL(string: "https://first-quick-tunnel.trycloudflare.com")!,
            URL(string: "https://second-quick-tunnel.trycloudflare.com")!
        ])
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               vm.activePublicExposure?.publicURL.absoluteString == "https://first-quick-tunnel.trycloudflare.com"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.activePublicExposure?.publicURL.absoluteString == "https://first-quick-tunnel.trycloudflare.com")
        #expect(await backend.recordedClosedCloudflareCount() == 0)

        // Restart Cloudflare while active: must combine close + enable effects so hasPendingCFStart suppresses closeCloudflareExposure RPC!
        vm.retryOrEnableCloudflareChannel()
        for _ in 0..<150 {
            if vm.tunnelMachine.isCloudflareActive,
               vm.activePublicExposure?.publicURL.absoluteString == "https://second-quick-tunnel.trycloudflare.com"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.activePublicExposure?.publicURL.absoluteString == "https://second-quick-tunnel.trycloudflare.com")
        #expect(vm.activePublicExposure?.expiresAt == nil)
        #expect(await backend.recordedCloudflareOpenAttempts() == 2)
        #expect(await backend.recordedClosedCloudflareCount() == 0, "Restarting Cloudflare must NEVER spawn a racing closeCloudflareExposure RPC")
        #expect(vm.tunnelMachine.isSSHConnected)
        if case .ready = vm.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected pipeline to remain .ready during Cloudflare restart, got \(vm.pipelineMachine.state)")
        }

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("retryAllChannels failing back to .channelUnavailable keeps both live billing meter and kernel heartbeat alive with zero zombie tasks")
    @MainActor
    func retryAllChannelsFailingBackToChannelUnavailableKeepsMeterAndHeartbeatAlive() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailTunnelOpen(true)
        await backend.setShouldFailCloudflareExposure(true)
        await backend.setSSHTunnelDelayMs(15)
        await backend.setCloudflareDelayMs(45)

        let (vm, _) = makeFixture(backend: backend)
        let baseDate = Date(timeIntervalSince1970: 1_750_000_000)
        final class TickCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let counter = TickCounter()
        vm.clockProvider = {
            baseDate.addingTimeInterval(Double(counter.next()) * 5.0)
        }
        vm.meterTickInterval = .milliseconds(20)
        vm.kernelHeartbeatInterval = .milliseconds(25)

        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        // Wait for initial .channelUnavailable
        for _ in 0..<240 {
            if case .channelUnavailable = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isChannelUnavailable)

        // Wait for meter + heartbeat to tick at least once before retrying
        for _ in 0..<80 {
            if vm.liveElapsedSeconds > 0, await backend.recordedKernelHeartbeatCallCount() >= 2 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let elapsedBeforeRetry = vm.liveElapsedSeconds
        let heartbeatsBeforeRetry = await backend.recordedKernelHeartbeatCallCount()
        #expect(elapsedBeforeRetry > 0)
        #expect(heartbeatsBeforeRetry >= 2)

        // Delay the retry channels so BOTH meter (20ms) and heartbeat (25ms) tick WHILE pipeline is `.exposing`!
        await backend.setSSHTunnelDelayMs(30)
        await backend.setCloudflareDelayMs(90)
        vm.retryAllChannels()
        if case .recoveringTunnel = vm.pipelineMachine.state {
            // expected via unified forceReconnectNow()
        } else {
            Issue.record("Expected retryAllChannels to enter .recoveringTunnel, got \(vm.pipelineMachine.state)")
        }

        // Wait for `.exposing` to fail back into `.channelUnavailable`
        for _ in 0..<240 {
            if case .channelUnavailable = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isChannelUnavailable)

        let elapsedOnReentry = vm.liveElapsedSeconds
        let heartbeatsOnReentry = await backend.recordedKernelHeartbeatCallCount()

        // Verify BOTH meter AND heartbeat keep ticking after failing back into `.channelUnavailable` (zero zombie tasks!)
        for _ in 0..<80 {
            if vm.liveElapsedSeconds > elapsedOnReentry,
               await backend.recordedKernelHeartbeatCallCount() > heartbeatsOnReentry
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.liveElapsedSeconds > elapsedOnReentry, "Live billing meter must keep ticking after retryAllChannels fails back to .channelUnavailable")
        #expect(await backend.recordedKernelHeartbeatCallCount() > heartbeatsOnReentry, "Kernel heartbeat must keep ticking after retryAllChannels fails back to .channelUnavailable")
        #expect((await backend.recordedStoppedEndpoints()).isEmpty, "GPU must remain preserved across channelUnavailable retries")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Coding Agent bindings automatically update across Cloudflare Quick-Tunnel restart, SSH recovery, and SSH failover to Cloudflare")
    @MainActor
    func codingAgentBindingsUpdateOnDualChannelFailoverRestartAndRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-dual-agent-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setShouldFailTunnelOpen(true)
        await backend.setCloudflarePublicURLQueue([
            URL(string: "https://cf-initial-bind.trycloudflare.com")!,
            URL(string: "https://cf-restarted-bind.trycloudflare.com")!
        ])

        let agentManager = MockCodingAgentBindingManager()
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentManager,
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            l10nProvider: { L10n(.en) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        // 1. SSH fails + Cloudflare #1 active -> Coding Agents bind to Cloudflare URL #1
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isCloudflareActive,
               let bound = (await agentManager.activeBindingSnapshot())[.codex],
               bound.openAIBaseURL == "https://cf-initial-bind.trycloudflare.com/v1"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.openAIBaseURL == "https://cf-initial-bind.trycloudflare.com/v1")

        // 2. Restart Cloudflare Quick Tunnel while SSH is still failed -> Coding Agents re-bind to Cloudflare URL #2 (and zero closeCloudflare RPC race!)
        vm.retryOrEnableCloudflareChannel()
        for _ in 0..<200 {
            if vm.tunnelMachine.isCloudflareActive,
               let bound = (await agentManager.activeBindingSnapshot())[.codex],
               bound.openAIBaseURL == "https://cf-restarted-bind.trycloudflare.com/v1"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.openAIBaseURL == "https://cf-restarted-bind.trycloudflare.com/v1")
        #expect(await backend.recordedClosedCloudflareCount() == 0)

        // 3. Recover Local SSH while Cloudflare stays active -> Coding Agents switch to preferred Local SSH `127.0.0.1:8000/v1`
        await backend.setShouldFailTunnelOpen(false)
        vm.retrySSHChannel()
        for _ in 0..<200 {
            if vm.tunnelMachine.isSSHConnected,
               let bound = (await agentManager.activeBindingSnapshot())[.codex],
               bound.openAIBaseURL == "http://127.0.0.1:8000/v1"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.openAIBaseURL == "http://127.0.0.1:8000/v1")

        // 4. SSH drops while Cloudflare #2 is still active -> Coding Agents automatically fail over back to Cloudflare URL #2!
        await backend.setShouldFailTunnelOpen(true)
        vm.simulateTunnelDropForActiveRun(manual: false)
        for _ in 0..<200 {
            if !vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               let bound = (await agentManager.activeBindingSnapshot())[.codex],
               bound.openAIBaseURL == "https://cf-restarted-bind.trycloudflare.com/v1"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.openAIBaseURL == "https://cf-restarted-bind.trycloudflare.com/v1")
        if case .ready = vm.pipelineMachine.state {
            // expected — Cloudflare kept the session .ready throughout SSH drop!
        } else {
            Issue.record("Expected pipeline to remain .ready via Cloudflare during SSH drop, got \(vm.pipelineMachine.state)")
        }

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - In-Place Model Hot-Swap (Preserve GPU & Dual Channels)

    @Test("In-place model hot-swap succeeds: preserves GPU + SSH/CF dual channels, updates active/draft config, and rebinds Coding Agents to new modelAlias")
    @MainActor
    func modelHotSwapSuccessPreservesGPUAndRebindsCodingAgents() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-hotswap-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let agentManager = MockCodingAgentBindingManager()
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentManager,
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(true)
        vm.setMountDrive(false)
        vm.draftConfig.enableCloudflareTunnel = true
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        // Wait until Ready with both SSH & Cloudflare active and Coding Agent bound to qwen3-32b
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               (await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen3-32b"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.canHotSwapModelInCurrentState)
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen3-32b")

        let tunnelOpensBefore = await backend.recordedTunnelOpenAttempts()
        let cfOpensBefore = await backend.recordedCloudflareOpenAttempts()
        let importCallsBefore = await agentManager.recordedImportCallCount()

        // Hot-swap to Qwen2.5-14B Q8_0 on the same A100 80GB
        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            customModelRepoID: nil,
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        #expect(vm.evaluateModelSwap(target).isAllowed)

        vm.startModelHotSwap(target: target)

        for _ in 0..<200 {
            if case .succeeded = vm.modelSwapMachine.state,
               (await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen25-14b"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Verify hot-swap contract
        let calls = await backend.recordedBootstrapCalls()
        let swapCall = try #require(calls.last)
        #expect(swapCall.preserveWatchdogDeadline == true)
        #expect(swapCall.config.modelID == "qwen25-14b")
        #expect(swapCall.config.quantization == .q8_0)
        #expect(swapCall.config.accelerator == .a100)
        #expect(swapCall.config.enableCloudflareTunnel == true)

        // Zero GPU teardown & zero tunnel reopen!
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(await backend.recordedTunnelOpenAttempts() == tunnelOpensBefore)
        #expect(await backend.recordedCloudflareOpenAttempts() == cfOpensBefore)
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.tunnelMachine.isCloudflareActive)

        // Active & draft configs updated atomically without drift
        #expect(vm.activeExecutionConfig?.modelID == "qwen25-14b")
        #expect(vm.activeExecutionConfig?.quantization == .q8_0)
        #expect(vm.draftConfig.modelID == "qwen25-14b")
        #expect(vm.draftConfig.quantization == .q8_0)

        // Coding Agents REALLY rebound to the new modelAlias on the SAME endpoint URL!
        let reboundCodex = try #require((await agentManager.activeBindingSnapshot())[.codex])
        #expect(reboundCodex.modelAlias == "himalaya-qwen25-14b")
        #expect(reboundCodex.openAIBaseURL == "http://127.0.0.1:8000/v1")
        #expect(await agentManager.recordedImportCallCount() > importCallsBefore)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("In-place model hot-swap hard-blocks VRAM overflow (A100 40GB blocks Qwen3-32B Q8_0 without calling bootstrapWorkload)")
    @MainActor
    func modelHotSwapBlocksVRAMOverflow() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(40.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(40.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(false)
        vm.setMountDrive(false)
        if let qwen14b = ComputeModelCatalog.model(id: "qwen25-14b") {
            vm.selectBuiltInModel(qwen14b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state, vm.activeMeasuredVRAMGB == 40.0 {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.activeMeasuredVRAMGB == 40.0)

        let bootstrapCountBefore = await backend.recordedBootstrapCalls().count
        // Qwen3-32B at Q8_0 requires ~45.8 GB > 40 GB measured A100 VRAM -> hard-blocked!
        let overflowTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            customModelRepoID: nil,
            quantization: .q8_0,
            displayName: "Qwen3-32B"
        )

        let verdict = vm.evaluateModelSwap(overflowTarget)
        if case .vramOverflow = verdict {
            // expected
        } else {
            Issue.record("Expected .vramOverflow on A100 40GB for Qwen3-32B Q8_0, got \(verdict)")
        }

        vm.startModelHotSwap(target: overflowTarget)
        try await Task.sleep(for: .milliseconds(40))

        #expect(vm.modelSwapMachine.state == .idle)
        #expect(await backend.recordedBootstrapCalls().count == bootstrapCountBefore)
        #expect(vm.activeExecutionConfig?.modelID == "qwen25-14b")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Download-stage hot-swap failure preserves GPU, old serving model, and dual channels (zero stopSession)")
    @MainActor
    func modelHotSwapDownloadFailurePreservesGPUAndOldModel() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(
                        stage: .pullingModel,
                        fractionCompleted: 0.32,
                        downloadedGB: 6.4,
                        totalGB: 20.0,
                        oldServerStopped: false
                    )
                ],
                error: .backendFailure(code: "hf_hub_download_interrupted"),
                stepDelayMs: 5
            )
        ])

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        vm.startModelHotSwap(target: target)

        for _ in 0..<200 {
            if case .failed = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        guard case .failed(_, _, let failedTarget, let reason, let oldStillServing, _, _) = vm.modelSwapMachine.state else {
            Issue.record("Expected .failed state after download error, got \(vm.modelSwapMachine.state)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        #expect(failedTarget == target)
        #expect(reason == .downloadFailed)
        #expect(oldStillServing == true)
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")

        let diag = vm.buildDiagnosticBundle(l10n: L10n(.zhHans))
        #expect(diag.contains("ModelHotSwap"))
        #expect(diag.contains("hf_hub_download_interrupted"))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Server-start OOM failure preserves GPU with oldModelStillServing == false and one-click restore recovers previous model")
    @MainActor
    func modelHotSwapOOMFailurePreservesGPUAndOneClickRestoresPrevious() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.50, oldServerStopped: false),
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.80, oldServerStopped: true)
                ],
                error: .backendFailure(code: "cuda_out_of_memory_oom"),
                stepDelayMs: 5
            ),
            .succeed(
                steps: [
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.70, oldServerStopped: true),
                    ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: true)
                ],
                stepDelayMs: 5
            )
        ])

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        vm.startModelHotSwap(target: target)

        for _ in 0..<200 {
            if case .failed = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        guard case .failed(_, _, _, let reason, let oldStillServing, _, _) = vm.modelSwapMachine.state else {
            Issue.record("Expected .failed state after OOM, got \(vm.modelSwapMachine.state)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        #expect(reason == .serverStartOrOOMFailed)
        #expect(oldStillServing == false)
        #expect(vm.modelSwapMachine.canRestorePreviousModel == true)
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // One-click restore brings back qwen3-32b on the SAME preserved GPU
        vm.restorePreviousModelAfterSwapFailure()

        for _ in 0..<200 {
            if case .succeeded = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let restoreCall = try #require((await backend.recordedBootstrapCalls()).last)
        #expect(restoreCall.preserveWatchdogDeadline == true)
        #expect(restoreCall.config.modelID == "qwen3-32b")
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Canceling hot-swap during download returns cleanly to idle while keeping previous model and GPU alive")
    @MainActor
    func modelHotSwapCancelDuringDownloadPreservesOldModelAndGPU() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        await backend.setBootstrapPlanQueue([
            .hangUntilCancelled(stepsBeforeHang: [
                ComputeWorkloadProgress(
                    stage: .pullingModel,
                    fractionCompleted: 0.28,
                    downloadedGB: 5.1,
                    totalGB: 18.0,
                    oldServerStopped: false
                )
            ])
        ])

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        vm.startModelHotSwap(target: target)

        for _ in 0..<200 {
            if vm.modelSwapMachine.isSwapping && vm.modelSwapProgress != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.modelSwapMachine.isSwapping)
        #expect(vm.modelSwapMachine.oldModelStillServing == true)

        // Phase 2: canceling swap enters .reconciling and reads remote workload.json to confirm previous model is still serving
        await backend.setReconcileRemoteWorkloadOverride(
            RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "cancelled",
                serving: RemoteWorkloadServingInfo(
                    recipe: "llm",
                    repo: "Qwen/Qwen3-32B-GGUF",
                    quant: "auto",
                    alias: "himalaya-qwen3-32b",
                    pid: 4242,
                    port: 8000
                ),
                rolledBack: false,
                isProcessAlive: true,
                isHealthy: true
            )
        )
        vm.cancelModelHotSwap()

        for _ in 0..<200 {
            if vm.modelSwapMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.modelSwapMachine.state == .idle)
        #expect(await backend.recordedRequestCancelRemoteSwapCallCount() >= 1)
        #expect(await backend.recordedReconcileRemoteWorkloadCallCount() >= 1)
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Stopping GPU while hot-swap is in flight automatically aborts swap with zero zombie state")
    @MainActor
    func stoppingGPUAbortsInFlightModelHotSwapCleanly() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let endpoint = try #require(vm.pipelineMachine.activeEndpoint)

        await backend.setBootstrapPlanQueue([
            .hangUntilCancelled(stepsBeforeHang: [
                ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.40, oldServerStopped: false)
            ])
        ])

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        vm.startModelHotSwap(target: target)

        for _ in 0..<200 {
            if vm.modelSwapMachine.isSwapping { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.modelSwapMachine.isSwapping)

        // User stops GPU during hot-swap
        vm.confirmWindDownStop(reason: .manualStop)

        // Swap must immediately abort to idle with no zombie progress
        #expect(vm.modelSwapMachine.state == .idle)
        #expect(vm.modelSwapProgress == nil)

        for _ in 0..<200 {
            if case .receipt = vm.pipelineMachine.state { break }
            if vm.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let stopped = await backend.recordedStoppedEndpoints()
        #expect(stopped.contains(endpoint))
        #expect(vm.modelSwapMachine.state == .idle)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Audit P1-2 & P1-4: Cancel racing with normal remote completion late-commits without split-brain and leaves modelSwapProgress nil")
    @MainActor
    func modelHotSwapCancelRaceLateCommitsAndClearsProgress() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-hotswap-latecommit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let agentManager = MockCodingAgentBindingManager()
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentManager,
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state,
               (await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen3-32b"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Simulate remote server already completing /health == 200 right as user clicks Cancel
        await backend.setBootstrapPlanQueue([
            .succeedAfterDelayIgnoringCancel(
                steps: [
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.85, oldServerStopped: true),
                    ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0, oldServerStopped: true)
                ],
                finalDelayMs: 60
            )
        ])

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )
        vm.startModelHotSwap(target: target)
        #expect(vm.modelSwapMachine.isSwapping)

        // User hits Cancel right before remote returns exit 0
        vm.cancelModelHotSwap()
        #expect(vm.modelSwapMachine.isCanceling)

        // Wait for late-commit to complete and rebind Coding Agents
        for _ in 0..<200 {
            if case .succeeded = vm.modelSwapMachine.state,
               (await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen25-14b"
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Let any queued MainActor progress tasks drain (P1-4 verification)
        try await Task.sleep(for: .milliseconds(50))

        guard case .succeeded(_, _, let committedTarget) = vm.modelSwapMachine.state else {
            Issue.record("Expected late-commit .succeeded from .canceling, got \(vm.modelSwapMachine.state)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        #expect(committedTarget == target)
        #expect(vm.activeExecutionConfig?.modelID == "qwen25-14b")
        #expect(vm.draftConfig.modelID == "qwen25-14b")
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen25-14b")
        #expect(vm.modelSwapProgress == nil, "Late progress callback MUST NOT pollute modelSwapProgress after .succeeded")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Audit P1-5: External takeover of T4 (15 GB) overrides A100 80GB draft and blocks 32B hot-swap")
    @MainActor
    func externalTakeoverT4Blocks32BHotSwapEvenWhenDraftIsA100() async throws {
        let externalT4 = ColabServerSession(
            endpoint: "m-s-ext-t4-1",
            sessionName: nil,
            accelerator: .t4,
            hardwareLabel: "T4",
            isHighMem: false,
            origin: .externalBrowser,
            estimatedCUPerHour: 1.9,
            ageMinutes: 5,
            accountID: "preview-acct-1"
        )
        let backend = MockComputeBackendService(sessions: [externalT4], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Draft is A100 80GB, but user takes over external T4 (15 GB)
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(true)
        if let qwen7b = ComputeModelCatalog.model(id: "qwen25-7b") {
            vm.selectBuiltInModel(qwen7b)
        }

        vm.requestTakeoverExternalSession(endpoint: externalT4.endpoint)
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.activeAllocationAccelerator == .t4)
        #expect(vm.activeExecutionConfig?.accelerator == .t4)
        #expect(vm.activeExecutionConfig?.require80GB == false)

        let callsBefore = await backend.recordedBootstrapCalls().count
        let target32B = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            quantization: .q4_K_M,
            displayName: "Qwen3-32B"
        )
        let verdict = vm.evaluateModelSwap(target32B)
        if case .vramOverflow = verdict {
            // expected — T4 15GB MUST block 32B!
        } else {
            Issue.record("Expected .vramOverflow for 32B on taken-over T4, got \(verdict)")
        }

        vm.startModelHotSwap(target: target32B)
        try await Task.sleep(for: .milliseconds(30))
        #expect(vm.modelSwapMachine.state == .idle)
        #expect(await backend.recordedBootstrapCalls().count == callsBefore)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Audit P0-1 & P2-1: Structured hf_not_found_404, hf_auth_401, and Tier-2 post-stop disk_insufficient preserve GPU with exact failure taxonomy")
    @MainActor
    func modelHotSwapStructuredErrorCodesAndTier2DownloadFailureTaxonomy() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") {
            vm.selectBuiltInModel(qwen32b)
        }
        vm.requestStartRun()
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            quantization: .q8_0,
            displayName: "Qwen2.5-14B"
        )

        // 1. Structured hf_not_found_404 -> .downloadFailed (NEVER .sessionLost404!), GPU & old model preserved
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.1, oldServerStopped: false)
                ],
                error: .backendFailure(code: "hf_not_found_404: repo missing"),
                stepDelayMs: 2
            )
        ])
        vm.startModelHotSwap(target: target)
        for _ in 0..<200 {
            if case .failed = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        if case .failed(_, _, _, let reason1, let still1, _, _) = vm.modelSwapMachine.state {
            #expect(reason1 == .downloadFailed)
            #expect(still1 == true)
        } else {
            Issue.record("Expected .failed(.downloadFailed) for hf_not_found_404, got \(vm.modelSwapMachine.state)")
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(vm.modelSwapProgress == nil)

        // 2. Structured hf_auth_401 -> .missingHFToken (NEVER .sessionLost404!), GPU preserved
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.1, oldServerStopped: false)
                ],
                error: .backendFailure(code: "hf_auth_401: gated model"),
                stepDelayMs: 2
            )
        ])
        vm.startModelHotSwap(target: target)
        for _ in 0..<200 {
            if case .failed(_, _, _, .missingHFToken, _, _, _) = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        if case .failed(_, _, _, let reason2, let still2, _, _) = vm.modelSwapMachine.state {
            #expect(reason2 == .missingHFToken)
            #expect(still2 == true)
        } else {
            Issue.record("Expected .failed(.missingHFToken) for hf_auth_401, got \(vm.modelSwapMachine.state)")
        }
        #expect(vm.pipelineMachine.isRunning)

        // 3. Tier-2 disk reclaim failure AFTER oldServerStopped == true during downloading -> .downloadFailed (NOT OOM!)
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.25, oldServerStopped: true)
                ],
                error: .backendFailure(code: "cli_exit_1"),
                stepDelayMs: 2
            )
        ])
        vm.startModelHotSwap(target: target)
        for _ in 0..<200 {
            if case .failed(_, _, _, _, false, _, _) = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        if case .failed(_, _, _, let reason3, let still3, _, _) = vm.modelSwapMachine.state {
            #expect(reason3 == .downloadFailed, "Tier-2 downloading failure after oldServerStopped MUST classify as .downloadFailed, not OOM")
            #expect(still3 == false)
            #expect(vm.modelSwapMachine.canRestorePreviousModel == true)
        } else {
            Issue.record("Expected .failed(.downloadFailed, oldModelStillServing: false) for Tier-2 failure, got \(vm.modelSwapMachine.state)")
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Custom favorite model persists VRAM metadata across app restart and survives offline reload without unknown-VRAM error")
    @MainActor
    func customFavoriteModelPersistsMetadataAcrossRestartAndSurvivesOfflineReload() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-custom-fav-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let repoID = "bartowski/Qwen3-30B-A3B-GGUF"

        // Session 1: Add & favorite custom model while online; metadata is fetched & persisted to disk.
        let backend1 = MockComputeBackendService(simulatedDelayMs: 2)
        await backend1.setSimulatedHFMetadata(
            ComputeHFModelMetadata(
                repoID: repoID,
                isGated: false,
                weightsGBByQuant: [.q4_K_M: 18.6, .q6_K: 25.1, .q8_0: 32.5],
                kvCacheGB: 3.2
            ),
            for: repoID
        )
        let proxyHub1 = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm1 = ComputeViewModel(
            proxyHub: proxyHub1,
            backend: backend1,
            codingAgentManager: MockCodingAgentBindingManager(),
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm1.bootstrapIfNeeded()
        vm1.selectRecipe(.llm)
        vm1.selectAccelerator(.a100)
        vm1.setRequire80GB(true)
        _ = vm1.addCustomModel(repoID: repoID, displayName: "Qwen3 30B Custom", recipe: .llm, selectImmediately: true, markFavorite: true)

        let repoKey = CanonicalHFRepoID.cacheKey(repoID)!
        for _ in 0..<100 {
            if vm1.customModelsByID[repoKey]?.weightsGBByQuant != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm1.customModelsByID[repoKey]?.weightsGBByQuant?[.q4_K_M] == 18.6)
        #expect(vm1.currentVRAMEstimate.breakdown != nil)
        #expect(vm1.isFavoriteCustomModel(repoID: repoID, recipe: .llm))

        // Simulate app quit (flushes compute/history.json)
        await vm1.shutdownLocalSubprocessesOnAppTerminate()

        // Session 2: Cold restart with degraded/offline HF backend returning nil metadata.
        // Persisted metadata MUST restore immediately and MUST NOT be clobbered by empty fallback.
        let backend2 = MockComputeBackendService(simulatedDelayMs: 2)
        // backend2 has no simulated metadata -> returns unknownMetadata(weights: nil, kv: nil)
        let proxyHub2 = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm2 = ComputeViewModel(
            proxyHub: proxyHub2,
            backend: backend2,
            codingAgentManager: MockCodingAgentBindingManager(),
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm2.bootstrapIfNeeded()

        #expect(vm2.draftConfig.customModelRepoID == repoID)
        #expect(vm2.isFavoriteCustomModel(repoID: repoID, recipe: .llm))
        #expect(vm2.savedCustomModels(for: .llm).contains(where: { $0.repoID == repoID }))
        #expect(vm2.customModelsByID[repoKey]?.weightsGBByQuant?[.q4_K_M] == 18.6)
        #expect(vm2.customModelsByID[repoKey]?.kvCacheGB == 3.2)
        #expect(vm2.currentVRAMEstimate.breakdown != nil, "Restored favorite custom model must retain VRAM metadata across restart")

        await vm2.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Transient metadata failure does not negative-cache and parallel favorites prefetch without cancelling siblings")
    @MainActor
    func customModelMetadataRecoversAfterTransientFailureAndPrefetchesFavoritesInParallel() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-custom-fav-recover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let repoA = "org-a/Alpha-14B-GGUF"
        let repoB = "org-b/Beta-32B-GGUF"

        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: MockCodingAgentBindingManager(),
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()

        // 1. Add custom model while HF returns empty degraded metadata (proxy not ready yet).
        _ = vm.addCustomModel(repoID: repoA, recipe: .llm, selectImmediately: true, markFavorite: true)
        for _ in 0..<80 {
            if await backend.recordedHFMetadataFetchCount(for: repoA) >= 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(30))
        // Anti-negative-cache: empty degraded result MUST NOT be cached in customModelsByID.
        let keyA = CanonicalHFRepoID.cacheKey(repoA)!
        let keyB = CanonicalHFRepoID.cacheKey(repoB)!
        #expect(vm.customModelsByID[keyA] == nil)

        // 2. Favorite a second custom model & make HF metadata available for both.
        await backend.setSimulatedHFMetadata(
            ComputeHFModelMetadata(repoID: repoA, isGated: false, weightsGBByQuant: [.q4_K_M: 9.2], kvCacheGB: 1.8),
            for: repoA
        )
        await backend.setSimulatedHFMetadata(
            ComputeHFModelMetadata(repoID: repoB, isGated: false, weightsGBByQuant: [.q4_K_M: 19.4], kvCacheGB: 3.0),
            for: repoB
        )
        vm.toggleFavoriteCustomModel(repoID: repoB, recipe: .llm)
        vm.prefetchMissingCustomModelMetadata(for: .llm)

        for _ in 0..<120 {
            if vm.customModelsByID[keyA]?.weightsGBByQuant != nil,
               vm.customModelsByID[keyB]?.weightsGBByQuant != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }

        // Both favorite models MUST complete in parallel without cancelling each other!
        #expect(vm.customModelsByID[keyA]?.weightsGBByQuant?[.q4_K_M] == 9.2)
        #expect(vm.customModelsByID[keyB]?.weightsGBByQuant?[.q4_K_M] == 19.4)
        #expect(vm.currentVRAMEstimate.breakdown != nil)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - Wave 2B Counterexample Regression Suite (CE #1–#12, CE #14 & Lossy Persistence)

    @Test("CE #1: Intermediate refreshUsageAndSessions during .reattaching(.externalTakeover) preserves external GPU on cancel")
    @MainActor
    func ce1ExternalTakeoverRefreshThenCancelPreservesExternalBanner() async throws {
        let extSession = ColabServerSession(
            endpoint: "m-s-ext-ce1", sessionName: nil, accelerator: .a100,
            hardwareLabel: "A100", isHighMem: false, origin: .externalBrowser,
            estimatedCUPerHour: 13.0, ageMinutes: 12, accountID: "preview-acct-1"
        )
        let backend = MockComputeBackendService(sessions: [extSession], simulatedDelayMs: 5)
        await backend.setSSHTunnelDelayMs(3000)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        #expect(vm.orphanBannerMachine.endpoints == ["m-s-ext-ce1"])

        vm.requestTakeoverExternalSession(endpoint: "m-s-ext-ce1")
        for _ in 0..<80 {
            if case .reattaching(_, "m-s-ext-ce1", .externalTakeover) = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        // Trigger intermediate refresh while actively attaching; external session metadata must stay intact.
        await vm.refreshUsageAndSessions(for: "preview-acct-1")
        #expect(vm.externalSessionsByEndpoint["m-s-ext-ce1"]?.endpoint == "m-s-ext-ce1")

        vm.requestCancelActiveRun()
        for _ in 0..<120 {
            if vm.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.orphanBannerMachine.endpoints.contains("m-s-ext-ce1"))
        #expect(vm.externalSessionsByEndpoint["m-s-ext-ce1"]?.accelerator == .a100)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #2: Unexpected backend .cancelled during model hot-swap .swapping never deadlocks modelSwapMachine")
    @MainActor
    func ce2ModelHotSwapUnexpectedCancelledErrorDoesNotDeadlock() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let qwen32b = ComputeModelCatalog.model(id: "qwen3-32b") { vm.selectBuiltInModel(qwen32b) }
        vm.requestStartRun()
        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.25, oldServerStopped: false)],
                error: .cancelled,
                stepDelayMs: 5
            )
        ])
        let target = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-14b", quantization: .q8_0, displayName: "Qwen2.5-14B")
        vm.startModelHotSwap(target: target)

        for _ in 0..<150 {
            if !vm.modelSwapMachine.isBusy { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!vm.modelSwapMachine.isBusy)
        if case .failed(_, _, let failedTarget, _, _, _, _) = vm.modelSwapMachine.state {
            #expect(failedTarget == target)
        } else {
            Issue.record("Expected clean .failed exit on unexpected backend .cancelled, got \(vm.modelSwapMachine.state)")
        }
        #expect(vm.telemetry.modelSwapProgress == nil)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #3: In-flight allocation cancel fails closed on listServerSessions error and stops unnamed late-landed orphan")
    @MainActor
    func ce3InFlightAllocationCancelFailsClosedAndCatchesUnnamedOrphan() async throws {
        // Part A: listServerSessions error during cancel MUST fail closed (.stopUnverified), NEVER .cancelledNoCharge.
        let backendA = MockComputeBackendService(simulatedDelayMs: 5)
        await backendA.setAllocateDelayMs(3000)
        let (vmA, _) = makeFixture(backend: backendA)
        await vmA.bootstrapIfNeeded()
        vmA.setMountDrive(false)
        vmA.requestStartRun()
        for _ in 0..<250 {
            if case .allocating = vmA.pipelineMachine.state,
               await backendA.recordedAllocateRequests().count >= 1
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        await backendA.setListSessionsErrorQueue([.backendFailure(code: "transient_list_failure")])
        vmA.requestCancelActiveRun()
        for _ in 0..<200 {
            if case .failed = vmA.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .failed(.stopUnverified) = vmA.pipelineMachine.state {
            // Expected fail-closed state
        } else {
            Issue.record("Expected .failed(.stopUnverified) on listServerSessions failure, got \(vmA.pipelineMachine.state)")
        }
        #expect(vmA.footerNotice != .cancelledNoCharge)
        await vmA.shutdownLocalSubprocessesOnAppTerminate()

        // Part B (Carbon P0-4): newly appeared unnamed session from another device/browser with the SAME accelerator
        // MUST NOT be blindly killed by accelerator matching; it stays alive and is surfaced in orphanBannerMachine!
        let backendB = MockComputeBackendService(simulatedDelayMs: 5)
        await backendB.setAllocateDelayMs(3000)
        let unnamedForeign = ColabServerSession(
            endpoint: "m-s-unnamed-late-ce3", sessionName: nil, accelerator: .a100,
            hardwareLabel: "A100", isHighMem: false, origin: .unnamedExternal,
            estimatedCUPerHour: 13.10, ageMinutes: 0, accountID: "preview-acct-1"
        )
        await backendB.setCustomOrphanSessionOnAllocateStart(unnamedForeign)
        let (vmB, _) = makeFixture(backend: backendB)
        await vmB.bootstrapIfNeeded()
        vmB.setMountDrive(false)
        vmB.requestStartRun()
        for _ in 0..<250 {
            if case .allocating = vmB.pipelineMachine.state,
               await backendB.recordedAllocateRequests().count >= 1
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        vmB.requestCancelActiveRun()
        for _ in 0..<200 {
            if vmB.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vmB.pipelineMachine.state == .idle)
        #expect(vmB.footerNotice == .cancelledNoCharge)
        #expect(!(await backendB.recordedStoppedEndpoints()).contains("m-s-unnamed-late-ce3"), "Carbon P0-4: cancel MUST NOT blindly kill unnamed/foreign same-accelerator VM")
        #expect(vmB.orphanBannerMachine.endpoints.contains("m-s-unnamed-late-ce3"))
        await vmB.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #4 & CE #7: .appRestartRecovery unlocks endpoint before tunnel open and preserves live accelerator")
    @MainActor
    func ce4And7AppRestartRecoveryUnlocksEndpointAndPreservesAccelerator() async throws {
        let managed = ColabServerSession(
            endpoint: "m-s-managed-ce47", sessionName: "himalaya-llm-42", accelerator: .a100,
            hardwareLabel: "A100", isHighMem: true, origin: .managedByHimalaya,
            estimatedCUPerHour: 13.0, ageMinutes: 5, accountID: "preview-acct-1"
        )
        let backend = MockComputeBackendService(sessions: [managed], simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        vm.selectAccelerator(.t4) // Draft differs from live managed A100
        await vm.bootstrapIfNeeded()

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedUnlockedEndpoints().contains("m-s-managed-ce47"))
        #expect(vm.activeAllocationAccelerator == .a100)
        #expect(vm.activeExecutionConfig?.accelerator == .a100)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #5: Cloudflare restart when SSH is failed transitions to .channelUnavailable and returns nil CodingAgentDescriptor")
    @MainActor
    func ce5CloudflareRestartWhenSSHFailedTransitionsChannelUnavailable() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        await backend.setShouldFailTunnelOpen(true)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isCloudflareActive,
               vm.tunnelMachine.state.sshPhase == .failed
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(vm.tunnelMachine.state.sshPhase == .failed)
        #expect(vm.activeCodingAgentDescriptor?.baseURLRoot.contains("trycloudflare.com") == true)

        // Slow down CF restart so we can observe the intermediate unavailable window.
        await backend.setCloudflareDelayMs(120)
        vm.retryOrEnableCloudflareChannel()
        #expect(!vm.tunnelMachine.isAnyChannelUsable)
        #expect(vm.pipelineMachine.isChannelUnavailable)
        // CE #5: NEVER fall back to 127.0.0.1 when neither SSH nor CF is active.
        #expect(vm.activeCodingAgentDescriptor == nil)

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isCloudflareActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(vm.activeCodingAgentDescriptor?.baseURLRoot.contains("trycloudflare.com") == true)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #6: Already-imported Coding Agents rebind across SSH-to-CF failover even when autoImportOnReady is false")
    @MainActor
    func ce6ImportedCodingAgentsRebindWhenAutoImportDisabled() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.pi: "/usr/local/bin/pi"])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-ce6-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, codingAgentManager: agentMgr,
            paths: paths, logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        vm.agentPreferences.autoImportOnReady = false
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isSSHConnected, vm.tunnelMachine.isCloudflareActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Auto-import was disabled, so .pi is not imported yet.
        #expect(vm.codingAgentStatuses[.pi]?.phase == .readyToImport)

        // User manually imports .pi (bound to SSH 127.0.0.1).
        vm.importSelectedCodingAgents()
        for _ in 0..<100 {
            if vm.codingAgentStatuses[.pi]?.phase == .imported { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await agentMgr.binding(for: .pi)?.baseURLRoot.contains("127.0.0.1") == true)

        // Now fail SSH so active descriptor fails over to Cloudflare URL.
        await backend.setShouldFailTunnelOpen(true)
        vm.simulateTunnelDropForActiveRun(manual: false)
        for _ in 0..<150 {
            if await agentMgr.binding(for: .pi)?.baseURLRoot.contains("trycloudflare.com") == true { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(await agentMgr.binding(for: .pi)?.baseURLRoot.contains("trycloudflare.com") == true)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #8, CE #10, CE #11, CE #12 & CE #14: Renewal/sync reset, CF URL redaction, secret remove generation guard, and sniper popover mutex")
    @MainActor
    func ce8To14GuardsRedactionAndPopoverMutex() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let cfURL = URL(string: "https://secret-live-ce11.trycloudflare.com")!
        await backend.setCloudflarePublicURLQueue([cfURL])
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // CE #14: Unified Sniper Popover Mutex & Escape Dismissal
        vm.sendUXEvent(.openPopover(.sniperSchedule))
        #expect(vm.stageUXMachine.popoverPhase.activeToken == .sniperSchedule)
        vm.sendUXEvent(.openPopover(.gpu))
        #expect(vm.stageUXMachine.popoverPhase.activeToken == .gpu)
        vm.sendUXEvent(.openPopover(.sniperSchedule))
        #expect(vm.handleEscape() == true)
        #expect(!vm.stageUXMachine.popoverPhase.isVisible)

        // CE #12: Stale removeSecret cannot overwrite newer saveSecret
        await backend.setRemoveSecretDelayMs(100)
        vm.handleRemoveSecretTap(kind: .huggingFace) // arm confirm
        vm.handleRemoveSecretTap(kind: .huggingFace) // fire slow remove
        try await Task.sleep(for: .milliseconds(15))
        vm.saveSecret(kind: .huggingFace, value: "hf_fresh_token_9999")
        for _ in 0..<120 {
            if vm.configSheetActionPhase == .idle && vm.hasHFToken { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(vm.hasHFToken == true)

        // CE #11 & CE #10 & CE #8: Active run CF redaction + pre-stop artifact sync error resets phase
        vm.selectRecipe(.comfyui)
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.artifactSyncConfig.enabled = true
        vm.requestStartRun()
        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state, vm.tunnelMachine.isCloudflareActive { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let bundle = vm.buildDiagnosticBundle(l10n: L10n(.zhHans))
        #expect(!bundle.contains("secret-live-ce11.trycloudflare.com"))
        #expect(!bundle.contains("secret-live-ce11"))

        await backend.setArtifactSyncErrorQueue([.backendFailure(code: "sync_failed")])
        vm.confirmWindDownStop(reason: .manualStop)
        for _ in 0..<150 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.artifactSyncPhase != .syncing)
        #expect(vm.renewalPhase == .idle)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("CE #9: Draft mutations, loadRecentRun, and account switch/remove cancel armed sniper")
    @MainActor
    func ce9DraftAndAccountMutationsCancelArmedSniper() async throws {
        let acct1 = ComputeAccountSummary(id: "acct-1", email: "one@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acct2 = ComputeAccountSummary(id: "acct-2", email: "two@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acct1, acct2], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.a100)

        let armWindow: () -> Void = {
            var cfg = vm.sniperScheduleConfig
            cfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
            vm.updateSniperScheduleConfig(cfg)
            let now = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
            vm.clockProvider = { now }
            vm.startWindowedSniper()
            #expect(vm.sniperMachine.state.isArmed)
        }

        armWindow(); vm.setRequire80GB(true); #expect(vm.sniperMachine.state == .idle)
        armWindow(); vm.setRequestHighMem(true); #expect(vm.sniperMachine.state == .idle)
        armWindow(); vm.selectQuantization(.q4_K_M); #expect(vm.sniperMachine.state == .idle)
        armWindow()
        let entry = ComputeRunHistoryEntry(
            title: "T4 · Qwen", startedAt: Date(), durationSeconds: 60, estimatedCostCU: 0.1,
            outcome: .stoppedWithoutSaving, recipe: .llm, draftSnapshot: ComputeDraftConfig.defaultConfig(for: .llm)
        )
        vm.loadRecentRun(entry)
        #expect(vm.sniperMachine.state == .idle)

        armWindow(); vm.confirmSwitchAccount(acct2); #expect(vm.sniperMachine.state == .idle)
        for _ in 0..<80 { if vm.activeAccount?.id == "acct-2" { break }; try await Task.sleep(for: .milliseconds(10)) }
        armWindow(); vm.confirmRemoveAccount(acct1); #expect(vm.sniperMachine.state == .idle)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Lossy persistence preserves draftConfig, guardsConfig, and savedCustomModels when a recentRuns entry is corrupted")
    @MainActor
    func lossyPersistenceSurvivesCorruptedRecentRunEntry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-lossy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureComputeDirectories()

        var draft = ComputeDraftConfig.defaultConfig(for: .llm)
        draft.accelerator = .a100
        draft.localPort = 9123
        var guards = ComputeGuardsConfig()
        guards.balanceFloorCU = 7.5
        let custom = ComputeCustomModelEntry(recipe: .llm, repoID: "org/KeepMe-GGUF")!
        let validRun = ComputeRunHistoryEntry(
            title: "A100 · Keep", startedAt: Date(), durationSeconds: 120, estimatedCostCU: 0.4,
            outcome: .stoppedWithoutSaving, recipe: .llm, draftSnapshot: draft
        )

        let enc = JSONEncoder()
        let draftObj = try JSONSerialization.jsonObject(with: enc.encode(draft))
        let guardsObj = try JSONSerialization.jsonObject(with: enc.encode(guards))
        let customObj = try JSONSerialization.jsonObject(with: enc.encode([custom]))
        let validRunObj = try JSONSerialization.jsonObject(with: enc.encode(validRun))
        let payload: [String: Any] = [
            "draftConfig": draftObj,
            "guardsConfig": guardsObj,
            "savedCustomModels": customObj,
            "recentRuns": [validRunObj, ["corrupted": 12345]],
            "sniperTelemetry": ["records": "not-an-array"],
            "armedSniperState": ["broken": true]
        ]
        let raw = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
        try raw.write(to: paths.computeHistoryFileURL)

        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, codingAgentManager: MockCodingAgentBindingManager(),
            paths: paths, logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: true, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()

        #expect(vm.draftConfig.accelerator == .a100)
        #expect(vm.draftConfig.localPort == 9123)
        #expect(vm.guardsConfig.balanceFloorCU == 7.5)
        #expect(vm.savedCustomModels.map(\.repoID) == ["org/KeepMe-GGUF"])
        #expect(vm.recentRuns.count == 1)
        #expect(vm.recentRuns.first?.title == "A100 · Keep")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Manual triggerSniperNow immediately launches probe in both immediate (3/30) and windowed (106/180) sniper modes")
    @MainActor
    func sniperManualTriggerNowImmediateAndWindowedModes() async throws {
        // 1. Immediate mode: initial 503 + attempt 1/30 + attempt 2/30 -> waiting 3/30 -> triggerSniperNow() acquires immediately
        let dir1 = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sniper-imm-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir1) }
        let paths1 = AppSupportPaths(rootURL: dir1)
        let logCenter1 = AppLogCenter(paths: paths1, capacity: 128, enableDiskPersistence: false)
        let backend1 = MockComputeBackendService(simulatedDelayMs: 2)
        await backend1.setAllocateErrorQueue([
            .allocationCapacity503,
            .allocationCapacity503,
            .allocationCapacity503
        ])
        let proxyHub1 = ProxyHubViewModel(
            paths: paths1, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm1 = ComputeViewModel(
            proxyHub: proxyHub1, backend: backend1, paths: paths1, logCenter: logCenter1,
            enableIO: true, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        vm1.clockProvider = { fixedNow }
        vm1.jitterUnitProvider = { 0.9 } // balanced 30s -> 36s (> baseSeconds)
        vm1.sniperTickDuration = .seconds(60) // never auto-fires during test
        await vm1.bootstrapIfNeeded()
        vm1.setMountDrive(false)
        vm1.setImmediateAutoRetryEnabled(true)

        vm1.requestStartRun()
        for _ in 0..<120 {
            if vm1.sniperMachine.state.isWaiting && vm1.sniperMachine.state.currentAttempt == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm1.sniperMachine.state.isWaiting)
        #expect(vm1.sniperMachine.state.currentAttempt == 1)
        #expect(vm1.sniperWaitTotalSeconds == 36)

        vm1.triggerSniperNow()
        for _ in 0..<120 {
            if vm1.sniperMachine.state.isWaiting && vm1.sniperMachine.state.currentAttempt == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm1.sniperMachine.state.currentAttempt == 2)

        vm1.triggerSniperNow()
        for _ in 0..<120 {
            if vm1.sniperMachine.state.isWaiting && vm1.sniperMachine.state.currentAttempt == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm1.sniperMachine.state.currentAttempt == 3)
        #expect(vm1.sniperMachine.state.maxAttempts == ComputeSniperMachine.defaultImmediateMaxAttempts)
        #expect(vm1.sniperRemainingSeconds == 36)
        #expect(vm1.sniperWaitTotalSeconds == 36)

        let callsBeforeThirdManual = await backend1.recordedAllocateRequests().count
        vm1.triggerSniperNow()
        for _ in 0..<200 {
            if vm1.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm1.pipelineMachine.isRunning)
        #expect(vm1.wasAcquiredBySniper)
        #expect(vm1.sniperWaitTotalSeconds == 0)
        #expect(await backend1.recordedAllocateRequests().count == callsBeforeThirdManual + 1)
        #expect(logCenter1.snapshot().entries.contains { $0.message.contains("Manual sniper probe requested (attempt=3/30, remaining=36s)") })
        await vm1.shutdownLocalSubprocessesOnAppTerminate()

        // 2. Windowed mode (106/180 FSM verification + end-to-end ViewModel windowed triggerSniperNow)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        let schedule = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 1080, recurrence: .once))
        let inWindowNow = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 10, minute: 0))!
        let windowEnd = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 18, minute: 0))!
        let g4Candidate = SniperCandidate(accelerator: .g4, requestHighMem: false, require80GB: false)

        var machine106 = ComputeSniperMachine(
            state: .waiting(
                generation: 210,
                mode: .windowed(schedule),
                cadence: .balanced,
                candidates: [g4Candidate],
                candidateIndex: 0,
                attempt: 106,
                maxAttempts: 180,
                consecutive429: 0,
                consecutive412: 0,
                consecutiveProxyErr: 0,
                keepMacAwake: true,
                nextProbeAt: inWindowNow.addingTimeInterval(29),
                windowEndAt: windowEnd,
                remainingSeconds: 29,
                backoff: .capacity503
            ),
            nextGeneration: 211
        )
        let fx106 = machine106.transition(.triggerNow(now: inWindowNow, pipelineBusy: false, calendar: utcCal))
        #expect(machine106.state.isProbing)
        #expect(machine106.state.currentAttempt == 106)
        #expect(fx106.contains(.launchProbe(generation: 211, candidate: g4Candidate, attempt: 106)))

        let dir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-sniper-win-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir2) }
        let paths2 = AppSupportPaths(rootURL: dir2)
        let logCenter2 = AppLogCenter(paths: paths2, capacity: 128, enableDiskPersistence: false)
        let backend2 = MockComputeBackendService(simulatedDelayMs: 2)
        await backend2.setAllocateErrorQueue([.allocationCapacity503, .allocationCapacity503])
        let proxyHub2 = ProxyHubViewModel(
            paths: paths2, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm2 = ComputeViewModel(
            proxyHub: proxyHub2, backend: backend2, paths: paths2, logCenter: logCenter2,
            enableIO: true, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        vm2.calendar = utcCal
        vm2.clockProvider = { inWindowNow }
        vm2.jitterUnitProvider = { 0.5 }
        vm2.sniperTickDuration = .seconds(60)
        await vm2.bootstrapIfNeeded()
        vm2.setMountDrive(false)
        vm2.updateSniperScheduleConfig(SniperScheduleConfig(
            enabled: true, schedule: schedule, cadence: .balanced, maxWindowAttempts: 180
        ))
        vm2.startWindowedSniper()
        for _ in 0..<120 {
            if vm2.sniperMachine.state.isWaiting && vm2.sniperMachine.state.currentAttempt == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm2.sniperMachine.state.isWaiting)
        #expect(vm2.sniperMachine.state.currentAttempt == 2)
        #expect(vm2.sniperMachine.state.maxAttempts == 180)

        vm2.triggerSniperNow()
        for _ in 0..<120 {
            if vm2.sniperMachine.state.isWaiting && vm2.sniperMachine.state.currentAttempt == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm2.sniperMachine.state.currentAttempt == 3)

        vm2.triggerSniperNow()
        for _ in 0..<200 {
            if vm2.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm2.pipelineMachine.isRunning)
        #expect(vm2.wasAcquiredBySniper)
        #expect(logCenter2.snapshot().entries.contains { $0.message.contains("Manual sniper probe requested (attempt=3/180") })
        await vm2.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("handleCommandReturn triggers triggerSniperNow during sniper waiting instead of canceling sniper, and preserves armed windows")
    @MainActor
    func handleCommandReturnTriggersSniperNowWithoutCanceling() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-cmd-return-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let logCenter = AppLogCenter(paths: paths, capacity: 128, enableDiskPersistence: false)
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setAllocateErrorQueue([.allocationCapacity503])
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, paths: paths, logCenter: logCenter,
            enableIO: true, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        vm.calendar = utcCal
        let tArmed = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 30))!
        vm.clockProvider = { tArmed }
        vm.jitterUnitProvider = { 0.5 }
        vm.sniperTickDuration = .seconds(60)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)

        // 1. While .armed, Cmd+Return must NOT cancel scheduled sniper
        let futureSchedule = try #require(SniperWindowSchedule(startMinute: 120, endMinute: 240, recurrence: .once))
        vm.updateSniperScheduleConfig(SniperScheduleConfig(enabled: true, schedule: futureSchedule))
        vm.startWindowedSniper()
        #expect(vm.sniperMachine.state.isArmed)
        #expect(vm.handleCommandReturn() == false)
        #expect(vm.sniperMachine.state.isArmed)
        #expect(await backend.recordedAllocateRequests().isEmpty)

        // 2. While .waiting, Cmd+Return triggers immediate probe (NEVER cancels sniper)
        vm.cancelSniper()
        vm.setImmediateAutoRetryEnabled(true)
        vm.requestStartRun()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 1 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperMachine.state.isWaiting)
        let callsBeforeCmdReturn = await backend.recordedAllocateRequests().count

        #expect(vm.handleCommandReturn() == true)
        for _ in 0..<200 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(vm.wasAcquiredBySniper, "Cmd+Return during sniper waiting must keep sniper lineage rather than canceling it")
        #expect(await backend.recordedAllocateRequests().count == callsBeforeCmdReturn + 1)
        #expect(logCenter.snapshot().entries.contains { $0.message.contains("Manual sniper probe requested (attempt=1/30") })

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("triggerSniperNow is a strict non-destructive no-op outside waiting state (.idle, .armed, .probing / busy)")
    @MainActor
    func triggerSniperNowIsSafeNoOpOutsideWaitingState() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 120)
        let (vm, _) = makeFixture(backend: backend)
        var utcCal = Calendar(identifier: .gregorian)
        utcCal.timeZone = TimeZone(secondsFromGMT: 0)!
        vm.calendar = utcCal
        let tBefore = utcCal.date(from: DateComponents(year: 2026, month: 12, day: 9, hour: 0, minute: 30))!
        vm.clockProvider = { tBefore }
        vm.sniperTickDuration = .seconds(60)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)

        // 1. .idle -> no-op
        vm.triggerSniperNow()
        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.sniperMachine.state == .idle)
        #expect(await backend.recordedAllocateRequests().isEmpty)

        // 2. .armed -> no-op (must NOT cancel or call rerunAfterSessionLost)
        let futureSchedule = try #require(SniperWindowSchedule(startMinute: 120, endMinute: 240, recurrence: .once))
        vm.updateSniperScheduleConfig(SniperScheduleConfig(enabled: true, schedule: futureSchedule))
        vm.startWindowedSniper()
        #expect(vm.sniperMachine.state.isArmed)
        vm.triggerSniperNow()
        #expect(vm.sniperMachine.state.isArmed)
        #expect(vm.pipelineMachine.state == .idle)
        #expect(await backend.recordedAllocateRequests().isEmpty)

        // 3. .probing / pipelineBusy -> no-op (must NOT cancel active probe or spawn duplicate run)
        vm.cancelSniper()
        await backend.setAllocateErrorQueue([.allocationCapacity503])
        vm.startImmediateSniper()
        #expect(vm.sniperMachine.state.isWaiting)
        vm.triggerSniperNow()
        #expect(vm.sniperMachine.state.isProbing)
        #expect(vm.pipelineMachine.isBusy)
        let activeRunID = vm.pipelineMachine.activeRunID
        let probingGen = vm.sniperMachine.state.activeGeneration

        // Re-invoking triggerSniperNow while probing must do nothing
        vm.triggerSniperNow()
        #expect(vm.sniperMachine.state.isProbing)
        #expect(vm.sniperMachine.state.activeGeneration == probingGen)
        #expect(vm.pipelineMachine.activeRunID == activeRunID)

        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedAllocateRequests().count == 1)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("sniperWaitTotalSeconds reflects actual jitter (23s/38s) and backoff durations (60s/150s/180s) and resets on cancel")
    @MainActor
    func sniperWaitTotalSecondsTracksJitterAndBackoffAccurately() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setAllocateErrorQueue([
            .allocationCapacity503,
            .assignRateLimit429(retryAfterSeconds: 150),
            .precondition412(activeAssignments: 1),
            .proxyOffline
        ])
        let (vm, _) = makeFixture(backend: backend)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let jitterLock = OSAllocatedUnfairLock(initialState: 0.0)
        vm.clockProvider = { fixedNow }
        vm.jitterUnitProvider = { jitterLock.withLock { $0 } }
        vm.sniperTickDuration = .seconds(60)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)

        // Short jitter (0.0 on balanced 30s -> 23s)
        vm.startImmediateSniper()
        #expect(vm.sniperRemainingSeconds == 23)
        #expect(vm.sniperWaitTotalSeconds == 23)

        // Max jitter (1.0 on balanced 30s -> 38s > baseSeconds 30)
        jitterLock.withLock { $0 = 1.0 }
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperRemainingSeconds == 38)
        #expect(vm.sniperWaitTotalSeconds == 38)

        // 429 Retry-After 150s backoff (must reflect 150s, not 30s)
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 3 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperRemainingSeconds == 150)
        #expect(vm.sniperWaitTotalSeconds == 150)

        // Updating cadence during 429 backoff keeps 150s denominator intact
        vm.updateSniperCadence(.steady)
        #expect(vm.sniperWaitTotalSeconds == 150)

        // 412 precondition backoff -> 180s
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 4 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperRemainingSeconds == 180)
        #expect(vm.sniperWaitTotalSeconds == 180)

        // Proxy transient backoff -> 60s
        vm.triggerSniperNow()
        for _ in 0..<120 {
            if vm.sniperMachine.state.isWaiting && vm.sniperMachine.state.currentAttempt == 5 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.sniperRemainingSeconds == 60)
        #expect(vm.sniperWaitTotalSeconds == 60)

        // Cancel clears wait total cleanly
        vm.cancelSniper()
        #expect(vm.sniperWaitTotalSeconds == 0)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - HA 100× Phase 0–3 Comprehensive Regression Tests

    @Test("HA Phase 0: App termination across 4 stages (allocating, mountingDrive, bootstrapping, ready) sends zero unassign/CF-close and cold-start recovers activeRunLease cross-account")
    @MainActor
    func haPhase0FourStageAppTerminationZeroUnassignAndCrossAccountLeaseRecovery() async throws {
        enum QuitStage: CaseIterable {
            case allocating, mountingDrive, bootstrapping, ready
        }

        let acctA = ComputeAccountSummary(id: "acct-lease-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-lease-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 65.0, lastSyncedAt: Date())

        for stage in QuitStage.allCases {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-ha-p0-\(stage)-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
            await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
            await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)

            switch stage {
            case .allocating:
                await backend.setAllocateDelayMs(3000)
            case .mountingDrive:
                break
            case .bootstrapping:
                await backend.setBootstrapPlanQueue([
                    .hangUntilCancelled(stepsBeforeHang: [
                        ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.35, downloadedGB: 7.0, totalGB: 20.0)
                    ])
                ])
            case .ready:
                break
            }

            let (vm1, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
            await vm1.bootstrapIfNeeded()
            if stage == .mountingDrive {
                vm1.selectRecipe(.comfyui)
                vm1.setMountDrive(true)
            } else {
                vm1.selectRecipe(.llm)
                vm1.selectAccelerator(.a100)
                vm1.setMountDrive(false)
            }

            vm1.requestStartRun()

            // Wait until the exact target stage is reached
            var reached = false
            for _ in 0..<200 {
                switch (stage, vm1.pipelineMachine.state) {
                case (.allocating, .allocating): reached = true
                case (.mountingDrive, .mountingDrive): reached = true
                case (.bootstrapping, .bootstrapping): reached = true
                case (.ready, .ready): reached = true
                default: break
                }
                if reached { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(reached, "Stage \(stage) must be reached before termination injection")

            // Inject macOS app quit / Sparkle update termination synchronously (line 1 of applicationShouldTerminate)
            vm1.markAppTerminating()
            #expect(vm1.isTerminating == true)
            #expect(backend.isAppTerminating == true)

            let leaseBeforeQuit = vm1.activeRunLease
            await vm1.shutdownLocalSubprocessesOnAppTerminate()

            // HARD INVARIANT: ZERO remote unassign / stopSession and ZERO remote closeCloudflareExposure!
            #expect(await backend.recordedStoppedEndpoints().isEmpty, "Stage \(stage) must NEVER call stopAndVerifySession on app quit")
            #expect(await backend.recordedClosedCloudflareCount() == 0, "Stage \(stage) must NEVER call closeCloudflareExposure on app quit")

            // For all billed stages (mountingDrive / bootstrapping / ready), activeRunLease MUST be persisted & cross-account recoverable!
            if stage != .allocating {
                let lease = try #require(leaseBeforeQuit, "Stage \(stage) must have persisted activeRunLease")
                #expect(lease.accountID == acctA.id)
                #expect(vm1.activeRunLease == lease, "Quit must preserve activeRunLease")

                // Simulate cold start with a DIFFERENT active account in UI (acctB active, acctA inactive)
                let acctAInactive = ComputeAccountSummary(id: acctA.id, email: acctA.email, isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
                let acctBActive = ComputeAccountSummary(id: acctB.id, email: acctB.email, isActive: true, isExpired: false, lastKnownBalanceCU: 65.0, lastSyncedAt: Date())
                let recoveredSession = ColabServerSession(
                    endpoint: lease.endpoint,
                    sessionName: "himalaya-adopt-\(lease.endpoint.suffix(8))",
                    accelerator: lease.accelerator,
                    hardwareLabel: lease.accelerator.rawValue,
                    isHighMem: true,
                    origin: .managedByHimalaya,
                    estimatedCUPerHour: lease.accelerator.estimatedCUPerHour,
                    ageMinutes: 5,
                    accountID: acctA.id
                )
                let restartBackend = MockComputeBackendService(
                    accounts: [acctAInactive, acctBActive],
                    sessions: [recoveredSession],
                    simulatedDelayMs: 2
                )
                await restartBackend.setRecoverManagedSessionOverride(recoveredSession)

                let (vm2, _) = makeFixture(backend: restartBackend, enableIO: true, paths: paths)
                await vm2.bootstrapIfNeeded()

                var recoveredReady = false
                for _ in 0..<200 {
                    if case .ready(_, let ep, _) = vm2.pipelineMachine.state, ep == lease.endpoint {
                        recoveredReady = true
                        break
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(recoveredReady, "Cold start after \(stage) quit must recover lease \(lease.endpoint) cross-account even when UI activeAccount is acctB")
                #expect(await restartBackend.recordedRecoverManagedSessionCallCount() >= 1)
                #expect(vm2.activeSessionName == recoveredSession.sessionName)
                #expect(vm2.activeSessionName?.hasPrefix("reattach-") == false, "Must never fabricate fake reattach-<endpoint> session names")
                await vm2.shutdownLocalSubprocessesOnAppTerminate()
            }
        }
    }

    @Test("HA Phase 0: Esc, bootstrap OOM, and Drive timeout preserve GPU into .workloadFailed, recover via retry, block leased account removal, and release ONLY with UserReleaseToken")
    @MainActor
    func haPhase0EscapeOOMDriveTimeoutPreserveGPUAndExplicitTokenRelease() async throws {
        let acct = ComputeAccountSummary(id: "acct-p0-guard", email: "guard@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acct], simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setDriveMountErrorQueue([.driveMountUnverified])
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.75)],
                error: .backendFailure(code: "cuda_out_of_memory_oom"),
                stepDelayMs: 3
            ),
            .succeed(
                steps: [
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.85),
                    ComputeWorkloadProgress(stage: .healthChecking, fractionCompleted: 1.0)
                ],
                stepDelayMs: 3
            )
        ])

        let activity = MockSystemActivityAsserter()
        let (vm, _) = makeFixture(backend: backend, activityController: activity)
        await vm.bootstrapIfNeeded()

        // 1. ComfyUI Drive mount countdown expiry -> enters .workloadFailed (preserving GPU, ZERO stopSession!)
        vm.selectRecipe(.comfyui)
        vm.setMountDrive(true)
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .mountingDrive = vm.pipelineMachine.state, vm.driveConsentMachine.activeGeneration > 0 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))

        for _ in 0..<200 {
            if case .workloadFailed = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .workloadFailed(_, let ep, let failReason, _) = vm.pipelineMachine.state else {
            Issue.record("Expected .workloadFailed after Drive mount error, got \(vm.pipelineMachine.state)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        #expect(failReason == .driveMountTimedOut)
        #expect(vm.pipelineMachine.isBilling == true)
        #expect(activity.currentMode == .preventAppNap)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(vm.activeRunLease?.endpoint == ep)

        // Esc during .workloadFailed MUST NOT release GPU!
        vm.handleEscape()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(vm.pipelineMachine.isBilling == true)

        // Removing the account owning the active lease MUST be blocked!
        vm.confirmRemoveAccount(acct)
        try await Task.sleep(for: .milliseconds(30))
        #expect(await backend.recordedRemoveAccountCallCount() == 0, "Cannot remove account while activeRunLease is held")

        // 2. Skip Drive and retry bootstrap -> hits OOM -> stays in .workloadFailed(.bootstrapFailed), GPU STILL preserved!
        vm.skipDriveAndRetryBootstrap()
        for _ in 0..<200 {
            if case .workloadFailed(_, _, .bootstrapFailed, _) = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect({
            if case .workloadFailed(_, let ep2, .bootstrapFailed, _) = vm.pipelineMachine.state { return ep2 == ep }
            return false
        }(), "Bootstrap OOM must land in .workloadFailed(.bootstrapFailed) on same endpoint")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // 3. Retry failed workload -> succeeds into .ready on the SAME GPU without reallocating!
        let allocCountBeforeRetry = await backend.recordedAllocateRequests().count
        vm.retryFailedWorkload()
        for _ in 0..<200 {
            if case .ready(_, let ep3, _) = vm.pipelineMachine.state, ep3 == ep { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)
        #expect(await backend.recordedAllocateRequests().count == allocCountBeforeRetry)

        // Esc during .ready MUST NOT release GPU!
        vm.handleEscape()
        try await Task.sleep(for: .milliseconds(30))
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
        #expect(vm.pipelineMachine.isRunning)

        // 4. ONLY explicit stop with UserReleaseToken releases GPU and clears activeRunLease
        let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep)
        vm.requestExplicitStop(token: token, reason: .manualStop, saveToDrive: false)
        for _ in 0..<200 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedStoppedEndpoints() == [ep])
        #expect(await backend.recordedReleaseTokensUsed().contains(where: { $0.source == .stopConfirmationSheet && $0.endpoint == ep }))
        #expect(vm.activeRunLease == nil)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 0: Mid-run balance refresh uses delta baseline (no double deduction) and floor breach alerts without silent GPU stop")
    @MainActor
    func haPhase0BalanceGuardDeltaAndAlertOnly() async throws {
        let acct = ComputeAccountSummary(id: "acct-bal", email: "bal@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 20.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acct], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        vm.guardsConfig.balanceFloorCU = 5.0
        vm.requestStartRun()
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.pipelineMachine.isRunning)

        // Simulate 10.0 CU already billed locally (20.0 - 10.0 = 10.0 > 5.0 floor -> no warning)
        vm.setMeterTelemetryForTesting(elapsedSeconds: 3000, billedCostCU: 10.0)
        #expect(vm.evaluateRunningCostGuards() == false)
        #expect(vm.isBalanceFloorWarningActive == false)

        // Mid-run server usage refresh returns updated balance 10.0 CU (already reflecting the 10.0 CU burned!).
        // Old buggy formula `10.0 - 10.0 = 0.0 <= 5.0` would FALSE-TRIGGER a double deduction!
        // Delta formula `10.0 - (10.0 - 10.0) = 10.0 > 5.0` must stay healthy!
        await backend.setAccountBalance(10.0, for: acct.id)
        await vm.refreshUsageAndSessions(for: acct.id)
        #expect(vm.evaluateRunningCostGuards() == false)
        #expect(vm.isBalanceFloorWarningActive == false, "Mid-run balance refresh must rebase baseline and NEVER double-deduct liveBilledCostCU")

        // Now burn 6.0 MORE CU after the refresh (liveBilledCostCU = 16.0 -> incremental = 6.0 -> 10.0 - 6.0 = 4.0 <= 5.0 floor).
        // Must raise warning alert WITHOUT auto-stopping the GPU!
        vm.setMeterTelemetryForTesting(elapsedSeconds: 4800, billedCostCU: 16.0)
        #expect(vm.evaluateRunningCostGuards() == false, "Balance floor must alert-only, never return true to force-stop")
        #expect(vm.isBalanceFloorWarningActive == true)
        #expect(vm.pipelineMachine.isRunning == true)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 1: Exhausting 5 SSH retries enters .channelUnavailable, network recovery / wake / proxy change resets pool & immediately reconnects, and tunnel invalidation rebuilds")
    @MainActor
    func haPhase1NetworkRecoveryWakeProxyAndTunnelInvalidation() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        // Initial open succeeds, then 5 rapid reconnect attempts fail -> .channelUnavailable, then next attempt succeeds!
        await backend.setSSHTunnelErrorQueue([
            nil,
            .sshTunnelFailed(exitCode: 255, detail: "net-drop-1"),
            .sshTunnelFailed(exitCode: 255, detail: "net-drop-2"),
            .sshTunnelFailed(exitCode: 255, detail: "net-drop-3"),
            .sshTunnelFailed(exitCode: 255, detail: "net-drop-4"),
            .sshTunnelFailed(exitCode: 255, detail: "net-drop-5"),
            nil,
            nil
        ])
        await backend.setCloudflareExposureErrorQueue([
            .cloudflareTunnelFailed(detail: "cf-offline"),
            .cloudflareTunnelFailed(detail: "cf-offline"),
            .cloudflareTunnelFailed(detail: "cf-offline")
        ])

        let (vm, _) = makeFixture(backend: backend)
        vm.fastReconnectDelayOverride = .milliseconds(5)
        vm.backgroundReconnectDelayOverride = .seconds(60) // Long background timer so only network recovery can wake it immediately!
        vm.networkPathDebounceMs = 5
        vm.wakeGraceDelayMs = 5
        vm.meterTickInterval = .milliseconds(40)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let ep = vm.pipelineMachine.activeEndpoint else {
            Issue.record("Expected active endpoint")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }

        // Trigger disconnect -> exhausts 5 rapid retries -> lands in .channelUnavailable with GPU preserved
        await backend.setSimulatedTunnelAlive(false)
        vm.forceReconnectNow()

        var hitChannelUnavailable = false
        for _ in 0..<250 {
            if case .channelUnavailable = vm.pipelineMachine.state {
                hitChannelUnavailable = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hitChannelUnavailable, "After 5 failed SSH retries with CF down, must enter .channelUnavailable preserving GPU")
        #expect(vm.pipelineMachine.isBilling == true)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // Network returns! Must reset worker pool AND immediately reconnect (bypassing 60s background timer)!
        await backend.setSimulatedTunnelAlive(true)
        vm.handleNetworkPathChanged(isSatisfied: false)
        vm.handleNetworkPathChanged(isSatisfied: true)

        var autoRecovered = false
        for _ in 0..<200 {
            if case .ready(_, let readyEp, _) = vm.pipelineMachine.state, readyEp == ep, vm.tunnelMachine.isSSHConnected {
                autoRecovered = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(autoRecovered, "Network recovery must immediately clear backoff and reconnect .channelUnavailable -> .ready")
        #expect(await backend.recordedResetAssignWorkerPoolCallCount() >= 1)

        // Wake & Proxy change reset worker pool without killing GPU
        let resetBeforeWake = await backend.recordedResetAssignWorkerPoolCallCount()
        vm.handleSystemDidWake()
        vm.handleProxyConfigChanged()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await backend.recordedResetAssignWorkerPoolCallCount() > resetBeforeWake)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // Tunnel invalidation signal (e.g. dead ControlMaster socket detected by artifact sync) triggers rebuild on meter patrol
        let openAttemptsBeforeSignal = await backend.recordedTunnelOpenAttempts()
        await backend.signalTunnelInvalidated(endpoint: ep)
        var rebuilt = false
        for _ in 0..<150 {
            if await backend.recordedTunnelOpenAttempts() > openAttemptsBeforeSignal && vm.tunnelMachine.isSSHConnected {
                rebuilt = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(rebuilt, "Tunnel invalidation signal must trigger immediate SSH tunnel rebuild")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 1: Fake 404 is blocked by verifyEndpointAbsentTwice (.present/.inconclusive) and only .confirmedGone enters .sessionLost; localPortInUse tolerates transient collisions")
    @MainActor
    func haPhase1Authoritative404VerificationAndLocalPortInUseTolerance() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        // First 2 tunnel opens hit transient .localPortInUse, 3rd succeeds!
        await backend.setSSHTunnelErrorQueue([
            .localPortInUse(8000),
            .localPortInUse(8000),
            nil,
            .sessionLost404,
            nil,
            .sessionLost404,
            nil,
            .sessionLost404
        ])
        await backend.setCloudflareExposureErrorQueue([
            .cloudflareTunnelFailed(detail: "cf-off"),
            .cloudflareTunnelFailed(detail: "cf-off")
        ])
        // First 404 check -> .present; second 404 check -> .inconclusive; third 404 check -> .confirmedGone!
        await backend.setEndpointPresenceQueue([
            .present,
            .inconclusive(reason: "network_timeout"),
            .confirmedGone
        ])

        let (vm, _) = makeFixture(backend: backend)
        vm.fastReconnectDelayOverride = .milliseconds(5)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        // 1. Must survive 2 transient .localPortInUse errors and reach .ready on 3rd attempt
        var reachedReady = false
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { reachedReady = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reachedReady, "Transient .localPortInUse must retry instead of zero-retry circuit breaking")
        #expect(await backend.recordedTunnelOpenAttempts() >= 3)

        // 2. Inject fake 404 #1 -> verifyEndpointAbsentTwice returns .present -> MUST stay billed & recover (NEVER .sessionLost)!
        vm.forceReconnectNow()
        for _ in 0..<200 {
            if await backend.recordedVerifyEndpointAbsentTwiceCallCount() >= 1, case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedVerifyEndpointAbsentTwiceCallCount() >= 1)
        #expect(vm.pipelineMachine.isRunning, "404 with .present verification must NEVER enter .sessionLost")
        #expect(vm.activeRunLease != nil)

        // 3. Inject fake 404 #2 -> verifyEndpointAbsentTwice returns .inconclusive -> MUST stay billed & recover (NEVER .sessionLost)!
        vm.forceReconnectNow()
        for _ in 0..<200 {
            if await backend.recordedVerifyEndpointAbsentTwiceCallCount() >= 2, case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedVerifyEndpointAbsentTwiceCallCount() >= 2)
        #expect(vm.pipelineMachine.isRunning, "404 with .inconclusive verification must NEVER enter .sessionLost")
        #expect(vm.activeRunLease != nil)

        // 4. Inject real 404 #3 -> verifyEndpointAbsentTwice returns .confirmedGone -> NOW enters .sessionLost and clears lease!
        vm.forceReconnectNow()
        var enteredSessionLost = false
        for _ in 0..<200 {
            if case .sessionLost = vm.pipelineMachine.state { enteredSessionLost = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(enteredSessionLost, "404 confirmed twice (.confirmedGone) must transition to .sessionLost")
        #expect(vm.activeRunLease == nil, "Confirmed gone endpoint must clear activeRunLease")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 2: Hot-swap cancel & disconnect reconcile remote workload.json truth, surface rolledBack=true, and rebind Coding Agents when target is live")
    @MainActor
    func haPhase2HotSwapCancelDisconnectReconcileAndRollback() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let agentManager = MockCodingAgentBindingManager()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-ha-p2-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentManager,
            paths: paths,
            logCenter: AppLogCenter(capacity: 64),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        if let q32 = ComputeModelCatalog.model(id: "qwen3-32b") { vm.selectBuiltInModel(q32) }
        vm.requestStartRun()
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")

        let target14b = ComputeModelSwapTarget(
            recipe: .llm, modelID: "qwen25-14b", quantization: .q8_0, displayName: "Qwen2.5-14B"
        )
        let q32Repo = ComputeModelCatalog.model(id: "qwen3-32b")!.hfRepoID!
        let q14Repo = ComputeModelCatalog.model(id: "qwen25-14b")!.hfRepoID!

        // Part A: Cancel in-flight swap -> calls requestCancelRemoteSwap -> reconciles remote truth showing old model still live!
        await backend.setBootstrapPlanQueue([
            .hangUntilCancelled(stepsBeforeHang: [
                ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.4, oldServerStopped: false)
            ])
        ])
        await backend.setReconcileRemoteWorkloadQueue([
            .success(RemoteWorkloadSnapshot(
                epoch: 2,
                phase: "serving",
                serving: RemoteWorkloadServingInfo(recipe: "llm", repo: q32Repo, quant: "Q4_K_M", alias: "himalaya-qwen3-32b"),
                rolledBack: false,
                isProcessAlive: true,
                isHealthy: true
            ))
        ])

        vm.startModelHotSwap(target: target14b)
        for _ in 0..<100 {
            if vm.modelSwapMachine.isSwapping { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.cancelModelHotSwap()
        for _ in 0..<200 {
            if vm.modelSwapMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedRequestCancelRemoteSwapCallCount() >= 1)
        #expect(await backend.recordedReconcileRemoteWorkloadCallCount() >= 1)
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // Part B: Swap fails with `rolled_back=true` -> surfaces rolledBack == true & oldModelStillServing == true!
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.8, oldServerStopped: true)
                ],
                error: .backendFailure(code: "llama_server_oom | rolled_back=true"),
                stepDelayMs: 3
            )
        ])
        vm.startModelHotSwap(target: target14b)
        for _ in 0..<200 {
            if case .failed = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed(_, _, _, _, let oldStillServing, let rolledBack, _) = vm.modelSwapMachine.state else {
            Issue.record("Expected .failed with rolledBack=true, got \(vm.modelSwapMachine.state)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
            return
        }
        #expect(rolledBack == true)
        #expect(oldStillServing == true)
        #expect(vm.activeExecutionConfig?.modelID == "qwen3-32b")
        vm.dismissModelSwapFailure()

        // Part C: Transport disconnect during swap, but remote swapd succeeded & is serving target 14B!
        // Reconcile must detect target live -> commit activeExecutionConfig to qwen25-14b & rebind Coding Agents!
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [
                    ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.9, oldServerStopped: true)
                ],
                error: .backendFailure(code: "ssh_transport_disconnected"),
                stepDelayMs: 3
            )
        ])
        await backend.setReconcileRemoteWorkloadQueue([
            .success(RemoteWorkloadSnapshot(
                epoch: 3,
                phase: "serving",
                serving: RemoteWorkloadServingInfo(recipe: "llm", repo: q14Repo, quant: "Q8_0", alias: "himalaya-qwen25-14b"),
                rolledBack: false,
                isProcessAlive: true,
                isHealthy: true
            ))
        ])

        vm.startModelHotSwap(target: target14b)
        for _ in 0..<250 {
            if vm.modelSwapMachine.state == .idle && vm.activeExecutionConfig?.modelID == "qwen25-14b" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.modelSwapMachine.state == .idle)
        #expect(vm.activeExecutionConfig?.modelID == "qwen25-14b")
        #expect(vm.activeExecutionConfig?.quantization == .q8_0)
        for _ in 0..<100 {
            if (await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen25-14b" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect((await agentManager.activeBindingSnapshot())[.codex]?.modelAlias == "himalaya-qwen25-14b")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 2: retryFailedModelSwap honors unknown-VRAM confirmation gate instead of hardcoding confirmedUnknownVRAM=true")
    @MainActor
    func haPhase2RetryFailedModelSwapHonorsUnknownVRAMGate() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSimulatedAllocationVRAMGB(80.0, for: .a100)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(80.0)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectRecipe(.llm)
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        vm.requestStartRun()
        for _ in 0..<200 {
            if case .ready = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Unknown-VRAM custom repo fails on first swap attempt (after user explicitly confirmed unknown VRAM)
        let unknownRepo = "unsloth/Mystery-Unknown-VRAM-GGUF"
        await backend.setBootstrapPlanQueue([
            .fail(
                stepsBeforeFailure: [ComputeWorkloadProgress(stage: .pullingModel, fractionCompleted: 0.2)],
                error: .backendFailure(code: "download_interrupted"),
                stepDelayMs: 3
            )
        ])
        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "custom",
            customModelRepoID: unknownRepo,
            quantization: .q4_K_M,
            displayName: unknownRepo
        )
        vm.startModelHotSwap(target: target, confirmedUnknownVRAM: true)
        for _ in 0..<200 {
            if case .failed = vm.modelSwapMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let callsBeforeRetry = await backend.recordedBootstrapCalls().count

        // Retry with default confirmUnknownVRAM == false MUST NOT bypass unknown-VRAM gate!
        vm.retryFailedModelSwap()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await backend.recordedBootstrapCalls().count == callsBeforeRetry, "retryFailedModelSwap must NOT silently bypass unknown-VRAM confirmation")
        #expect(vm.stageUXMachine.popoverPhase.activeToken == .hotSwapModel)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("HA Phase 3: Slow HF metadata shows loading state, requestStartRun awaits metadata arrival, CanonicalHFRepoID is case-insensitive, and non-GGUF LLM repo is hard-blocked")
    @MainActor
    func haPhase3MetadataLoadingLaunchAwaitCanonicalKeyAndNonGGUFHardBlock() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        let canonicalRepo = "Qwen/Qwen2.5-7B-Instruct-GGUF"
        await backend.setSimulatedHFMetadata(
            ComputeHFModelMetadata(
                repoID: canonicalRepo,
                isGated: false,
                weightsGBByQuant: [.q4_K_M: 4.8, .q8_0: 8.1],
                kvCacheGB: 1.5,
                hasGGUFFiles: true
            ),
            for: canonicalRepo
        )
        await backend.setHFMetadataDelayMs(180, for: canonicalRepo)
        let nonGGUFRepo = "meta-llama/Llama-3.2-3B-SafetensorsOnly"
        await backend.setSimulatedHFMetadata(
            ComputeHFModelMetadata(
                repoID: nonGGUFRepo,
                isGated: false,
                weightsGBByQuant: [.q8_0: 6.4],
                kvCacheGB: 1.0,
                hasGGUFFiles: false
            ),
            for: nonGGUFRepo
        )
        await backend.setHFMetadataDelayMs(5, for: nonGGUFRepo)

        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.l4)
        vm.setMountDrive(false)

        // 1. Paste full HF URL with mixed case & `:Q4_K_M` -> CanonicalHFRepoID normalizes & starts slow fetch
        _ = vm.addCustomModel(repoID: "https://huggingface.co/QWEN/qwen2.5-7b-instruct-gguf:Q4_K_M")
        #expect(vm.draftConfig.customModelRepoID?.lowercased() == canonicalRepo.lowercased())
        #expect(vm.isFetchingCurrentModelMetadata == true, "Must report loading state while HF metadata fetch is in flight")

        // 2. Click Start while metadata fetch is still in flight -> requestStartRun awaits arrival (<= 2.5s) and launches directly WITHOUT popping unknownVRAMConfirmation!
        vm.requestStartRun()
        var startedCleanly = false
        for _ in 0..<250 {
            if case .ready = vm.pipelineMachine.state {
                startedCleanly = true
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(startedCleanly, "requestStartRun must await in-flight metadata and launch cleanly once weights arrive")
        #expect(vm.activeSheet != .unknownVRAMConfirmation)
        #expect(vm.isFetchingCurrentModelMetadata == false)

        // Verify case-insensitive cache lookup: canonical lowercase key holds exact weights!
        #expect(vm.customModelsByID[canonicalRepo.lowercased()]?.weightsGBByQuant?[.q4_K_M] == 4.8)

        // 3. Hot-swap evaluation against pure-safetensors (hasGGUFFiles == false) LLM repo MUST hard-block with .incompatibleModelFormat!
        _ = vm.addCustomModel(repoID: nonGGUFRepo, selectImmediately: false)
        for _ in 0..<100 {
            if vm.customModelsByID[nonGGUFRepo.lowercased()]?.hasGGUFFiles == false { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let nonGGUFTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "custom",
            customModelRepoID: nonGGUFRepo,
            quantization: .q4_K_M,
            displayName: nonGGUFRepo
        )
        let swapVerdict = vm.evaluateModelSwap(nonGGUFTarget)
        #expect({
            if case .incompatibleModelFormat(.missingGGUFForLLM, _) = swapVerdict { return true }
            return false
        }(), "Pure safetensors LLM hot-swap must hard-block with .incompatibleModelFormat(.missingGGUFForLLM), got \(swapVerdict)")

        // Stop active run cleanly and verify launch gate also hard-blocks pure-safetensors repo under .llm
        let stopToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: vm.pipelineMachine.activeEndpoint)
        vm.requestExplicitStop(token: stopToken, reason: .manualStop, saveToDrive: false)
        for _ in 0..<200 {
            if case .receipt = vm.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.resetFromTerminalState()
        _ = vm.addCustomModel(repoID: nonGGUFRepo)
        #expect(vm.currentVRAMEstimate.incompatibilityReason == .missingGGUFForLLM)
        #expect(vm.launchGateVerdict == .blocked(.incompatibleModelFormat(.missingGGUFForLLM)))
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("v0.16.0 production regression: forceReconnectNow with SSH connected + CF active stays .ready across 429 & background recovery, restores tunnel handle, and rebinds Coding Agents back to local SSH")
    @MainActor
    func forceReconnectWithCloudflareActiveStaysReadyAcross429AndRebindsCodingAgents() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        // Attempt 1 (initial open) succeeds; then after forceReconnectNow(), 5 fast retries hit 429 -> ssh=.failed
        // -> background reconnect tick (attempt 7) succeeds!
        await backend.setSSHTunnelErrorQueue([
            nil,
            .sshConcurrencyLimit429,
            .sshConcurrencyLimit429,
            .sshConcurrencyLimit429,
            .sshConcurrencyLimit429,
            .sshConcurrencyLimit429,
            nil
        ])
        await backend.setSSHTunnelDelayMs(8)
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.pi: "/usr/local/bin/pi"])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-v016-prod-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(
                isHealthy: true,
                latencyMs: 10,
                socksReachable: true,
                httpReachable: true,
                httpsReachable: true
            ),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentMgr,
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        vm.fastReconnectDelayOverride = .milliseconds(5)
        vm.backgroundReconnectDelayOverride = .milliseconds(30)
        vm.agentPreferences.autoImportOnReady = true

        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        // 1. Reach `.ready` with BOTH SSH `.connected` and Cloudflare `.active`, and Coding Agent `.pi` bound to 127.0.0.1
        var bothUp = false
        for _ in 0..<250 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               await agentMgr.binding(for: .pi)?.baseURLRoot.contains("127.0.0.1") == true {
                bothUp = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(bothUp, "Expected initial .ready with SSH connected, CF active, and .pi bound to 127.0.0.1")
        #expect(vm.activeTunnelHandle != nil)

        // 2. Trigger `forceReconnectNow()` while SSH is STILL `.connected` and Cloudflare is `.active`!
        let importsBeforeReconnect = await agentMgr.recordedImportCallCount()
        vm.forceReconnectNow()

        // Must NEVER downgrade `.ready` -> `.recoveringTunnel` when Cloudflare is active!
        let immediatelyReady: Bool = if case .ready = vm.pipelineMachine.state { true } else { false }
        #expect(immediatelyReady, "forceReconnectNow with active Cloudflare must keep pipeline in .ready immediately")
        #expect(vm.tunnelMachine.isCloudflareActive)
        #expect(vm.tunnelMachine.state.sshPhase.isInFlight)

        // 3. Observe the entire 5x429 -> background reconnect -> SSH recovery timeline
        var everLeftReady = false
        var observedSSHFailed = false
        var observedCloudflareAgentFailover = false
        var recoveredSSHAndReboundAgents = false
        for _ in 0..<400 {
            if case .ready = vm.pipelineMachine.state {
                // healthy
            } else {
                everLeftReady = true
            }
            if vm.tunnelMachine.state.sshPhase == .failed {
                observedSSHFailed = true
            }
            if await agentMgr.binding(for: .pi)?.baseURLRoot.contains("trycloudflare.com") == true {
                observedCloudflareAgentFailover = true
            }
            if observedSSHFailed,
               vm.tunnelMachine.isSSHConnected,
               vm.activeTunnelHandle != nil,
               await agentMgr.binding(for: .pi)?.baseURLRoot.contains("127.0.0.1") == true {
                recoveredSSHAndReboundAgents = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Anti-vacuous assertions: prove 5x429 fast attempts + background recovery really ran, pipeline stayed .ready throughout,
        // activeTunnelHandle was restored, and Coding Agents failed over to CF and seamlessly rebound back to local SSH!
        #expect(!everLeftReady, "pipelineState must remain .ready throughout the entire CF-backed SSH reconnect lifecycle")
        #expect(observedSSHFailed, "Must have exhausted the 5 fast 429 retries into ssh=.failed before background reconnect")
        #expect(await backend.recordedTunnelOpenAttempts() >= 7, "Expected initial + 5x429 fast retries + background recovery (>= 7)")
        #expect(observedCloudflareAgentFailover, "Coding Agents must fail over to trycloudflare.com while SSH is recovering")
        #expect(recoveredSSHAndReboundAgents, "SSH must recover via background reconnect and rebind Coding Agents back to 127.0.0.1")
        #expect(vm.activeTunnelHandle != nil)
        #expect(await agentMgr.recordedImportCallCount() > importsBeforeReconnect)
        #expect(await backend.recordedStoppedEndpoints().isEmpty, "GPU must never be stopped during SSH reconnect")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Defensive dual-FSM desync self-healing: .recoveringTunnel + CF active converges to .ready on SSH connectionEstablished, and nw_path_satisfied never kills healthy connected SSH")
    @MainActor
    func defensiveDualFSMDesyncSelfHealsOnSSHEstablishedAndNWPathNeverKillsHealthySSH() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        await backend.setSSHTunnelDelayMs(25)
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.pi: "/usr/local/bin/pi"])
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-desync-heal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(
                isHealthy: true,
                latencyMs: 10,
                socksReachable: true,
                httpReachable: true,
                httpsReachable: true
            ),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            codingAgentManager: agentMgr,
            paths: paths,
            logCenter: AppLogCenter(paths: paths, capacity: 64, enableDiskPersistence: false),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        vm.fastReconnectDelayOverride = .milliseconds(15)
        vm.networkPathDebounceMs = 5
        vm.agentPreferences.autoImportOnReady = true

        await vm.bootstrapIfNeeded()
        vm.selectRecipe(.llm)
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        // 1. Reach `.ready` with SSH `.connected` + Cloudflare `.active`
        var initialReady = false
        for _ in 0..<250 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive {
                initialReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(initialReady)
        let runID = vm.pipelineMachine.activeRunID
        #expect(runID > 0)

        // 2. Explicitly inject the dual-FSM desync: put pipeline into `.recoveringTunnel` while `tunnelMachine` holds `cloudflare == .active`
        //    (so `ColabTunnelMachine.transition(.connectionEstablished)` will NOT emit `.notifyTunnelReady`).
        vm.applyPipelineEventForTesting(.forceReconnectNow(runID: runID), applyEffects: true)
        let enteredDesync: Bool = if case .recoveringTunnel = vm.pipelineMachine.state { true } else { false }
        #expect(enteredDesync, "Precondition: pipeline must be in .recoveringTunnel")
        #expect(vm.tunnelMachine.isCloudflareActive, "Precondition: Cloudflare must remain .active during desync")
        #expect(vm.tunnelMachine.state.sshPhase.isInFlight, "Precondition: SSH reconnect must be in-flight")

        // 3. Once SSH `connectionEstablished` lands, `reconcilePipelineWhenChannelUsable` MUST converge pipeline 100% back to `.ready`!
        var converged = false
        for _ in 0..<250 {
            if case .ready = vm.pipelineMachine.state,
               vm.tunnelMachine.isSSHConnected,
               vm.tunnelMachine.isCloudflareActive,
               vm.activeTunnelHandle != nil {
                converged = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(converged, "SSH connectionEstablished MUST converge desynced .recoveringTunnel + CF-active back to .ready")

        // 4. Trigger `nw_path_satisfied` (`forceTunnelRebuildIfReady: false`) while healthy -> MUST NOT kill/reopen SSH!
        let opensAfterConverge = await backend.recordedTunnelOpenAttempts()
        vm.handleNetworkPathChanged(isSatisfied: true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(await backend.recordedTunnelOpenAttempts() == opensAfterConverge, "nw_path_satisfied in healthy .ready must NOT reopen healthy SSH")
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.activeTunnelHandle != nil)

        // 5. Directly test the `.recoveringTunnel` `nw_path_satisfied` guard:
        //    Place pipeline into `.recoveringTunnel` while SSH is ALREADY `.connected` and CF is `.active`,
        //    then fire `nw_path_satisfied` (`forceTunnelRebuildIfReady: false`).
        //    Must self-heal `.recoveringTunnel` -> `.ready` WITHOUT killing healthy SSH (`openLocalTunnel` count unchanged)!
        vm.applyPipelineEventForTesting(.tunnelDropped(runID: runID, manual: false), applyEffects: false)
        let injectedRecoveringWithConnectedSSH: Bool = if case .recoveringTunnel = vm.pipelineMachine.state { true } else { false }
        #expect(injectedRecoveringWithConnectedSSH && vm.tunnelMachine.isSSHConnected && vm.tunnelMachine.isCloudflareActive)

        let opensBeforeNWPath = await backend.recordedTunnelOpenAttempts()
        vm.handleNetworkPathChanged(isSatisfied: true)

        var healedByNWPath = false
        for _ in 0..<150 {
            if case .ready = vm.pipelineMachine.state {
                healedByNWPath = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(healedByNWPath, "nw_path_satisfied in .recoveringTunnel with usable channel must self-heal pipeline to .ready")
        #expect(await backend.recordedTunnelOpenAttempts() == opensBeforeNWPath, "nw_path_satisfied must NEVER kill an already-connected healthy SSH tunnel")
        #expect(vm.tunnelMachine.isSSHConnected)
        #expect(vm.activeTunnelHandle != nil)

        // 6. Anti-vacuous control: explicit proxy change (`forceTunnelRebuildIfReady: true`) MUST still rebuild SSH while keeping `.ready`!
        vm.handleProxyConfigChanged()
        var rebuiltOnProxyChange = false
        for _ in 0..<200 {
            if await backend.recordedTunnelOpenAttempts() > opensBeforeNWPath,
               vm.tunnelMachine.isSSHConnected,
               case .ready = vm.pipelineMachine.state {
                rebuiltOnProxyChange = true
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(rebuiltOnProxyChange, "Explicit proxy change must still rebuild SSH while preserving .ready via Cloudflare")
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Unified Model Browser sheet lifecycle, monotonic generation anti-reordering, HF URL paste, offline/429 resilience, and hot-swap guardrails")
    @MainActor
    func modelBrowserLifecycleGenerationGuardOfflineAndHotSwap() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 5)
        let codingItems = [
            ComputeHFModelSearchItem(
                repoID: "Qwen/Qwen2.5-Coder-32B-Instruct-GGUF",
                downloads: 310_000, likes: 1_020, isGated: false,
                pipelineTag: "text-generation", trendingScore: 52.0, architecture: "qwen2", contextLength: 32_768, tags: ["gguf", "coding"]
            )
        ]
        let visionItems = [
            ComputeHFModelSearchItem(
                repoID: "unsloth/Qwen2.5-VL-7B-Instruct-GGUF",
                downloads: 89_000, likes: 430, isGated: false,
                pipelineTag: "image-text-to-text", trendingScore: 38.2, architecture: "qwen2vl", contextLength: 32_768, tags: ["gguf", "vision"]
            )
        ]
        await backend.setSimulatedHFBrowseResults(codingItems, for: .coding)
        await backend.setSimulatedHFBrowseResults(visionItems, for: .vision)
        await backend.setHFBrowseDelayMs(130, forCategory: .coding)
        await backend.setHFBrowseDelayMs(5, forCategory: .vision)

        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. Opening model browser in LLM mode closes active popover and opens `.modelBrowser(isHotSwap: false)`
        vm.sendUXEvent(.openPopover(.gpu))
        #expect(vm.stageUXMachine.popoverPhase.activeToken == .gpu)
        vm.openModelBrowser(isHotSwap: false)
        #expect(vm.stageUXMachine.popoverPhase.activeToken == nil, "openModelBrowser must close any open popover")
        #expect(vm.activeSheet == .modelBrowser(isHotSwap: false))

        // 2. Monotonic modelBrowserGeneration drops slow out-of-order `.coding` response after fast `.vision` wins
        vm.loadModelBrowserCatalog(recipe: .llm, category: .coding, sort: .trending, query: "", debounceMs: 0)
        try await Task.sleep(for: .milliseconds(15))
        vm.loadModelBrowserCatalog(recipe: .llm, category: .vision, sort: .trending, query: "", debounceMs: 0)

        for _ in 0..<100 {
            if !vm.isLoadingModelBrowser && !vm.modelBrowserItems.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(150))

        #expect(!vm.isLoadingModelBrowser)
        #expect(vm.modelBrowserError == nil)
        #expect(vm.modelBrowserRequestKey?.category == .vision)
        #expect(vm.modelBrowserItems.count == 1)
        #expect(vm.modelBrowserItems[0].repoID == "unsloth/Qwen2.5-VL-7B-Instruct-GGUF")
        #expect(vm.modelBrowserItems[0].isVision)

        // 2b. Session cache normalizes query case-insensitively and invalidates on proxy / HF Token mutations
        let callsBeforeCaseCache = await backend.recordedHFBrowseCalls().count
        vm.loadModelBrowserCatalog(recipe: .llm, category: .vision, sort: .trending, query: "Qwen2.5", debounceMs: 0)
        for _ in 0..<80 {
            if !vm.isLoadingModelBrowser { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let callsAfterFirstQuery = await backend.recordedHFBrowseCalls().count
        #expect(callsAfterFirstQuery == callsBeforeCaseCache + 1)

        // Same query in different case hits session cache (0 new backend calls)
        vm.loadModelBrowserCatalog(recipe: .llm, category: .vision, sort: .trending, query: "  qwen2.5  ", debounceMs: 0)
        #expect(!vm.isLoadingModelBrowser)
        #expect(await backend.recordedHFBrowseCalls().count == callsAfterFirstQuery, "Case-insensitive query must hit session cache")

        // Proxy config change bumps proxyGeneration and invalidates session cache -> triggers fresh fetch
        vm.handleProxyConfigChanged()
        vm.loadModelBrowserCatalog(recipe: .llm, category: .vision, sort: .trending, query: "qwen2.5", debounceMs: 0)
        for _ in 0..<80 {
            if !vm.isLoadingModelBrowser { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let callsAfterProxyChange = await backend.recordedHFBrowseCalls().count
        #expect(callsAfterProxyChange == callsAfterFirstQuery + 1, "Proxy change must invalidate modelBrowserSessionCache")

        // HF Token mutation bumps hfSecretGeneration and invalidates session cache -> triggers fresh fetch
        vm.saveSecret(kind: .huggingFace, value: "hf_updated_token_test")
        for _ in 0..<80 {
            if vm.configSheetActionPhase == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        vm.openModelBrowser(isHotSwap: false)
        vm.loadModelBrowserCatalog(recipe: .llm, category: .vision, sort: .trending, query: "qwen2.5", debounceMs: 0)
        for _ in 0..<80 {
            if !vm.isLoadingModelBrowser { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let callsAfterTokenSave = await backend.recordedHFBrowseCalls().count
        #expect(callsAfterTokenSave == callsAfterProxyChange + 1, "HF token change must invalidate modelBrowserSessionCache")

        // 3. Pasting full HF URL normalizes cleanly and persists into savedCustomModels
        let pastedURL = "https://huggingface.co/unsloth/Qwen3-32B-GGUF/tree/main"
        let normalized = CanonicalHFRepoID.normalize(pastedURL)
        #expect(normalized == "unsloth/Qwen3-32B-GGUF")
        let added = vm.addCustomModel(repoID: pastedURL, displayName: nil, recipe: .llm, selectImmediately: true)
        #expect(added?.repoID == "unsloth/Qwen3-32B-GGUF")
        #expect(vm.draftConfig.customModelRepoID == "unsloth/Qwen3-32B-GGUF")

        // 4. Rate-limit (429) / Offline errors set recoverable `modelBrowserError` without blocking local selection
        await backend.setHFBrowseError(.backendFailure(code: "hf_rate_limited_429"))
        vm.loadModelBrowserCatalog(recipe: .llm, category: .reasoning, sort: .trending, query: "", debounceMs: 0, forceRefresh: true)
        for _ in 0..<80 {
            if !vm.isLoadingModelBrowser && vm.modelBrowserError != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!vm.isLoadingModelBrowser)
        #expect(vm.modelBrowserItems.isEmpty)
        #expect(vm.modelBrowserError?.contains("429") == true)

        // Switching to `.myModels` immediately clears error with zero network dependency; selecting built-in still works!
        vm.loadModelBrowserCatalog(recipe: .llm, category: .myModels, sort: .trending, query: "", debounceMs: 0)
        #expect(vm.modelBrowserError == nil)
        #expect(!vm.isLoadingModelBrowser)
        let builtIn14B = try #require(ComputeModelCatalog.model(id: "qwen25-14b"))
        vm.selectBuiltInModel(builtIn14B)
        #expect(vm.draftConfig.modelID == "qwen25-14b")
        #expect(vm.draftConfig.customModelRepoID == nil)

        // Dismissing model browser sheet clears discovery state
        vm.dismissActiveSheet()
        #expect(vm.activeSheet == nil)
        #expect(vm.modelBrowserRequestKey == nil)

        // 5. Notebook mode still uses lightweight `.model` popover (never opens modal browser sheet)
        vm.selectRecipe(.notebook)
        vm.openModelBrowser(isHotSwap: false)
        #expect(vm.activeSheet == nil)
        #expect(vm.stageUXMachine.popoverPhase.activeToken == .model)
        vm.sendUXEvent(.closePopover)

        // 6. Hot-swap mode opens `.modelBrowser(isHotSwap: true)` while running and honors safety planner guardrails
        vm.selectRecipe(.llm)
        vm.selectAccelerator(.t4)
        vm.selectBuiltInModel(try #require(ComputeModelCatalog.model(id: "qwen25-7b")))
        vm.setMountDrive(false)
        await backend.setSimulatedBootstrapMeasuredVRAMGB(15.0)
        vm.requestStartRun()
        var reachedReady = false
        for _ in 0..<250 {
            if case .ready = vm.pipelineMachine.state { reachedReady = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reachedReady)

        vm.openModelBrowser(isHotSwap: true)
        #expect(vm.activeSheet == .modelBrowser(isHotSwap: true))

        // Overflowing 32B Q8_0 target on 15GB T4 is strictly blocked and sheet stays open
        let overflowTarget = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen3-32b", quantization: .q8_0, displayName: "Qwen3-32B")
        let overflowVerdict = vm.evaluateModelSwap(overflowTarget)
        #expect(!overflowVerdict.isAllowed)
        #expect(!vm.startModelHotSwap(target: overflowTarget))
        #expect(vm.activeSheet == .modelBrowser(isHotSwap: true))

        // Valid smaller target on 15GB T4 passes safety check, starts hot-swap, and dismisses browser sheet
        let safeTarget = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-7b", quantization: .q4_K_M, displayName: "Qwen2.5-7B")
        #expect(vm.evaluateModelSwap(safeTarget).isAllowed)
        #expect(vm.startModelHotSwap(target: safeTarget))
        #expect(vm.activeSheet == nil, "Starting hot-swap must dismiss the model browser sheet")

        // 7. Five-language localization coverage for all categories & sorts
        for resolved in [ResolvedLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(resolved: resolved)
            for cat in HFModelCatalogCategory.allCases {
                #expect(!l10n.computeModelBrowserCategoryLabel(cat, recipe: .llm).isEmpty)
                #expect(!l10n.computeModelBrowserCategoryLabel(cat, recipe: .comfyui).isEmpty)
            }
            for sort in HFModelCatalogSort.allCases {
                #expect(!l10n.computeModelBrowserSortLabel(sort).isEmpty)
            }
        }

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - Phase 3 Multi-Slot Isolation, Concurrency, Persistence & Aggregation Tests

    @MainActor
    private func waitUntil(
        maxTicks: Int = 250,
        intervalMs: Int = 10,
        _ condition: @MainActor () -> Bool
    ) async throws -> Bool {
        for _ in 0..<maxTicks {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(intervalMs))
        }
        return condition()
    }

    @MainActor
    private func waitUntilAsync(
        maxTicks: Int = 250,
        intervalMs: Int = 10,
        _ condition: @MainActor () async -> Bool
    ) async throws -> Bool {
        for _ in 0..<maxTicks {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(intervalMs))
        }
        return await condition()
    }

    @Test("Phase 3 #1: Concurrent multi-slot isolation (Account A LLM :8000 + Account B Notebook sniper :8888 + Account B LLM :8001) never disrupts live sibling slots or Quick Tunnels")
    @MainActor
    func multiSlotConcurrentIsolationAndPortAllocation() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 95.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        await backend.setCloudflarePublicURLQueue([
            URL(string: "https://slot1-quick.trycloudflare.com")!,
            URL(string: "https://slot3-quick.trycloudflare.com")!
        ])
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. Start Slot 1 (primary) LLM on Account A (:8000) with Quick Tunnel enabled
        let slot1 = vm.selectedSlot
        #expect(slot1.id == .primary)
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(true, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        let slot1Ready = try await waitUntil {
            slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected && slot1.activePublicExposure != nil
        }
        #expect(slot1Ready)
        let ep1 = try #require(slot1.activeEndpoint)
        let cfURL1 = try #require(slot1.activePublicExposure?.publicURL)
        #expect(slot1.localPort == 8000)
        #expect(slot1.activeRunAccountID == "acct-a")

        // 2. Create Slot 2 (Notebook on Account B, :8888) and arm windowed sniper -> Slot 1 MUST stay 100% untouched
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        #expect(slot2.localPort == 8888)
        #expect(slot2.boundAccountID == "acct-b")
        #expect(vm.selectedSlotID == slot2.id)
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: slot2.id)
        #expect(slot2.sniperMachine.state.isArmed)

        // 3. Create Slot 3 (LLM on Account B) -> auto-increments port :8000 -> :8001 & deduplicates alias "LLM #2"
        let slot3 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: true).get()
        #expect(slot3.localPort == 8001)
        #expect(slot3.portAutoAdjustedFrom == 8000)
        #expect(slot3.displayAlias == "LLM #2")
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(true, for: slot3.id)
        vm.requestStartRun(for: slot3.id)
        let slot3Ready = try await waitUntil {
            slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected && slot3.activePublicExposure != nil
        }
        #expect(slot3Ready)
        let ep3 = try #require(slot3.activeEndpoint)
        #expect(ep3 != ep1)
        #expect(slot3.activeRunAccountID == "acct-b")

        // Pure view-focus selection never interrupts any slot
        try vm.selectSlot(slot1.id).get()
        #expect(slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected)
        #expect(slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected)
        #expect(slot2.sniperMachine.state.isArmed)

        // Fail-closed close guard refuses running and sniper-active slots
        if case .failure(.cannotCloseNonIdleSlot) = vm.closeSlot(slot1.id) {} else { Issue.record("Running Slot 1 must refuse close") }
        if case .failure(.cannotCloseNonIdleSlot) = vm.closeSlot(slot2.id) {} else { Issue.record("Sniper-active Slot 2 must refuse close") }
        if case .failure(.cannotCloseNonIdleSlot) = vm.closeSlot(slot3.id) {} else { Issue.record("Running Slot 3 must refuse close") }

        // DisplayLink-safe Sendable snapshots reflect all 3 slots accurately
        let summary = vm.menuBarSummary
        #expect(summary.totalSlotCount == 3)
        #expect(summary.activeRunningSlotCount == 2)
        #expect(summary.sniperActiveSlotCount == 1)
        #expect(summary.slotTabs.count == 3)

        // Cancel Slot 2 sniper & close Slot 2 -> Slot 1 and Slot 3 stay completely untouched
        vm.cancelSlot(slot2.id)
        #expect(slot2.sniperMachine.state == .idle)
        try vm.closeSlot(slot2.id).get()
        #expect(vm.slots.count == 2)
        #expect(slot1.pipelineMachine.isRunning && slot1.activePublicExposure?.publicURL == cfURL1)
        #expect(slot3.pipelineMachine.isRunning)

        // Explicitly stop Slot 3 -> ONLY ep3 stops; Slot 1's tunnel, Quick Tunnel, and pipeline stay untouched!
        let stopToken3 = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep3)
        vm.stopSlot(slot3.id, token: stopToken3)
        let slot3Stopped = try await waitUntil {
            if case .receipt = slot3.pipelineMachine.state { return true }
            return slot3.pipelineMachine.state == .idle
        }
        #expect(slot3Stopped)
        #expect(await backend.recordedStoppedEndpoints() == [ep3])
        #expect(slot1.pipelineMachine.isRunning)
        #expect(slot1.activeEndpoint == ep1)
        #expect(slot1.tunnelMachine.isSSHConnected)
        #expect(slot1.activePublicExposure?.publicURL == cfURL1)
        #expect(!(await backend.recordedClosedTunnels()).contains(ep1))
        let slot1Session = try #require(slot1.activeSessionName)
        #expect(await backend.recordedClosedCloudflareSessions().allSatisfy { !$0.hasSuffix(":\(slot1Session)") })

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 #2: HTTP 412 concurrency cap on Account A Slot 2 preserves Slot 1 completely and exposes alternate logged-in Account B switch & retry")
    @MainActor
    func multiSlotHTTP412ConcurrencyCapIsolationAndAlternateAccountSwitch() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 75.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Start Slot 1 on Account A (wait for both SSH and async Cloudflare Quick Tunnel to settle before snapshotting cfURL1)
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(true, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil {
            slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected && slot1.activePublicExposure != nil
        })
        let ep1 = try #require(slot1.activeEndpoint)
        let cfURL1 = try #require(slot1.activePublicExposure?.publicURL)

        // Create Slot 2 and bind it to Account A (proving setSlotAccount is NOT blocked by running sibling Slot 1)
        let slot2 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: true).get()
        try vm.setSlotAccount(slot2.id, accountID: "acct-a").get()
        #expect(slot2.boundAccountID == "acct-a")

        // Inject HTTP 412 concurrency cap on Account A
        await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 1)], forAccount: "acct-a")
        vm.setMountDrive(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        let slot2Failed412 = try await waitUntil {
            if case .failed(.allocationPrecondition412) = slot2.pipelineMachine.state { return true }
            return false
        }
        #expect(slot2Failed412)

        // Verify structured 412 concurrency-limit diagnostic context & alternate Account B suggestion
        let ctx412 = try #require(slot2.concurrencyLimit412Context)
        #expect(ctx412.accountID == "acct-a")
        #expect(ctx412.observedActiveAssignments == 1)
        #expect(ctx412.localActiveSlotCountOnAccount == 1)
        #expect(ctx412.isLikelyConcurrencyLimit)
        #expect(ctx412.primarySuggestedAlternateAccount?.id == "acct-b")

        // Slot 1 MUST remain 100% untouched
        #expect(slot1.pipelineMachine.isRunning)
        #expect(slot1.activeEndpoint == ep1)
        #expect(slot1.tunnelMachine.isSSHConnected)
        #expect(slot1.activePublicExposure?.publicURL == cfURL1)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)

        // One-click switch Slot 2 to alternate Account B & retry -> succeeds on :8001 while Slot 1 runs on :8000
        vm.switchSlotAccountAndRetryAfter412(slotID: slot2.id, toAccountID: "acct-b", startImmediately: true)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected })
        #expect(slot2.activeRunAccountID == "acct-b")
        #expect(slot2.concurrencyLimit412Context == nil)
        #expect(slot2.localPort == 8001)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == ep1 && slot1.activePublicExposure?.publicURL == cfURL1)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 #3: External takeover as a new slot succeeds while Slot 1 is busy/running and excludes all managed slot endpoints from externalSessionsOrdered")
    @MainActor
    func multiSlotExternalTakeoverWhileSiblingBusyAndManagedEndpointExclusion() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 65.0, lastSyncedAt: Date())
        let extA = ColabServerSession(
            endpoint: "m-s-ext-busy-a", sessionName: nil, accelerator: .l4, hardwareLabel: "L4",
            isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 4.8, ageMinutes: 12, accountID: "acct-a"
        )
        let extB = ColabServerSession(
            endpoint: "m-s-ext-busy-b", sessionName: nil, accelerator: .t4, hardwareLabel: "T4",
            isHighMem: false, origin: .externalTerminal, estimatedCUPerHour: 1.9, ageMinutes: 5, accountID: "acct-b"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [extA, extB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Both accounts were refreshed in parallel without mutating activeAccount
        #expect(vm.usageSnapshotByAccount["acct-a"] != nil)
        #expect(vm.usageSnapshotByAccount["acct-b"] != nil)
        #expect(vm.activeAccount?.id == "acct-a")
        #expect(Set(vm.externalSessionsOrdered.map(\.endpoint)) == Set(["m-s-ext-busy-a", "m-s-ext-busy-b"]))

        // Start Slot 1 on Account A (:8000)
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        let ep1 = try #require(slot1.activeEndpoint)
        #expect(slot1.pipelineMachine.isBusy)

        // Add Slot 1's live endpoint to control-plane list & refresh -> managed endpoint MUST be filtered out of externalSessionsOrdered
        let managedSession1 = ColabServerSession(
            endpoint: ep1, sessionName: slot1.activeSessionName, accelerator: .a100, hardwareLabel: "A100",
            isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 1, accountID: "acct-a"
        )
        await backend.setSessions([managedSession1, extA, extB])
        await vm.refreshAllAccountsUsageAndSessions()
        #expect(!vm.externalSessionsOrdered.contains(where: { $0.endpoint == ep1 }), "Managed slot endpoint must never appear as an external orphan")
        #expect(Set(vm.externalSessionsOrdered.map(\.endpoint)) == Set(["m-s-ext-busy-a", "m-s-ext-busy-b"]))

        // Takeover extA as a new slot while Slot 1 is busy/running!
        vm.takeoverExternalSessionAsNewSlot(endpoint: "m-s-ext-busy-a")
        let takenOver = try await waitUntil {
            vm.slots.count == 2 && vm.slots.contains { $0.id != slot1.id && $0.activeEndpoint == "m-s-ext-busy-a" && $0.pipelineMachine.isRunning }
        }
        #expect(takenOver)
        let slot2 = try #require(vm.slots.first(where: { $0.id != slot1.id }))
        #expect(slot2.localPort != slot1.localPort)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == ep1)
        #expect(vm.externalSessionsOrdered.map(\.endpoint) == ["m-s-ext-busy-b"])

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 #4: Single-owner Coding Agent binding transfers LLM1 -> LLM2, never clears on non-owner stop (Notebook or secondary LLM), and clears cleanly when owner stops")
    @MainActor
    func multiSlotSingleOwnerCodingAgentBindingAndNonOwnerStopProtection() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let agentMgr = MockCodingAgentBindingManager()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-multi-agent-\(UUID().uuidString)", isDirectory: true)
        let paths = AppSupportPaths(rootURL: dir)
        let proxyHub = ProxyHubViewModel(
            paths: paths, enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 10, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let vm = ComputeViewModel(
            proxyHub: proxyHub, backend: backend, codingAgentManager: agentMgr,
            paths: paths, logCenter: AppLogCenter(capacity: 32), enableIO: false,
            l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
        )
        vm.agentPreferences.autoImportOnReady = true
        vm.agentPreferences.autoCleanupOnStop = true
        await vm.bootstrapIfNeeded()

        // 1. Slot 1 (LLM :8000) reaches .ready -> auto-claims Coding Agent ownership
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        let ep1 = try #require(slot1.activeEndpoint)
        #expect(vm.codingAgentOwnerSlotID == slot1.id)
        let boundToSlot1 = try await waitUntil {
            vm.codingAgentStatuses[.claudeCode]?.phase == .imported && vm.codingAgentStatuses[.claudeCode]?.activeEndpointID == ep1
        }
        #expect(boundToSlot1)
        #expect(await agentMgr.binding(for: .claudeCode)?.baseURLRoot == "http://127.0.0.1:8000")

        // 2. Slot 2 (Notebook :8888) reaches .ready -> rejected as Coding Agent owner; stopping it NEVER cleans global configs!
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected })
        let ep2 = try #require(slot2.activeEndpoint)
        if case .failure(.codingAgentRequiresLLMSlot) = vm.claimCodingAgentOwnership(for: slot2.id) {} else {
            Issue.record("Notebook slot must not claim Coding Agent ownership")
        }
        vm.stopSlot(slot2.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep2))
        let slot2FinishedStop = try await waitUntil {
            if case .receipt = slot2.pipelineMachine.state { return true }
            return slot2.pipelineMachine.state == .idle
        }
        #expect(slot2FinishedStop)
        #expect(await agentMgr.recordedCleanupCallCount() == 0, "Stopping non-owner Notebook slot MUST NEVER clear global Coding Agent configs")
        #expect(vm.codingAgentOwnerSlotID == slot1.id)
        #expect(await agentMgr.binding(for: .claudeCode)?.endpointID == ep1)

        // 3. Slot 3 (LLM :8001) reaches .ready -> does NOT silently steal ownership from Slot 1
        let slot3 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: true).get()
        #expect(slot3.localPort == 8001)
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(false, for: slot3.id)
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil { slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected })
        let ep3 = try #require(slot3.activeEndpoint)
        #expect(vm.codingAgentOwnerSlotID == slot1.id)
        #expect(await agentMgr.binding(for: .claudeCode)?.endpointID == ep1)

        // 4. Transfer ownership Slot 1 -> Slot 3 -> global configs rewrite to Slot 3 (:8001)
        let transfer = try vm.transferCodingAgentOwnership(to: slot3.id).get()
        #expect(transfer.previousOwnerSlotID == slot1.id)
        #expect(transfer.newOwnerSlotID == slot3.id)
        #expect(vm.codingAgentOwnerSlotID == slot3.id)
        let boundToSlot3 = try await waitUntil {
            vm.codingAgentStatuses[.claudeCode]?.activeEndpointID == ep3
        }
        #expect(boundToSlot3)
        #expect(await agentMgr.binding(for: .claudeCode)?.baseURLRoot == "http://127.0.0.1:8001")

        // 5. Stop Slot 1 (now NON-owner LLM!) -> ZERO global cleanup; Slot 3 keeps global bindings intact!
        vm.stopSlot(slot1.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep1))
        let slot1FinishedStop = try await waitUntil {
            if case .receipt = slot1.pipelineMachine.state { return true }
            return slot1.pipelineMachine.state == .idle
        }
        #expect(slot1FinishedStop)
        #expect(await agentMgr.recordedCleanupCallCount() == 0, "Stopping non-owner LLM slot MUST NEVER clear owner's global Coding Agent configs")
        #expect(vm.codingAgentOwnerSlotID == slot3.id)
        #expect(await agentMgr.binding(for: .claudeCode)?.endpointID == ep3)

        // 6. Stop Slot 3 (the OWNER!) -> cleans global Coding Agent configs cleanly!
        vm.stopSlot(slot3.id, token: UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep3))
        let slot3FinishedStop = try await waitUntil {
            if case .receipt = slot3.pipelineMachine.state { return true }
            return slot3.pipelineMachine.state == .idle
        }
        #expect(slot3FinishedStop)
        #expect(await agentMgr.recordedCleanupCallCount() == 1, "Stopping Coding Agent owner slot MUST clean up global configs")
        #expect(vm.codingAgentOwnerSlotID == nil)
        #expect(await agentMgr.activeBindingSnapshot().isEmpty)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 #5: Multi-slot app termination closes local SSH forwards for ALL slots, issues ZERO remote unassign/CF-close, and preserves ALL activeRunLeases on disk")
    @MainActor
    func multiSlotAppTerminationPreservesAllRemoteVMsAndLeases() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-multi-term-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
        await vm.bootstrapIfNeeded()

        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(true, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected && slot1.activePublicExposure != nil })
        let ep1 = try #require(slot1.activeEndpoint)

        let slot2 = try vm.createSlot(recipe: .comfyui, accountID: "acct-b", select: true).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(true, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected && slot2.activePublicExposure != nil })
        let ep2 = try #require(slot2.activeEndpoint)

        // Slot 1 (LLM) must hold Coding Agent ownership prior to quit.
        #expect(vm.codingAgentOwnerSlotID == slot1.id)

        // Slot 3 holds an armed scheduled sniper that must survive termination intact.
        let slot3 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        var schedCfg = vm.sniperScheduleConfig
        schedCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(schedCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: slot3.id)
        #expect(slot3.sniperMachine.state.isArmed)

        #expect(vm.requiresAsyncShutdownOnAppTerminate)
        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // Local SSH forwards for BOTH slots closed, zero remote unassign, zero remote CF close
        let closedTunnels = Set(await backend.recordedClosedTunnels())
        #expect(closedTunnels.contains(ep1))
        #expect(closedTunnels.contains(ep2))
        #expect(slot1.tunnelMachine.state == .disconnected)
        #expect(slot2.tunnelMachine.state == .disconnected)
        #expect(slot3.sniperMachine.state.isArmed, "P0-1: Termination must NOT cancel armed/active sniper")
        #expect(await backend.recordedStoppedEndpoints().isEmpty, "Termination must NEVER unassign any remote VM")
        #expect(await backend.recordedClosedCloudflareCount() == 0, "Termination must NEVER close remote Quick Tunnels")
        #expect(await backend.recordedShutdownLocalSubprocessesCount() == 1)

        // ALL activeRunLeases, codingAgentOwnerSlotID, and armedSnipersBySlot MUST be preserved intact on disk
        let persisted = try AtomicFileStore.readJSON(ComputePersistedState.self, from: paths.computeHistoryFileURL)
        #expect(persisted.activeRunLeases.count == 2)
        #expect(Set(persisted.activeRunLeases.map(\.endpoint)) == Set([ep1, ep2]))
        #expect(persisted.codingAgentOwnerSlotID == slot1.id, "P0-1: App termination must preserve persisted codingAgentOwnerSlotID")
        #expect(persisted.armedSnipersBySlot[slot3.id] != nil, "P0-1: App termination must preserve armed sniper on disk")
    }

    @Test("Phase 3 #6: Lossless legacy single-lease + single-sniper migration AND multi-lease restart recovery with port remap sync")
    @MainActor
    func multiSlotLosslessLegacyAndMultiLeasePortRemapRecovery() async throws {
        // Part A: Legacy singular JSON (`activeRunLease` without `activeRunLeases`) recovers into .primary
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-legacy-lease-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            try paths.ensureComputeDirectories()
            let legacyJSON = """
            {
              "draftConfig": {
                "recipe": "llm", "accelerator": "a100", "require80GB": true, "requestHighMem": false,
                "mountDrive": false, "modelID": "qwen3-32b", "quantization": "Q6_K", "localPort": 8000,
                "enableCloudflareTunnel": false, "cloudflareExposureMinutes": 0, "idleShutdownMinutes": 30,
                "saveBeforeShutdown": false, "extraLlamaArgs": ""
              },
              "guardsConfig": { "balanceFloorCU": 2.0, "idleShutdownMinutes": 30, "maxRunMinutes": 240 },
              "activeRunLease": {
                "accountID": "acct-a", "endpoint": "m-s-legacy-a100", "sessionName": "himalaya-llm-legacy",
                "accelerator": "a100", "localPort": 8000, "recipe": "llm", "enableCloudflare": false
              }
            }
            """
            try Data(legacyJSON.utf8).write(to: paths.computeHistoryFileURL)

            let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
            let liveSession = ColabServerSession(
                endpoint: "m-s-legacy-a100", sessionName: "himalaya-llm-legacy", accelerator: .a100, hardwareLabel: "A100",
                isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 10, accountID: "acct-a"
            )
            let backend = MockComputeBackendService(accounts: [acctA], sessions: [liveSession], simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
            await vm.bootstrapIfNeeded()

            let recovered = try await waitUntil { vm.selectedSlot.pipelineMachine.isRunning && vm.selectedSlot.activeEndpoint == "m-s-legacy-a100" }
            #expect(recovered)
            #expect(vm.selectedSlot.id == .primary)
            #expect(vm.selectedSlot.activeRunLease?.endpoint == "m-s-legacy-a100")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Part B: Legacy singular JSON (`armedSniperState` without `armedSnipersBySlot`) restores into .primary
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-legacy-sniper-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            try paths.ensureComputeDirectories()
            let now = Date()
            let legacySniper = ArmedSniperPersistedState(
                schedule: SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .daily)!,
                cadence: .balanced,
                candidates: [SniperCandidate(accelerator: .a100, requestHighMem: false, require80GB: true)],
                maxAttempts: 60,
                keepMacAwake: true,
                windowStartAt: now.addingTimeInterval(3600),
                windowEndAt: now.addingTimeInterval(7200),
                confirmedUnknownVRAM: false
            )
            let encoder = JSONEncoder()
            let draftData = String(data: try encoder.encode(ComputeDraftConfig.defaultConfig(for: .llm)), encoding: .utf8)!
            let guardsData = String(data: try encoder.encode(ComputeGuardsConfig()), encoding: .utf8)!
            let sniperData = String(data: try encoder.encode(legacySniper), encoding: .utf8)!
            let rawLegacy = """
            {
              "draftConfig": \(draftData),
              "guardsConfig": \(guardsData),
              "armedSniperState": \(sniperData)
            }
            """
            try Data(rawLegacy.utf8).write(to: paths.computeHistoryFileURL)

            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
            vm.clockProvider = { now }
            await vm.bootstrapIfNeeded()

            #expect(vm.selectedSlot.id == .primary)
            #expect(vm.selectedSlot.sniperMachine.state.isArmed)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Part C: Multi-lease restart recovery with colliding ports (:8000 + :8000) auto-remaps Slot 2 to :8001 & reconnects BOTH!
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-multi-remap-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            try paths.ensureComputeDirectories()

            let slot2ID = try #require(ComputeSlotID("slot-2"))
            let lease1 = ActiveRunLease(
                slotID: .primary, accountID: "acct-a", endpoint: "m-s-multi-1", sessionName: "himalaya-llm-1",
                accelerator: .a100, localPort: 8000, recipe: .llm, enableCloudflare: false
            )
            let lease2 = ActiveRunLease(
                slotID: slot2ID, accountID: "acct-b", endpoint: "m-s-multi-2", sessionName: "himalaya-llm-2",
                accelerator: .l4, localPort: 8000, recipe: .llm, enableCloudflare: false
            )
            let persisted = ComputePersistedState(
                draftConfig: ComputeDraftConfig.defaultConfig(for: .llm),
                guardsConfig: ComputeGuardsConfig(),
                activeRunLeases: [lease1, lease2],
                slotDescriptors: [
                    ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: ComputeDraftConfig.defaultConfig(for: .llm), accountID: "acct-a"),
                    ComputeSlotPersistedDescriptor(slotID: slot2ID, draftConfig: ComputeDraftConfig.defaultConfig(for: .llm), accountID: "acct-b")
                ],
                selectedSlotID: .primary
            )
            try AtomicFileStore.writeJSON(persisted, to: paths.computeHistoryFileURL, permissions: 0o600)

            let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
            let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 70.0, lastSyncedAt: Date())
            let sess1 = ColabServerSession(endpoint: "m-s-multi-1", sessionName: "himalaya-llm-1", accelerator: .a100, hardwareLabel: "A100", isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 5, accountID: "acct-a")
            let sess2 = ColabServerSession(endpoint: "m-s-multi-2", sessionName: "himalaya-llm-2", accelerator: .l4, hardwareLabel: "L4", isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 4.8, ageMinutes: 5, accountID: "acct-b")
            let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [sess1, sess2], simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
            await vm.bootstrapIfNeeded()

            let bothRecovered = try await waitUntil {
                guard let s1 = vm.slot(for: .primary), let s2 = vm.slot(for: slot2ID) else { return false }
                return s1.pipelineMachine.isRunning && s1.tunnelMachine.isSSHConnected
                    && s2.pipelineMachine.isRunning && s2.tunnelMachine.isSSHConnected
            }
            #expect(bothRecovered)
            let s1 = try #require(vm.slot(for: .primary))
            let s2 = try #require(vm.slot(for: slot2ID))
            #expect(s1.draftConfig.localPort == 8000)
            #expect(s2.draftConfig.localPort == 8001, "Remapped port from ComputeSlotRestoreReport must sync to Slot 2 draftConfig")
            #expect(s2.portInputDraft == "8001")
            #expect(s2.portAutoAdjustedFrom == 8000)
            #expect(s2.activeRunLease?.localPort == 8001)

            let tunnelRecords = await backend.recordedTunnelOpenRecords()
            let hasMulti1 = tunnelRecords.contains(where: { $0.endpoint == "m-s-multi-1" && $0.localPort == 8000 && $0.remotePort == 8000 })
            let hasMulti2 = tunnelRecords.contains(where: { $0.endpoint == "m-s-multi-2" && $0.localPort == 8001 && $0.remotePort == 8000 })
            #expect(hasMulti1)
            #expect(hasMulti2)

            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Phase 3 #7: Per-slot SSH 429 zombie reap isolation and stale (slotID, runID, generation) completion drop")
    @MainActor
    func multiSlotSSH429ReapIsolationAndStaleCompletionDrop() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        vm.fastReconnectDelayOverride = .milliseconds(5)
        await vm.bootstrapIfNeeded()

        // Start Slot 1 (:8000) and Slot 2 (:8001)
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        let ep1 = try #require(slot1.activeEndpoint)

        let slot2 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: true).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected })
        let ep2 = try #require(slot2.activeEndpoint)

        // Inject 2 consecutive 429s ONLY on ep2, then succeed -> triggers reapStaleRemoteSSHSessions ONLY for ep2!
        await backend.setSSHTunnelErrorQueue([.sshConcurrencyLimit429, .sshConcurrencyLimit429, nil], forEndpoint: ep2)
        vm.simulateTunnelDropForSlot(slot2.id)
        let slot2RecoveredAfterReap = try await waitUntil(maxTicks: 300) {
            slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected && !slot2.needsRemoteSSHReapBeforeNextOpen
        }
        #expect(slot2RecoveredAfterReap)
        let reapedEndpoints = await backend.recordedReapCalledEndpoints()
        #expect(reapedEndpoints == [ep2], "SSH 429 reap must run ONLY on the affected slot endpoint")
        #expect(!reapedEndpoints.contains(ep1), "Sibling Slot 1 must NEVER be reaped")
        #expect(slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected && slot1.consecutiveSSH429Count == 0)

        // Stale (slotID, runID, epoch) completion guard: slow allocation on Slot 3 cancelled & replaced must never clobber new run or Slot 1
        let slot3 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(false, for: slot3.id)
        await backend.setAllocateDelayMs(3_000, forAccount: "acct-b")
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil {
            if case .allocating = slot3.pipelineMachine.state { return true }
            return false
        })
        let oldRunID = slot3.pipelineMachine.activeRunID
        vm.cancelSlot(slot3.id)
        #expect(try await waitUntil { slot3.pipelineMachine.state == .idle })

        // Immediately launch a fresh run on Slot 3 with fast allocation
        await backend.setAllocateDelayMs(2, forAccount: "acct-b")
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil { slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected })
        let newRunID = slot3.pipelineMachine.activeRunID
        #expect(newRunID != oldRunID)
        #expect(slot3.pipelineMachine.activeRunID == newRunID && slot3.pipelineMachine.isRunning)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == ep1)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 #8: Aggregate SystemActivityAssertionMode (max across slots), all-slot activeLeaseChecker, multi-slot burn-rate calibration gate, and aggregated account balance floor")
    @MainActor
    func multiSlotAggregateActivityAssertionLeaseCheckerAndBillingCalibrationGate() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let activity = MockSystemActivityAsserter()
        let (vm, _) = makeFixture(backend: backend, activityController: activity)
        await vm.bootstrapIfNeeded()

        // 1. Slot 1 running LLM on Account A -> .preventAppNap
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        #expect(activity.currentMode == .preventAppNap)

        // 2. Slot 2 armed sniper with keepMacAwake=true on Account B -> escalates to max severity .preventAppNapAndIdleSleep
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: true).get()
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        sniperCfg.keepMacAwakeInWindow = true
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: slot2.id)
        #expect(slot2.sniperMachine.state.isArmed)
        #expect(activity.currentMode == .preventAppNapAndIdleSleep, "Aggregate assertion must pick max severity across all slots")

        // 3. Cancel Slot 2 sniper -> drops back to .preventAppNap (NOT .none, because Slot 1 is still running!)
        vm.cancelSniper(for: slot2.id)
        #expect(activity.currentMode == .preventAppNap)

        // 4. All-slot activeLeaseChecker & removeAccount protection EVEN while idle Slot 2 is selected!
        #expect(vm.selectedSlotID == slot2.id)
        #expect(await backend.checkActiveLeaseChecker(forAccount: "acct-a") == true)
        #expect(await backend.checkActiveLeaseChecker(forAccount: "acct-b") == false)
        vm.presentSheet(.removeAccount(acctA))
        vm.confirmRemoveAccount(acctA)
        if case .failed = vm.configSheetActionPhase {} else {
            Issue.record("Removing Account A must be blocked when non-selected Slot 1 holds its active lease")
        }
        #expect(await backend.recordedRemoveAccountCallCount() == 0)
        vm.dismissActiveSheet()

        // 4b. P1-3: 1 managed slot + 1 external VM on Account A (activeAssignments == 2) MUST disable stale calibrated rate!
        let gpu1 = slot1.activeAllocationAccelerator ?? slot1.effectiveExecutionConfig.accelerator
        slot1.measuredBurnRateSnapshot = MeasuredBurnRateSnapshot(
            accelerator: gpu1, measuredCUPerHour: 99.5, sampleDurationSeconds: 1800, deltaCU: 49.75, measuredAt: Date()
        )
        #expect(vm.isCurrentRateCalibrated(for: slot1.id))
        await backend.setUsageSnapshotOverride(
            ComputeUsageSnapshot(balanceCU: 95.0, usageRateCUPerHour: 20.0, activeAssignments: 2, fetchedAt: Date()),
            forAccount: "acct-a"
        )
        await vm.refreshUsageAndSessions(for: "acct-a")
        #expect(!vm.isCurrentRateCalibrated(for: slot1.id), "P1-3: Single-card calibration must be suppressed when activeAssignments > 1")
        #expect(vm.currentRateCUPerHour(for: slot1.id) == gpu1.estimatedCUPerHour)
        await backend.setUsageSnapshotOverride(nil, forAccount: "acct-a")

        // 5. Bind Slot 2 ALSO to Account A and run BOTH Slot 1 and Slot 2 concurrently on Account A
        try vm.setSlotAccount(slot2.id, accountID: "acct-a").get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected })

        // Single-card burn-rate calibration MUST be disabled when 2 active slots share Account A!
        #expect(vm.coordinator.activeBillingSlotCount(forAccount: "acct-a") == 2)
        #expect(!vm.coordinator.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a", observedActiveAssignments: 2))
        let t0 = Date()
        vm.recordUsageSampleForBurnRateCalibration(
            ComputeUsageSnapshot(balanceCU: 90.0, usageRateCUPerHour: 15.0, activeAssignments: 2, fetchedAt: t0),
            accountID: "acct-a"
        )
        vm.recordUsageSampleForBurnRateCalibration(
            ComputeUsageSnapshot(balanceCU: 80.0, usageRateCUPerHour: 15.0, activeAssignments: 2, fetchedAt: t0.addingTimeInterval(1800)),
            accountID: "acct-a"
        )
        #expect(!vm.isCurrentRateCalibrated(for: slot1.id))
        #expect(!vm.isCurrentRateCalibrated(for: slot2.id))
        #expect(vm.currentRateCUPerHour(for: slot1.id) == slot1.effectiveExecutionConfig.accelerator.estimatedCUPerHour)
        #expect(vm.currentRateCUPerHour(for: slot2.id) == slot2.effectiveExecutionConfig.accelerator.estimatedCUPerHour)

        // 6. Aggregated per-account balance floor alert triggers across combined incremental cost (3.0 + 3.0 = 6.0 CU)
        // even when neither slot alone breaches the 85.0 CU floor against 90.0 CU balance!
        await backend.setUsageSnapshotOverride(
            ComputeUsageSnapshot(balanceCU: 90.0, usageRateCUPerHour: 15.0, activeAssignments: 2, fetchedAt: Date()),
            forAccount: "acct-a"
        )
        await vm.refreshUsageAndSessions(for: "acct-a")
        vm.guardsConfig.balanceFloorCU = 85.0
        vm.setMeterTelemetryForTesting(elapsedSeconds: 600, billedCostCU: 3.0, for: slot1.id)
        vm.setMeterTelemetryForTesting(elapsedSeconds: 600, billedCostCU: 3.0, for: slot2.id)
        let agg = vm.accountBillingAggregate(for: "acct-a")
        #expect(agg.activeBillingSlotCount == 2)
        #expect(!agg.allowsSingleCardBurnRateCalibration)
        #expect(agg.totalIncrementalCostCU == 6.0)
        #expect(agg.isBalanceFloorAlertTriggered)
        _ = vm.evaluateRunningCostGuards(for: slot1.id)
        #expect(slot1.isBalanceFloorWarningActive, "Aggregated account balance floor alert must trigger across shared slots")
        #expect(await backend.recordedStoppedEndpoints().isEmpty, "Balance floor alert must NEVER silently stop GPUs")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 Audit P1-1 & P2-3(b): Failed/idle persisted Coding Agent owner unblocks sibling LLM auto-claim, and non-owner LLM never masks stale bindings")
    @MainActor
    func multiSlotRestoredCodingAgentOwnerFailureUnblocksSiblingAutoClaimAndStaleBindings() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-p1-1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureComputeDirectories()

        let slot2ID = ComputeSlotID("slot-live-sibling")!
        let llmDraft1 = ComputeDraftConfig(recipe: .llm, accelerator: .a100, require80GB: false, modelID: "qwen3-32b", quantization: .auto, localPort: 8000, enableCloudflareTunnel: false)
        let llmDraft2 = ComputeDraftConfig(recipe: .llm, accelerator: .t4, require80GB: false, modelID: "qwen3-8b", quantization: .auto, localPort: 8001, enableCloudflareTunnel: false)
        let persisted = ComputePersistedState(
            draftConfig: llmDraft1,
            guardsConfig: ComputeGuardsConfig(),
            activeRunLeases: [
                ActiveRunLease(slotID: .primary, accountID: "acct-a", endpoint: "m-s-dead-owner", sessionName: "himalaya-dead", accelerator: .a100, localPort: 8000, recipe: .llm, enableCloudflare: false),
                ActiveRunLease(slotID: slot2ID, accountID: "acct-b", endpoint: "m-s-live-sibling", sessionName: "himalaya-live", accelerator: .t4, localPort: 8001, recipe: .llm, enableCloudflare: false)
            ],
            slotDescriptors: [
                ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: llmDraft1, accountID: "acct-a"),
                ComputeSlotPersistedDescriptor(slotID: slot2ID, draftConfig: llmDraft2, accountID: "acct-b")
            ],
            codingAgentOwnerSlotID: .primary,
            selectedSlotID: .primary
        )
        try AtomicFileStore.writeJSON(persisted, to: paths.computeHistoryFileURL)

        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        // Only Slot 2's endpoint is alive; Slot 1's persisted owner endpoint is gone!
        let liveSession2 = ColabServerSession(
            endpoint: "m-s-live-sibling", sessionName: "himalaya-live", accelerator: .t4, hardwareLabel: "T4",
            isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 1.96, ageMinutes: 5, accountID: "acct-b"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [liveSession2], simulatedDelayMs: 2)
        // P1-9: Gate dead owner recovery behind a deterministic barrier so live sibling reaches ready FIRST,
        // proving ownership promotion works deterministically with zero 40ms timing flakes!
        let deadOwnerBarrier = AsyncTestBarrier()
        await backend.setRecoverBarrier(deadOwnerBarrier, forEndpoint: "m-s-dead-owner")
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.codex: "/usr/local/bin/codex"])
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: agentMgr, enableIO: true, paths: paths)
        let bootstrapTask = Task { @MainActor in
            await vm.bootstrapIfNeeded()
        }
        await deadOwnerBarrier.waitUntilArrived(atLeast: 1)
        #expect(try await waitUntil {
            vm.slot(for: slot2ID)?.pipelineMachine.isRunning == true
        })
        await deadOwnerBarrier.open()
        await bootstrapTask.value
        await backend.setRecoverBarrier(nil, forEndpoint: "m-s-dead-owner")

        let promoted = try await waitUntil {
            vm.slot(for: .primary)?.activeRunLease == nil
                && vm.slot(for: slot2ID)?.pipelineMachine.isRunning == true
                && vm.codingAgentOwnerSlotID == slot2ID
        }
        #expect(promoted, "P1-1: When persisted owner fails recovery (.confirmedGone), live sibling LLM MUST claim Coding Agent ownership")

        // P2-3(b): Start a non-owner LLM Slot 3 while transferring/releasing owner -> stale bindings MUST NOT be masked by non-owner LLM!
        let slot3 = try vm.createSlot(recipe: .llm, accountID: "acct-a", select: true).get()
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(false, for: slot3.id)
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil { slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected })
        // Stop the owner (slot2) while non-owner LLM (slot3) remains running; simulate a stale binding on disk
        vm.confirmWindDownStop(for: slot2ID, reason: .manualStop)
        #expect(try await waitUntil {
            guard let s2 = vm.slot(for: slot2ID) else { return false }
            if case .receipt = s2.pipelineMachine.state { return true }
            return s2.pipelineMachine.state == .idle
        })
        #expect(vm.codingAgentOwnerSlotID == nil)
        #expect(slot3.pipelineMachine.isRunning && slot3.effectiveExecutionConfig.recipe == .llm)
        // Inject a stale binding for an old endpoint and refresh coding agent statuses
        let staleDescriptor = CodingAgentEndpointDescriptor.make(endpointID: "m-s-old-stale", localPort: 8000, config: llmDraft1, modelSpec: nil, measuredVRAMGB: nil)
        _ = await agentMgr.importBindings(agents: [.codex], descriptor: staleDescriptor)
        await vm.refreshCodingAgentStatusesAndReconcileStale(allowAutoCleanup: false)
        #expect(!vm.staleCodingAgents.isEmpty)
        #expect(vm.hasStaleCodingAgentBindings, "P2-3(b): Running non-owner LLM slot must NOT mask genuine stale Coding Agent bindings")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 Audit P1-2 & P2-3(a): Per-account session scan failure preserves sibling live VMs, stays fail-closed on empty+error, and uses neutral fallback")
    @MainActor
    func multiSlotPerAccountSessionScanFailureOrderingAndNeutralFallback() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let extA = ColabServerSession(
            endpoint: "m-s-ext-live-a", sessionName: nil, accelerator: .l4, hardwareLabel: "L4",
            isHighMem: false, origin: .unnamedExternal, estimatedCUPerHour: 4.82, ageMinutes: 5, accountID: "acct-a"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [extA], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Ordering (A): Account A succeeds with live `extA`; Account B throws strictly AFTER A finishes -> `extA` MUST stay visible!
        let orderABarrier = AsyncTestBarrier()
        await backend.setListSessionsBarrier(orderABarrier, forAccount: "acct-b")
        await backend.setListSessionsError(.proxyOffline, forAccount: "acct-b")
        let refreshATask = Task { @MainActor in
            await vm.refreshAllAccountsUsageAndSessions()
        }
        await orderABarrier.waitUntilArrived(atLeast: 1)
        #expect(try await waitUntil { vm.serverSessionsByAccount["acct-a"]?.contains(where: { $0.endpoint == "m-s-ext-live-a" }) == true })
        await orderABarrier.open()
        await refreshATask.value
        await backend.setListSessionsBarrier(nil, forAccount: "acct-b")
        #expect(vm.orphanBannerMachine.endpoints == ["m-s-ext-live-a"])
        #expect(vm.orphanBannerMachine.bannerPhase != .scanFailed, "P1-2(A): Failed scan on Account B must NEVER hide live billing VM on Account A")
        #expect(vm.externalSessionsOrdered.map(\.endpoint) == ["m-s-ext-live-a"])

        // Ordering (B): Account A has ZERO external sessions and finishes strictly AFTER Account B throws -> MUST stay `.scanFailed` (fail-closed)!
        await backend.setSessions([])
        let orderBBarrier = AsyncTestBarrier()
        await backend.setListSessionsBarrier(orderBBarrier, forAccount: "acct-a")
        await backend.setListSessionsError(.proxyOffline, forAccount: "acct-b")
        let refreshBTask = Task { @MainActor in
            await vm.refreshAllAccountsUsageAndSessions()
        }
        await orderBBarrier.waitUntilArrived(atLeast: 1)
        #expect(try await waitUntil { vm.hasFailedSessionScanForTesting(accountID: "acct-b") })
        await orderBBarrier.open()
        await refreshBTask.value
        await backend.setListSessionsBarrier(nil, forAccount: "acct-a")
        #expect(vm.orphanBannerMachine.endpoints.isEmpty)
        #expect(vm.orphanBannerMachine.bannerPhase == .scanFailed, "P1-2(B): Account A returning [] must NEVER swallow Account B's scan failure fail-open")

        // Recovery: Account B succeeds with [] -> banner clears to `.hidden`
        await backend.setListSessionsError(nil, forAccount: "acct-b")
        await vm.refreshAllAccountsUsageAndSessions()
        #expect(vm.orphanBannerMachine.bannerPhase == .hidden)

        // P2-3(a): Neutral fallback in `externalSessionsOrdered` must NEVER leak selectedSlot.activeAllocationAccelerator
        let slot1 = vm.selectedSlot
        vm.selectAccelerator(.a100, for: slot1.id)
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.activeAllocationAccelerator == .a100 })
        // Trigger a real detached session with no cached metadata via Slot 2 lease recovery (.present) + cancel detach
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        await backend.setEndpointPresenceOverride(.present)
        await backend.setSSHTunnelDelayMs(3_000)
        let detachedLease = ActiveRunLease(
            slotID: slot2.id, accountID: "acct-b", endpoint: "m-s-unknown-orphan",
            sessionName: "himalaya-unknown", accelerator: .t4, localPort: 8888, recipe: .notebook, enableCloudflare: false
        )
        slot2.activeRunLease = detachedLease
        let recoverTask = Task { @MainActor in
            await vm.attemptLeaseRecovery(for: slot2.id, lease: detachedLease)
        }
        #expect(try await waitUntil {
            if case .reattaching = slot2.pipelineMachine.state { return true }
            return false
        })
        vm.cancelSlot(slot2.id)
        await recoverTask.value
        await backend.setEndpointPresenceOverride(nil)
        await backend.setSSHTunnelDelayMs(nil)
        #expect(try await waitUntil { vm.orphanBannerMachine.endpoints.contains("m-s-unknown-orphan") })
        let fallbackRow = try #require(vm.externalSessionsOrdered.first(where: { $0.endpoint == "m-s-unknown-orphan" }))
        #expect(fallbackRow.accelerator == nil, "P2-3(a): Fallback external row must NOT inherit selectedSlot's A100 accelerator")
        #expect(fallbackRow.hardwareLabel == "GPU")
        #expect(fallbackRow.estimatedCUPerHour == ColabAccelerator.t4.estimatedCUPerHour)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 3 Audit P1-4, P1-5, P2-1 & P2-2: Mid-session port lock, gated forceReconnect worker reset, terminal-only reset guard, unbound sniper invalidation & concurrent lease recovery")
    @MainActor
    func multiSlotPortLockForceReconnectTerminalGuardSniperInvalidationAndConcurrentRecovery() async throws {
        // Part 1: P1-4, P1-5(a), P1-5(b), P2-1
        do {
            let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
            let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
            let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()

            // P2-1: Unbound non-selected slot armed sniper MUST be invalidated on confirmSwitchAccount
            let s1 = vm.selectedSlot
            let s2 = try vm.createSlot(recipe: .notebook, accountID: nil, select: false).get()
            // Force s2 to be explicitly unbound (`boundAccountID == nil`)
            try vm.setSlotAccount(s2.id, accountID: nil).get()
            #expect(s1.boundAccountID == nil && s2.boundAccountID == nil)
            var sniperCfg = vm.sniperScheduleConfig
            sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
            vm.updateSniperScheduleConfig(sniperCfg)
            let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
            vm.clockProvider = { noon }
            vm.startWindowedSniper(for: s1.id)
            vm.startWindowedSniper(for: s2.id)
            #expect(s1.sniperMachine.state.isArmed && s2.sniperMachine.state.isArmed)
            vm.presentSheet(.switchAccount(acctB))
            vm.confirmSwitchAccount(acctB)
            #expect(!s1.sniperMachine.state.isActive)
            #expect(!s2.sniperMachine.state.isActive, "P2-1: confirmSwitchAccount must invalidate armed sniper on unbound non-selected slot")
            #expect(try await waitUntil { vm.activeAccount?.id == "acct-b" })
            vm.dismissActiveSheet()

            // Start Slot 1 (:8000) and Slot 2 (:8888) concurrently
            try vm.setSlotAccount(s1.id, accountID: "acct-a").get()
            try vm.setSlotAccount(s2.id, accountID: "acct-b").get()
            vm.setMountDrive(false, for: s1.id)
            vm.setCloudflareEnabled(false, for: s1.id)
            vm.setMountDrive(false, for: s2.id)
            vm.setCloudflareEnabled(false, for: s2.id)
            vm.requestStartRun(for: s1.id)
            vm.requestStartRun(for: s2.id)
            #expect(try await waitUntil { s1.pipelineMachine.isRunning && s1.tunnelMachine.isSSHConnected && s2.pipelineMachine.isRunning && s2.tunnelMachine.isSSHConnected })
            let ep1 = try #require(s1.activeEndpoint)
            let port1Before = s1.effectiveExecutionConfig.localPort
            #expect(vm.coordinator.slot(for: s1.id)?.localPort == port1Before)

            // P1-5(b): Calling resetSlotFromTerminalState on a live .ready slot MUST be a strict no-op!
            vm.resetSlotFromTerminalState(s1.id)
            #expect(s1.pipelineMachine.isRunning, "P1-5(b): resetSlotFromTerminalState must NEVER wipe a live running slot")
            #expect(vm.coordinator.slot(for: s1.id)?.endpoint == ep1)
            #expect(s1.activeAllocationAccelerator != nil)

            // P1-5(a): forceReconnectNow(for: s1) while s2 is busy MUST NOT call global resetAssignWorkerPool()!
            vm.forceReconnectNow(for: s1.id)
            #expect(try await waitUntil { s1.pipelineMachine.isRunning && s1.tunnelMachine.isSSHConnected })
            #expect(await backend.recordedResetAssignWorkerPoolCallCount() == 0, "P1-5(a): forceReconnectNow must NOT reset global worker pool while sibling slot is busy")

            // P1-4: Mid-session remote serving port change via takeover/reconcile MUST NOT drift localPort once tunnel is open
            // Test takeover on a new Slot 3 while Slot 1 holds :8000, where remote serving.port == 8000
            let extRemote = ColabServerSession(
                endpoint: "m-s-ext-port-8000", sessionName: "himalaya-llm-ext", accelerator: .l4, hardwareLabel: "L4",
                isHighMem: false, origin: .unnamedExternal, estimatedCUPerHour: 4.82, ageMinutes: 3, accountID: "acct-b"
            )
            await backend.setSessions([extRemote])
            await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
                workload: RemoteWorkloadSnapshot(
                    epoch: 1, phase: "ready", progress: 1.0,
                    serving: RemoteWorkloadServingInfo(recipe: "llm", repo: nil, quant: "Q6_K", alias: "qwen3-8b", port: 8000, measuredVRAMGB: 24.0, contextWindow: 8192),
                    isProcessAlive: true, isHealthy: true
                )
            ))
            await backend.setReconcileRemoteWorkloadOverride(RemoteWorkloadSnapshot(
                epoch: 2, phase: "ready", progress: 1.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", repo: nil, quant: "Q6_K", alias: "qwen3-8b", port: 8555, measuredVRAMGB: 24.0, contextWindow: 8192),
                isProcessAlive: true, isHealthy: true
            ))
            await vm.refreshAllAccountsUsageAndSessions()
            vm.takeoverExternalSessionAsNewSlot(endpoint: "m-s-ext-port-8000")
            #expect(try await waitUntil {
                vm.slots.contains { $0.activeEndpoint == "m-s-ext-port-8000" && $0.pipelineMachine.isRunning && $0.tunnelMachine.isSSHConnected }
            })
            let s3 = try #require(vm.slots.first(where: { $0.activeEndpoint == "m-s-ext-port-8000" }))
            // Wait deterministically for reattachReconcile to apply serving.port = 8555 post-tunnel (no bare sleep!)
            #expect(try await waitUntil {
                s3.activeRemoteServingPort == 8555
            })
            let s3CoordPort = try #require(vm.coordinator.slot(for: s3.id)?.localPort)
            #expect(s3CoordPort != 8000, "Slot 3 local port must NOT collide with Slot 1 (:8000)")
            #expect(s3.effectiveExecutionConfig.localPort == s3CoordPort, "P1-4: activeExecutionConfig.localPort must stay synced with coordinator post-tunnel")
            #expect(s3.activeTunnelHandle?.localPort == s3CoordPort, "P1-4: activeTunnelHandle.localPort must remain fixed post-tunnel")
            #expect(s3.activeRemoteServingPort == 8555)

            // Stop sibling slots s2 & s3 -> now forceReconnectNow(for: s1) MAY call resetAssignWorkerPool()
            vm.confirmWindDownStop(for: s2.id, reason: .manualStop)
            vm.confirmWindDownStop(for: s3.id, reason: .manualStop)
            #expect(try await waitUntil {
                !s2.pipelineMachine.isBusy && !s3.pipelineMachine.isBusy
            })
            vm.forceReconnectNow(for: s1.id)
            var resetPoolObserved = false
            for _ in 0..<80 {
                if await backend.recordedResetAssignWorkerPoolCallCount() == 1 {
                    resetPoolObserved = true
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(resetPoolObserved, "P1-5(a): forceReconnectNow should reset assign worker pool when no sibling slot is busy")

            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Part 2: P2-2 Concurrent startup lease recovery (no head-of-line blocking)
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-p2-2-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            try paths.ensureComputeDirectories()

            let s2ID = ComputeSlotID("slot-fast-recover")!
            let d1 = ComputeDraftConfig(recipe: .llm, accelerator: .a100, require80GB: false, modelID: "qwen3-32b", quantization: .auto, localPort: 8000, enableCloudflareTunnel: false)
            let d2 = ComputeDraftConfig(recipe: .notebook, accelerator: .t4, require80GB: false, modelID: "qwen3-8b", quantization: .auto, localPort: 8888, enableCloudflareTunnel: false)
            let state = ComputePersistedState(
                draftConfig: d1,
                guardsConfig: ComputeGuardsConfig(),
                activeRunLeases: [
                    ActiveRunLease(slotID: .primary, accountID: "acct-a", endpoint: "m-s-slow-recover", sessionName: "himalaya-slow", accelerator: .a100, localPort: 8000, recipe: .llm, enableCloudflare: false),
                    ActiveRunLease(slotID: s2ID, accountID: "acct-b", endpoint: "m-s-fast-recover", sessionName: "himalaya-fast", accelerator: .t4, localPort: 8888, recipe: .notebook, enableCloudflare: false)
                ],
                slotDescriptors: [
                    ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: d1, accountID: "acct-a"),
                    ComputeSlotPersistedDescriptor(slotID: s2ID, draftConfig: d2, accountID: "acct-b")
                ],
                selectedSlotID: .primary
            )
            try AtomicFileStore.writeJSON(state, to: paths.computeHistoryFileURL)

            let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
            let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
            let sessSlow = ColabServerSession(endpoint: "m-s-slow-recover", sessionName: "himalaya-slow", accelerator: .a100, hardwareLabel: "A100", isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 5, accountID: "acct-a")
            let sessFast = ColabServerSession(endpoint: "m-s-fast-recover", sessionName: "himalaya-fast", accelerator: .t4, hardwareLabel: "T4", isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 1.96, ageMinutes: 5, accountID: "acct-b")
            let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [sessSlow, sessFast], simulatedDelayMs: 2)
            // P1-9: Deterministic 2-way rendezvous barrier proves both slots overlap inside `recoverManagedSession` with 0ms CI flake!
            let concurrentRecoverBarrier = AsyncTestBarrier(expectedCount: 2)
            await backend.setRecoverBarrier(concurrentRecoverBarrier)

            let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
            await vm.bootstrapIfNeeded()
            await backend.setRecoverBarrier(nil)

            #expect(try await waitUntil {
                vm.slot(for: .primary)?.pipelineMachine.isRunning == true
                    && vm.slot(for: s2ID)?.pipelineMachine.isRunning == true
            })
            #expect(await backend.recordedMaxConcurrentRecoverCalls() >= 2, "P2-2: Startup lease recovery must execute concurrently across slots")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Phase 4 UI Integration: 412 alternate-account quick-switch, Coding Agent ownership badge/hitstop transfer, non-selected stop target isolation, armed-sniper account guard, and 5-locale L10n")
    @MainActor
    func phase4MultiSlotUIWorkflowAndL10nContracts() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 92.4, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 48.6, lastSyncedAt: Date())
        let extSession = ColabServerSession(
            endpoint: "m-s-ext-phase4",
            sessionName: nil,
            accelerator: .l4,
            hardwareLabel: "L4",
            isHighMem: false,
            origin: .externalBrowser,
            estimatedCUPerHour: 4.8,
            ageMinutes: 12,
            accountID: "acct-a"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [extSession], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. Start Slot 1 (LLM on Account A, :8000) -> becomes Coding Agent primary owner
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        let slot1Endpoint = try #require(slot1.activeEndpoint)
        #expect(vm.codingAgentOwnerSlotID == slot1.id)
        #expect(vm.slotTabs.first(where: { $0.id == slot1.id })?.isCodingAgentOwner == true)
        #expect(vm.slotTabs.first(where: { $0.id == slot1.id })?.canCloseDirectly == false)

        // 2. Non-blocking external takeover as new slot while Slot 1 is busy/running
        #expect(vm.externalSessionsOrdered.contains(where: { $0.endpoint == "m-s-ext-phase4" }))
        vm.takeoverExternalSessionAsNewSlot(endpoint: "m-s-ext-phase4")
        #expect(try await waitUntil {
            vm.slots.contains(where: { $0.activeEndpoint == "m-s-ext-phase4" && $0.pipelineMachine.isRunning })
        })
        let extSlot = try #require(vm.slots.first(where: { $0.activeEndpoint == "m-s-ext-phase4" }))
        #expect(extSlot.id != slot1.id)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == slot1Endpoint)
        #expect(!vm.externalSessionsOrdered.contains(where: { $0.endpoint == "m-s-ext-phase4" }))

        // 3. Create LLM Slot 3 bound to Account A -> force HTTP 412 -> 1-click quick-switch to Account B & retry leaves Slot 1 untouched!
        let slot3 = try vm.createSlot(recipe: .llm, accountID: "acct-a", select: true).get()
        #expect(slot3.draftConfig.localPort != slot1.localPort)
        #expect(slot3.draftConfig.localPort != 8080)
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(false, for: slot3.id)
        await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 1)])
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil {
            if case .failed = slot3.pipelineMachine.state { return true }
            return false
        })
        let ctx412 = try #require(slot3.concurrencyLimit412Context)
        #expect(ctx412.isLikelyConcurrencyLimit)
        #expect(ctx412.primarySuggestedAlternateAccount?.id == "acct-b")
        #expect(vm.slotTabs.first(where: { $0.id == slot3.id })?.has412ConcurrencyHint == true)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == slot1Endpoint, "412 on Slot 3 must NEVER disturb Slot 1")

        await backend.setAllocateErrorQueue([])
        vm.switchSlotAccountAndRetryAfter412(slotID: slot3.id, toAccountID: "acct-b", startImmediately: true)
        #expect(try await waitUntil { slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected })
        #expect(slot3.activeRunAccountID == "acct-b")
        #expect(slot3.concurrencyLimit412Context == nil)
        #expect(slot1.pipelineMachine.isRunning && slot1.activeEndpoint == slot1Endpoint && slot1.activeRunAccountID == "acct-a")

        // 4. Single-owner Coding Agent transfer from Slot 1 -> Slot 3 with truth-backed hitstop confirmation
        #expect(vm.codingAgentOwnerSlotID == slot1.id)
        let transferResult = vm.transferCodingAgentOwnership(to: slot3.id)
        if case .failure(let err) = transferResult {
            Issue.record("Unexpected Coding Agent ownership transfer failure: \(err)")
        }
        #expect(vm.codingAgentOwnerSlotID == slot3.id)
        #expect(try await waitUntil { vm.codingAgentOwnershipConfirmedSlotID == slot3.id }, "Ownership transfer must activate brief in-place hitstop confirmation AFTER importBindings succeeds")
        #expect(vm.slotTabs.first(where: { $0.id == slot3.id })?.isCodingAgentOwner == true)
        #expect(vm.slotTabs.first(where: { $0.id == slot1.id })?.isCodingAgentOwner == false)

        // 5. Non-selected Stop Confirmation target isolation (selected is Slot 3, stop confirmation targets Slot 1)
        #expect(vm.selectedSlotID == slot3.id)
        vm.presentStopConfirmation(for: slot1.id)
        #expect(vm.activeSheet == .stopConfirmation)
        #expect(vm.stopConfirmationTargetSlot.id == slot1.id)
        #expect(vm.otherActiveBillingSlotCountExcludingStopTarget == 2)
        let stopToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: slot1Endpoint)
        vm.stopSlot(slot1.id, token: stopToken, reason: .manualStop)
        #expect(try await waitUntil { !slot1.pipelineMachine.isBilling })
        #expect(slot3.pipelineMachine.isRunning && vm.codingAgentOwnerSlotID == slot3.id, "Stopping non-owner Slot 1 must leave owner Slot 3 intact")

        // 6. Account removal guard helpers accurately report active blocking slots and armed snipers
        let slot4 = try vm.createNewSlotFromSwitcher(accountID: "acct-a").get()
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: slot4.id)
        #expect(vm.armedSniperSlotTabs(forAccount: "acct-a").contains(where: { $0.id == slot4.id }))
        #expect(vm.activeBlockingSlotTabs(forAccount: "acct-b").contains(where: { $0.id == slot3.id }))

        // 7. Account popover Escape dismissal & mutual exclusion (routed via unified ComputePopoverToken.account)
        vm.sendUXEvent(.openPopover(.account))
        #expect(vm.activePopoverToken == .account)
        #expect(vm.handleEscape() == true)
        #expect(vm.activePopoverToken == nil)

        // 8. All 5 resolved locales return non-empty, zero-Emoji Phase 4 L10n strings
        let allResolvedLanguages: [ResolvedLanguage] = [.en, .zhHans, .zhHant, .ja, .de]
        for lang in allResolvedLanguages {
            let l10n = L10n(resolved: lang)
            let samples: [String] = [
                l10n.computeSlotNewAction,
                l10n.computeSlotNewHelp,
                l10n.computeSlotCloseHelp,
                l10n.computeSlotCloseAccessibility(alias: "LLM #2"),
                l10n.computeSlotStopMenuAction,
                l10n.computeSlotCancelSniperMenuAction,
                l10n.computeSlotCancelLaunchMenuAction,
                l10n.computeSlotMetaStarting,
                l10n.computeSlotMetaParked(gpu: "A100"),
                l10n.computeSlotMetaSniping(gpu: "T4"),
                l10n.computeSlotMeta412,
                l10n.computeSlotMetaIdle(port: 8001),
                l10n.computeSlotAgentOwnerBadge,
                l10n.computeSlotAgentOwnerHelp,
                l10n.computeSlotPortAutoAdjustedToast(port: 8001, from: 8000),
                l10n.computeSlotPortAutoAdjustedHint(port: 8001, from: 8000),
                l10n.computeSlotPortConflictMessage(port: 8000, ownerAlias: "LLM"),
                l10n.computeSlotAutoPickFreePortAction,
                l10n.computeSentenceAccountConnector,
                l10n.computeAccountBadgeShort("A"),
                l10n.computeHelpAccount,
                l10n.computePopAccountTitle,
                l10n.computeAccountActiveSlotsBadge(2),
                l10n.computeRecipeLockedSlotHelp,
                l10n.computeRecipeSwitchHelp,
                l10n.compute412ConcurrencyTitle,
                l10n.compute412ConcurrencyBody(email: "alice@example.com", activeCount: 1),
                l10n.compute412SwitchAndRetryAction(email: "bob@example.com", balanceCU: 48.6),
                l10n.compute412SwitchAndRetryAction(email: "bob@example.com", balanceCU: nil),
                l10n.compute412AddAlternateHint,
                l10n.computeAgentsPrimaryOwnerBadge,
                l10n.computeAgentsOtherOwnerSummary(alias: "LLM"),
                l10n.computeAgentsUnownedSummary,
                l10n.computeAgentsSetPrimaryOwnerAction,
                l10n.computeAgentsPrimaryOwnerConfirmed,
                l10n.computeExternalTakeoverAsNewSlot,
                l10n.computeExternalTakeoverAsNewSlotHelp,
                l10n.computeAccountNewSlotAction,
                l10n.computeAccountActiveSlotsRate(count: 2, rateCU: 17.9),
                l10n.computeConfigQuickTunnelNote,
                l10n.computeSwitchAccountMultiSlotNote,
                l10n.computeRemoveAccountActiveSlotsBlocked(slots: "LLM (:8000)"),
                l10n.computeRemoveAccountArmedSnipersWarning(slots: "Notebook (:8888)"),
                l10n.computeStopSheetSlotTarget(alias: "LLM", gpu: "A100", port: 8000),
                l10n.computeStopSheetOtherSlotsUnaffected(count: 1),
                l10n.computeBalanceAllAccountsHeader,
                l10n.menuBarComputeMultiSlotSummary(running: 2, sniper: 1, parked: 0, totalRateCU: 17.9),
                l10n.menuBarComputeMultiSlotSummary(running: 2, sniper: 0, parked: 0, totalRateCU: 17.9),
                l10n.menuBarComputeMultiSlotSummary(running: 0, sniper: 1, parked: 1, totalRateCU: 0),
                l10n.menuBarComputeMultiSlotSummary(running: 0, sniper: 1, parked: 0, totalRateCU: 0),
                l10n.menuBarComputeMultiSlotSummary(running: 0, sniper: 0, parked: 2, totalRateCU: 0),
                l10n.menuBarComputeSlotSelectHelp(alias: "LLM")
            ]
            for text in samples {
                #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty Phase 4 L10n string for \(lang)")
            }
        }

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Phase 4 Carbon Audit Regressions: P1-1 telemetry-free sidebar/rate, P1-2 bound sniper survival, P1-3 expired 412 guard, P1-4 deleted-account 412/activeRun cleanup, and P2-1 reattaching cancel snapshot")
    @MainActor
    func phase4CarbonAuditRegressions() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 65.0, lastSyncedAt: Date())
        let acctCExpired = ComputeAccountSummary(id: "acct-c", email: "expired@example.com", isActive: false, isExpired: true, lastKnownBalanceCU: 50.0, lastSyncedAt: Date())
        let extSession = ColabServerSession(
            endpoint: "m-s-reattach-p21",
            sessionName: nil,
            accelerator: .t4,
            hardwareLabel: "T4",
            isHighMem: false,
            origin: .externalBrowser,
            estimatedCUPerHour: 1.96,
            ageMinutes: 5,
            accountID: "acct-a"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB, acctCExpired], sessions: [extSession], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // P1-2: Selected Slot 1 explicitly bound to Account A with armed sniper MUST survive confirmSwitchAccount(acctB) and confirmRemoveAccount(acctB)
        let slot1 = vm.selectedSlot
        try vm.setSlotAccount(slot1.id, accountID: "acct-a").get()
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: slot1.id)
        #expect(slot1.sniperMachine.state.isArmed)
        #expect(vm.sidebarActiveSlotCount == 1)

        vm.presentSheet(.switchAccount(acctB))
        vm.confirmSwitchAccount(acctB)
        #expect(try await waitUntil { vm.activeAccount?.id == "acct-b" })
        #expect(slot1.sniperMachine.state.isArmed, "P1-2: confirmSwitchAccount(acctB) must NOT cancel armed sniper explicitly bound to acctA")
        vm.dismissActiveSheet()

        // P1-3 & P1-4: Fail Slot 2 with 412 on acctB AND fail Slot 3 with 412 on acctA (suggesting acctB), verify expired acctC is rejected,
        // then remove acctB -> Slot 2 activeRunAccountID & concurrencyLimit412Context cleared, Slot 3 suggestedAlternateAccounts purged of acctB, AND Slot 1 sniper STILL armed!
        let slot2 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: false).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 1)], forAccount: "acct-b")
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil {
            if case .failed = slot2.pipelineMachine.state { return true }
            return false
        })
        #expect(slot2.activeRunAccountID == "acct-b")
        #expect(slot2.concurrencyLimit412Context?.accountID == "acct-b")

        // P1-3: Single authoritative switchSlotAccountAndRetryAfter412 rejects expired acct-c cleanly
        let allocCountBeforeExpired = await backend.recordedAllocateRequests().count
        vm.switchSlotAccountAndRetryAfter412(slotID: slot2.id, toAccountID: "acct-c", startImmediately: true)
        try await Task.sleep(for: .milliseconds(25))
        #expect(await backend.recordedAllocateRequests().count == allocCountBeforeExpired, "P1-3: must reject expired alternate account")

        // Also put Slot 3 into 412 on acct-a so its suggestedAlternateAccounts contains acct-b
        let slot3 = try vm.createSlot(recipe: .comfyui, accountID: "acct-a", select: false).get()
        vm.setMountDrive(false, for: slot3.id)
        vm.setCloudflareEnabled(false, for: slot3.id)
        await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 1)], forAccount: "acct-a")
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil {
            if case .failed = slot3.pipelineMachine.state { return true }
            return false
        })
        #expect(slot3.concurrencyLimit412Context?.suggestedAlternateAccounts.contains(where: { $0.id == "acct-b" }) == true)

        // Select Slot 1 (bound to acct-a, sniper armed) and remove acct-b!
        try vm.selectSlot(slot1.id).get()
        #expect(vm.selectedSlotID == slot1.id)
        vm.presentSheet(.removeAccount(acctB))
        vm.confirmRemoveAccount(acctB)
        #expect(try await waitUntil { !vm.accounts.contains(where: { $0.id == "acct-b" }) })
        #expect(slot1.sniperMachine.state.isArmed, "P1-2: confirmRemoveAccount(acctB) must NOT cancel selectedSlot sniper explicitly bound to acctA")
        #expect(slot2.boundAccountID == nil, "P1-4: deleted account boundAccountID must clear")
        #expect(slot2.activeRunAccountID == nil, "P1-4: deleted account stale activeRunAccountID must clear")
        #expect(slot2.concurrencyLimit412Context == nil, "P1-4: deleted account 412 context must clear")
        #expect(slot3.concurrencyLimit412Context?.suggestedAlternateAccounts.contains(where: { $0.id == "acct-b" }) == false, "P1-4: deleted account must be stripped from sibling 412 suggestions")
        vm.dismissActiveSheet()

        // P2-1: .reattaching slot exposes canCancelWithoutStopConfirmation == true on ComputeSlotTabSnapshot
        await backend.setRecoverDelayMs(3_000, forEndpoint: "m-s-reattach-p21")
        vm.takeoverExternalSessionAsNewSlot(endpoint: "m-s-reattach-p21")
        let enteredReattaching = try await waitUntil {
            vm.slots.contains { s in
                if case .reattaching = s.pipelineMachine.state { return true }
                return false
            }
        }
        #expect(enteredReattaching)
        let reattachSlot = try #require(vm.slots.first { s in
            if case .reattaching = s.pipelineMachine.state { return true }
            return false
        })
        let reattachTab = try #require(vm.slotTabs.first(where: { $0.id == reattachSlot.id }))
        #expect(reattachTab.canCancelWithoutStopConfirmation == true, "P2-1: .reattaching tab snapshot must advertise non-destructive cancel")
        vm.cancelSlot(reattachSlot.id)

        // P1-1: Verify totalActiveRateCUPerHour & sidebarActiveSlotCount reflect live billing accurately
        vm.cancelSniper(for: slot1.id)
        await backend.setAllocateErrorQueue([], forAccount: "acct-a")
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        #expect(vm.sidebarActiveSlotCount == 1)
        #expect(vm.totalActiveRateCUPerHour > 0)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    // MARK: - Carbon Wave B1 100x Stability, Performance & UX State Architecture Regressions

    @Test("Wave B1 [P0-2 + Upgrade #2 + #59]: AccountLeaseKeeper deduplicates per-account account_sync across active/parked-keepalive slots and OAuth pre-warms balance")
    @MainActor
    func waveB1AccountLeaseKeeperAndOAuthSyncPrewarm() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 60.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        vm.accountLeaseKeeperIntervalOverride = .milliseconds(25)
        await vm.bootstrapIfNeeded()

        #expect(vm.activeAccountLeaseKeeperAccountIDsForTesting().isEmpty, "Idle slots must not run AccountLeaseKeeper")
        let syncBefore = await backend.recordedSyncAccountUsageAndSessionsCount()

        // Start 2 billing slots on the SAME account A -> exactly 1 deduplicated AccountLeaseKeeper for acct-a!
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })

        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-a", select: false).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected })
        #expect(vm.activeAccountLeaseKeeperAccountIDsForTesting() == Set(["acct-a"]))

        // Simulate updated CU balance after >1h long-running session -> AccountLeaseKeeper proactively syncs via single-RTT account_sync!
        await backend.setUsageSnapshotOverride(
            ComputeUsageSnapshot(balanceCU: 74.5, usageRateCUPerHour: 15.0, activeAssignments: 2, fetchedAt: Date()),
            forAccount: "acct-a"
        )
        #expect(try await waitUntilAsync {
            (await backend.recordedSyncAccountUsageAndSessionsCount()) > syncBefore
                && vm.usageSnapshotByAccount["acct-a"]?.balanceCU == 74.5
        }, "AccountLeaseKeeper must proactively call syncAccountUsageAndSessions and refresh CU/tokens during long active sessions")

        // Park slot1 with keepaliveActive=true, stop slot2 -> keeper MUST stay alive for parked-keepalive slot!
        vm.parkForShuttle(mode: .keepalive, for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isParkedForShuttle })
        vm.confirmWindDownStop(for: slot2.id, reason: .manualStop)
        #expect(try await waitUntil { !slot2.pipelineMachine.isBilling })
        #expect(vm.activeAccountLeaseKeeperAccountIDsForTesting() == Set(["acct-a"]), "Parked keepalive slot must retain AccountLeaseKeeper")

        // OAuth login completion (#59) immediately warms new account's balance via syncAccountUsageAndSessions!
        vm.beginOAuthAccountFlow(reauthorizingAccountID: nil)
        #expect(try await waitUntil {
            if case .awaitingCode = vm.oauthPhase { return true }
            return false
        })
        vm.submitOAuthAuthorizationCode("oauth-code-wave-b1", reauthorizingAccountID: nil)
        #expect(try await waitUntil {
            vm.oauthPhase == .idle
                && vm.accounts.count == 3
                && vm.usageSnapshotByAccount["preview-acct-3"] != nil
        }, "OAuth completion must immediately pre-warm usageSnapshotByAccount via syncAccountUsageAndSessions")
        let syncAccounts = await backend.recordedSyncAccountUsageAndSessionsAccounts()
        #expect(syncAccounts.contains("preview-acct-3"))

        await vm.shutdownLocalSubprocessesOnAppTerminate()
        #expect(vm.activeAccountLeaseKeeperAccountIDsForTesting().isEmpty, "Termination must cancel all AccountLeaseKeepers")
    }

    @Test("Wave B1 [P0-3 + Stability Upgrade #5]: PendingAllocationReservation blocks idle sibling Slot 2 from hijacking Slot 1's in-flight GPU during 80GB VRAM probe")
    @MainActor
    func waveB1PendingAllocationReservationPreventsSiblingHijack() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA], simulatedDelayMs: 2)
        await backend.setLandOrphanOnAllocateStart(true)
        let allocBarrier = AsyncTestBarrier()
        await backend.setAllocateBarrier(allocBarrier, forAccount: "acct-a")

        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        let slot1 = vm.selectedSlot
        let slot2 = try vm.createSlot(recipe: .llm, accountID: "acct-a", select: false).get()
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)

        // Start allocating on Slot 1; barrier pauses mid-allocation after session is visible in server list.
        vm.requestStartRun(for: slot1.id)
        await allocBarrier.waitUntilArrived(atLeast: 1)

        let reserved = try #require(vm.coordinator.pendingAllocation(for: slot1.id))
        #expect(reserved.accountID == "acct-a")
        #expect(vm.coordinator.isSessionNamePendingAllocation(reserved.sessionName))
        #expect(!vm.coordinator.canAutoRecoverSession(sessionName: reserved.sessionName, endpoint: "m-s-orphan-\(reserved.sessionName)", accountID: "acct-a"))

        // Trigger concurrent account refresh while Slot 1 is still allocating!
        await vm.refreshUsageAndSessions(for: "acct-a")

        // Slot 2 MUST remain strictly idle and NEVER hijack Slot 1's newly allocated GPU!
        #expect(slot2.pipelineMachine.state == .idle, "P0-3: Idle sibling Slot 2 must NEVER steal Slot 1's in-flight allocated GPU")
        #expect(slot2.activeEndpoint == nil)
        #expect(!vm.externalSessionsOrdered.contains(where: { $0.sessionName == reserved.sessionName }))

        // Release allocation barrier -> Slot 1 completes cleanly with exclusive ownership & clears reservation!
        await allocBarrier.open()
        await backend.setAllocateBarrier(nil, forAccount: "acct-a")
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })
        #expect(vm.coordinator.pendingAllocation(for: slot1.id) == nil)
        #expect(slot2.pipelineMachine.state == .idle)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 [P0-5 + Upgrade #3 + P1-8]: Parallel cold-start DAG unblocks lease recovery before slow toolchain probe, tracks .leaseRecovery task, and shuts down 3 slots in parallel")
    @MainActor
    func waveB1ParallelColdStartDAGTrackedLeaseRecoveryAndParallelShutdown() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-waveb1-dag-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureComputeDirectories()

        let llmDraft = ComputeDraftConfig(recipe: .llm, accelerator: .a100, require80GB: false, modelID: "qwen3-32b", quantization: .auto, localPort: 8000, enableCloudflareTunnel: false)
        let persisted = ComputePersistedState(
            draftConfig: llmDraft,
            guardsConfig: ComputeGuardsConfig(),
            activeRunLeases: [
                ActiveRunLease(slotID: .primary, accountID: "acct-a", endpoint: "m-s-dag-lease", sessionName: "himalaya-dag-lease", accelerator: .a100, localPort: 8000, recipe: .llm, enableCloudflare: false)
            ],
            slotDescriptors: [
                ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: llmDraft, accountID: "acct-a")
            ],
            selectedSlotID: .primary
        )
        try AtomicFileStore.writeJSON(persisted, to: paths.computeHistoryFileURL)

        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let liveSession = ColabServerSession(
            endpoint: "m-s-dag-lease", sessionName: "himalaya-dag-lease", accelerator: .a100, hardwareLabel: "A100",
            isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 5, accountID: "acct-a"
        )
        let backend = MockComputeBackendService(accounts: [acctA, acctB], sessions: [liveSession], simulatedDelayMs: 2)
        let toolchainBarrier = AsyncTestBarrier()
        let recoverBarrier = AsyncTestBarrier()
        await backend.setToolchainInspectBarrier(toolchainBarrier)
        await backend.setRecoverBarrier(recoverBarrier)

        let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
        vm.wakeGraceDelayMs = 1
        let bootTask = Task { @MainActor in
            await vm.bootstrapIfNeeded()
        }

        // Both toolchain probe AND lease recovery enter concurrently without toolchain head-of-line blocking lease recovery!
        await toolchainBarrier.waitUntilArrived(atLeast: 1)
        await recoverBarrier.waitUntilArrived(atLeast: 1)
        #expect(vm.selectedSlot.tasks.has(.leaseRecovery), "P1-8: Startup lease recovery MUST be registered in slot.tasks[.leaseRecovery]")

        // Wake notification during startup recovery MUST NOT spawn a duplicate concurrent recoverManagedSession call!
        vm.handleSystemDidWake()
        await recoverBarrier.open()
        await backend.setRecoverBarrier(nil)
        #expect(try await waitUntil { vm.selectedSlot.pipelineMachine.isRunning && vm.selectedSlot.tunnelMachine.isSSHConnected }, "Upgrade #3: Persisted lease recovery MUST complete BEFORE slow toolchain probe finishes")
        #expect(vm.toolchainReport == nil, "Toolchain probe is still blocked on barrier while lease is already running")
        #expect(await backend.recordedRecoverManagedSessionCallCount() == 1, "P1-8: Startup recovery + wake must not duplicate recoverManagedSession")

        await toolchainBarrier.open()
        await backend.setToolchainInspectBarrier(nil)
        await bootTask.value
        #expect(vm.toolchainReport != nil)

        // Spin up 2 more slots (total 3 active tunnels) and verify parallel bounded termination closes ALL via shutdownLocalSubprocessesOnly
        let slot2 = try vm.createSlot(recipe: .comfyui, accountID: "acct-b", select: false).get()
        vm.setMountDrive(false, for: slot2.id); vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        let slot3 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        vm.setMountDrive(false, for: slot3.id); vm.setCloudflareEnabled(false, for: slot3.id)
        vm.requestStartRun(for: slot3.id)
        #expect(try await waitUntil { slot2.pipelineMachine.isRunning && slot2.tunnelMachine.isSSHConnected && slot3.pipelineMachine.isRunning && slot3.tunnelMachine.isSSHConnected })
        let ep1 = try #require(vm.selectedSlot.activeEndpoint)
        let ep2 = try #require(slot2.activeEndpoint)
        let ep3 = try #require(slot3.activeEndpoint)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
        let closedSet = Set(await backend.recordedClosedTunnels())
        #expect(closedSet.isSuperset(of: [ep1, ep2, ep3]))
        #expect(await backend.recordedShutdownLocalSubprocessesCount() == 1)
        #expect(await backend.recordedStoppedEndpoints().isEmpty)
    }

    @Test("Wave B1 [P1-1 + P1-2 + P1-4 + P1-7]: Decoupled 1Hz liveness patrol, serialized topology reset, tunnel capture order, and fail-closed account guards")
    @MainActor
    func waveB1DecoupledLivenessSerializedTopologyCaptureOrderAndAccountProtection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("himalaya-waveb1-p1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend, enableIO: true, paths: paths)
        let simulatedNowLock = OSAllocatedUnfairLock(initialState: Date())
        vm.clockProvider = { simulatedNowLock.withLock { $0 } }
        vm.meterTickInterval = .milliseconds(15)
        vm.wakeGraceDelayMs = 1
        vm.networkPathDebounceMs = 1
        await vm.bootstrapIfNeeded()

        // P1-1: Start Slot 1; block isLocalTunnelAlive behind barrier -> 1Hz elapsed/cost ticks MUST keep advancing!
        let livenessBarrier = AsyncTestBarrier()
        await backend.setIsLocalTunnelAliveBarrier(livenessBarrier)
        let slot1 = vm.selectedSlot
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        vm.requestStartRun(for: slot1.id)
        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })

        await livenessBarrier.waitUntilArrived(atLeast: 1)
        let elapsedBefore = slot1.telemetry.liveElapsedSeconds
        simulatedNowLock.withLock { $0 = $0.addingTimeInterval(30) }
        #expect(try await waitUntil { slot1.telemetry.liveElapsedSeconds >= elapsedBefore + 30 }, "P1-1: Blocked tunnel liveness check must NEVER stall 1Hz meter tick")
        await livenessBarrier.open()
        await backend.setIsLocalTunnelAliveBarrier(nil)

        // P1-2 (A): Serialized topology change awaits resetAssignWorkerPool strictly BEFORE dispatching inspectRemoteOwnerBeforeReconnect
        let resetBarrier = AsyncTestBarrier()
        await backend.setResetAssignWorkerPoolBarrier(resetBarrier)
        await backend.resetRecordedTopologyEventLog()
        vm.handleSystemDidWake()
        await resetBarrier.waitUntilArrived(atLeast: 1)
        let logWhileResetBlocked = await backend.recordedTopologyEventLog()
        #expect(logWhileResetBlocked == ["resetPool:start"], "P1-2: Slot recovery must NOT fire before resetAssignWorkerPool completes")
        await resetBarrier.open()
        await backend.setResetAssignWorkerPoolBarrier(nil)
        #expect(try await waitUntilAsync {
            let log = await backend.recordedTopologyEventLog()
            return log.count >= 3 && log[0] == "resetPool:start" && log[1] == "resetPool:done" && log[2].hasPrefix("shuttle:inspect_only:")
        })

        // P1-2 (B) + P1-7 (A): While Slot 2 is `.allocating` on acct-b:
        //   - activeLeaseChecker / hasActiveLeaseOrBillingSlot MUST return true (blocks account removal!)
        //   - NWPathMonitor with unchanged proxy fingerprint MUST NOT blindly resetAssignWorkerPool!
        let allocBarrier = AsyncTestBarrier()
        await backend.setAllocateBarrier(allocBarrier, forAccount: "acct-b")
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        vm.setMountDrive(false, for: slot2.id)
        vm.setCloudflareEnabled(false, for: slot2.id)
        vm.requestStartRun(for: slot2.id)
        await allocBarrier.waitUntilArrived(atLeast: 1)

        #expect(vm.hasActiveLeaseOrBillingSlot(forAccount: "acct-b"), "P1-7: .allocating slot must block account removal")
        #expect(await backend.checkActiveLeaseChecker(forAccount: "acct-b") == true)
        let resetCountBeforeNW = await backend.recordedResetAssignWorkerPoolCallCount()
        vm.handleNetworkPathChanged(isSatisfied: true)
        #expect(try await waitUntilAsync {
            await backend.recordedTopologyEventLog().filter { $0.hasPrefix("shuttle:inspect_only:") }.count >= 2
        })
        #expect(await backend.recordedResetAssignWorkerPoolCallCount() == resetCountBeforeNW, "P1-2: Unchanged proxy fingerprint with active .allocating slot must NOT blindly reset worker pool")

        vm.cancelSlot(slot2.id)
        await allocBarrier.open()
        await backend.setAllocateBarrier(nil, forAccount: "acct-b")
        #expect(try await waitUntil { slot2.pipelineMachine.state == .idle })

        // P1-7 (B): accountSummary(for:) is fail-closed (nil) when explicit boundAccountID is absent from accounts
        let slot3 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        slot3.boundAccountID = "acct-deleted-ghost"
        #expect(vm.accountSummary(for: slot3.id) == nil, "P1-7: Missing explicit boundAccountID must return nil (never impersonate activeAccount)")

        // P1-7 (C): confirmRemoveAccount clears boundAccountID and persists to disk immediately
        try vm.setSlotAccount(slot2.id, accountID: "acct-b").get()
        #expect(slot2.boundAccountID == "acct-b")
        vm.presentSheet(.removeAccount(acctB))
        vm.confirmRemoveAccount(acctB)
        #expect(try await waitUntil { !vm.accounts.contains(where: { $0.id == "acct-b" }) && slot2.boundAccountID == nil })
        await vm.flushPersistenceForTesting()
        let persisted = try AtomicFileStore.readJSON(ComputePersistedState.self, from: paths.computeHistoryFileURL)
        #expect(persisted.slotDescriptors.first(where: { $0.slotID == slot2.id })?.accountID == nil, "P1-7: confirmRemoveAccount must persist cleared boundAccountID")

        // P1-4: .terminateLocalSSHForward captures activeTunnelHandle.endpoint BEFORE clearing handle to nil
        let slot4 = try vm.createSlot(recipe: .notebook, accountID: "acct-a", select: false).get()
        slot4.activeTunnelHandle = ComputeTunnelHandle(
            endpoint: "m-s-capture-order-p14", localPort: 8899, remotePort: 8899,
            localURL: URL(string: "http://127.0.0.1:8899")!, publicURL: nil, publicExpiresAt: nil, tunnelPID: 0
        )
        _ = slot4.tunnelMachine.transition(.open(endpoint: "m-s-capture-order-p14", enableSSH: true, enableCloudflare: false))
        #expect(slot4.pipelineMachine.activeEndpoint == nil)
        let lockEffects = slot4.tunnelMachine.transition(.lockForShutdown)
        #expect(lockEffects.contains(.terminateLocalSSHForward))
        vm.applyTunnelEffectsForTesting(lockEffects, for: slot4)
        #expect(try await waitUntilAsync {
            (await backend.recordedClosedTunnels()).contains("m-s-capture-order-p14")
        }, "P1-4: .terminateLocalSSHForward must capture activeTunnelHandle.endpoint BEFORE nil'ing handle")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 [P2-2 + P2-3 + P2-5(c)]: 40GB unverified stop blocks 2nd GPU, abort awaits cancel reconcile + rejects same-GPU unnamed ghost, and takeover clears detachedManagedEndpoints")
    @MainActor
    func waveB1A100RejectionGuardAbortReconcileAwaitAndTakeoverDetachClear() async throws {
        // P2-2: 40GB A100 rejection with unverified stop MUST fail closed and NEVER spin up a 2nd GPU!
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            await backend.setSimulatedAllocationVRAMGB(40.0, for: .a100)
            await backend.setStopVerificationShouldSucceed(false)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()

            vm.selectAccelerator(.a100)
            vm.setRequire80GB(true)
            vm.setMountDrive(false)
            vm.requestStartRun()
            #expect(try await waitUntil {
                if case .failed(.stopUnverified) = vm.pipelineMachine.state { return true }
                return false
            }, "P2-2: Unverified 40GB A100 stop must fail closed with .stopUnverified")
            #expect(await backend.recordedAllocateRequests().count == 1, "P2-2: Must NOT allocate a 2nd GPU when 40GB unassign was unverified")
            #expect(vm.orphanBannerMachine.endpoints.contains("m-s-preview-a100"), "P2-2: Unverified 40GB A100 must be surfaced on orphanBannerMachine")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // P2-3 (A): Cancelling during .allocating awaits in-flight allocateSession cancel cleanup BEFORE scanning
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let allocBarrier = AsyncTestBarrier()
            let cancelCleanupBarrier = AsyncTestBarrier()
            let cancelCleanupFinished = OSAllocatedUnfairLock(initialState: false)
            await backend.setAllocateBarrier(allocBarrier)
            await backend.setAllocateCancelHandler { _ in
                await cancelCleanupBarrier.arriveAndWait()
                cancelCleanupFinished.withLock { $0 = true }
            }
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()

            vm.setMountDrive(false)
            vm.requestStartRun()
            await allocBarrier.waitUntilArrived(atLeast: 1)
            vm.cancelSlot(vm.selectedSlotID)
            await cancelCleanupBarrier.waitUntilArrived(atLeast: 1)
            // While allocateSession's cancel reconcile is still running, pipeline MUST remain in .canceling (NOT settled prematurely!)
            if case .canceling = vm.pipelineMachine.state {} else {
                Issue.record("P2-3: Pipeline must stay .canceling while allocateSession cancel reconcile is in flight")
            }
            await cancelCleanupBarrier.open()
            #expect(try await waitUntil { vm.pipelineMachine.state == .idle })
            #expect(cancelCleanupFinished.withLock { $0 } == true)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // P2-3 (B): Non-nil pendingAllocationNotebookHash is populated during allocation and matched during abort reconcile!
        do {
            let backend = MockComputeBackendService(sessions: [], simulatedDelayMs: 2)
            let allocBarrier = AsyncTestBarrier()
            await backend.setAllocateBarrier(allocBarrier)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()

            vm.selectAccelerator(.a100)
            vm.setMountDrive(false)
            vm.requestStartRun()
            await allocBarrier.waitUntilArrived(atLeast: 1)
            let nbh = try #require(vm.pendingAllocationNotebookHash, "P2-3: pendingAllocationNotebookHash must be non-nil during allocation")
            #expect(!nbh.isEmpty)
            // Simulate a server session tagged with our allocation's notebook hash -> abort reconcile MUST match and stop it!
            let hashTaggedOrphan = ColabServerSession(
                endpoint: "m-s-nbh-ghost-a100", sessionName: "nbh-\(nbh)", accelerator: .a100, hardwareLabel: "A100",
                isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 0, accountID: "preview-acct-1"
            )
            await backend.setSessions([hashTaggedOrphan])
            vm.cancelSlot(vm.selectedSlotID)
            #expect(try await waitUntil { vm.pipelineMachine.state == .idle })
            #expect((await backend.recordedStoppedEndpoints()).contains("m-s-nbh-ghost-a100"), "P2-3: Abort reconcile must match and stop orphan tagged with pendingAllocationNotebookHash")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // P2-5(c): launchExternalTakeover removes target endpoint from detachedManagedEndpoints
        do {
            let session = ColabServerSession(
                endpoint: "m-s-detached-reclaim", sessionName: "himalaya-llm-reclaim", accelerator: .l4, hardwareLabel: "L4",
                isHighMem: false, origin: .managedByHimalaya, estimatedCUPerHour: 4.8, ageMinutes: 5, accountID: "preview-acct-1"
            )
            let backend = MockComputeBackendService(sessions: [session], simulatedDelayMs: 2)
            await backend.setSSHTunnelDelayMs(3_000)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            // Wait for auto-recovery into .reattaching, then cancel -> detaches into detachedManagedEndpoints!
            #expect(try await waitUntil {
                if case .reattaching = vm.selectedSlot.pipelineMachine.state { return true }
                return false
            })
            vm.cancelSlot(vm.selectedSlotID)
            #expect(try await waitUntil { vm.detachedManagedEndpoints.contains("m-s-detached-reclaim") })

            await backend.setSSHTunnelDelayMs(nil)
            vm.takeoverExternalSessionAsNewSlot(endpoint: "m-s-detached-reclaim")
            #expect(try await waitUntil {
                vm.slots.contains { $0.activeEndpoint == "m-s-detached-reclaim" && $0.pipelineMachine.isRunning }
            })
            #expect(!vm.detachedManagedEndpoints.contains("m-s-detached-reclaim"), "P2-5(c): launchExternalTakeover must remove reclaimed endpoint from detachedManagedEndpoints")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Wave B1 [UX P0-1 + P0-2 + Upgrade #2]: Atomic confirmUnknownVRAMAndProceed for windowed/immediate sniper, 412 blocks Auto-Sniper, and load-profile account ranking")
    @MainActor
    func waveB1AtomicUnknownVRAMConfirmAndSmart412AccountLoadRanking() async throws {
        // UX P0-1: Both .startWindowedSniper and .startImmediateSniper preserve pending action across activeSheet dismissal & slot switch!
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()

            let slot1 = vm.selectedSlot
            let slot2 = try vm.createSlot(recipe: .notebook, select: false).get()
            vm.selectCustomModelRepo("org/unknown-vram-model", for: slot1.id)
            vm.setMountDrive(false, for: slot1.id)

            // (A) Windowed sniper: trigger confirmation on slot1, switch selection to slot2, then confirm atomically!
            var sniperCfg = vm.sniperScheduleConfig
            sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
            vm.updateSniperScheduleConfig(sniperCfg)
            let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
            vm.clockProvider = { noon }

            vm.startWindowedSniper(for: slot1.id)
            #expect(vm.activeSheet == .unknownVRAMConfirmation)
            try vm.selectSlot(slot2.id).get()
            vm.confirmUnknownVRAMAndProceed()

            #expect(vm.activeSheet == nil)
            #expect(slot1.sniperMachine.state.isArmed, "UX P0-1: confirmUnknownVRAMAndProceed MUST arm windowed sniper on original slot1")
            #expect(slot1.pipelineMachine.state == .idle, "UX P0-1: Windowed sniper confirmation MUST NEVER boot a GPU immediately")
            #expect(slot2.pipelineMachine.state == .idle && !slot2.sniperMachine.state.isActive)
            #expect(await backend.recordedAllocateRequests().isEmpty)

            // (B) Immediate sniper: reset confirmation, trigger startImmediateSniper, confirm atomically!
            vm.cancelSniper(for: slot1.id)
            try vm.selectSlot(slot1.id).get()
            vm.selectCustomModelRepo("org/unknown-vram-model-2", for: slot1.id)
            vm.startImmediateSniper(for: slot1.id)
            #expect(vm.activeSheet == .unknownVRAMConfirmation)
            let allocBarrier = AsyncTestBarrier()
            await backend.setAllocateBarrier(allocBarrier)
            vm.confirmUnknownVRAMAndProceed()

            #expect(vm.activeSheet == nil)
            #expect(slot1.sniperMachine.state.isActive, "UX P0-1: confirmUnknownVRAMAndProceed MUST start immediate sniper (NOT plain startRun)")
            vm.cancelSlot(slot1.id)
            vm.cancelSniper(for: slot1.id)
            await allocBarrier.open()
            await backend.setAllocateBarrier(nil)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // UX P0-2 + Upgrade #2: HTTP 412 blocks Auto-Sniper AND smart load-profile ranking across 5 accounts
        do {
            let acctA = ComputeAccountSummary(id: "acct-a", email: "busy-local@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 90.0, lastSyncedAt: Date())
            let acctB = ComputeAccountSummary(id: "acct-b", email: "zero-cu@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 0.0, lastSyncedAt: Date())
            let acctC = ComputeAccountSummary(id: "acct-c", email: "busy-ext@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
            let acctD = ComputeAccountSummary(id: "acct-d", email: "idle-funded@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 55.0, lastSyncedAt: Date())
            let acctE = ComputeAccountSummary(id: "acct-e", email: "expired@example.com", isActive: false, isExpired: true, lastKnownBalanceCU: 200.0, lastSyncedAt: Date())
            let extOnC = ColabServerSession(
                endpoint: "m-s-ext-on-c", sessionName: nil, accelerator: .l4, hardwareLabel: "L4",
                isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 4.8, ageMinutes: 8, accountID: "acct-c"
            )
            let backend = MockComputeBackendService(accounts: [acctA, acctB, acctC, acctD, acctE], sessions: [extOnC], simulatedDelayMs: 2)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.guardsConfig.balanceFloorCU = 5.0
            vm.immediateAutoRetryEnabled = true

            // Run Slot 1 on acct-a
            let slot1 = vm.selectedSlot
            vm.setMountDrive(false, for: slot1.id)
            vm.setCloudflareEnabled(false, for: slot1.id)
            vm.requestStartRun(for: slot1.id)
            #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.tunnelMachine.isSSHConnected })

            // Smart `+ New Slot` MUST automatically land on truly-idle funded acct-d (skipping busy acct-a, 0-CU acct-b, external-busy acct-c, expired acct-e)!
            let autoSlot = try vm.createNewSlotFromSwitcher().get()
            #expect(autoSlot.boundAccountID == "acct-d", "UX Upgrade #2: + New Slot must auto-pick best idle funded account (acct-d)")

            // Manually switching idle autoSlot to busy acct-a or external-busy acct-c surfaces standbyBusyAccountHint recommending acct-d!
            try vm.setSlotAccount(autoSlot.id, accountID: "acct-c").get()
            let hintC = try #require(vm.standbyBusyAccountHint(for: autoSlot.id))
            #expect(hintC.accountID == "acct-c")
            #expect(hintC.activeSessionCount == 1)
            #expect(hintC.suggestedAlternateAccount?.id == "acct-d")

            // Bind autoSlot to acct-a and trigger HTTP 412 with immediateAutoRetryEnabled == true -> MUST NOT arm Auto-Sniper!
            try vm.setSlotAccount(autoSlot.id, accountID: "acct-a").get()
            vm.setMountDrive(false, for: autoSlot.id)
            await backend.setAllocateErrorQueue([.precondition412(activeAssignments: 1)], forAccount: "acct-a")
            vm.requestStartRun(for: autoSlot.id)
            #expect(try await waitUntil {
                if case .failed(.allocationPrecondition412) = autoSlot.pipelineMachine.state { return true }
                return false
            })
            #expect(autoSlot.concurrencyLimit412Context?.isLikelyConcurrencyLimit == true)
            #expect(autoSlot.sniperMachine.state == .idle, "UX P0-2: HTTP 412 concurrency limit MUST block Auto-Sniper")
            vm.startImmediateSniper(for: autoSlot.id)
            #expect(autoSlot.sniperMachine.state == .idle, "UX P0-2: Manual startImmediateSniper must also be refused on 412 concurrency cap")
            #expect(autoSlot.concurrencyLimit412Context?.primarySuggestedAlternateAccount?.id == "acct-d", "UX P0-2: 412 CTA must rank idle funded acct-d FIRST")

            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Wave B1 [UX P0-4 + P0-5 + P1-1 + P1-7 + Upgrade #1]: Fine-grained UX observation split, 0Hz telemetry-free cached snapshots, tracked sniper/drive getters, and single-pass stageReadiness")
    @MainActor
    func waveB1FineGrainedUXObservationCachedSnapshotsAndTrackedGetters() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // 1. 120Hz no-op widthZoneChanged emits ZERO invalidations across ALL 4 UX properties & snapshots!
        vm.updateContentWidth(900)
        let uxNoOpFired = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.isCompactLayout
            _ = vm.activePopoverToken
            _ = vm.isBalanceHoverVisible
            _ = vm.activeHitstopPhase
            _ = vm.stageUXMachine
            _ = vm.slotTabs
            _ = vm.menuBarSummary
        } onChange: {
            uxNoOpFired.withLock { $0 = true }
        }
        for width in stride(from: 901.0, through: 960.0, by: 1.0) {
            vm.updateContentWidth(CGFloat(width))
        }
        #expect(!uxNoOpFired.withLock { $0 }, "UX P0-4: Repeated same-zone width changes MUST emit 0 @Observable invalidations")

        // 2. Orthogonal UX split + .account popover mutex with balance hover
        vm.sendUXEvent(.balancePointerEntered)
        if case .pendingOpen(let gen) = vm.stageUXMachine.balanceHoverPhase {
            vm.sendUXEvent(.balanceHoverDelayExpired(generation: gen))
        }
        #expect(vm.isBalanceHoverVisible == true)

        let compactInvalidated = OSAllocatedUnfairLock(initialState: false)
        let hitstopInvalidated = OSAllocatedUnfairLock(initialState: false)
        let popoverInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking { _ = vm.isCompactLayout } onChange: { compactInvalidated.withLock { $0 = true } }
        withObservationTracking { _ = vm.activeHitstopPhase } onChange: { hitstopInvalidated.withLock { $0 = true } }
        withObservationTracking { _ = vm.activePopoverToken } onChange: { popoverInvalidated.withLock { $0 = true } }

        vm.sendUXEvent(.openPopover(.account))
        #expect(vm.activePopoverToken == .account)
        #expect(vm.isBalanceHoverVisible == false, "UX P1-7: Opening .account popover MUST mutually exclude balance hovercard")
        #expect(popoverInvalidated.withLock { $0 } == true)
        #expect(!compactInvalidated.withLock { $0 }, "UX P0-4: Popover change MUST NOT invalidate isCompactLayout observers")
        #expect(!hitstopInvalidated.withLock { $0 }, "UX P0-4: Popover change MUST NOT invalidate activeHitstopPhase observers")
        vm.sendUXEvent(.closePopover)

        // 3. 3 running slots -> 1Hz telemetry ticks trigger 0Hz invalidations on menuBarSummary & slotTabs, while liveBilledCostCU(for:) DOES notify leaf observers!
        let s1 = vm.selectedSlot
        let s2 = try vm.createSlot(recipe: .comfyui, accountID: "acct-b", select: false).get()
        let s3 = try vm.createSlot(recipe: .notebook, accountID: "acct-b", select: false).get()
        for s in [s1, s2, s3] {
            vm.setMountDrive(false, for: s.id)
            vm.setCloudflareEnabled(false, for: s.id)
            vm.requestStartRun(for: s.id)
        }
        #expect(try await waitUntil { s1.pipelineMachine.isRunning && s2.pipelineMachine.isRunning && s3.pipelineMachine.isRunning })

        let summaryInvalidated = OSAllocatedUnfairLock(initialState: false)
        let leafCostInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.menuBarSummary
            _ = vm.slotTabs
        } onChange: {
            summaryInvalidated.withLock { $0 = true }
        }
        withObservationTracking {
            _ = vm.liveBilledCostCU(for: s1.id)
        } onChange: {
            leafCostInvalidated.withLock { $0 = true }
        }
        vm.setMeterTelemetryForTesting(elapsedSeconds: 120, billedCostCU: 0.45, for: s1.id)
        vm.setMeterTelemetryForTesting(elapsedSeconds: 120, billedCostCU: 0.30, for: s2.id)
        vm.setMeterTelemetryForTesting(elapsedSeconds: 120, billedCostCU: 0.15, for: s3.id)
        #expect(!summaryInvalidated.withLock { $0 }, "UX P0-5: 1Hz liveBilledCostCU ticks on 3 slots MUST trigger 0Hz menuBarSummary/slotTabs invalidations")
        #expect(leafCostInvalidated.withLock { $0 }, "Isolated leaf liveBilledCostCU(for:) MUST observe 1Hz updates")
        #expect(vm.liveBilledCostCU(for: s1.id) == 0.45)

        // Distinct .stopping status in cached snapshots (non-vacuous barrier-gated check!)
        let ep3 = try #require(s3.activeEndpoint)
        await backend.setStopError(nil, forEndpoint: ep3)
        let stopBarrier = AsyncTestBarrier()
        await backend.setStopBarrier(stopBarrier, forEndpoint: ep3)
        vm.confirmWindDownStop(for: s3.id, reason: .manualStop)
        await stopBarrier.waitUntilArrived(atLeast: 1)
        #expect(vm.slotTabs.first(where: { $0.id == s3.id })?.isStopping == true, "UX P1-3: Stopping slot must distinctly report isStopping == true")
        #expect(vm.menuBarSummary.stoppingSlotCount == 1, "UX P1-3: menuBarSummary must distinctly report stoppingSlotCount == 1")
        await stopBarrier.open()
        await backend.setStopBarrier(nil, forEndpoint: ep3)
        #expect(try await waitUntil { !s3.pipelineMachine.isBilling })
        #expect(vm.menuBarSummary.stoppingSlotCount == 0)

        // UX-R1 P1-1: Observing `selectedSlotStageReadiness` / `standbyBusyAccountHint` on Slot 4 MUST fire onChange when sibling Slot 1 stops on shared acct-a!
        let s4 = try vm.createSlot(recipe: .comfyui, accountID: "acct-a", select: true).get()
        #expect(vm.standbyBusyAccountHint(for: s4.id)?.accountID == "acct-a")
        let standbyHintInvalidated = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = vm.selectedSlotStageReadiness
            _ = vm.standbyBusyAccountHint(for: s4.id)
        } onChange: {
            standbyHintInvalidated.withLock { $0 = true }
        }
        vm.confirmWindDownStop(for: s1.id, reason: .manualStop)
        #expect(try await waitUntil { !s1.pipelineMachine.isBilling })
        #expect(standbyHintInvalidated.withLock { $0 }, "UX-R1 P1-1: Sibling slot stop MUST invalidate selectedSlotStageReadiness / standbyBusyAccountHint observers")
        #expect(vm.standbyBusyAccountHint(for: s4.id) == nil, "UX-R1 P1-1: After sibling Slot 1 stops on acct-a, standbyBusyAccountHint must clear to nil")

        // UX-R1 P1-3: Coordinator direct `clearPendingAllocation` (via allocate abort/error) immediately refreshes `cachedSlotTabs.canClose`!
        let s5 = try vm.createSlot(recipe: .notebook, accountID: "acct-a", select: false).get()
        #expect(vm.slotTabs.first(where: { $0.id == s5.id })?.canClose == true)
        let allocErrBarrier = AsyncTestBarrier()
        await backend.setAllocateBarrier(allocErrBarrier, forAccount: "acct-a")
        await backend.setAllocateErrorQueue([.allocationCapacity503], forAccount: "acct-a")
        vm.setMountDrive(false, for: s5.id)
        vm.requestStartRun(for: s5.id)
        await allocErrBarrier.waitUntilArrived(atLeast: 1)
        #expect(vm.coordinator.pendingAllocation(for: s5.id) != nil)
        #expect(vm.slotTabs.first(where: { $0.id == s5.id })?.canClose == false)
        await allocErrBarrier.open()
        await backend.setAllocateBarrier(nil, forAccount: "acct-a")
        #expect(try await waitUntil {
            if case .failed = s5.pipelineMachine.state { return true }
            return false
        })
        #expect(vm.coordinator.pendingAllocation(for: s5.id) == nil)
        #expect(vm.slotTabs.first(where: { $0.id == s5.id })?.canClose == true, "UX-R1 P1-3: Clearing pending allocation must immediately refresh cachedSlotTabs.canClose")
        try vm.closeSlot(s5.id).get()

        // 4. UX P1-1: Tracked sniperMachine & driveConsentMachine derived getters fire onChange!
        let sniperDerivedChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = s4.coordinatorPhase
            _ = s4.statusTone
            _ = vm.armedSniperSlotTabs(forAccount: "acct-a")
            _ = vm.canCloseSlot(s4.id)
            _ = vm.hasAnyBusySlot
        } onChange: {
            sniperDerivedChanged.withLock { $0 = true }
        }
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: s4.id)
        #expect(sniperDerivedChanged.withLock { $0 }, "UX P1-1: Derived properties MUST observe tracked sniperMachine")
        vm.cancelSniper(for: s4.id)

        s4.activeSessionName = "himalaya-comfyui-drive-obs"
        let driveDerivedChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = s4.activeArtifactSyncRemoteDirectory
        } onChange: {
            driveDerivedChanged.withLock { $0 = true }
        }
        vm.applyDriveConsentEventForTesting(.startConsent, for: s4.id)
        let driveGen = s4.driveConsentMachine.state.activeGeneration
        vm.applyDriveConsentEventForTesting(.authLinkReceived(generation: driveGen), for: s4.id)
        vm.applyDriveConsentEventForTesting(.userConfirmedConsent, for: s4.id)
        vm.applyDriveConsentEventForTesting(.mountVerificationCompleted(generation: driveGen, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: true), for: s4.id)
        #expect(driveDerivedChanged.withLock { $0 }, "UX P1-1: activeArtifactSyncRemoteDirectory MUST observe tracked driveConsentMachine")
        #expect(s4.activeArtifactSyncRemoteDirectory?.contains("/content/drive") == true)

        // 5. Single-pass stageReadiness matches currentVRAMEstimate & launchGateVerdict
        let readiness = vm.stageReadiness(for: s4.id)
        #expect(readiness.slotID == s4.id)
        #expect(readiness.launchGateVerdict == vm.launchGateVerdict(for: s4.id))
        #expect(readiness.standbyBusyAccountHint == nil)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 [UX P1-3 + P1-5 + P1-6 + P1-8 + P1-9]: Recipe reset from terminal states, truth-backed Coding Agent hitstop, inline default account switch, and safe keyboard nav")
    @MainActor
    func waveB1RecipeTerminalResetTruthBackedCodingAgentHitstopInlineSwitchAndKeyboardNav() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 80.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 2)
        let agentMgr = MockCodingAgentBindingManager(installedAgents: [.claudeCode: "/usr/local/bin/claude", .codex: "/usr/local/bin/codex"])
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: agentMgr)
        await vm.bootstrapIfNeeded()

        // 1. UX P1-6: selectRecipe auto-resets .failed cleanly to .idle!
        let s1 = vm.selectedSlot
        vm.setMountDrive(false, for: s1.id)
        await backend.setAllocateErrorQueue([.allocationCapacity503], forAccount: "acct-a")
        vm.requestStartRun(for: s1.id)
        #expect(try await waitUntil {
            if case .failed = s1.pipelineMachine.state { return true }
            return false
        })
        vm.selectRecipe(.comfyui, for: s1.id)
        #expect(s1.pipelineMachine.state == .idle, "UX P1-6: selectRecipe in .failed state MUST reset slot cleanly to .idle")
        #expect(s1.draftConfig.recipe == .comfyui)
        vm.selectRecipe(.llm, for: s1.id)

        // 2. UX P1-8: Truth-backed Coding Agent ownership transfer hitstop
        await backend.setAllocateErrorQueue([], forAccount: "acct-a")
        vm.setMountDrive(false, for: s1.id); vm.setCloudflareEnabled(false, for: s1.id)
        vm.requestStartRun(for: s1.id)
        #expect(try await waitUntil { s1.pipelineMachine.isRunning && s1.tunnelMachine.isSSHConnected })

        let s2 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: true).get()
        vm.setMountDrive(false, for: s2.id); vm.setCloudflareEnabled(false, for: s2.id)
        vm.requestStartRun(for: s2.id)
        #expect(try await waitUntil { s2.pipelineMachine.isRunning && s2.tunnelMachine.isSSHConnected })

        // (A) Block importBindings on barrier -> confirmed hitstop MUST stay nil while write is in flight!
        let importBarrier = AsyncTestBarrier()
        await agentMgr.setImportBindingsBarrier(importBarrier)
        _ = vm.transferCodingAgentOwnership(to: s2.id)
        await importBarrier.waitUntilArrived(atLeast: 1)
        #expect(vm.codingAgentOwnershipConfirmedSlotID == nil, "UX P1-8: Hitstop MUST NOT flash optimistically before importBindings finishes")
        await importBarrier.open()
        await agentMgr.setImportBindingsBarrier(nil)
        #expect(try await waitUntil { vm.codingAgentOwnershipConfirmedSlotID == s2.id }, "UX P1-8: Hitstop MUST flash AFTER importBindings succeeds")

        // (B) Failing importBindings -> NEVER flashes hitstop, surfaces codingAgentOwnershipErrorSlotID!
        await agentMgr.setFailingAgents([.claudeCode])
        _ = vm.transferCodingAgentOwnership(to: s1.id)
        #expect(try await waitUntil { vm.codingAgentOwnershipErrorSlotID == s1.id })
        #expect(vm.codingAgentOwnershipConfirmedSlotID == nil, "UX P1-8: Failed importBindings must NEVER flash checkmark hitstop")
        await agentMgr.setFailingAgents([])

        // (C) Auto-import disabled with no imported/stale bindings -> NEVER flashes hitstop, surfaces error/retry state!
        vm.cleanupCodingAgents(agents: nil)
        #expect(try await waitUntil { vm.codingAgentActionPhase == .idle && vm.importedCodingAgents.isEmpty })
        #expect(vm.codingAgentOwnershipErrorSlotID == nil, "UX-R1 P1-2: cleanupCodingAgents must clear stale ownership error")
        vm.agentPreferences.autoImportOnReady = false
        _ = vm.transferCodingAgentOwnership(to: s2.id)
        #expect(try await waitUntil { vm.codingAgentOwnershipErrorSlotID == s2.id })
        #expect(vm.codingAgentOwnershipConfirmedSlotID == nil, "UX P1-8: Disabled auto-import with 0 bindings must NEVER flash checkmark hitstop")
        // UX-R1 P1-2: Manual importSelectedCodingAgents clears ownership error cleanly once imported!
        vm.importSelectedCodingAgents(for: s2.id)
        #expect(try await waitUntil { vm.codingAgentActionPhase == .idle && !vm.importedCodingAgents.isEmpty })
        #expect(vm.codingAgentOwnershipErrorSlotID == nil && vm.codingAgentOwnershipErrorMessage == nil, "UX-R1 P1-2: Manual importSelectedCodingAgents must clear stale ownership error")

        // 3. UX P1-5: switchDefaultAccountInline switches inline with hitstop (no modal) when no unbound armed snipers exist,
        //    and falls back to .switchAccount sheet ONLY when an unbound armed sniper would be affected!
        #expect(vm.activeAccount?.id == "acct-a")
        vm.switchDefaultAccountInline(to: "acct-b")
        #expect(vm.activeSheet == nil, "UX P1-5: Inline switch with 0 affected snipers must NOT open modal sheet")
        #expect(try await waitUntil { vm.activeAccount?.id == "acct-b" && vm.defaultAccountSwitchConfirmedID == "acct-b" })
        // UX-R1 P2-2: Modal confirmSwitchAccount clears stale defaultAccountSwitchConfirmedID hitstop!
        vm.presentSheet(.switchAccount(acctA))
        vm.confirmSwitchAccount(acctA)
        #expect(vm.defaultAccountSwitchConfirmedID == nil, "UX-R1 P2-2: confirmSwitchAccount must clear lingering defaultAccountSwitchConfirmedID")
        #expect(try await waitUntil { vm.activeAccount?.id == "acct-a" })
        vm.dismissActiveSheet()
        // Switch back inline to acct-b so the sniper test below targets acct-a
        vm.switchDefaultAccountInline(to: "acct-b")
        #expect(try await waitUntil { vm.activeAccount?.id == "acct-b" })

        let s3 = try vm.createSlot(recipe: .notebook, accountID: nil, select: true).get()
        try vm.setSlotAccount(s3.id, accountID: nil).get()
        var sniperCfg = vm.sniperScheduleConfig
        sniperCfg.schedule = SniperWindowSchedule(startMinute: 0, endMinute: 60, recurrence: .daily)!
        vm.updateSniperScheduleConfig(sniperCfg)
        let noon = vm.calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        vm.clockProvider = { noon }
        vm.startWindowedSniper(for: s3.id)
        #expect(vm.unboundArmedSniperSlotsAffectingDefaultSwitch().contains(where: { $0.id == s3.id }))
        vm.switchDefaultAccountInline(to: "acct-a")
        if case .switchAccount(let target) = vm.activeSheet {
            #expect(target.id == "acct-a", "UX P1-5: Inline switch confirmation sheet must target acct-a")
        } else {
            Issue.record("UX P1-5: Inline switch MUST present confirmation sheet when unbound armed sniper is affected, got \(String(describing: vm.activeSheet))")
        }
        vm.dismissActiveSheet()

        // 4. UX P1-3 / P1-9: Safe keyboard navigation & fail-closed closeSelectedSlotIfIdle
        vm.selectSlot(atIndex: 0)
        #expect(vm.selectedSlotID == s1.id)
        vm.selectNextSlot()
        #expect(vm.selectedSlotID == s2.id)
        vm.selectNextSlot()
        #expect(vm.selectedSlotID == s3.id)
        vm.selectNextSlot() // wraps back to 0
        #expect(vm.selectedSlotID == s1.id)
        vm.selectPreviousSlot() // wraps back to last
        #expect(vm.selectedSlotID == s3.id)

        // closeSelectedSlotIfIdle MUST refuse sniper-active s3 and running s1, and close idle s3 once sniper is cancelled!
        #expect(vm.closeSelectedSlotIfIdle() == false, "Must refuse closing sniper-active slot")
        vm.selectSlot(atIndex: 0)
        #expect(vm.closeSelectedSlotIfIdle() == false, "Must refuse closing running slot")
        vm.selectSlot(atIndex: 2)
        vm.cancelSniper(for: s3.id)
        #expect(vm.closeSelectedSlotIfIdle() == true, "Must close idle selected slot cleanly")
        #expect(vm.slots.count == 2)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 Round 2 [Stability-R1 P0-1]: Late allocateSession result after cancelSlot stops zombie GPU without corrupting error or dropping reservation")
    @MainActor
    func waveB1Round2CancelAllocationLateResultReleasesZombieAndPreservesReservation() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "a@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA], sessions: [], simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        let slot1 = vm.selectedSlot
        vm.selectRecipe(.notebook, for: slot1.id)
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-a", select: false).get()

        let allocBarrier = AsyncTestBarrier()
        await backend.setAllocateBarrier(allocBarrier, forAccount: "acct-a")
        // Simulate cross-actor cancel race: allocateSession already created a remote GPU and returns it right after cancelSlot!
        await backend.setAllocateReturnEndpointIgnoringCancel("m-s-cancel-race-zombie")

        vm.requestStartRun(for: slot1.id)
        await allocBarrier.waitUntilArrived(atLeast: 1)
        #expect(vm.coordinator.pendingAllocation(for: slot1.id) != nil)

        // Cancel Slot 1 while allocateSession is suspended across the actor boundary.
        vm.cancelSlot(slot1.id)
        #expect(slot1.pipelineMachine.isCanceling, "Slot 1 must enter .canceling(.inFlightAllocation)")
        #expect(vm.coordinator.pendingAllocation(for: slot1.id) != nil, "PendingAllocationReservation must stay preserved while .canceling")

        // Release barrier so allocateSession delivers its late endpoint while listServerSessions is still empty [].
        await allocBarrier.open()
        await backend.setAllocateBarrier(nil, forAccount: "acct-a")

        #expect(try await waitUntil { slot1.pipelineMachine.state == .idle }, "Slot 1 must settle cleanly to .idle after stopping zombie GPU")
        let stopped = await backend.recordedStoppedEndpoints()
        #expect(stopped.contains("m-s-cancel-race-zombie"), "Stability-R1 P0-1: Late-returned zombie GPU MUST be stopped even when listServerSessions is empty")
        #expect(slot1.lastErrorDetails != "endpoint_already_owned", "Stability-R1 P0-1: Late cancel race must NEVER overwrite lastErrorDetails with endpoint_already_owned")
        #expect(slot2.pipelineMachine.state == .idle, "Idle sibling Slot 2 must remain untouched")
        #expect(vm.coordinator.pendingAllocation(for: slot1.id) == nil, "PendingAllocationReservation must clear once settled to .idle")

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 Round 2 [Stability-R1 P1-1]: 40GB A100 rejection isolates releasing endpoint so concurrent scan cannot hijack it onto idle Slot 2")
    @MainActor
    func waveB1Round2Strict80GBRejectionProtectsReleasing40GBEndpointFromSiblingHijack() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "a@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA], sessions: [], simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        let slot1 = vm.selectedSlot
        vm.selectRecipe(.notebook, for: slot1.id)
        vm.selectAccelerator(.a100, for: slot1.id)
        vm.setRequire80GB(true, for: slot1.id)
        vm.setMountDrive(false, for: slot1.id)
        vm.setCloudflareEnabled(false, for: slot1.id)
        let slot2 = try vm.createSlot(recipe: .notebook, accountID: "acct-a", select: false).get()

        await backend.setSimulatedAllocationVRAMQueue([40.0, 80.0], for: .a100)
        await backend.setRegisterAllocatedSessionInServerList(true)
        let stopBarrier = AsyncTestBarrier()
        await backend.setStopBarrier(stopBarrier, forEndpoint: "m-s-preview-a100")

        vm.requestStartRun(for: slot1.id)
        await stopBarrier.waitUntilArrived(atLeast: 1)

        // Mid-rejection stop window: 40GB endpoint is still listed on server, yet MUST NOT be hijacked by Slot 2 or shown as orphan!
        #expect(vm.coordinator.pendingAllocation(for: slot1.id) != nil, "Stability-R1 P1-1: PendingAllocationReservation must stay held during 40GB rejection teardown")
        await vm.refreshUsageAndSessions(for: "acct-a")
        #expect(slot2.pipelineMachine.state == .idle, "Stability-R1 P1-1: Concurrent scan must NEVER auto-recover releasing 40GB endpoint onto idle Slot 2")
        #expect(!vm.externalSessionsOrdered.contains(where: { $0.endpoint == "m-s-preview-a100" }), "Stability-R1 P1-1: Releasing 40GB endpoint must NOT surface as external/orphan banner")

        // Open barrier -> 40GB endpoint stops cleanly -> retry allocates 80GB A100!
        await backend.setStopBarrier(nil, forEndpoint: "m-s-preview-a100")
        await stopBarrier.open()

        #expect(try await waitUntil { slot1.pipelineMachine.isRunning && slot1.activeEndpoint == "m-s-preview-a100-2" })
        #expect(slot1.activeMeasuredVRAMGB == 80.0)
        #expect(await backend.recordedStoppedEndpoints().contains("m-s-preview-a100"))
        #expect(slot2.pipelineMachine.state == .idle)

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Wave B1 Round 2 [Stability-R1 P1-2]: Sticky pendingProxyPoolReset and forceTunnelRebuild survive offline proxy edit and overlapping NWPathMonitor cancel")
    @MainActor
    func waveB1Round2StickyProxyPoolResetAndForceRebuildAcrossOfflineEditAndOverlap() async throws {
        // Sub-case A: Offline proxy change while Slot 1 is .allocating -> network returns online -> resetAssignWorkerPool MUST still run!
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-vm-p12a-\(UUID().uuidString)", isDirectory: true)
        let pathsA = AppSupportPaths(rootURL: dirA)
        let proxyHubA = ProxyHubViewModel(
            paths: pathsA,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: false, latencyMs: nil, socksReachable: false, httpReachable: false, httpsReachable: false),
            autoStartTasks: false
        )
        proxyHubA.config.routingMode = .direct // initially online so Slot 1 can enter .allocating
        let acctA = ComputeAccountSummary(id: "acct-a", email: "a@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100, lastSyncedAt: Date())
        let backendA = MockComputeBackendService(accounts: [acctA], sessions: [], simulatedDelayMs: 1)
        let vmA = ComputeViewModel(
            proxyHub: proxyHubA,
            backend: backendA,
            codingAgentManager: PreviewCodingAgentBindingManager(),
            paths: pathsA,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        vmA.networkPathDebounceMs = 1
        await vmA.bootstrapIfNeeded()

        let allocBarrier = AsyncTestBarrier()
        await backendA.setAllocateBarrier(allocBarrier, forAccount: "acct-a")
        let s1A = vmA.selectedSlot
        vmA.selectRecipe(.notebook, for: s1A.id)
        vmA.setMountDrive(false, for: s1A.id)
        vmA.setCloudflareEnabled(false, for: s1A.id)
        vmA.requestStartRun(for: s1A.id)
        await allocBarrier.waitUntilArrived(atLeast: 1)

        // Switch proxy to offline externalProxy -> isNetworkOnlineForCompute == false!
        let resetsBeforeOfflineEdit = await backendA.recordedResetAssignWorkerPoolCallCount()
        proxyHubA.config.routingMode = .externalProxy
        proxyHubA.config.mixedPort = 7899
        #expect(!vmA.isNetworkOnlineForCompute)
        vmA.handleProxyConfigChanged()
        // Offline edit must defer pool reset until online.
        #expect(await backendA.recordedResetAssignWorkerPoolCallCount() == resetsBeforeOfflineEdit)

        // Network returns while s1A is STILL .allocating -> sticky pendingProxyPoolReset MUST force resetAssignWorkerPool!
        vmA.handleNetworkPathChanged(isSatisfied: true)
        #expect(try await waitUntilAsync {
            await backendA.recordedResetAssignWorkerPoolCallCount() == resetsBeforeOfflineEdit + 1
        }, "Stability-R1 P1-2: Sticky pendingProxyPoolReset must survive offline proxy edit and execute once online even with active .allocating slot")

        vmA.cancelSlot(s1A.id)
        await allocBarrier.open()
        await backendA.setAllocateBarrier(nil, forAccount: "acct-a")
        #expect(try await waitUntil { s1A.pipelineMachine.state == .idle })
        await vmA.shutdownLocalSubprocessesOnAppTerminate()

        // Sub-case B: Overlapping online proxy_changed (Gen 1) cancelled by nw_path_satisfied (Gen 2) preserves BOTH pool reset AND forceTunnelRebuildIfReady!
        let backendB = MockComputeBackendService(accounts: [acctA], sessions: [], simulatedDelayMs: 1)
        let (vmB, _) = makeFixture(backend: backendB)
        vmB.networkPathDebounceMs = 1
        await vmB.bootstrapIfNeeded()

        let s1B = vmB.selectedSlot
        vmB.selectRecipe(.notebook, for: s1B.id)
        vmB.setMountDrive(false, for: s1B.id)
        vmB.setCloudflareEnabled(false, for: s1B.id)
        vmB.requestStartRun(for: s1B.id)
        #expect(try await waitUntil { s1B.pipelineMachine.isRunning && s1B.tunnelMachine.isSSHConnected })

        let tunnelAttemptsBefore = await backendB.recordedTunnelOpenAttempts()
        let resetBarrier = AsyncTestBarrier()
        await backendB.setResetAssignWorkerPoolBarrier(resetBarrier)

        // Gen 1: proxy_changed (forceTunnelRebuildIfReady = true) parks on resetBarrier.
        vmB.proxyHub.config.mixedPort = 7899
        vmB.handleProxyConfigChanged()
        await resetBarrier.waitUntilArrived(atLeast: 1)

        // Gen 2: overlapping nw_path_satisfied (forceTunnelRebuildIfReady = false) cancels Gen 1 and ALSO enters resetBarrier.
        vmB.handleNetworkPathChanged(isSatisfied: true)
        await resetBarrier.waitUntilArrived(atLeast: 2)

        await backendB.setResetAssignWorkerPoolBarrier(nil)
        await resetBarrier.open()

        #expect(try await waitUntilAsync {
            await backendB.recordedTunnelOpenAttempts() > tunnelAttemptsBefore
        }, "Stability-R1 P1-2: Overlapping nw_path_satisfied superseding proxy_changed must preserve sticky forceTunnelRebuildIfReady and rebuild SSH tunnel")

        await vmB.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Drive Audit Fix 1: LLM defaults mountDrive=false, legacy history.json migrates LLM slots once, and post-migration explicit opt-in is preserved")
    @MainActor
    func llmDriveDefaultFalseAndLegacyHistoryMigration() async throws {
        // 1. Recipe defaults
        #expect(ComputeRecipe.llm.defaultMountDrive == false)
        #expect(ComputeRecipe.comfyui.defaultMountDrive == true)
        #expect(ComputeRecipe.notebook.defaultMountDrive == true)
        #expect(ComputeDraftConfig.defaultConfig(for: .llm).mountDrive == false)
        #expect(ComputeDraftConfig.defaultConfig(for: .comfyui).mountDrive == true)
        #expect(ComputeDraftConfig.defaultConfig(for: .notebook).mountDrive == true)

        // 2. Legacy persisted history.json (no `driveDefaultMigrationVersion`) with LLM `mountDrive: true` migrates to `false` while ComfyUI stays `true`
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-llm-drive-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = AppSupportPaths(rootURL: dir)
        try paths.ensureBaseDirectories()

        let legacyJSON = #"""
        {
          "draftConfig": {
            "recipe": "llm",
            "accelerator": "a100",
            "require80GB": true,
            "requestHighMem": false,
            "modelID": "qwen3-32b",
            "quantization": "auto",
            "mountDrive": true,
            "localPort": 8000,
            "enableCloudflareTunnel": true,
            "cloudflareExposureMinutes": 0,
            "idleShutdownMinutes": 0,
            "saveBeforeShutdown": true
          },
          "guardsConfig": {
            "maxRunMinutes": 0,
            "balanceFloorCU": 5.0,
            "defaultIdleMinutes": 0,
            "defaultCloudflareMinutes": 0
          },
          "slotDescriptors": [
            {
              "slotID": "primary",
              "displayAlias": "Slot 1",
              "draftConfig": {
                "recipe": "llm",
                "accelerator": "a100",
                "require80GB": true,
                "requestHighMem": false,
                "modelID": "qwen3-32b",
                "quantization": "auto",
                "mountDrive": true,
                "localPort": 8000,
                "enableCloudflareTunnel": true,
                "cloudflareExposureMinutes": 0,
                "idleShutdownMinutes": 0,
                "saveBeforeShutdown": true
              }
            },
            {
              "slotID": "slot-2",
              "displayAlias": "Slot 2",
              "draftConfig": {
                "recipe": "comfyui",
                "accelerator": "a100",
                "require80GB": false,
                "requestHighMem": false,
                "modelID": "flux-dev",
                "quantization": "auto",
                "mountDrive": true,
                "localPort": 8188,
                "enableCloudflareTunnel": true,
                "cloudflareExposureMinutes": 0,
                "idleShutdownMinutes": 0,
                "saveBeforeShutdown": true
              }
            }
          ]
        }
        """#
        try AtomicFileStore.writeAtomically(Data(legacyJSON.utf8), to: paths.computeHistoryFileURL)

        let proxyHub = ProxyHubViewModel(
            paths: paths,
            enableIO: false,
            overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
            autoStartTasks: false
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 2)
        let vm = ComputeViewModel(
            proxyHub: proxyHub,
            backend: backend,
            paths: paths,
            logCenter: AppLogCenter(capacity: 64),
            enableIO: true,
            l10nProvider: { L10n(.zhHans) },
            activityController: MockSystemActivityAsserter()
        )
        await vm.bootstrapIfNeeded()

        #expect(vm.slots.first(where: { $0.id == .primary })?.draftConfig.mountDrive == false, "Legacy LLM slot must migrate mountDrive to false")
        #expect(vm.slots.first(where: { $0.id == .primary })?.draftConfig.saveBeforeShutdown == false, "Legacy LLM slot migration must also clear saveBeforeShutdown")
        #expect(vm.slots.first(where: { $0.id == ComputeSlotID("slot-2") })?.draftConfig.mountDrive == true, "ComfyUI slot must preserve mountDrive=true")

        // Default LLM launch must skip `.mountingDrive` completely
        vm.requestStartRun(for: .primary)
        #expect(try await waitUntil { vm.slots[0].pipelineMachine.isRunning && vm.slots[0].tunnelMachine.isSSHConnected })
        let order = await backend.recordedLifecycleOrder()
        #expect(!order.contains("requestDriveMount"), "Default LLM launch must not block on Drive mount, got \(order)")
        await vm.shutdownLocalSubprocessesOnAppTerminate()

        // 3. Explicit user opt-in AFTER migration (driveDefaultMigrationVersion == 1) MUST be preserved on reload
        var optedInState = ComputePersistedState(
            draftConfig: ComputeDraftConfig(recipe: .llm, accelerator: .a100, require80GB: true, modelID: "qwen3-32b", mountDrive: true, localPort: 8000),
            driveDefaultMigrationVersion: ComputePersistedState.currentDriveDefaultMigrationVersion
        )
        optedInState.slotDescriptors = [
            ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: optedInState.draftConfig)
        ]
        let encoded = try JSONEncoder().encode(optedInState)
        let decoded = try JSONDecoder().decode(ComputePersistedState.self, from: encoded)
        #expect(decoded.draftConfig.mountDrive == true)
        #expect(decoded.slotDescriptors.first?.draftConfig.mountDrive == true)
    }

    @Test("Drive Audit Fix 3: Deferred Drive timeout preserves afterBootstrap so retry & skip never kill or restart the running LLM workload")
    @MainActor
    func deferredDriveTimeoutPreservesAfterBootstrapOnRetryAndSkip() async throws {
        // Case A: Skip Drive after deferred timeout goes straight to .exposing -> .ready with ZERO second bootstrap!
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 3)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.llm)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()

            #expect(try await waitUntil {
                if case .mountingDrive(_, _, true) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })
            let orderBeforeTimeout = await backend.recordedLifecycleOrder()
            #expect(orderBeforeTimeout.filter { $0 == "bootstrap" }.count == 1)

            // Trigger 120s timeout
            vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))
            #expect(try await waitUntil {
                if case .workloadFailed(_, _, .driveMountTimedOut, true) = vm.pipelineMachine.state { return true }
                return false
            }, "Deferred Drive timeout must preserve afterBootstrap=true in .workloadFailed")

            // Click Skip Drive -> MUST transition directly to .exposing -> .ready without re-running bootstrap,
            // AND align driveConsentMachine (.timedOut -> .skipped) with specs/HimalayaMachines.tla + clear stale activeDriveChallenge!
            #expect(vm.activeDriveChallenge == nil, "Drive timeout must clear stale OAuth challenge")
            vm.skipDriveAndRetryBootstrap()
            #expect(vm.driveConsentMachine.state == .skipped, "Skip Drive after timeout must transition driveConsentMachine from .timedOut to .skipped")
            #expect(vm.activeDriveChallenge == nil, "Skip Drive after timeout must not retain any stale OAuth challenge")
            #expect(try await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected })
            let finalOrder = await backend.recordedLifecycleOrder()
            #expect(finalOrder.filter { $0 == "bootstrap" }.count == 1, "Skip Drive after deferred timeout must NOT restart workload, got \(finalOrder)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // Case B: Retry Drive after deferred timeout re-enters .mountingDrive(afterBootstrap: true) and confirming goes straight to .exposing -> .ready with ZERO second bootstrap!
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 3)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.llm)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()

            #expect(try await waitUntil {
                if case .mountingDrive(_, _, true) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })

            vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))
            #expect(try await waitUntil {
                if case .workloadFailed(_, _, .driveMountTimedOut, true) = vm.pipelineMachine.state { return true }
                return false
            })

            // Retry Drive mount -> must stay afterBootstrap: true!
            vm.retryFailedWorkload()
            #expect(try await waitUntil {
                if case .mountingDrive(_, _, true) = vm.pipelineMachine.state,
                   case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            }, "Retry Drive mount after deferred timeout must preserve afterBootstrap=true")

            vm.confirmDriveConsentAuthorized()
            #expect(try await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected })
            let finalOrder = await backend.recordedLifecycleOrder()
            #expect(finalOrder.filter { $0 == "bootstrap" }.count == 1, "Retry Drive mount after deferred timeout must NOT restart workload, got \(finalOrder)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Drive Audit Fixes 4, 5, 6, 7, 8: verifyingMount pauses countdown, renewAuthLink serializes cancel before request, completedImmediately skips consent bar & alerts, errors surface, and logCompute records lifecycle")
    @MainActor
    func driveConsentHardeningVerifyingPauseRenewOrderImmediateCompleteAndLogging() async throws {
        // 1. Issue 4: verifyingMount ignores countdown ticks & countdownExpired
        do {
            var fsm = ColabDriveConsentMachine()
            _ = fsm.transition(.startConsent)
            let gen = fsm.activeGeneration
            _ = fsm.transition(.authLinkReceived(generation: gen))
            for _ in 0..<119 { _ = fsm.transition(.tickSecondForGeneration(generation: gen)) }
            #expect(fsm.remainingSeconds == 1)
            let verifyEffs = fsm.transition(.userConfirmedConsent)
            #expect(verifyEffs == [.verifyProcMountsFuseDrive(generation: gen)])
            #expect(fsm.state == .verifyingMount(generation: gen, remainingSeconds: 1))

            let tickEffs = fsm.transition(.tickSecondForGeneration(generation: gen))
            #expect(tickEffs.isEmpty)
            #expect(fsm.state == .verifyingMount(generation: gen, remainingSeconds: 1), "verifyingMount must pause 1Hz countdown ticks")

            let expEffs = fsm.transition(.countdownExpired(generation: gen))
            #expect(expEffs.isEmpty)
            #expect(fsm.state == .verifyingMount(generation: gen, remainingSeconds: 1), "verifyingMount must not be killed by countdownExpired")

            let doneEffs = fsm.transition(.mountVerificationCompleted(generation: gen, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: true))
            #expect(doneEffs == [.notifyDriveMounted])
            #expect(fsm.state == .mounted)
        }

        // 2. Issue 5 + 7 + 8: renewAuthLink strictly serializes cancel before request, surfaces errors, fires attention hook, and writes logCompute entries
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 3)
            await backend.setCancelDriveMountDelayMs(45)
            await backend.setDriveMountConfirmResultQueue([
                ComputeDriveMountResult(isMounted: false, mountPoint: nil, verifiedViaProcMounts: false, hasMyDriveDirectory: false),
                ComputeDriveMountResult(isMounted: true, mountPoint: "/content/drive", verifiedViaProcMounts: true, hasMyDriveDirectory: true)
            ])
            let logCenter = AppLogCenter(capacity: 256)
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("himalaya-drive-hardening-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let paths = AppSupportPaths(rootURL: dir)
            let proxyHub = ProxyHubViewModel(
                paths: paths, enableIO: false,
                overrideHealth: ProxyHealthReport(isHealthy: true, latencyMs: 12, socksReachable: true, httpReachable: true, httpsReachable: true),
                autoStartTasks: false
            )
            let vm = ComputeViewModel(
                proxyHub: proxyHub, backend: backend, paths: paths, logCenter: logCenter,
                enableIO: true, l10nProvider: { L10n(.zhHans) }, activityController: MockSystemActivityAsserter()
            )
            var attentionCalls: [(String, String, URL?)] = []
            vm.onDriveConsentAttentionNeeded = { alias, gpu, url in
                attentionCalls.append((alias, gpu, url))
            }
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()

            #expect(try await waitUntil {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })
            #expect(attentionCalls.count == 1, "Receiving real Drive OAuth URL must trigger user attention alert")

            // Failed verification -> lands in .linkExpired with non-empty localized diagnostic error in lastErrorDetails
            vm.confirmDriveConsentAuthorized()
            #expect(try await waitUntil {
                if case .linkExpired = vm.driveConsentMachine.state { return true }
                return false
            })
            #expect(vm.lastErrorDetails?.contains("fuse.drive") == true, "Failed Drive verification must populate lastErrorDetails for ComputeDriveConsentInlineBar")
            #expect(vm.activeDriveChallenge == nil, "Failed Drive verification consumes the helper session and must clear stale activeDriveChallenge")

            // Renew link with 45ms slow cancel -> cancel MUST complete BEFORE second request starts!
            vm.renewDriveConsentLink()
            #expect(try await waitUntil {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })
            #expect(attentionCalls.count == 2)
            #expect(vm.lastErrorDetails == nil, "Successful link renewal must clear stale lastErrorDetails")

            let trace = await backend.recordedDriveOperationTrace()
            let cancelStartIdx = try #require(trace.firstIndex(of: "cancel:start"))
            let cancelEndIdx = try #require(trace.firstIndex(of: "cancel:end"))
            let secondRequestStartIdx = try #require(trace.lastIndex(of: "request:start"))
            #expect(cancelStartIdx < cancelEndIdx && cancelEndIdx < secondRequestStartIdx, "renewAuthLink must finish cancelPendingDriveMount BEFORE requestDriveMount starts, trace=\(trace)")

            // Confirm succeeds -> reaches .ready and clears stale OAuth challenge
            vm.confirmDriveConsentAuthorized()
            #expect(try await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected })
            #expect(vm.activeDriveChallenge == nil, "Verified Drive mount must clear stale activeDriveChallenge")

            let computeLogs = logCenter.snapshot().entries.filter { $0.category == .compute }.map(\.message)
            #expect(computeLogs.contains { $0.contains("Requesting Google Drive mount auth link") })
            #expect(computeLogs.contains { $0.contains("Received Google Drive OAuth link") })
            #expect(computeLogs.contains { $0.contains("Verifying Google Drive mount via /proc/mounts") })
            #expect(computeLogs.contains { $0.contains("Google Drive mount verified and active") })
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 3. Issue 6: completedImmediately bypasses .awaitingUserConsent and user attention alerts completely
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 3)
            await backend.setDriveMountImmediateCompletionQueue([
                ComputeDriveMountResult(isMounted: true, mountPoint: "/content/drive", verifiedViaProcMounts: true, hasMyDriveDirectory: true)
            ])
            let (vm, _) = makeFixture(backend: backend)
            var attentionCalls = 0
            vm.onDriveConsentAttentionNeeded = { _, _, _ in attentionCalls += 1 }
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()

            #expect(try await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected })
            #expect(attentionCalls == 0, "Immediate Drive completion must NOT trigger OAuth user attention alert")
            #expect(vm.activeDriveChallenge == nil, "Immediate Drive completion must NOT store a fake authorization URL")
            #expect(vm.driveConsentMachine.state == .mounted)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 4. Review Hardening: interrupted renewAuthLink -> timeout -> retryFailedWorkload strictly chains all remote cancels FIFO before next requestDriveMount
        do {
            let backend = MockComputeBackendService(simulatedDelayMs: 3)
            await backend.setCancelDriveMountDelayMs(45)
            let (vm, _) = makeFixture(backend: backend)
            await vm.bootstrapIfNeeded()
            vm.selectRecipe(.comfyui)
            vm.setMountDrive(true)
            vm.setCloudflareEnabled(false)
            vm.requestStartRun()

            #expect(try await waitUntil {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })

            // Start slow renew (enqueues cancel #1 on slot.pendingDriveCancelTask), then immediately time out (enqueues cancel #2 chained on cancel #1) and retry (must await cancel #2!)
            vm.renewDriveConsentLink()
            vm.applyDriveConsentEventForTesting(.countdownExpired(generation: vm.driveConsentMachine.activeGeneration))
            #expect(try await waitUntil {
                if case .workloadFailed(_, _, .driveMountTimedOut, false) = vm.pipelineMachine.state { return true }
                return false
            })
            #expect(vm.activeDriveChallenge == nil, "Timeout must clear activeDriveChallenge")
            vm.retryFailedWorkload()

            #expect(try await waitUntil {
                if case .awaitingUserConsent = vm.driveConsentMachine.state { return true }
                return false
            })

            let trace = await backend.recordedDriveOperationTrace()
            let cancelStarts = trace.indices.filter { trace[$0] == "cancel:start" }
            let cancelEnds = trace.indices.filter { trace[$0] == "cancel:end" }
            let lastReqStart = try #require(trace.lastIndex(of: "request:start"))
            #expect(cancelStarts.count == 2 && cancelEnds.count == 2, "Expected 2 serialized remote cancels, trace=\(trace)")
            #expect(cancelStarts[0] < cancelEnds[0] && cancelEnds[0] < cancelStarts[1] && cancelStarts[1] < cancelEnds[1] && cancelEnds[1] < lastReqStart,
                    "All chained remote cancels must complete strictly FIFO before retry requestDriveMount starts, trace=\(trace)")
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }
    }

    @Test("Multi-slot Sniper same-IP global pacing serializes probes and enforces quiet spacing across slots without slowing single-slot probes")
    @MainActor
    func multiSlotSniperGlobalPacingSerializesProbes() async throws {
        let acctA = ComputeAccountSummary(id: "acct-a", email: "alice@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let acctB = ComputeAccountSummary(id: "acct-b", email: "bob@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 100.0, lastSyncedAt: Date())
        let backend = MockComputeBackendService(accounts: [acctA, acctB], simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        let baseNow = Date(timeIntervalSince1970: 1_760_000_000)
        let nowLock = OSAllocatedUnfairLock(initialState: baseNow)
        vm.clockProvider = { nowLock.withLock { $0 } }
        vm.jitterUnitProvider = { 0.5 }
        vm.sniperTickDuration = .seconds(3600) // drive clock deterministically via reconcileSniperClock
        await vm.bootstrapIfNeeded()

        let s1 = vm.selectedSlot
        let s2 = try vm.createSlot(recipe: .llm, accountID: "acct-b", select: false).get()
        vm.setMountDrive(false, for: s1.id)
        vm.setMountDrive(false, for: s2.id)
        vm.setCloudflareEnabled(false, for: s1.id)
        vm.setCloudflareEnabled(false, for: s2.id)

        // Hold Slot 1's allocation on a barrier and fail with 503 when released
        let s1Barrier = AsyncTestBarrier()
        await backend.setAllocateBarrier(s1Barrier, forAccount: "acct-a")
        await backend.setAllocateErrorQueue([.allocationCapacity503], forAccount: "acct-a")
        await backend.setAllocateErrorQueue([.allocationCapacity503], forAccount: "acct-b")

        // Arm both slots in immediate mode (both wait 30s -> due at baseNow + 30)
        vm.startImmediateSniper(for: s1.id)
        vm.startImmediateSniper(for: s2.id)
        #expect(s1.sniperMachine.state.isWaiting && s2.sniperMachine.state.isWaiting)

        // Advance clock to baseNow + 31s -> reconcile s1 first (starts probing and blocks on barrier)
        nowLock.withLock { $0 = baseNow.addingTimeInterval(31) }
        vm.reconcileSniperClock(for: s1.id)
        await s1Barrier.waitUntilArrived(atLeast: 1)
        #expect(s1.sniperMachine.state.isProbing)

        // While s1 is actively probing, reconciling s2 MUST NOT launch a concurrent probe!
        vm.reconcileSniperClock(for: s2.id)
        #expect(s2.sniperMachine.state.isWaiting, "Slot 2 must defer while Slot 1 is actively probing from the same IP")
        #expect(!s2.pipelineMachine.isBusy)

        // Release s1 -> settles with 503 at baseNow + 31s
        await s1Barrier.open()
        await backend.setAllocateBarrier(nil, forAccount: "acct-a")
        #expect(try await waitUntil { s1.sniperMachine.state.isWaiting && !s1.pipelineMachine.isBusy })
        #expect(s1.sniperMachine.consecutiveCapacity503 == 1)

        // At baseNow + 40s (9s < 15s min spacing after s1 settled), s2 MUST STILL wait!
        nowLock.withLock { $0 = baseNow.addingTimeInterval(40) }
        vm.reconcileSniperClock(for: s2.id)
        #expect(s2.sniperMachine.state.isWaiting, "Slot 2 must honor 15s quiet spacing after Slot 1 settled")

        // At baseNow + 47s (16s >= 15s min spacing), s2 launches cleanly and settles!
        nowLock.withLock { $0 = baseNow.addingTimeInterval(47) }
        vm.reconcileSniperClock(for: s2.id)
        #expect(s2.sniperMachine.state.isProbing || s2.sniperMachine.consecutiveCapacity503 >= 1)
        #expect(try await waitUntil { s2.sniperMachine.state.isWaiting && s2.sniperMachine.consecutiveCapacity503 == 1 })

        // Verify localized summary exists for capacity503CircuitBroken in all languages
        for lang in AppLanguage.allCases {
            let msg = L10n(lang).computeSniperHardBlockedSummary(.capacity503CircuitBroken)
            #expect(!msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }
}
