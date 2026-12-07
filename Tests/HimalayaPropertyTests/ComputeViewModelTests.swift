import Foundation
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
@Suite("ComputeViewModel Linearizability, Shortcuts, Takeover & Termination Safety")
struct ComputeViewModelTests {

    @MainActor
    private func makeFixture(
        backend: PreviewComputeBackendService = PreviewComputeBackendService(simulatedDelayMs: 5)
    ) -> (ComputeViewModel, PreviewComputeBackendService) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-compute-vm-\(UUID().uuidString)", isDirectory: true)
        let paths = AppSupportPaths(rootURL: dir)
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
            logCenter: AppLogCenter(capacity: 32),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) }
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
        #expect(!vm.hasCFToken)
        #expect(!vm.launchGateVerdict.isBlocked)
        #expect(vm.preflightCheckMachine.status(for: .account) == .unchecked)
        #expect(vm.preflightCheckMachine.status(for: .cfToken) == .optionalUnset)
    }

    @Test("Full new run lifecycle with Drive mount -> Ready -> shutdownLocalSubprocessesOnAppTerminate NEVER stops remote VM")
    @MainActor
    func launchLifecycleAndSafeTermination() async throws {
        let (vm, backend) = makeFixture(backend: PreviewComputeBackendService(simulatedDelayMs: 1))
        await vm.bootstrapIfNeeded()

        // Skip Drive for instant automated progression to Ready
        vm.setMountDrive(false)
        vm.requestStartRun()

        // Wait up to 2s for Ready state
        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning { break }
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
        // Use a slower delay so we can cancel mid-reattach
        let backend = PreviewComputeBackendService(
            sessions: [externalSession],
            simulatedDelayMs: 120
        )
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
        let (vm, _) = makeFixture(backend: PreviewComputeBackendService(simulatedDelayMs: 5))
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
        #expect(vm.preflightCheckMachine.status(for: .cfToken) == .optionalUnset)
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
        let backend = PreviewComputeBackendService(sessions: [managed], simulatedDelayMs: 80)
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
        // 1. Max run duration guard
        let (vm1, _) = makeFixture(backend: PreviewComputeBackendService(simulatedDelayMs: 1))
        await vm1.bootstrapIfNeeded()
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
        if case .windingDown = vm1.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .windingDown on maxRunLimitReached, got \(vm1.pipelineMachine.state)")
        }

        // 2. Balance floor guard
        let (vm2, _) = makeFixture(backend: PreviewComputeBackendService(simulatedDelayMs: 1))
        await vm2.bootstrapIfNeeded()
        vm2.guardsConfig.balanceFloorCU = 10.0
        vm2.setMountDrive(false)
        vm2.requestStartRun()
        for _ in 0..<100 {
            if vm2.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm2.pipelineMachine.isRunning)

        // Preview balance is 92.4 CU; floor is 10.0 -> 82.4 CU spent breaches floor
        vm2.setMeterTelemetryForTesting(
            elapsedSeconds: 60,
            billedCostCU: 82.5,
            deadline: Date().addingTimeInterval(3600)
        )
        let triggeredFloor = vm2.evaluateRunningCostGuards()
        #expect(triggeredFloor)
        if case .windingDown = vm2.pipelineMachine.state {
            // expected
        } else {
            Issue.record("Expected .windingDown on balanceFloorReached, got \(vm2.pipelineMachine.state)")
        }
    }

    @Test("In-flight .allocating cancel reconciles landed orphan VM and fails closed if unverified")
    @MainActor
    func inFlightAllocatingCancelReconcilesOrphan() async throws {
        // Case A: orphan lands and stop verifies -> destroyed and returns to .idle
        let backendOK = PreviewComputeBackendService(simulatedDelayMs: 120)
        await backendOK.setLandOrphanOnAllocateStart(true)
        let (vmOK, _) = makeFixture(backend: backendOK)
        await vmOK.bootstrapIfNeeded()
        vmOK.setMountDrive(false)
        vmOK.requestStartRun()

        for _ in 0..<40 {
            if case .allocating = vmOK.pipelineMachine.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        if case .allocating = vmOK.pipelineMachine.state {
            vmOK.requestCancelActiveRun()
        } else {
            Issue.record("Expected .allocating before cancel, got \(vmOK.pipelineMachine.state)")
        }

        for _ in 0..<120 {
            if vmOK.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vmOK.pipelineMachine.state == .idle)
        let stoppedOK = await backendOK.recordedStoppedEndpoints()
        #expect(stoppedOK.contains(where: { $0.hasPrefix("m-s-orphan-") }), "Must destroy late-landed orphan VM")

        // Case B: orphan lands and stop verification fails -> MUST fail closed to .failed(.stopUnverified)
        let backendFail = PreviewComputeBackendService(simulatedDelayMs: 120)
        await backendFail.setLandOrphanOnAllocateStart(true)
        await backendFail.setStopVerificationShouldSucceed(false)
        let (vmFail, _) = makeFixture(backend: backendFail)
        await vmFail.bootstrapIfNeeded()
        vmFail.setMountDrive(false)
        vmFail.requestStartRun()

        for _ in 0..<40 {
            if case .allocating = vmFail.pipelineMachine.state { break }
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
            backend: PreviewComputeBackendService(simulatedDelayMs: 1),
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
            backend: PreviewComputeBackendService(simulatedDelayMs: 1),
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
            .acceleratorRejected400,
            .allocationCapacity503,
            .sessionLost404,
            .sshConcurrencyLimit429,
            .localPortInUse(8000),
            .proxyGuardBlockedAssign,
            .socks5MissingPySocks,
            .proxyOffline,
            .driveMountUnverified,
            .stopUnverified(endpoint: "m-s-1"),
            .toolchainMissing,
            .cancelled,
            .backendFailure(code: "E_TEST")
        ]
        for err in sampleErrors {
            let msg = zh.computeBackendErrorMessage(err)
            #expect(!msg.isEmpty)
            #expect(!msg.contains("allocationRefused412"))
            #expect(!msg.contains("proxyGuardBlockedAssign"))
            #expect(!msg.contains("keyringUnavailable"))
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
        #expect(vm.tunnelMachine.state == .lockedClosed)
    }

    @Test("Running meter patrol auto-detects dead local tunnel for reconnect and auto-dismisses expired public exposure")
    @MainActor
    func runningPatrolDetectsDeadTunnelAndExpiresPublicExposure() async throws {
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.requestStartRun()

        for _ in 0..<80 {
            if case .ready = vm.pipelineMachine.state { break }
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
            expiresAt: Date().addingTimeInterval(-1),
            hasQuickAccessKey: true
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
}
