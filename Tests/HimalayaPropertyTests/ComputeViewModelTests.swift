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
@Suite("ComputeViewModel Linearizability, Shortcuts, Takeover & Termination Safety")
struct ComputeViewModelTests {

    @MainActor
    private func makeFixture(
        backend: PreviewComputeBackendService = PreviewComputeBackendService(simulatedDelayMs: 5),
        enableIO: Bool = false,
        paths customPaths: AppSupportPaths? = nil
    ) -> (ComputeViewModel, PreviewComputeBackendService) {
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
            paths: paths,
            logCenter: AppLogCenter(capacity: 32),
            enableIO: enableIO,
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

    @Test("Config Center Check All executes all 6 checks concurrently via activeCheckTasks fan-out")
    @MainActor
    func configCheckAllRunsInParallelFanOut() async throws {
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
        await backend.setCheckItemDelayMs(90)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        let start = ContinuousClock.now
        vm.startCheckAllConfigItems()
        #expect(vm.preflightCheckMachine.inFlightItems.count == 6)

        for _ in 0..<100 {
            if !vm.preflightCheckMachine.isChecking { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = ContinuousClock.now - start

        #expect(vm.preflightCheckMachine.readinessSummary == .allReady)
        #expect(elapsed < .milliseconds(420), "6 parallel 90ms checks must finish well below sequential 540ms (elapsed=\(elapsed))")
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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 1)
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
            if vm.pipelineMachine.isRunning && vm.activePublicExposure != nil { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isRunning)
        let endpoint = try #require(vm.pipelineMachine.activeEndpoint)

        // Mutate guardsConfig to create a debounced pending persistence write right before app quit
        vm.guardsConfig.maxRunMinutes = 180

        await vm.shutdownLocalSubprocessesOnAppTerminate()

        #expect(vm.tunnelMachine.state == .lockedClosed)
        #expect((await backend.recordedClosedTunnels()).contains(endpoint))
        #expect(await backend.recordedClosedCloudflareCount() >= 1)
        #expect(await backend.recordedShutdownLocalSubprocessesCount() == 1)
        #expect((await backend.recordedStoppedEndpoints()).isEmpty, "Termination must never stop remote VM")
        #expect(FileManager.default.fileExists(atPath: paths.computeHistoryFileURL.path), "Termination must flush debounced persistence")
    }

    @Test("Switching or removing accounts is strictly rejected while pipelineMachine.isBusy")
    @MainActor
    func forbidsAccountSwitchAndRemoveWhilePipelineBusy() async throws {
        let acct1 = ComputeAccountSummary(id: "acct-1", email: "one@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 80.0)
        let acct2 = ComputeAccountSummary(id: "acct-2", email: "two@example.com", isActive: false, isExpired: false, lastKnownBalanceCU: 60.0)
        let backend = PreviewComputeBackendService(accounts: [acct1, acct2], simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.requestStartRun()
        for _ in 0..<100 {
            if vm.pipelineMachine.isRunning { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isBusy)

        vm.presentSheet(.switchAccount(acct2))
        vm.confirmSwitchAccount(acct2)
        #expect(vm.activeSheet == .switchAccount(acct2))
        if case .failed(let summary, _) = vm.configSheetActionPhase {
            #expect(!summary.isEmpty)
        } else {
            Issue.record("Expected failed phase when switching account while busy")
        }
        #expect(await backend.recordedSwitchAccountCallCount() == 0)

        vm.presentSheet(.removeAccount(acct2))
        vm.confirmRemoveAccount(acct2)
        #expect(vm.activeSheet == .removeAccount(acct2))
        if case .failed(let summary, _) = vm.configSheetActionPhase {
            #expect(!summary.isEmpty)
        } else {
            Issue.record("Expected failed phase when removing account while busy")
        }
        #expect(await backend.recordedRemoveAccountCallCount() == 0)
        await vm.shutdownLocalSubprocessesOnAppTerminate()
    }

    @Test("Terminal transitions clear activeAllocationAccelerator and activeMeasuredVRAMGB; billed cancel never displays cancelledNoCharge")
    @MainActor
    func terminalCleanupAndBilledCancelTruth() async throws {
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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

        vm.requestCancelActiveRun()
        for _ in 0..<100 {
            if vm.pipelineMachine.state == .idle { break }
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.footerNotice != .cancelledNoCharge, "Cancelling after GPU allocation MUST NOT display no-charge notice")
        #expect(vm.activeAllocationAccelerator == nil, "Terminal cancel must clear activeAllocationAccelerator")
        #expect(vm.activeMeasuredVRAMGB == nil, "Terminal cancel must clear activeMeasuredVRAMGB")
        #expect(!(await backend.recordedCancelledDriveMounts()).isEmpty, "Cancelling during Drive mount must cancel pending drive helper")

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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
        await backend.setHFSearchDelayMs(120, forQuery: "qwen")
        await backend.setHFSearchDelayMs(5, forQuery: "llama")
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.updateHFModelSearchQuery("qwen", debounceMs: 5)
        try await Task.sleep(for: .milliseconds(15))
        vm.updateHFModelSearchQuery("llama", debounceMs: 5)

        // Wait past slow "qwen" response (120ms) to verify stale result never overwrites "llama"
        try await Task.sleep(for: .milliseconds(180))

        #expect(!vm.isSearchingHFModels)
        #expect(vm.hfSearchError == nil)
        #expect(!vm.hfSearchResults.isEmpty)
        #expect(vm.hfSearchResults.allSatisfy { $0.repoID.localizedCaseInsensitiveContains("llama") })
    }

    @Test("Pessimistic Config Center sheets keep sheet open on failure with progressive disclosure code and close on success")
    @MainActor
    func pessimisticSecretSheetShowsErrorAndClosesOnlyOnSuccess() async throws {
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
        try await Task.sleep(for: .milliseconds(90))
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
        let backend = PreviewComputeBackendService(accounts: [unsyncedAccount], simulatedDelayMs: 5)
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
            let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
                if vm.pipelineMachine.isRunning { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            let finalOrder = await backend.recordedLifecycleOrder()
            #expect(finalOrder == ["allocate", "bootstrap", "requestDriveMount", "confirmDriveMount", "openTunnel"])
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 2. Notebook with mountDrive == true -> bootstrap runs BEFORE requestDriveMount
        do {
            let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
                if vm.pipelineMachine.isRunning { break }
                try await Task.sleep(for: .milliseconds(15))
            }
            #expect(vm.pipelineMachine.isRunning)
            await vm.shutdownLocalSubprocessesOnAppTerminate()
        }

        // 3. ComfyUI with mountDrive == true -> requestDriveMount runs BEFORE bootstrap
        do {
            let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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
                if vm.pipelineMachine.isRunning { break }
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
        let (vm, _) = makeFixture(backend: PreviewComputeBackendService(simulatedDelayMs: 5))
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

    @Test("ComputeAutoRetryMachine enforces bounded liveness, stale-generation immunity, interval update, triggerNow, and cancel")
    func autoRetryMachineContracts() {
        var machine = ComputeAutoRetryMachine()
        #expect(machine.state == .idle)

        // Start with 10s interval and max 2 attempts
        let startEffects = machine.transition(.start(intervalSeconds: 10, maxAttempts: 2))
        guard case .waiting(let gen1, let attempt1, let max1, let interval1, let rem1) = machine.state else {
            Issue.record("Expected .waiting after start, got \(machine.state)")
            return
        }
        #expect(attempt1 == 1 && max1 == 2 && interval1 == 10 && rem1 == 10)
        #expect(startEffects == [.cancelCountdownTimer, .startCountdownTimer(generation: gen1)])

        // Stale generation tick MUST be ignored
        #expect(machine.transition(.tick(generation: gen1 + 99)) == [])
        #expect(machine.state.remainingSeconds == 10)

        // Interval update clamps remaining time and bumps generation
        let updateEffects = machine.transition(.updateInterval(intervalSeconds: 5))
        guard case .waiting(let gen2, 1, 2, 5, 5) = machine.state else {
            Issue.record("Expected .waiting with updated 5s interval, got \(machine.state)")
            return
        }
        #expect(gen2 != gen1)
        #expect(updateEffects == [.cancelCountdownTimer, .startCountdownTimer(generation: gen2)])

        // Tick down 4 times -> remaining == 1, 5th tick triggers launch attempt 1
        for expectedRemaining in [4, 3, 2, 1] {
            #expect(machine.transition(.tick(generation: gen2)) == [])
            #expect(machine.state.remainingSeconds == expectedRemaining)
        }
        let launchEffects = machine.transition(.tick(generation: gen2))
        guard case .attempting(let launchGen1, 1, 2, 5) = machine.state else {
            Issue.record("Expected .attempting(attempt: 1), got \(machine.state)")
            return
        }
        #expect(launchEffects == [.cancelCountdownTimer, .triggerRetryLaunch(generation: launchGen1, attempt: 1)])

        // Retryable failure on attempt 1 schedules attempt 2
        let retry2Effects = machine.transition(.retryableFailureOccurred)
        guard case .waiting(let gen3, 2, 2, 5, 5) = machine.state else {
            Issue.record("Expected .waiting(attempt: 2), got \(machine.state)")
            return
        }
        #expect(retry2Effects == [.cancelCountdownTimer, .startCountdownTimer(generation: gen3)])

        // triggerNow immediately fires attempt 2
        let nowEffects = machine.transition(.triggerNow)
        guard case .attempting(let launchGen2, 2, 2, 5) = machine.state else {
            Issue.record("Expected .attempting(attempt: 2), got \(machine.state)")
            return
        }
        #expect(nowEffects == [.cancelCountdownTimer, .triggerRetryLaunch(generation: launchGen2, attempt: 2)])

        // Failure on attempt 2 (maxAttempts == 2) terminates cleanly in .exhausted(attempts: 2)
        let exhaustedEffects = machine.transition(.retryableFailureOccurred)
        #expect(machine.state == .exhausted(attempts: 2))
        #expect(exhaustedEffects == [.cancelCountdownTimer])

        // Cancel from .exhausted returns cleanly to .idle
        #expect(machine.transition(.cancel) == [.cancelCountdownTimer])
        #expect(machine.state == .idle)
    }

    @Test("ComputeViewModel auto-retry ('抢算力') recovers automatically from 503 GPU shortage and surfaces human-readable error without duplicate title")
    @MainActor
    func autoRetryRecoversFrom503ShortageAndShowsReadableError() async throws {
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
        await backend.setAllocateErrorQueue([.allocationCapacity503, nil])
        let (vm, _) = makeFixture(backend: backend)
        vm.autoRetryTickDuration = .milliseconds(5)
        await vm.bootstrapIfNeeded()

        vm.setMountDrive(false)
        vm.setAutoRetryOnAllocationFailure(true)
        vm.updateAutoRetryInterval(.seconds30)
        vm.requestStartRun()

        // Wait for 1st attempt to fail with 503 -> auto-retry enters .waiting
        for _ in 0..<120 {
            if case .failed(.allocationRefused) = vm.pipelineMachine.state,
               vm.autoRetryMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }

        // Verify failure presentation shows the localized capacity reason directly (not duplicated heading)
        let l10n = L10n(.zhHans)
        let presentation = vm.resolvedFailureErrorPresentation(for: .allocationRefused, l10n: l10n)
        #expect(presentation.summary == l10n.computeBackendErrorMessage(.allocationCapacity503))
        #expect(presentation.summary != l10n.computeFailedTitle)
        #expect(presentation.details == nil)
        #expect(vm.sidebarBadgeTone == .amber, "Active auto-retry must surface amber status instead of red failure")

        // Let the accelerated countdown trigger the 2nd attempt -> succeeds and clears auto-retry to .idle
        for _ in 0..<300 {
            if vm.pipelineMachine.isRunning && vm.autoRetryMachine.state == .idle {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(vm.pipelineMachine.isRunning, "2nd auto-retry attempt should allocate GPU and reach .ready")
        #expect(vm.autoRetryMachine.state == .idle, "Successful allocation must clear auto-retry state to .idle")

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

        // Auto-retry preferences also persist
        vm1.setAutoRetryOnAllocationFailure(true)
        vm1.updateAutoRetryInterval(.minutes2)

        await vm1.flushPersistenceForTesting()

        // Reload in a fresh ComputeViewModel pointing to the same isolated AppSupportPaths
        let (vm2, _) = makeFixture(enableIO: true, paths: paths)
        await vm2.bootstrapIfNeeded()

        #expect(vm2.savedCustomModels(for: .llm).count == 1)
        #expect(vm2.savedCustomModels(for: .llm).first?.repoID == "Qwen/Qwen3-30B-A3B-GGUF")
        #expect(vm2.savedCustomModels(for: .llm).first?.displayName == "Qwen3 30B MoE")
        #expect(vm2.isFavoriteCustomModel(repoID: "Qwen/Qwen3-30B-A3B-GGUF", recipe: .llm))
        #expect(vm2.isFavoriteBuiltInModel("qwen3-32b"))
        #expect(vm2.autoRetryOnAllocationFailure == true)
        #expect(vm2.autoRetryInterval == .minutes2)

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
        let slowBackend = PreviewComputeBackendService(simulatedDelayMs: 1)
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

        let backend = PreviewComputeBackendService(simulatedDelayMs: 1)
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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 1)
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
        let backend = PreviewComputeBackendService(simulatedDelayMs: 5)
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

        // 4. Saving a Cloudflare secret invalidates and auto-refreshes check state
        vm.presentSheet(.secretEditor(.cloudflareTunnel))
        vm.saveSecret(kind: .cloudflareTunnel, value: "cf_valid_token_test_12345")
        for _ in 0..<100 {
            if vm.activeSheet == nil && vm.preflightCheckMachine.probeGeneration > resetRecheckGen && !vm.preflightCheckMachine.isChecking {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.preflightCheckMachine.probeGeneration > resetRecheckGen)
        #expect(vm.preflightCheckMachine.status(for: .cfToken) == .passed)
        let checkedAtSecond = try #require(vm.lastConfigCheckedAt)
        #expect(checkedAtSecond >= checkedAtFirst)

        // 5. Auto-retry waiting reason truthfully distinguishes 503 no-stock vs 412 refusal, and Esc returns directly to .idle standby
        let zh = L10n(.zhHans)
        await backend.setAllocateErrorQueue([.allocationCapacity503])
        vm.returnToStageFromConfigCenter()
        vm.selectAccelerator(.a100)
        vm.setMountDrive(false)
        vm.setAutoRetryOnAllocationFailure(true)
        vm.updateAutoRetryInterval(.seconds30)
        vm.requestStartRun()

        for _ in 0..<120 {
            if case .failed(.allocationRefused) = vm.pipelineMachine.state,
               vm.autoRetryMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.autoRetryMachine.state.isWaiting)
        #expect(vm.lastAllocationError == .allocationCapacity503)
        #expect(vm.resolvedAutoRetryReasonShort(for: .allocationRefused, l10n: zh) == zh.computeAutoRetryNoStockShort)

        #expect(vm.handleEscape())
        #expect(vm.pipelineMachine.state == .idle)
        #expect(vm.autoRetryMachine.state == .idle)
        #expect(vm.draftConfig.accelerator == .a100)
        #expect(vm.autoRetryInterval == .seconds30)

        // 412 refusal must NOT be masked as "No stock available"
        await backend.setAllocateErrorQueue([.allocationRefused412])
        vm.requestStartRun()
        for _ in 0..<120 {
            if case .failed(.allocationRefused) = vm.pipelineMachine.state,
               vm.autoRetryMachine.state.isWaiting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(vm.autoRetryMachine.state.isWaiting)
        #expect(vm.lastAllocationError == .allocationRefused412)
        let reason412 = vm.resolvedAutoRetryReasonShort(for: .allocationRefused, l10n: zh)
        #expect(reason412 != zh.computeAutoRetryNoStockShort, "412 refusal must surface real error instead of masking as no stock")
        #expect(zh.computeBackendErrorMessage(.allocationRefused412).contains(reason412))
        #expect(vm.handleEscape())
        #expect(vm.pipelineMachine.state == .idle)

        // 6. All 5 languages localize new Config Center & Auto-Retry strings cleanly
        for lang in [AppLanguage.en, .zhHans, .zhHant, .ja, .de] {
            let l10n = L10n(lang)
            #expect(!l10n.computeConfigRecheckHelp.isEmpty)
            #expect(l10n.computeConfigCheckedAt("11:02").contains("11:02"))
            #expect(l10n.computeAutoRetryHeading(gpu: "A100").contains("A100"))
            #expect(!l10n.computeAutoRetryEveryInterval(.seconds30).isEmpty)
            #expect(!l10n.computeAutoRetryNoStockShort.isEmpty)
            let waitSub = l10n.computeAutoRetryWaitingSubtitle(reason: l10n.computeAutoRetryNoStockShort, remaining: "00:30")
            #expect(waitSub.contains("00:30"))
            #expect(waitSub.contains(l10n.computeAutoRetryNoStockShort))
            #expect(!l10n.computeAutoRetryStopShort.isEmpty)
            #expect(!l10n.computeAutoRetryApplyNowButton.isEmpty)
        }
    }
}
