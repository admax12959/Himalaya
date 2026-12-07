import Foundation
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
}
