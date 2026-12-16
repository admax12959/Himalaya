import Foundation
import Testing
import HimalayaCore
import HimalayaInfra
@testable import HimalayaFeatures

/// End-to-end ViewModel & Core regression suite for:
/// - Bug 1: Hot-swap & deploy telemetry refresh (`bootstrapWorkload -> RemoteWorkloadSnapshot?`) + stale field clearing
/// - Bug 2: Pi / OpenCode context window propagation on BOTH SSH & Cloudflare (256K & downward-clamped <64K)
/// - Bug 3: Explicit `ComputeContextLengthOption`, VRAM estimator scaling, same-model context hot-swap,
///          `.workloadFailed` context adjustment + retry, and `attemptLeaseRecovery` preservation
/// - Bug 4: `trycloudflare` CF-1 (remoteServingPort hot-swap), CF-3 (notifyAllChannelsRecovering, retryAllChannels,
///          dead-CF patrol reconciliation, reattach port mismatch), and CF-4 (orphan CF cleanup vs shuttle preservation)
@Suite("Compute Context Length, Hot-Swap Telemetry & TryCloudflare Regressions", .serialized)
struct ComputeContextAndCloudflareRegressionTests {

    private actor SpyCodingAgentManager: CodingAgentBindingManaging {
        private(set) var importedDescriptors: [CodingAgentEndpointDescriptor] = []
        private var installed: [CodingAgentKind: String] = [
            .pi: "/usr/local/bin/pi",
            .opencode: "/usr/local/bin/opencode"
        ]

        func detectInstalledAgents() async -> [CodingAgentKind: String] { installed }

        func currentStatuses(activeEndpointID: String?) async -> [CodingAgentKind: CodingAgentBindingState] {
            var out: [CodingAgentKind: CodingAgentBindingState] = [:]
            for (agent, path) in installed {
                out[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: true,
                    executablePath: path,
                    phase: activeEndpointID == nil ? .readyToImport : .imported,
                    activeEndpointID: activeEndpointID,
                    modelAlias: importedDescriptors.last?.modelAlias
                )
            }
            return out
        }

        func importBindings(
            agents: Set<CodingAgentKind>,
            descriptor: CodingAgentEndpointDescriptor
        ) async -> [CodingAgentKind: CodingAgentBindingState] {
            importedDescriptors.append(descriptor)
            var out: [CodingAgentKind: CodingAgentBindingState] = [:]
            for (agent, path) in installed {
                out[agent] = CodingAgentBindingState(
                    agent: agent,
                    isInstalled: true,
                    executablePath: path,
                    phase: agents.contains(agent) ? .imported : .readyToImport,
                    activeEndpointID: descriptor.endpointID,
                    modelAlias: descriptor.modelAlias
                )
            }
            return out
        }

        func cleanupBindings(agents: Set<CodingAgentKind>?) async -> [CodingAgentKind: CodingAgentBindingState] {
            await currentStatuses(activeEndpointID: nil)
        }

        func recordedDescriptors() -> [CodingAgentEndpointDescriptor] {
            importedDescriptors
        }
    }

    @MainActor
    private final class NoOpActivityAsserter: SystemActivityAsserting {
        func updateActivity(mode: SystemActivityAssertionMode, reason: String) {}
    }

    @MainActor
    private func makeFixture(
        backend: MockComputeBackendService = MockComputeBackendService(simulatedDelayMs: 1),
        codingAgentManager: any CodingAgentBindingManaging = PreviewCodingAgentBindingManager()
    ) -> (ComputeViewModel, MockComputeBackendService) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-ctx-cf-\(UUID().uuidString)", isDirectory: true)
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
            codingAgentManager: codingAgentManager,
            paths: paths,
            logCenter: AppLogCenter(capacity: 64),
            enableIO: false,
            l10nProvider: { L10n(.zhHans) },
            activityController: NoOpActivityAsserter()
        )
        return (vm, backend)
    }

    @MainActor
    private func waitUntil(
        timeoutMs: Int = 3_000,
        _ predicate: @MainActor () -> Bool
    ) async -> Bool {
        let steps = max(1, timeoutMs / 15)
        for _ in 0..<steps {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return predicate()
    }

    // MARK: - Bug 1: Hot-Swap & Deploy Telemetry Refresh + Stale Field Clearing + Synchronous Coding Agent Rebind

    @Test("Bug 1: hot-swap applies returned RemoteWorkloadSnapshot before .swapSucceeded, clears stale tok/s & mmproj, and writes 256K on first Pi/OpenCode rebind")
    @MainActor
    func hotSwapTelemetryUpdatesImmediatelyAndClearsStaleFields() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let spyAgents = SpyCodingAgentManager()
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: spyAgents)
        await vm.bootstrapIfNeeded()

        vm.agentPreferences.enabledAgents = [.pi, .opencode]
        vm.agentPreferences.autoImportOnReady = true
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectContextLength(.k64)

        let initialSnap = RemoteWorkloadSnapshot(
            epoch: 1,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "Qwen/Qwen3-32B-GGUF",
                quant: "Q8_0",
                alias: "himalaya-qwen3-32b",
                pid: 1001,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 65_536
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "qwen3-32b",
            displayName: "Qwen3-32B",
            quantPref: "Q8_0",
            measuredTokPerSec: 332.4,
            actualContextWindow: 65_536,
            mmprojFile: "mmproj-BF16.gguf"
        )
        let swappedSnap = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "Qwen/Qwen3-32B-GGUF",
                quant: "Q8_0",
                alias: "himalaya-qwen3-32b",
                pid: 2002,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 262_144
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "qwen3-32b",
            displayName: "Qwen3-32B",
            quantPref: "Q8_0",
            measuredTokPerSec: nil,
            actualContextWindow: 262_144,
            mmprojFile: nil
        )
        await backend.setBootstrapSnapshotQueue([initialSnap, swappedSnap])
        await backend.setSimulatedAllocationVRAMGB(96.0, for: .g4)
        vm.selectAccelerator(.g4)

        vm.requestStartRun()
        let becameReady = await waitUntil {
            vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected && vm.activeActualContextWindow == 65_536
        }
        #expect(becameReady)
        #expect(vm.activeMeasuredTokPerSec == 332.4)
        #expect(vm.activeMMProjFile == "mmproj-BF16.gguf")

        let initialRebindDone = await waitUntil {
            vm.selectedSlot.lastPublishedCodingAgentDescriptor?.contextWindow == 65_536
        }
        #expect(initialRebindDone)
        let beforeSwapDescriptors = await spyAgents.recordedDescriptors()
        #expect(beforeSwapDescriptors.last?.contextWindow == 65_536)

        // Same model + same quant, ONLY context length changes from 64K -> 256K!
        let target256K = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: vm.effectiveExecutionConfig.modelID,
            customModelRepoID: vm.effectiveExecutionConfig.customModelRepoID,
            quantization: vm.effectiveExecutionConfig.quantization,
            contextLength: .k256,
            displayName: "Qwen3-32B"
        )
        #expect(!target256K.matches(vm.effectiveExecutionConfig))
        let verdict = vm.evaluateModelSwap(target256K)
        #expect(verdict.isAllowed, "Same-model 64K -> 256K swap must be allowed on 96GB G4, got \(verdict)")

        let started = vm.startModelHotSwap(target: target256K)
        #expect(started)

        let swapFinished = await waitUntil {
            !vm.modelSwapMachine.isBusy && vm.activeActualContextWindow == 262_144
        }
        #expect(swapFinished)
        #expect(vm.effectiveExecutionConfig.contextLength == .k256)
        #expect(vm.activeActualContextWindow == 262_144)
        #expect(vm.activeMeasuredTokPerSec == nil, "Stale tok/s from prior model must be cleared on fresh ready snapshot")
        #expect(vm.activeMMProjFile == nil, "Stale mmproj from prior VLM must be cleared on text-only ready snapshot")

        let rebind256Done = await waitUntil {
            vm.selectedSlot.lastPublishedCodingAgentDescriptor?.contextWindow == 262_144
        }
        #expect(rebind256Done)
        let afterSwapDescriptors = await spyAgents.recordedDescriptors()
        let swapWrites = afterSwapDescriptors.dropFirst(beforeSwapDescriptors.count)
        #expect(!swapWrites.isEmpty, "Hot-swap must trigger coding agent rebind")
        #expect(swapWrites.first?.contextWindow == 262_144, "First rebind write after hot-swap must already carry 262144, never stale 65536")
    }

    // MARK: - Bug 2: Pi / OpenCode Context Window on Both SSH & Cloudflare (256K & <64K Downward Clamp)

    @Test("Bug 2: CodingAgentEndpointDescriptor and CodingAgentConfigManager honor actualContextWindow (256K & 40K) on both SSH and Cloudflare")
    @MainActor
    func codingAgentDescriptorHonorsActualContextOnSSHAndCloudflare() async throws {
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.accelerator = .g4
        cfg.contextLength = .auto

        // 1. Direct descriptor unit checks: actualContextWindow > extraLlamaArgs > contextLength > GPU auto
        let d256 = CodingAgentEndpointDescriptor.make(
            endpointID: "ep-1",
            localPort: 8000,
            config: cfg,
            modelSpec: ComputeModelCatalog.model(id: cfg.modelID),
            measuredVRAMGB: 96.0,
            actualContextWindow: 262_144
        )
        #expect(d256.contextWindow == 262_144)
        #expect(d256.maxTokens == 32_768)

        let d40 = CodingAgentEndpointDescriptor.make(
            endpointID: "ep-1",
            localPort: 8000,
            config: cfg,
            modelSpec: ComputeModelCatalog.model(id: cfg.modelID),
            measuredVRAMGB: 96.0,
            actualContextWindow: 40_960
        )
        #expect(d40.contextWindow == 40_960)
        #expect(d40.maxTokens == 10_240)

        var cfgWithExtra = cfg
        cfgWithExtra.extraLlamaArgs = "--temp 0.7 -c 262144"
        let dFromExtra = CodingAgentEndpointDescriptor.make(
            endpointID: "ep-1",
            localPort: 8000,
            config: cfgWithExtra,
            modelSpec: nil,
            measuredVRAMGB: 96.0
        )
        #expect(dFromExtra.contextWindow == 262_144)

        var cfgWithSelector = cfg
        cfgWithSelector.contextLength = .k128
        let dFromSelector = CodingAgentEndpointDescriptor.make(
            endpointID: "ep-1",
            localPort: 8000,
            config: cfgWithSelector,
            modelSpec: nil,
            measuredVRAMGB: 96.0
        )
        #expect(dFromSelector.contextWindow == 131_072)

        // 2. Live ComputeViewModel on SSH-only AND Cloudflare-only (SSH failed)
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-agent-home-\(UUID().uuidString)", isDirectory: true)
        let tempBin = tempHome.appendingPathComponent("bin", isDirectory: true)
        let tempAppSupport = tempHome.appendingPathComponent("app-support", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempAppSupport, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        for exe in ["pi", "opencode"] {
            let exeURL = tempBin.appendingPathComponent(exe)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exeURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
        }

        let configManager = CodingAgentConfigManager(
            appSupportPaths: AppSupportPaths(rootURL: tempAppSupport),
            homeDirectoryURL: tempHome,
            cliSearchPaths: [tempBin.path],
            logCenter: nil
        )
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: configManager)
        await vm.bootstrapIfNeeded()
        vm.agentPreferences.enabledAgents = [.pi, .opencode]
        vm.agentPreferences.autoImportOnReady = true
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.selectContextLength(.k256)
        await backend.setSSHTunnelErrorQueue([.sshTunnelFailed(exitCode: 255, detail: "ssh_blocked")])
        await backend.setShouldFailTunnelOpen(true)
        await backend.setCloudflarePublicURLQueue([URL(string: "https://ctx256-cf-test.trycloudflare.com")!])
        await backend.setBootstrapSnapshotQueue([
            RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "ready",
                stage: "healthChecking",
                progress: 1.0,
                measuredVRAMGB: 96.0,
                isProcessAlive: true,
                isHealthy: true,
                actualContextWindow: 262_144
            )
        ])

        vm.requestStartRun()
        let cfReady = await waitUntil {
            vm.pipelineMachine.isRunning && vm.tunnelMachine.isCloudflareActive && !vm.tunnelMachine.isSSHConnected
        }
        #expect(cfReady)
        let cfDesc = try #require(vm.activeCodingAgentDescriptor)
        #expect(cfDesc.baseURLRoot == "https://ctx256-cf-test.trycloudflare.com")
        #expect(cfDesc.contextWindow == 262_144, "Cloudflare descriptor must NOT hardcode 64K")

        // Verify Pi (models.json) and OpenCode (opencode.json) actually persisted 262144 on disk
        let importDone = await waitUntil {
            vm.selectedSlot.lastPublishedCodingAgentDescriptor == cfDesc
        }
        #expect(importDone)

        let piModelsURL = tempHome.appendingPathComponent(".pi/agent/models.json")
        let piJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: piModelsURL)) as? [String: Any])
        let piProviders = try #require(piJSON["providers"] as? [String: Any])
        let piProvider = try #require(piProviders[CodingAgentEndpointDescriptor.providerID] as? [String: Any])
        let piModels = try #require(piProvider["models"] as? [[String: Any]])
        #expect(piModels.first?["contextWindow"] as? Int == 262_144)

        let ocURL = tempHome.appendingPathComponent(".config/opencode/opencode.json")
        let ocJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: ocURL)) as? [String: Any])
        let ocProviders = try #require(ocJSON["provider"] as? [String: Any])
        let ocProvider = try #require(ocProviders[CodingAgentEndpointDescriptor.providerID] as? [String: Any])
        let ocModels = try #require(ocProvider["models"] as? [String: Any])
        let ocModel = try #require(ocModels[cfDesc.modelAlias] as? [String: Any])
        let ocLimit = try #require(ocModel["limit"] as? [String: Any])
        #expect(ocLimit["context"] as? Int == 262_144)
    }

    // MARK: - Bug 3: Codable Compatibility, Sanitizer, VRAM Scaling, .workloadFailed Retry & Lease Recovery

    @Test("Bug 3a: Backward-compatible Codable, sanitizer -c parsing/stripping, VRAM estimator 256K scaling & swap reconcile")
    func contextLengthModelsSanitizerAndVRAMEstimator() throws {
        // 1. Legacy JSON without `contextLength` decodes cleanly to `.auto`
        let legacyDraftJSON = #"{"recipe":"llm","accelerator":"g4","require80GB":false,"modelID":"qwen3-32b","localPort":8000}"#
        let decodedDraft = try JSONDecoder().decode(ComputeDraftConfig.self, from: Data(legacyDraftJSON.utf8))
        #expect(decodedDraft.contextLength == .auto)

        let legacyTargetJSON = #"{"recipe":"llm","modelID":"qwen3-32b","quantization":"Q8_0","displayName":"Qwen3-32B"}"#
        let decodedTarget = try JSONDecoder().decode(ComputeModelSwapTarget.self, from: Data(legacyTargetJSON.utf8))
        #expect(decodedTarget.contextLength == .auto)

        let legacyLeaseJSON = #"{"accountID":"a1","endpoint":"m-s-1","accelerator":"g4","localPort":8000,"recipe":"llm"}"#
        let decodedLease = try JSONDecoder().decode(ActiveRunLease.self, from: Data(legacyLeaseJSON.utf8))
        #expect(decodedLease.contextLength == nil)
        #expect(decodedLease.extraLlamaArgs == nil)

        // 2. Sanitizer -c/--ctx-size extraction must never confuse -ctk/-ctv with -c
        #expect(ColabLlamaArgsSanitizer.extractContextSizeOverride(from: "-ctk q8_0 -ctv q8_0 --temp 0.6") == nil)
        #expect(ColabLlamaArgsSanitizer.extractContextSizeOverride(from: "-c 65536 --ctx-size=262144") == 262_144)
        #expect(ColabLlamaArgsSanitizer.extractContextSizeOverride(from: "--ctx-size 0") == 0)
        #expect(ColabLlamaArgsSanitizer.removingContextSizeFlags(from: "--temp 0.7 -c 65536 --top-p 0.9") == "--temp 0.7 --top-p 0.9")
        #expect(ColabLlamaArgsSanitizer.removingContextSizeFlags(from: "-ctk q8_0 --ctx-size=262144") == "-ctk q8_0")

        // 3. Target applying strips conflicting -c when contextLength changes
        var base = ComputeDraftConfig.defaultConfig(for: .llm)
        base.accelerator = .g4
        base.contextLength = .auto
        base.extraLlamaArgs = "--temp 0.7 -c 65536"
        let swapTo256 = ComputeModelSwapTarget(recipe: .llm, modelID: base.modelID, quantization: base.quantization, contextLength: .k256)
        let applied = swapTo256.applying(to: base)
        #expect(applied.contextLength == .k256)
        #expect(applied.extraLlamaArgs == "--temp 0.7")

        // 4. ComputeVRAMEstimator scales KV cache for 256K (both kvBytesPerToken and built-in kvCacheGB)
        let customSpec = ComputeModelSpec(
            id: "org/27b-gguf",
            recipe: .llm,
            displayName: "27B",
            hfRepoID: "org/27b-gguf",
            weightsGBByQuant: [.q8_0: 28.0, .q4_K_M: 16.0],
            kvCacheGB: nil,
            hasGGUFFiles: true,
            kvBytesPerToken: 65_536.0, // 64 KiB/tok -> 4 GiB @ 64K, 16 GiB @ 256K
            maxContextTokens: 262_144
        )
        var cfgAuto = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgAuto.accelerator = .g4
        cfgAuto.quantization = .q8_0
        cfgAuto.contextLength = .auto
        let estAuto = try #require(ComputeVRAMEstimator.estimate(config: cfgAuto, model: customSpec, actualMeasuredVRAMGB: 96.0).breakdown)
        #expect(estAuto.kvCacheGB == 4.0)

        var cfg256 = cfgAuto
        cfg256.contextLength = .k256
        let est256 = try #require(ComputeVRAMEstimator.estimate(config: cfg256, model: customSpec, actualMeasuredVRAMGB: 96.0).breakdown)
        #expect(est256.kvCacheGB == 16.0)
        #expect(est256.requiredGB > estAuto.requiredGB)

        var cfgExtra256 = cfgAuto
        cfgExtra256.extraLlamaArgs = "-c 262144"
        let estExtra = try #require(ComputeVRAMEstimator.estimate(config: cfgExtra256, model: customSpec, actualMeasuredVRAMGB: 96.0).breakdown)
        #expect(estExtra.kvCacheGB == 16.0)

        // 5. RemoteWorkloadSnapshot.toModelSwapReconcileOutcome distinguishes same-model 64K vs 256K
        var prev64 = ComputeDraftConfig.defaultConfig(for: .llm)
        prev64.contextLength = .k64
        let targetSameModel256 = ComputeModelSwapTarget(recipe: .llm, modelID: prev64.modelID, quantization: prev64.quantization, contextLength: .k256)
        let still64Snap = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "downloading",
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                alias: CodingAgentEndpointDescriptor.makeModelAlias(for: prev64),
                pid: 42,
                port: 8000,
                contextWindow: 65_536
            ),
            isProcessAlive: true,
            isHealthy: true,
            actualContextWindow: 65_536
        )
        #expect(still64Snap.toModelSwapReconcileOutcome(target: targetSameModel256, previousConfig: prev64) == .previousModelLive(rolledBack: false))

        let live256Snap = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                alias: CodingAgentEndpointDescriptor.makeModelAlias(for: prev64),
                pid: 99,
                port: 8000,
                contextWindow: 262_144
            ),
            isProcessAlive: true,
            isHealthy: true,
            actualContextWindow: 262_144
        )
        #expect(live256Snap.toModelSwapReconcileOutcome(target: targetSameModel256, previousConfig: prev64) == .targetLive(targetSameModel256))
    }

    @Test("Bug 3b: .workloadFailed permits dialing back contextLength & extraLlamaArgs and retries with updated config")
    @MainActor
    func workloadFailedAllowsContextAdjustmentAndRetry() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectAccelerator(.g4)
        vm.selectContextLength(.k256)

        await backend.setBootstrapPlanQueue([
            .fail(stepsBeforeFailure: [], error: .backendFailure(code: "server_start_oom")),
            .succeed(steps: nil, stepDelayMs: 1)
        ])

        vm.requestStartRun()
        let failed = await waitUntil { vm.pipelineMachine.isWorkloadFailed }
        #expect(failed)
        #expect(vm.canEditInferenceParameters, "Context length & extraLlamaArgs must be editable during .workloadFailed")

        // Dial back 256K -> 64K and add valid sampling flag
        vm.draftContextLength = .k64
        vm.draftConfig.extraLlamaArgs = "--temp 0.6"
        #expect(vm.effectiveExecutionConfig.contextLength == .k64)
        #expect(vm.effectiveExecutionConfig.extraLlamaArgs == "--temp 0.6")

        // Fail-closed guard: invalid extraLlamaArgs must block retry
        vm.draftConfig.extraLlamaArgs = "--host 0.0.0.0"
        vm.retryFailedWorkload()
        #expect(vm.pipelineMachine.isWorkloadFailed, "Invalid extraLlamaArgs must block retryFailedWorkload")

        // Restore valid args and retry -> bootstrapWorkload receives 64K + --temp 0.6
        vm.draftConfig.extraLlamaArgs = "--temp 0.6"
        vm.retryFailedWorkload()
        let recovered = await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected }
        #expect(recovered)

        let calls = await backend.recordedBootstrapCalls()
        #expect(calls.count == 2)
        #expect(calls[0].config.contextLength == .k256)
        #expect(calls[1].config.contextLength == .k64)
        #expect(calls[1].config.extraLlamaArgs == "--temp 0.6")
    }

    @Test("Bug 3c: attemptLeaseRecovery preserves contextLength and extraLlamaArgs across restart instead of resetting to 64K")
    @MainActor
    func attemptLeaseRecoveryPreservesContextLengthAndExtraArgs() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        vm.selectAccelerator(.g4)
        vm.selectContextLength(.k256)
        vm.draftConfig.extraLlamaArgs = "-c 262144 --temp 0.7"

        let lease = ActiveRunLease(
            slotID: vm.selectedSlotID,
            accountID: "preview-acct-1",
            endpoint: "m-s-lease-256k",
            sessionName: "himalaya-llm-256k",
            accelerator: .g4,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: false,
            acquiredAt: Date().addingTimeInterval(-60),
            contextLength: .k256,
            extraLlamaArgs: "-c 262144 --temp 0.7"
        )
        vm.selectedSlot.activeRunLease = lease
        await backend.setRecoverManagedSessionOverride(ColabServerSession(
            endpoint: "m-s-lease-256k",
            sessionName: "himalaya-llm-256k",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 12.0,
            ageMinutes: 1,
            accountID: "preview-acct-1"
        ))

        await vm.attemptLeaseRecovery(lease: lease)
        #expect(vm.effectiveExecutionConfig.contextLength == .k256)
        #expect(vm.effectiveExecutionConfig.extraLlamaArgs == "-c 262144 --temp 0.7")
    }

    // MARK: - Bug 4: CF-1, CF-3, CF-4 Regressions

    @Test("Bug 4 CF-1: hot-swap targets slot.remoteServingPort while keeping remapped localPort intact")
    @MainActor
    func hotSwapUsesRemoteServingPortWithoutBreakingRemappedLocalPort() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectAccelerator(.g4)

        vm.requestStartRun()
        let ready = await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected }
        #expect(ready)

        // Simulate port-remapped multi-slot reattach: localPort=8001, remoteServingPort=8000
        var exec = vm.effectiveExecutionConfig
        exec.localPort = 8001
        vm.selectedSlot.activeExecutionConfig = exec
        vm.selectedSlot.activeRemoteServingPort = 8000

        let target = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: exec.modelID,
            quantization: exec.quantization,
            contextLength: .k128
        )
        #expect(vm.startModelHotSwap(target: target))
        let done = await waitUntil { !vm.modelSwapMachine.isBusy && vm.effectiveExecutionConfig.contextLength == .k128 }
        #expect(done)

        let swapCall = try #require((await backend.recordedBootstrapCalls()).last)
        #expect(swapCall.config.localPort == 8000, "CF-1: bootstrapWorkload during hot-swap MUST use remoteServingPort (8000)")
        #expect(vm.effectiveExecutionConfig.localPort == 8001, "CF-1: local remapped port (8001) must remain untouched")
    }

    @Test("Bug 4 CF-3d & CE #5: Cloudflare-only retry from .channelUnavailable recovers cleanly without spawning SSH, and retryAllChannels retries BOTH SSH & Cloudflare")
    @MainActor
    func channelUnavailableCloudflareRetryAndRetryAllChannels() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        vm.fastReconnectDelayOverride = .milliseconds(1)
        vm.backgroundReconnectDelayOverride = .seconds(60)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)

        // Force both SSH (6 attempts = 1 initial + 5 fast reconnects) and Cloudflare to fail into .channelUnavailable
        await backend.setShouldFailTunnelOpen(true)
        await backend.setShouldFailCloudflareExposure(true)

        vm.requestStartRun()
        let unavailable = await waitUntil(timeoutMs: 4_000) {
            vm.pipelineMachine.isChannelUnavailable
                && vm.tunnelMachine.state.sshPhase == .failed
                && vm.tunnelMachine.state.cloudflarePhase == .failed
        }
        #expect(unavailable)

        // 1. CE #5 contract: Retry ONLY Cloudflare from .channelUnavailable -> CF enters .starting, descriptor stays nil,
        //    SSH is NOT spuriously spawned, and once CF finishes the pipeline transitions cleanly to .ready!
        let sshOpensBeforeCF = await backend.recordedTunnelOpenAttempts()
        await backend.setShouldFailCloudflareExposure(false)
        await backend.setCloudflareDelayMs(60)
        vm.retryOrEnableCloudflareChannel()

        #expect(vm.tunnelMachine.state.cloudflarePhase == .starting)
        #expect(vm.pipelineMachine.isChannelUnavailable)
        #expect(vm.activeCodingAgentDescriptor == nil)
        let recoveredViaCF = await waitUntil {
            if case .ready = vm.pipelineMachine.state { return vm.tunnelMachine.isCloudflareActive }
            return false
        }
        #expect(recoveredViaCF)
        let sshOpensAfterCF = await backend.recordedTunnelOpenAttempts()
        #expect(sshOpensAfterCF == sshOpensBeforeCF, "CF-only retry must NOT spuriously spawn SSH")

        // 2. CF-3d: Now fail Cloudflare back into .channelUnavailable and verify retryAllChannels retries BOTH SSH and Cloudflare!
        await backend.setCloudflareDelayMs(5)
        await backend.setShouldFailCloudflareExposure(true)
        vm.retryOrEnableCloudflareChannel()
        let backToUnavailable = await waitUntil {
            vm.pipelineMachine.isChannelUnavailable && vm.tunnelMachine.state.cloudflarePhase == .failed
        }
        #expect(backToUnavailable)

        let sshBeforeAll = await backend.recordedTunnelOpenAttempts()
        let cfBeforeAll = await backend.recordedCloudflareOpenAttempts()
        await backend.setShouldFailTunnelOpen(false)
        await backend.setShouldFailCloudflareExposure(false)

        vm.retryAllChannels()
        let bothReady = await waitUntil {
            if case .ready = vm.pipelineMachine.state {
                return vm.tunnelMachine.isSSHConnected && vm.tunnelMachine.isCloudflareActive
            }
            return false
        }
        #expect(bothReady, "CF-3d: retryAllChannels must restore BOTH SSH and Cloudflare")
        #expect(await backend.recordedTunnelOpenAttempts() > sshBeforeAll)
        #expect(await backend.recordedCloudflareOpenAttempts() > cfBeforeAll)
    }

    @Test("Bug 4 CF-3b & CF-3c: dead remote cloudflared reconciled on patrol inspect, and mismatched remotePort rejected on reattach")
    @MainActor
    func cloudflareDeadPatrolReconcileAndReattachPortMismatch() async throws {
        // Part 1: Dead remote cloudflared detected during liveness patrol inspect transitions CF out of false-green .active
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        vm.meterTickInterval = .milliseconds(25)
        vm.fastReconnectDelayOverride = .milliseconds(200)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)

        vm.requestStartRun()
        let bothActive = await waitUntil {
            if case .ready = vm.pipelineMachine.state {
                return vm.tunnelMachine.isSSHConnected && vm.tunnelMachine.isCloudflareActive
            }
            return false
        }
        #expect(bothActive)

        let localDev = backend.localDeviceIdentity()
        let nowEpoch = Date().timeIntervalSince1970
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(
                ownerDeviceID: localDev.deviceID,
                ownerDeviceName: localDev.deviceName,
                leaseEpoch: vm.localOwnedLeaseEpoch ?? 1,
                state: .active,
                updatedAtEpoch: nowEpoch,
                serverNowEpoch: nowEpoch
            ),
            cloudflare: RemoteCloudflareSnapshot(active: false, pid: nil, publicURL: nil, expiresAtEpoch: nil)
        ))
        await backend.setSimulatedTunnelAlive(false)

        let cfMarkedFailed = await waitUntil(timeoutMs: 3_000) {
            vm.tunnelMachine.state.cloudflarePhase == .failed && vm.activePublicExposure == nil
        }
        #expect(cfMarkedFailed, "CF-3b: Patrol inspect with cloudflare.active=false must clear false-green Cloudflare state")

        // Part 2: Reattach ignores remote Cloudflare tunnel whose remotePort mismatches serving port
        let backend2 = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm2, _) = makeFixture(backend: backend2)
        await vm2.bootstrapIfNeeded()
        let now2 = Date().timeIntervalSince1970
        let dev2 = backend2.localDeviceIdentity()
        await backend2.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(
                ownerDeviceID: dev2.deviceID,
                ownerDeviceName: dev2.deviceName,
                leaseEpoch: 1,
                state: .active,
                updatedAtEpoch: now2,
                serverNowEpoch: now2
            ),
            workload: RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "ready",
                serving: RemoteWorkloadServingInfo(recipe: "llm", alias: "himalaya-qwen3-32b", pid: 77, port: 8000, contextWindow: 65_536),
                isProcessAlive: true,
                isHealthy: true,
                actualContextWindow: 65_536
            ),
            cloudflare: RemoteCloudflareSnapshot(
                active: true,
                pid: 88,
                publicURL: "https://wrong-port-cf.trycloudflare.com",
                expiresAtEpoch: nil,
                remotePort: 9999
            ),
            claimed: true
        ))
        let ext = ColabServerSession(
            endpoint: "m-s-port-mismatch",
            sessionName: "himalaya-llm-mismatch",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 12.0,
            ageMinutes: 2,
            accountID: "preview-acct-1"
        )
        await backend2.setSessions([ext])
        await vm2.refreshAllAccountsUsageAndSessions()
        vm2.requestTakeoverExternalSession(endpoint: ext.endpoint)
        let reattached = await waitUntil {
            if case .ready = vm2.pipelineMachine.state { return vm2.tunnelMachine.isSSHConnected }
            return false
        }
        #expect(reattached)
        #expect(!vm2.tunnelMachine.isCloudflareActive, "CF-3c: Reattach must ignore Cloudflare tunnel targeting mismatched port 9999 vs serving 8000")
        #expect(vm2.activePublicExposure == nil)
    }

    @Test("Bug 4 CF-4: late-returning cancelled startCloudflareTunnel cleans up orphan remote cloudflared (and preserves shuttle park)")
    @MainActor
    func staleCloudflareOpenCleansUpOrphanWithoutBreakingShuttlePark() async throws {
        // Part 1: User closes Cloudflare while openCloudflareExposure is still completing -> orphan cleanup invoked
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)

        vm.requestStartRun()
        let sshReady = await waitUntil { vm.pipelineMachine.isRunning && vm.tunnelMachine.isSSHConnected }
        #expect(sshReady)

        await backend.setCloudflareDelayMs(120)
        await backend.setCloudflareIgnoreCancelDuringDelay(true)
        let closesBefore = await backend.recordedClosedCloudflareCount()
        vm.retryOrEnableCloudflareChannel()
        #expect(vm.tunnelMachine.state.cloudflarePhase == .starting)

        // Close Cloudflare before openCloudflareExposure returns (activeCloudflareGeneration becomes 0)
        vm.closeActivePublicExposure()
        #expect(vm.tunnelMachine.activeCloudflareGeneration == 0)

        let orphanCleaned = await waitUntil(timeoutMs: 2_000) {
            vm.tunnelMachine.state.cloudflarePhase == .disabled
        }
        #expect(orphanCleaned)
        try await Task.sleep(for: .milliseconds(220))
        let closesAfter = await backend.recordedClosedCloudflareCount()
        // Expect >= 2 closes: 1 from immediate `.closeCloudflareTunnel` effect + 1 from CF-4 late-return orphan cleanup!
        #expect(closesAfter >= closesBefore + 2, "CF-4: Late-returning stale openCloudflareExposure must invoke closeCloudflareExposure cleanup (before=\(closesBefore), after=\(closesAfter))")

        // Part 2: Park for shuttle while openCloudflareExposure is in flight -> MUST NOT close remote cloudflared!
        let backend2 = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm2, _) = makeFixture(backend: backend2)
        await vm2.bootstrapIfNeeded()
        vm2.setMountDrive(false)
        vm2.setCloudflareEnabled(false)
        vm2.requestStartRun()
        let ready2 = await waitUntil { vm2.pipelineMachine.isRunning && vm2.tunnelMachine.isSSHConnected }
        #expect(ready2)

        await backend2.setCloudflareDelayMs(120)
        await backend2.setCloudflareIgnoreCancelDuringDelay(true)
        let closesBeforePark = await backend2.recordedClosedCloudflareCount()
        vm2.retryOrEnableCloudflareChannel()
        #expect(vm2.tunnelMachine.state.cloudflarePhase == .starting)

        vm2.parkForShuttle(mode: .keepalive)
        let parked = await waitUntil {
            if case .parkedForShuttle = vm2.pipelineMachine.state { return true }
            return false
        }
        #expect(parked)
        try await Task.sleep(for: .milliseconds(220))
        let closesAfterPark = await backend2.recordedClosedCloudflareCount()
        #expect(closesAfterPark == closesBeforePark, "CF-4 must preserve shuttle invariant: never close remote cloudflared when parked for shuttle")
    }

    // MARK: - Adversarial Audit Regressions (F3, F4, F5, F6)

    @Test("Audit F3: toModelSwapReconcileOutcome rejects stale-epoch .auto(64K)->256K ready snapshot and checks BOTH quant & context together")
    func reconcileOutcomeHandlesAutoAndCombinedQuantContextSwaps() {
        var prevAuto64 = ComputeDraftConfig.defaultConfig(for: .llm)
        prevAuto64.accelerator = .g4
        prevAuto64.quantization = .auto
        prevAuto64.contextLength = .auto

        let target256 = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: prevAuto64.modelID,
            quantization: .auto,
            contextLength: .k256
        )
        // Stale epoch 1 still has phase="ready" at 65536 (e.g., cancelled before epoch 2 wrote workload.json)
        let staleReady64 = RemoteWorkloadSnapshot(
            epoch: 1,
            phase: "ready",
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                quant: "Q8_0",
                alias: CodingAgentEndpointDescriptor.makeModelAlias(for: prevAuto64),
                pid: 101,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 65_536
            ),
            isProcessAlive: true,
            isHealthy: true,
            actualContextWindow: 65_536
        )
        #expect(
            staleReady64.toModelSwapReconcileOutcome(target: target256, previousConfig: prevAuto64) == .previousModelLive(rolledBack: false),
            "F3: stale ready snapshot serving 64K must NOT falsely commit .k256 targetLive"
        )

        // Combined quant + context swap (.auto -> .q8_0 AND .k64 -> .k256):
        // serving Q8_0 @ 64K must NOT match target just because quant matches!
        var prevAutoK64 = prevAuto64
        prevAutoK64.contextLength = .k64
        let targetQ8And256 = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: prevAutoK64.modelID,
            quantization: .q8_0,
            contextLength: .k256
        )
        #expect(
            staleReady64.toModelSwapReconcileOutcome(target: targetQ8And256, previousConfig: prevAutoK64) == .previousModelLive(rolledBack: false),
            "F3: combined quant+context swap must check context too, never short-circuit on matching quant"
        )

        let readyQ8And256 = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                quant: "Q8_0",
                alias: CodingAgentEndpointDescriptor.makeModelAlias(for: prevAutoK64),
                pid: 202,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 262_144
            ),
            isProcessAlive: true,
            isHealthy: true,
            actualContextWindow: 262_144
        )
        #expect(readyQ8And256.toModelSwapReconcileOutcome(target: targetQ8And256, previousConfig: prevAutoK64) == .targetLive(targetQ8And256))

        // Reverse direction: .k256 -> .auto on 96GB G4
        var prev256 = prevAuto64
        prev256.contextLength = .k256
        let targetBackToAuto = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: prev256.modelID,
            quantization: prev256.quantization,
            contextLength: .auto
        )
        #expect(staleReady64.toModelSwapReconcileOutcome(target: targetBackToAuto, previousConfig: prev256) == .targetLive(targetBackToAuto))
        #expect(readyQ8And256.toModelSwapReconcileOutcome(target: targetBackToAuto, previousConfig: prev256) == .previousModelLive(rolledBack: false))
    }

    @Test("Audit F4: hot-swap clears stale per-model telemetry even when bootstrapWorkload returns nil, so Pi/OpenCode gets 256K")
    @MainActor
    func hotSwapClearsStaleTelemetryWhenBootstrapReturnsNil() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let spyAgents = SpyCodingAgentManager()
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: spyAgents)
        await vm.bootstrapIfNeeded()

        vm.agentPreferences.enabledAgents = [.pi, .opencode]
        vm.agentPreferences.autoImportOnReady = true
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectAccelerator(.g4)
        vm.selectContextLength(.k64)

        let initialSnap = RemoteWorkloadSnapshot(
            epoch: 1,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(recipe: "llm", alias: "himalaya-qwen3-32b", pid: 1001, port: 8000, measuredVRAMGB: 96.0, contextWindow: 65_536),
            isProcessAlive: true,
            isHealthy: true,
            displayName: "OldModel",
            measuredTokPerSec: 332.4,
            actualContextWindow: 65_536,
            mmprojFile: "mmproj-old.gguf"
        )
        // First deploy returns initialSnap; second call (hot-swap) returns nil!
        await backend.setBootstrapSnapshotQueue([initialSnap, nil])
        await backend.setSimulatedAllocationVRAMGB(96.0, for: .g4)

        vm.requestStartRun()
        let ready = await waitUntil { vm.pipelineMachine.isRunning && vm.activeActualContextWindow == 65_536 }
        #expect(ready)
        let firstBind = await waitUntil { vm.selectedSlot.lastPublishedCodingAgentDescriptor?.contextWindow == 65_536 }
        #expect(firstBind)
        let countBefore = (await spyAgents.recordedDescriptors()).count

        let target256 = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: vm.effectiveExecutionConfig.modelID,
            quantization: vm.effectiveExecutionConfig.quantization,
            contextLength: .k256
        )
        #expect(vm.startModelHotSwap(target: target256))
        let done = await waitUntil { !vm.modelSwapMachine.isBusy && vm.effectiveExecutionConfig.contextLength == .k256 }
        #expect(done)
        #expect(vm.activeActualContextWindow == nil, "F4: stale 65536 must be cleared when swap bootstrap returns nil")
        #expect(vm.activeMeasuredTokPerSec == nil, "F4: stale tok/s must be cleared")
        #expect(vm.activeMMProjFile == nil, "F4: stale mmproj must be cleared")

        let rebound256 = await waitUntil { vm.selectedSlot.lastPublishedCodingAgentDescriptor?.contextWindow == 262_144 }
        #expect(rebound256)
        let newWrites = (await spyAgents.recordedDescriptors()).dropFirst(countBefore)
        #expect(newWrites.first?.contextWindow == 262_144, "F4: first rebind after nil-snapshot hot-swap must resolve to 262144, never stale 65536")
    }

    @Test("Audit F5 & F6: -c case-sensitivity (-C cpu-mask preserved), -c 262144 -> Auto hot-swap, remote 256K takeover preset inference, and new-lease extraArgs isolation")
    @MainActor
    func caseSensitiveCFlagManualOverrideExitAndRemote256KTakeover() async throws {
        // 1. F5: Uppercase -C (--cpu-mask) must NEVER be misclassified as -c (--ctx-size)
        #expect(ColabLlamaArgsSanitizer.extractContextSizeOverride(from: "-C 4 --temp 0.7") == nil)
        #expect(ColabLlamaArgsSanitizer.extractContextSizeOverride(from: "-C=4 --temp 0.7") == nil)
        #expect(ColabLlamaArgsSanitizer.removingContextSizeFlags(from: "-C 4 --temp 0.7") == "-C 4 --temp 0.7")
        #expect(ColabLlamaArgsSanitizer.removingContextSizeFlags(from: "-C 4 -c 262144 --temp 0.7") == "-C 4 --temp 0.7")

        // 2. F6a: Running with contextLength=.auto + extraLlamaArgs="-c 262144" reflects effectiveContextLengthPreset=.k256,
        //    and swapping back to .auto is NOT .sameAsCurrent and strips -c 262144!
        var cfgManual256 = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgManual256.accelerator = .g4
        cfgManual256.contextLength = .auto
        cfgManual256.extraLlamaArgs = "--temp 0.7 -c 262144"
        #expect(cfgManual256.effectiveContextLengthPreset == .k256)

        let same256Target = ComputeModelSwapTarget(recipe: .llm, modelID: cfgManual256.modelID, quantization: cfgManual256.quantization, contextLength: .k256)
        #expect(same256Target.matches(cfgManual256), "F6a: .k256 target matches manual -c 262144 config")

        let backToAutoTarget = ComputeModelSwapTarget(recipe: .llm, modelID: cfgManual256.modelID, quantization: cfgManual256.quantization, contextLength: .auto)
        #expect(!backToAutoTarget.matches(cfgManual256), "F6a: .auto target must NOT be .sameAsCurrent when -c 262144 is active")
        let appliedAuto = backToAutoTarget.applying(to: cfgManual256)
        #expect(appliedAuto.contextLength == .auto)
        #expect(appliedAuto.extraLlamaArgs == "--temp 0.7", "F6a: switching back to .auto must strip -c 262144")

        // 3. F6b: Remote shuttle takeover of a 256K G4 session infers activeExecutionConfig.contextLength == .k256
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        let now = Date().timeIntervalSince1970
        let dev = backend.localDeviceIdentity()
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: dev.deviceID, ownerDeviceName: dev.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "ready",
                measuredVRAMGB: 96.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", alias: "himalaya-qwen3-32b", pid: 77, port: 8000, measuredVRAMGB: 96.0, contextWindow: 262_144),
                isProcessAlive: true,
                isHealthy: true,
                actualContextWindow: 262_144
            ),
            claimed: true
        ))
        let ext = ColabServerSession(
            endpoint: "m-s-takeover-256k",
            sessionName: "himalaya-llm-256k-mac-a",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 12.0,
            ageMinutes: 2,
            accountID: "preview-acct-1"
        )
        await backend.setSessions([ext])
        await vm.refreshAllAccountsUsageAndSessions()
        vm.requestTakeoverExternalSession(endpoint: ext.endpoint)
        let attached = await waitUntil {
            if case .ready = vm.pipelineMachine.state { return vm.tunnelMachine.isSSHConnected }
            return false
        }
        #expect(attached)
        #expect(vm.activeActualContextWindow == 262_144)
        #expect(vm.effectiveExecutionConfig.contextLength == .k256, "F6b: Takeover of 256K G4 session must infer .k256 so hot-swap popover keeps 256K")

        // 4. F6c: New-format ActiveRunLease(contextLength: .k64, extraLlamaArgs: nil) must NOT inherit stale draftConfig.extraLlamaArgs
        let backend2 = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm2, _) = makeFixture(backend: backend2)
        await vm2.bootstrapIfNeeded()
        vm2.selectAccelerator(.g4)
        vm2.draftConfig.extraLlamaArgs = "-c 262144"
        let lease64 = ActiveRunLease(
            slotID: vm2.selectedSlotID,
            accountID: "preview-acct-1",
            endpoint: "m-s-lease-64k",
            sessionName: "himalaya-llm-64k",
            accelerator: .g4,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: false,
            acquiredAt: Date().addingTimeInterval(-30),
            contextLength: .k64,
            extraLlamaArgs: nil
        )
        vm2.selectedSlot.activeRunLease = lease64
        await backend2.setRecoverManagedSessionOverride(ColabServerSession(
            endpoint: "m-s-lease-64k",
            sessionName: "himalaya-llm-64k",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 12.0,
            ageMinutes: 1,
            accountID: "preview-acct-1"
        ))
        await vm2.attemptLeaseRecovery(lease: lease64)
        #expect(vm2.effectiveExecutionConfig.contextLength == .k64)
        #expect(vm2.effectiveExecutionConfig.extraLlamaArgs.isEmpty, "F6c: new-format lease with nil extraLlamaArgs must not inherit conflicting -c 262144 from draft")
    }

    // MARK: - Round 2 Audit Regressions (D1–D4: effectiveContextLengthPreset consistency)

    @Test("D1: ComputeModelSwapTarget.fromConfig & restorePreviousModel preserve -c 262144 and non-preset -c overrides without downgrading to 64K")
    func fromConfigAndRestorePreviousPreserveEffectiveContextPreset() throws {
        // 1. contextLength == .auto + extraLlamaArgs "-c 262144" -> fromConfig preserves 256K
        var cfgAutoManual256 = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgAutoManual256.accelerator = .g4
        cfgAutoManual256.contextLength = .auto
        cfgAutoManual256.extraLlamaArgs = "--temp 0.7 -c 262144"

        let reloadTarget = ComputeModelSwapTarget.fromConfig(cfgAutoManual256)
        #expect(reloadTarget.contextLength == .k256, "D1: fromConfig must use effectiveContextLengthPreset (.k256), never raw .auto")
        #expect(reloadTarget.matches(cfgAutoManual256), "D1: fromConfig round-trip must satisfy matches(_:)")
        let appliedReload = reloadTarget.applying(to: cfgAutoManual256)
        #expect(appliedReload.contextLength == .k256, "D1: Reload/Restore applying(to:) must preserve 256K instead of downgrading to .auto/64K")
        #expect(appliedReload.effectiveContextLengthPreset == .k256)
        #expect(appliedReload.extraLlamaArgs == "--temp 0.7", "D1: redundant -c 262144 should be normalized into contextLength=.k256")
        #expect(appliedReload.resolvedTargetContextWindow(measuredVRAMGB: 96.0) == 262_144)

        // 2. contextLength == .k64 + extraLlamaArgs "-c 262144" -> fromConfig also preserves 256K
        var cfg64Manual256 = cfgAutoManual256
        cfg64Manual256.contextLength = .k64
        let reloadFrom64 = ComputeModelSwapTarget.fromConfig(cfg64Manual256)
        #expect(reloadFrom64.contextLength == .k256)
        let appliedFrom64 = reloadFrom64.applying(to: cfg64Manual256)
        #expect(appliedFrom64.contextLength == .k256)
        #expect(appliedFrom64.extraLlamaArgs == "--temp 0.7")

        // 3. Non-preset override (-c 98304) with .auto stays untouched on reload/restore
        var cfgNonPreset = cfgAutoManual256
        cfgNonPreset.extraLlamaArgs = "--temp 0.7 -c 98304"
        let reloadNonPreset = ComputeModelSwapTarget.fromConfig(cfgNonPreset)
        #expect(reloadNonPreset.contextLength == .auto)
        let appliedNonPreset = reloadNonPreset.applying(to: cfgNonPreset)
        #expect(appliedNonPreset.extraLlamaArgs == "--temp 0.7 -c 98304")
        #expect(appliedNonPreset.resolvedTargetContextWindow(measuredVRAMGB: 96.0) == 98_304)

        // 4. ColabModelSwapMachine.restorePreviousModel preserves 256K from previousConfig
        var machine = ColabModelSwapMachine()
        let failingTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: cfgAutoManual256.modelID,
            quantization: .q8_0,
            contextLength: .k128
        )
        _ = machine.transition(.startSwap(runID: 1, target: failingTarget, previousConfig: cfgAutoManual256, pipelineIsRunning: true))
        let swapID = machine.activeSwapID
        _ = machine.transition(.swapFailed(runID: 1, swapID: swapID, reason: .serverStartOrOOMFailed, oldServerStopped: true))
        let restoreEffects = machine.transition(.restorePreviousModel(runID: 1, pipelineIsRunning: true))
        let executeTarget: ComputeModelSwapTarget? = restoreEffects.compactMap { effect in
            if case .executeModelSwap(_, _, let target, _) = effect { return target }
            return nil
        }.first
        let restored = try #require(executeTarget, "D1: restorePreviousModel must emit .executeModelSwap")
        #expect(restored.contextLength == .k256, "D1: restorePreviousModel must preserve 256K when previousConfig used -c 262144")
        #expect(restored.applying(to: cfgAutoManual256).resolvedTargetContextWindow(measuredVRAMGB: 96.0) == 262_144)
    }

    @Test("D1 (buildRemoteSwapTarget): reattach during in-flight swap preserves 256K from -c 262144 instead of downgrading to .auto")
    @MainActor
    func buildRemoteSwapTargetPreservesEffectiveContextPresetOnReattach() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.g4)

        let now = Date().timeIntervalSince1970
        let dev = backend.localDeviceIdentity()
        let leaseManual256 = ActiveRunLease(
            slotID: vm.selectedSlotID,
            accountID: "preview-acct-1",
            endpoint: "m-s-swapd-256k",
            sessionName: "himalaya-llm-swapd-256k",
            accelerator: .g4,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: false,
            acquiredAt: Date().addingTimeInterval(-30),
            contextLength: .auto,
            extraLlamaArgs: "--temp 0.7 -c 262144"
        )
        vm.selectedSlot.activeRunLease = leaseManual256
        await backend.setRecoverManagedSessionOverride(ColabServerSession(
            endpoint: "m-s-swapd-256k",
            sessionName: "himalaya-llm-swapd-256k",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 12.0,
            ageMinutes: 1,
            accountID: "preview-acct-1"
        ))
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: dev.deviceID, ownerDeviceName: dev.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 2,
                phase: "downloading",
                measuredVRAMGB: 96.0,
                candidate: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b"),
                modelID: "qwen3-32b",
                displayName: "Qwen3-32B",
                quantPref: "Q8_0"
            ),
            swapd: RemoteSwapdSnapshot(pid: 555, isAlive: true),
            claimed: true
        ))
        await backend.setReconcileRemoteWorkloadOverride(RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "Qwen/Qwen3-32B-GGUF",
                quant: "Q8_0",
                alias: "himalaya-qwen3-32b",
                pid: 777,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 262_144
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "qwen3-32b",
            displayName: "Qwen3-32B",
            quantPref: "Q8_0",
            actualContextWindow: 262_144
        ))

        await vm.attemptLeaseRecovery(lease: leaseManual256)
        let reconciled = await waitUntil(timeoutMs: 3_000) {
            if case .ready = vm.pipelineMachine.state {
                return !vm.modelSwapMachine.isBusy && vm.effectiveExecutionConfig.effectiveContextLengthPreset == .k256 && vm.effectiveExecutionConfig.contextLength == .k256
            }
            return false
        }
        #expect(reconciled, "D1: reattach with in-flight swap must preserve 256K preset instead of downgrading to .auto")
        #expect(vm.effectiveExecutionConfig.contextLength == .k256)
        #expect(vm.effectiveExecutionConfig.extraLlamaArgs == "--temp 0.7")
    }

    @Test("D2: ComputeViewModel.draftContextLength reflects -c 262144 override and allows dialing back to Auto/64K (idle & .workloadFailed)")
    @MainActor
    func draftContextLengthReflectsEffectivePresetAndStripsOverrideOnDialBack() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.g4)

        // 1. Raw contextLength == .auto + extraLlamaArgs == "-c 262144"
        vm.selectContextLength(.auto)
        vm.draftConfig.extraLlamaArgs = "--temp 0.7 -c 262144"
        #expect(vm.draftConfig.contextLength == .auto)
        #expect(vm.draftContextLength == .k256, "D2: draftContextLength must surface effectiveContextLengthPreset (.k256)")

        // Clicking Auto in segmented control now sees .k256 != .auto and invokes setter -> strips -c 262144
        vm.draftContextLength = .auto
        #expect(vm.draftContextLength == .auto)
        #expect(vm.draftConfig.contextLength == .auto)
        #expect(vm.draftConfig.extraLlamaArgs == "--temp 0.7", "D2: setting draftContextLength = .auto must strip -c 262144")

        // 2. Raw contextLength == .k64 + extraLlamaArgs == "-c 262144" -> clicking 64K strips -c 262144
        vm.selectContextLength(.k64)
        vm.draftConfig.extraLlamaArgs = "-c 262144"
        #expect(vm.draftConfig.contextLength == .k64)
        #expect(vm.draftContextLength == .k256)
        vm.draftContextLength = .k64
        #expect(vm.draftContextLength == .k64)
        #expect(vm.draftConfig.contextLength == .k64)
        #expect(vm.draftConfig.extraLlamaArgs.isEmpty, "D2: setting draftContextLength = .k64 must strip -c 262144")

        // 3. Same flow during .workloadFailed (OOM deploy with raw .auto + "-c 262144")
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectContextLength(.auto)
        vm.draftConfig.extraLlamaArgs = "--temp 0.5 -c 262144"
        #expect(vm.draftContextLength == .k256)

        await backend.setBootstrapPlanQueue([
            .fail(stepsBeforeFailure: [], error: .backendFailure(code: "server_start_oom")),
            .succeed(steps: nil, stepDelayMs: 1)
        ])
        vm.requestStartRun()
        let failed = await waitUntil { vm.pipelineMachine.isWorkloadFailed }
        #expect(failed)
        #expect(vm.draftContextLength == .k256, "D2: .workloadFailed context control must show 256K when -c 262144 caused OOM")

        vm.draftContextLength = .auto
        #expect(vm.draftContextLength == .auto)
        #expect(vm.draftConfig.extraLlamaArgs == "--temp 0.5")
        #expect(vm.effectiveExecutionConfig.contextLength == .auto)
        #expect(vm.effectiveExecutionConfig.extraLlamaArgs == "--temp 0.5")
    }

    @Test("D3: evaluateDraftModelCandidate strips stale -c 262144 when previewing Auto context length")
    @MainActor
    func evaluateDraftModelCandidateStripsStaleOverrideWhenPreviewingAuto() async throws {
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()

        // Built-in qwen3-32b: Q4_K_M = 21.0 GB weights, base kvCacheGB = 8.0 GB (@ 64K) -> 32.0 GB (@ 256K).
        // On conservative A100 (38 GB usable): 256K overflows (~55.5 GB > 38 GB), whereas Auto 64K fits (~31.5 GB <= 38 GB).
        vm.selectAccelerator(.a100)
        vm.setRequire80GB(false)
        vm.selectContextLength(.auto)
        vm.draftConfig.extraLlamaArgs = "--temp 0.7 -c 262144"

        let eval256 = vm.evaluateDraftModelCandidate(
            recipe: .llm,
            modelID: "qwen3-32b",
            customRepoID: nil,
            quantization: .q4_K_M,
            contextLength: .k256
        )
        let b256 = try #require(eval256.estimate.breakdown)
        #expect(b256.kvCacheGB == 32.0)
        #expect(!b256.fits, "D3: 256K preview on 40GB A100 must overflow")

        let evalAuto = vm.evaluateDraftModelCandidate(
            recipe: .llm,
            modelID: "qwen3-32b",
            customRepoID: nil,
            quantization: .q4_K_M,
            contextLength: .auto
        )
        let bAuto = try #require(evalAuto.estimate.breakdown)
        #expect(bAuto.kvCacheGB == 8.0, "D3: switching Draft Model Browser back to .auto must preview 64K baseline KV (8.0 GB), not stale -c 262144 (32.0 GB)")
        #expect(bAuto.fits, "D3: switching Draft Model Browser back to .auto must NOT show a false 256K VRAM overflow")
        #expect(bAuto.requiredGB < b256.requiredGB)
    }

    @Test("D4: Draft Model Browser overflow quick-fix evaluates Q4_K_M against selected effectiveContext (not stale baseConfig context)")
    func draftOverflowQuickFixRespectsEffectiveContextAndStripsConflictingCFlag() {
        // On L4 (22.5 GB usable), overhead ~1.5 GB:
        // - q8_0 = 20.0 GB weights, q4_K_M = 12.0 GB weights, kvBytesPerToken = 64 KiB/tok:
        //   * @ 32K (2.0 GB KV): q8_0 = 20 + 2 + 1.5 = 23.5 GB (overflows), q4_K_M = 12 + 2 + 1.5 = 15.5 GB (fits!)
        //   * @ 256K (16.0 GB KV): q8_0 = 37.5 GB (overflows), q4_K_M = 12 + 16 + 1.5 = 29.5 GB (ALSO overflows!)
        let spec = ComputeModelSpec(
            id: "org/d4-test-model-gguf",
            recipe: .llm,
            displayName: "D4 Test",
            hfRepoID: "org/d4-test-model-gguf",
            weightsGBByQuant: [.q8_0: 20.0, .q4_K_M: 12.0],
            kvCacheGB: nil,
            hasGGUFFiles: true,
            kvBytesPerToken: 65_536.0,
            maxContextTokens: 262_144
        )

        // 1. baseConfig is .auto (32K on L4), user selects 256K in browser -> Q4_K_M ALSO overflows at 256K -> MUST return nil!
        var baseAuto = ComputeDraftConfig.defaultConfig(for: .llm)
        baseAuto.accelerator = .l4
        baseAuto.quantization = .q8_0
        baseAuto.contextLength = .auto
        baseAuto.extraLlamaArgs = ""

        let fixAt256 = ComputeModelBrowserSheet.recommendedLowerQuantForDraftOverflow(
            recipe: .llm,
            baseConfig: baseAuto,
            spec: spec,
            effectiveQuant: .q8_0,
            effectiveContext: .k256
        )
        #expect(fixAt256 == nil, "D4: must NOT suggest Q4_K_M at 256K when Q4_K_M overflows at 256K (only fitted stale 32K baseConfig)")

        // 2. baseConfig has .auto + "-c 262144", user selects .k32 in browser -> stale -c 262144 stripped -> Q4_K_M fits at 32K!
        var baseManual256 = baseAuto
        baseManual256.extraLlamaArgs = "-c 262144"
        let fixAt32 = ComputeModelBrowserSheet.recommendedLowerQuantForDraftOverflow(
            recipe: .llm,
            baseConfig: baseManual256,
            spec: spec,
            effectiveQuant: .q8_0,
            effectiveContext: .k32
        )
        #expect(fixAt32 == .q4_K_M, "D4: switching back to 32K from -c 262144 must strip stale -c and suggest Q4_K_M when it fits at 32K")
    }

    // MARK: - Round 2 Independent Review Regressions (R1–R5)

    @Test("R1: in-flight 64K->256K hot-swap reattach (with & without candidate.contextWindow) and passive resolvedLiveTarget commit 256K instead of clobbering back to 64K")
    @MainActor
    func inFlight64KTo256KReattachCommits256KWithoutClobbering() async throws {
        // Part A: Pre-swap lease was 64K; remote in-flight candidate carries context_window=262144 -> reattach & reconcile commit .k256 across active, draft, and lease!
        let backendA = MockComputeBackendService(simulatedDelayMs: 1)
        let (vmA, _) = makeFixture(backend: backendA)
        await vmA.bootstrapIfNeeded()
        vmA.selectAccelerator(.g4)
        vmA.selectContextLength(.k64)

        let now = Date().timeIntervalSince1970
        let devA = backendA.localDeviceIdentity()
        let lease64A = ActiveRunLease(
            slotID: vmA.selectedSlotID,
            accountID: "preview-acct-1",
            endpoint: "m-s-inflight-256k-a",
            sessionName: "himalaya-llm-inflight-a",
            accelerator: .g4,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: false,
            acquiredAt: Date().addingTimeInterval(-30),
            contextLength: .k64,
            extraLlamaArgs: ""
        )
        vmA.selectedSlot.activeRunLease = lease64A
        await backendA.setRecoverManagedSessionOverride(ColabServerSession(
            endpoint: "m-s-inflight-256k-a",
            sessionName: "himalaya-llm-inflight-a",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.2,
            ageMinutes: 1,
            accountID: "preview-acct-1"
        ))
        await backendA.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: devA.deviceID, ownerDeviceName: devA.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 2,
                phase: "downloading",
                measuredVRAMGB: 96.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", pid: 100, port: 8000, measuredVRAMGB: 96.0, contextWindow: 65_536),
                candidate: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", port: 8000, contextWindow: 262_144),
                modelID: "qwen3-32b",
                displayName: "Qwen3-32B",
                quantPref: "Q8_0"
            ),
            swapd: RemoteSwapdSnapshot(pid: 556, isAlive: true),
            claimed: true
        ))
        await backendA.setReconcileRemoteWorkloadOverride(RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", pid: 200, port: 8000, measuredVRAMGB: 96.0, contextWindow: 262_144),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "qwen3-32b",
            displayName: "Qwen3-32B",
            quantPref: "Q8_0",
            actualContextWindow: 262_144
        ))

        await vmA.attemptLeaseRecovery(lease: lease64A)
        let syncedA = await waitUntil(timeoutMs: 3_000) {
            if case .ready = vmA.pipelineMachine.state {
                return !vmA.modelSwapMachine.isBusy
                    && vmA.effectiveExecutionConfig.contextLength == .k256
                    && vmA.draftConfig.contextLength == .k256
                    && vmA.selectedSlot.activeRunLease?.contextLength == .k256
            }
            return false
        }
        #expect(syncedA, "R1a: in-flight 64K->256K reattach with candidate.contextWindow=262144 must commit .k256 everywhere")
        #expect(vmA.activeActualContextWindow == 262_144)

        // Part B: Legacy remote swapd (candidate.contextWindow == nil during in-flight) finishes at 256K ->
        // `.commitSwappedConfig` must NOT clobber active/draft/lease context back down to .k64!
        let backendB = MockComputeBackendService(simulatedDelayMs: 1)
        let (vmB, _) = makeFixture(backend: backendB)
        await vmB.bootstrapIfNeeded()
        vmB.selectAccelerator(.g4)
        vmB.selectContextLength(.k64)

        let devB = backendB.localDeviceIdentity()
        let lease64B = ActiveRunLease(
            slotID: vmB.selectedSlotID,
            accountID: "preview-acct-1",
            endpoint: "m-s-inflight-256k-b",
            sessionName: "himalaya-llm-inflight-b",
            accelerator: .g4,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: false,
            acquiredAt: Date().addingTimeInterval(-30),
            contextLength: .k64,
            extraLlamaArgs: ""
        )
        vmB.selectedSlot.activeRunLease = lease64B
        await backendB.setRecoverManagedSessionOverride(ColabServerSession(
            endpoint: "m-s-inflight-256k-b",
            sessionName: "himalaya-llm-inflight-b",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.2,
            ageMinutes: 1,
            accountID: "preview-acct-1"
        ))
        await backendB.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: devB.deviceID, ownerDeviceName: devB.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 2,
                phase: "downloading",
                measuredVRAMGB: 96.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", pid: 100, port: 8000, measuredVRAMGB: 96.0, contextWindow: 65_536),
                candidate: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", port: 8000, contextWindow: nil),
                modelID: "qwen3-32b",
                displayName: "Qwen3-32B",
                quantPref: "Q8_0"
            ),
            swapd: RemoteSwapdSnapshot(pid: 557, isAlive: true),
            claimed: true
        ))
        await backendB.setReconcileRemoteWorkloadOverride(RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: "himalaya-qwen3-32b", pid: 201, port: 8000, measuredVRAMGB: 96.0, contextWindow: 262_144),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "qwen3-32b",
            displayName: "Qwen3-32B",
            quantPref: "Q8_0",
            actualContextWindow: 262_144
        ))

        await vmB.attemptLeaseRecovery(lease: lease64B)
        let syncedB = await waitUntil(timeoutMs: 3_000) {
            if case .ready = vmB.pipelineMachine.state {
                return !vmB.modelSwapMachine.isBusy
                    && vmB.effectiveExecutionConfig.contextLength == .k256
                    && vmB.draftConfig.contextLength == .k256
                    && vmB.selectedSlot.activeRunLease?.contextLength == .k256
            }
            return false
        }
        #expect(syncedB, "R1b: legacy swapd reconcile finishing at 256K must NOT clobber active/draft/lease context back to 64K")
        #expect(vmB.activeActualContextWindow == 262_144)

        // Part C: Passive recovery `resolvedLiveTarget` across a model switch to 256K preserves .k256
        var m1Cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        m1Cfg.accelerator = .g4
        m1Cfg.modelID = "qwen3-32b"
        m1Cfg.contextLength = .k64
        let sameAliasFallback = ComputeModelSwapTarget.fromConfig(m1Cfg)
        let passive256Snap = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            progress: 1.0,
            oldServerStopped: true,
            measuredVRAMGB: 96.0,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "meta-llama/Llama-3.1-8B-Instruct",
                quant: "Q6_K",
                alias: "himalaya-llama31-8b",
                pid: 4322,
                port: 8000,
                measuredVRAMGB: 96.0,
                contextWindow: 262_144
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "llama31-8b",
            displayName: "Llama 3.1 8B",
            quantPref: "Q6_K",
            actualContextWindow: 262_144
        )
        let passiveOutcome = passive256Snap.toModelSwapReconcileOutcome(target: sameAliasFallback, previousConfig: m1Cfg)
        if case .targetLive(let resolved) = passiveOutcome {
            #expect(resolved.modelID == "llama31-8b")
            #expect(resolved.contextLength == .k256, "R1c: resolvedLiveTarget must adopt remote 256K instead of stale fallback .k64")
        } else {
            Issue.record("R1c: expected .targetLive, got \(passiveOutcome)")
        }
    }

    @Test("R2: remote takeover reconciles conflicting local -c 65536 to authoritative 256K while preserving non-conflicting -c 0")
    @MainActor
    func remoteTakeoverClearsConflictingLocalCFlagAndPreservesNativeMax() async throws {
        // 1. Stale local `-c 65536` conflicts with remote live 256K -> stripped and synced to `.k256`
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.selectAccelerator(.g4)
        vm.draftConfig.extraLlamaArgs = "--temp 0.7 -c 65536"

        let now = Date().timeIntervalSince1970
        let dev = backend.localDeviceIdentity()
        await backend.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: dev.deviceID, ownerDeviceName: dev.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "ready",
                measuredVRAMGB: 96.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", alias: "himalaya-qwen3-32b", pid: 77, port: 8000, measuredVRAMGB: 96.0, contextWindow: 262_144),
                isProcessAlive: true,
                isHealthy: true,
                actualContextWindow: 262_144
            ),
            claimed: true
        ))
        let ext = ColabServerSession(
            endpoint: "m-s-takeover-conflict-c",
            sessionName: "himalaya-llm-conflict-c",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.2,
            ageMinutes: 2,
            accountID: "preview-acct-1"
        )
        await backend.setSessions([ext])
        await vm.refreshAllAccountsUsageAndSessions()
        vm.requestTakeoverExternalSession(endpoint: ext.endpoint)
        let attached = await waitUntil {
            if case .ready = vm.pipelineMachine.state { return vm.tunnelMachine.isSSHConnected }
            return false
        }
        #expect(attached)
        #expect(vm.effectiveExecutionConfig.contextLength == .k256)
        #expect(vm.effectiveExecutionConfig.effectiveContextLengthPreset == .k256)
        #expect(vm.effectiveExecutionConfig.extraLlamaArgs == "--temp 0.7", "R2: stale -c 65536 must be stripped while preserving --temp 0.7")
        #expect(ComputeModelSwapTarget.fromConfig(vm.effectiveExecutionConfig).contextLength == .k256)

        // 2. Non-conflicting `-c 0` (model native max) must be preserved when remote reports 131072
        let backend2 = MockComputeBackendService(simulatedDelayMs: 1)
        let (vm2, _) = makeFixture(backend: backend2)
        await vm2.bootstrapIfNeeded()
        vm2.selectAccelerator(.g4)
        vm2.draftConfig.extraLlamaArgs = "--temp 0.5 -c 0"

        let dev2 = backend2.localDeviceIdentity()
        await backend2.setShuttleTruthOverride(RemoteShuttleTruthSnapshot(
            owner: RemoteOwnerLease(ownerDeviceID: dev2.deviceID, ownerDeviceName: dev2.deviceName, leaseEpoch: 1, state: .active, updatedAtEpoch: now, serverNowEpoch: now),
            workload: RemoteWorkloadSnapshot(
                epoch: 1,
                phase: "ready",
                measuredVRAMGB: 96.0,
                serving: RemoteWorkloadServingInfo(recipe: "llm", alias: "himalaya-qwen3-32b", pid: 88, port: 8000, measuredVRAMGB: 96.0, contextWindow: 131_072),
                isProcessAlive: true,
                isHealthy: true,
                actualContextWindow: 131_072
            ),
            claimed: true
        ))
        let ext2 = ColabServerSession(
            endpoint: "m-s-takeover-c0",
            sessionName: "himalaya-llm-c0",
            accelerator: .g4,
            hardwareLabel: "G4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.2,
            ageMinutes: 2,
            accountID: "preview-acct-1"
        )
        await backend2.setSessions([ext2])
        await vm2.refreshAllAccountsUsageAndSessions()
        vm2.requestTakeoverExternalSession(endpoint: ext2.endpoint)
        let attached2 = await waitUntil {
            if case .ready = vm2.pipelineMachine.state { return vm2.tunnelMachine.isSSHConnected }
            return false
        }
        #expect(attached2)
        #expect(vm2.effectiveExecutionConfig.extraLlamaArgs == "--temp 0.5 -c 0", "R2: explicit native-max -c 0 must not be stripped on takeover")
    }

    @Test("R3: Draft Model Browser commit preserves untouched non-preset -c overrides (matching preview) while still committing preset changes")
    func draftModelBrowserCommitContextGateMatchesPreview() {
        var cfgNonPreset = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgNonPreset.contextLength = .auto
        cfgNonPreset.extraLlamaArgs = "--temp 0.7 -c 98304"

        // Leaving Auto untouched when non-preset -c 98304 or -c 0 is active -> must NOT call selectContextLength (preserves override)
        #expect(!ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgNonPreset, effectiveContext: .auto))
        // Explicitly choosing 128K -> MUST call selectContextLength (strips -c 98304, sets .k128)
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgNonPreset, effectiveContext: .k128))

        var cfgNativeMax = cfgNonPreset
        cfgNativeMax.extraLlamaArgs = "-c 0"
        #expect(!ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgNativeMax, effectiveContext: .auto))
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgNativeMax, effectiveContext: .k256))

        // Preset override (-c 262144 with raw .auto or .k64): BOTH keeping .k256 (normalizes to .k256) and dialing back to .auto/.k64 MUST commit
        var cfgManual256 = cfgNonPreset
        cfgManual256.extraLlamaArgs = "-c 262144"
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgManual256, effectiveContext: .k256))
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfgManual256, effectiveContext: .auto))

        var cfg64Manual256 = cfgManual256
        cfg64Manual256.contextLength = .k64
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfg64Manual256, effectiveContext: .k256))
        #expect(ComputeModelBrowserSheet.shouldCommitDraftContextLength(baseConfig: cfg64Manual256, effectiveContext: .k64))
    }

    @Test("R4 & R5: removingContextSizeFlags round-trips backslash/empty tokens losslessly, and CodingAgentEndpointDescriptor honors -c 0 without modelSpec")
    func sanitizerSpecialTokenRoundTripAndCodingAgentC0Parity() throws {
        // R4: Backslash and empty quoted args must round-trip losslessly after stripping -c
        let rawBackslash = #"--foo a\\b -c 262144 --bar 1"#
        let strippedBackslash = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: rawBackslash)
        #expect(try ColabLlamaArgsSanitizer.tokenize(strippedBackslash) == ["--foo", #"a\b"#, "--bar", "1"])

        let rawEmptyArg = #"--foo "" -c 262144 --bar 1"#
        let strippedEmptyArg = ColabLlamaArgsSanitizer.removingContextSizeFlags(from: rawEmptyArg)
        #expect(try ColabLlamaArgsSanitizer.tokenize(strippedEmptyArg) == ["--foo", "", "--bar", "1"])

        // R5: `-c 0` with unknown modelSpec (`maxContextTokens == nil`) overrides raw `.k32` and uses GPU auto (65536 on G4), matching resolvedTargetContextWindow
        var cfgC0 = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgC0.accelerator = .g4
        cfgC0.contextLength = .k32
        cfgC0.extraLlamaArgs = "-c 0"
        let expectedCtx = cfgC0.resolvedTargetContextWindow(measuredVRAMGB: 96.0, modelMaxContextTokens: nil)
        #expect(expectedCtx == 65_536)
        let agentCtx = CodingAgentEndpointDescriptor.resolvedContextWindow(
            actualContextWindow: nil,
            config: cfgC0,
            modelSpec: nil,
            measuredVRAMGB: 96.0
        )
        #expect(agentCtx == expectedCtx, "R5: CodingAgentEndpointDescriptor must match resolvedTargetContextWindow for -c 0 without modelSpec")
    }

    @Test("512K and 1M context length presets: Codable, telemetry formatting, VRAM scaling/clamping, hot-swap & Pi/OpenCode 1M sync")
    @MainActor
    func contextLength512KAnd1MEndToEnd() async throws {
        // 1. Preset token counts, labels, matching, and Codable round-trip
        #expect(ComputeContextLengthOption.k512.tokenCount == 524_288)
        #expect(ComputeContextLengthOption.k512.shortLabel == "512K")
        #expect(ComputeContextLengthOption.m1.tokenCount == 1_048_576)
        #expect(ComputeContextLengthOption.m1.shortLabel == "1M")
        #expect(ComputeContextLengthOption.matching(tokenCount: 524_288) == .k512)
        #expect(ComputeContextLengthOption.matching(tokenCount: 1_048_576) == .m1)
        let encodedM1 = try JSONEncoder().encode(ComputeContextLengthOption.m1)
        #expect(try JSONDecoder().decode(ComputeContextLengthOption.self, from: encodedM1) == .m1)
        let encoded512 = try JSONEncoder().encode(ComputeContextLengthOption.k512)
        #expect(try JSONDecoder().decode(ComputeContextLengthOption.self, from: encoded512) == .k512)

        // 2. Telemetry formatting displays "1M ctx" (not "1024K ctx") and "512K ctx"
        let l10n = L10n(.en)
        #expect(l10n.computeTelemetryContextShort(tokens: 1_048_576) == "1M ctx")
        #expect(l10n.computeTelemetryContextShort(tokens: 1_000_000) == "1M ctx")
        #expect(l10n.computeTelemetryContextShort(tokens: 524_288) == "512K ctx")
        #expect(l10n.computeContextLengthOptionLabel(.k512) == "512K")
        #expect(l10n.computeContextLengthOptionLabel(.m1) == "1M")

        // 3. effectiveContextLengthPreset maps `-c 524288` -> .k512 and `-c 1048576` -> .m1
        var cfgExtra1M = ComputeDraftConfig.defaultConfig(for: .llm)
        cfgExtra1M.accelerator = .g4
        cfgExtra1M.extraLlamaArgs = "-c 1048576"
        #expect(cfgExtra1M.effectiveContextLengthPreset == .m1)
        cfgExtra1M.extraLlamaArgs = "--ctx-size=524288"
        #expect(cfgExtra1M.effectiveContextLengthPreset == .k512)

        // 4. VRAM estimator scales KV smoothly up to 1M and clamps to model.maxContextTokens when lower
        let model1M = ComputeModelSpec(
            id: "test-1m-model",
            recipe: .llm,
            displayName: "Test 1M Model",
            hfRepoID: "org/test-1m-gguf",
            weightsGBByQuant: [.q8_0: 14.0, .q4_K_M: 8.0],
            kvCacheGB: nil,
            hasGGUFFiles: true,
            kvBytesPerToken: 32_768.0, // 32 KiB/tok q8_0 KV -> 8 GiB @ 256K, 32 GiB @ 1M
            maxContextTokens: 1_048_576
        )
        var cfg256 = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg256.accelerator = .g4
        cfg256.quantization = .q8_0
        cfg256.contextLength = .k256
        var cfg1M = cfg256
        cfg1M.contextLength = .m1
        let est256 = try #require(ComputeVRAMEstimator.estimate(config: cfg256, model: model1M, actualMeasuredVRAMGB: 96.0).breakdown)
        let est1M = try #require(ComputeVRAMEstimator.estimate(config: cfg1M, model: model1M, actualMeasuredVRAMGB: 96.0).breakdown)
        #expect(abs(est256.kvCacheGB - 8.0) < 0.2)
        #expect(abs(est1M.kvCacheGB - 32.0) < 0.2)

        let model256Cap = ComputeModelSpec(
            id: "test-256k-cap",
            recipe: .llm,
            displayName: "Test 256K Cap",
            hfRepoID: "org/test-256k-gguf",
            weightsGBByQuant: [.q8_0: 14.0],
            kvCacheGB: nil,
            hasGGUFFiles: true,
            kvBytesPerToken: 32_768.0,
            maxContextTokens: 262_144
        )
        let estClamped = try #require(ComputeVRAMEstimator.estimate(config: cfg1M, model: model256Cap, actualMeasuredVRAMGB: 96.0).breakdown)
        #expect(abs(estClamped.kvCacheGB - 8.0) < 0.2, "1M preset on 256K-native model must clamp KV estimate to 256K")

        // 5. Same-model hot-swap 64K -> 1M propagates 1_048_576 to UI telemetry and Pi / OpenCode JSON on disk
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("himalaya-1m-ctx-\(UUID().uuidString)", isDirectory: true)
        let tempBin = tempHome.appendingPathComponent("bin", isDirectory: true)
        let tempAppSupport = tempHome.appendingPathComponent("app-support", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tempAppSupport, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }
        for exe in ["pi", "opencode"] {
            let exeURL = tempBin.appendingPathComponent(exe)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: exeURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exeURL.path)
        }
        let manager = CodingAgentConfigManager(
            appSupportPaths: AppSupportPaths(rootURL: tempAppSupport),
            homeDirectoryURL: tempHome,
            cliSearchPaths: [tempBin.path],
            logCenter: nil
        )
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        let initialReady = RemoteWorkloadSnapshot(
            epoch: 1,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            measuredVRAMGB: 96.0,
            isProcessAlive: true,
            isHealthy: true,
            measuredTokPerSec: 120.0,
            actualContextWindow: 65_536
        )
        let oneMReady = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            stage: "healthChecking",
            progress: 1.0,
            measuredVRAMGB: 96.0,
            isProcessAlive: true,
            isHealthy: true,
            measuredTokPerSec: 95.0,
            actualContextWindow: 1_048_576
        )
        await backend.setBootstrapSnapshotQueue([initialReady, oneMReady])
        await backend.setSimulatedAllocationVRAMGB(96.0, for: .g4)
        let (vm, _) = makeFixture(backend: backend, codingAgentManager: manager)
        await vm.bootstrapIfNeeded()
        vm.agentPreferences.enabledAgents = [.pi, .opencode]
        vm.agentPreferences.autoImportOnReady = true
        vm.selectAccelerator(.g4)
        vm.selectBuiltInModel(try #require(ComputeModelCatalog.model(id: "qwen25-7b")))
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(false)
        vm.selectContextLength(.k64)
        vm.requestStartRun()
        #expect(await waitUntil { vm.pipelineMachine.isRunning && vm.activeActualContextWindow == 65_536 })

        let target1M = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: vm.effectiveExecutionConfig.modelID,
            quantization: vm.effectiveExecutionConfig.quantization,
            contextLength: .m1,
            displayName: "Qwen2.5-7B"
        )
        let verdict1M = vm.evaluateModelSwap(target1M)
        #expect(verdict1M.isAllowed, "Qwen2.5-7B 64K -> 1M must fit on 96GB G4, got \(verdict1M)")
        let started1M = vm.startModelHotSwap(target: target1M)
        #expect(started1M)
        #expect(await waitUntil { !vm.modelSwapMachine.isBusy && vm.activeActualContextWindow == 1_048_576 })
        #expect(vm.effectiveExecutionConfig.contextLength == .m1)
        let activeDesc = try #require(vm.activeCodingAgentDescriptor)
        #expect(activeDesc.contextWindow == 1_048_576)
        #expect(await waitUntil {
            vm.selectedSlot.lastPublishedCodingAgentDescriptor == activeDesc
        })

        let piModelsURL = tempHome.appendingPathComponent(".pi/agent/models.json")
        let piJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: piModelsURL)) as? [String: Any])
        let piProviders = try #require(piJSON["providers"] as? [String: Any])
        let piProvider = try #require(piProviders[CodingAgentEndpointDescriptor.providerID] as? [String: Any])
        let piModels = try #require(piProvider["models"] as? [[String: Any]])
        #expect(piModels.first?["contextWindow"] as? Int == 1_048_576)

        let ocURL = tempHome.appendingPathComponent(".config/opencode/opencode.json")
        let ocJSON = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: ocURL)) as? [String: Any])
        let ocProviders = try #require(ocJSON["provider"] as? [String: Any])
        let ocProvider = try #require(ocProviders[CodingAgentEndpointDescriptor.providerID] as? [String: Any])
        let ocModels = try #require(ocProvider["models"] as? [String: Any])
        let ocModel = try #require(ocModels[activeDesc.modelAlias] as? [String: Any])
        let ocLimit = try #require(ocModel["limit"] as? [String: Any])
        #expect(ocLimit["context"] as? Int == 1_048_576)
    }

    @Test("Cloudflare 429 hardening: diagnostic extraction strips colab/progress noise, ViewModel enforces 429 cooldown without spamming, and saving Named Tunnel Token normalizes command input & clears cooldown")
    @MainActor
    func cloudflare429DiagnosticExtractionCooldownAndNamedToken() async throws {
        // 1. Diagnostic extraction preserves actual Tunnelstore 429 error even under 256-char timeline cap
        let noisyStderr = """
        HIMALAYA_CF_ERROR_CODE: rate_limited_429
        HIMALAYA_CF_ERROR: quick tunnel provisioning rate-limited by Cloudflare (status 429)
        2026-12-13T02:41:45Z INF Requesting new quick Tunnel on https://api.trycloudflare.com...
        quick tunnel provisioning failed with status 429: [10000] Tunnelstore request failed
        /usr/local/lib/python3.13/dist-packages/IPython/core/interactiveshell.py:3561: UserWarning: To exit: use 'exit', 'quit', or Ctrl-D.
          warn("To exit: use 'exit', 'quit', or Ctrl-D.", stacklevel=1)
        An exception has occurred, use %tb to see the full traceback.
        SystemExit: 1
        [colab] A new version of Colab CLI is available: 0.8.1 (current: 0.8.0)
        [colab] Run 'colab update' to update.
        [colab] To silence this check, set "enable_update_check": false in ~/.config/colab-cli/settings.json
        """
        let noisyStdout = """
        HIMALAYA_CF_PROGRESS:ensure_bin
        HIMALAYA_CF_PROGRESS:attempt_1
        """
        let extracted = try #require(
            ColabCLIRunner.extractCloudflareDiagnosticDetail(
                stdout: noisyStdout,
                stderr: noisyStderr,
                maxCharacters: 256
            )
        )
        #expect(extracted.contains("Tunnelstore request failed") || extracted.contains("status 429"))
        #expect(!extracted.contains("[colab]"))
        #expect(!extracted.contains("HIMALAYA_CF_PROGRESS:"))
        #expect(!extracted.contains("SystemExit: 1"))

        // 2. Named Tunnel Token input normalization strips pasted cloudflared install/run commands
        let rawTok = "eyJhIjoiYWNjdDEiLCJ0IjoidHVubmVsMSIsInMiOiJzZWNyZXQxIn0="
        #expect(ComputeViewModel.normalizeSecretInput(kind: .cloudflareTunnel, rawValue: "  \(rawTok)  ") == rawTok)
        #expect(ComputeViewModel.normalizeSecretInput(kind: .cloudflareTunnel, rawValue: "sudo cloudflared service install \(rawTok)") == rawTok)
        #expect(ComputeViewModel.normalizeSecretInput(kind: .cloudflareTunnel, rawValue: "cloudflared tunnel run --token \(rawTok)") == rawTok)
        #expect(ComputeViewModel.normalizeSecretInput(kind: .cloudflareTunnel, rawValue: "cloudflared tunnel --no-autoupdate run --token=\"\(rawTok)\"") == rawTok)
        #expect(ComputeViewModel.normalizeSecretInput(kind: .huggingFace, rawValue: "hf_token_keep_me") == "hf_token_keep_me")

        // 3. ViewModel 429 cooldown stops rapid retry spamming, then saving Named Tunnel Token immediately clears cooldown & succeeds
        let backend = MockComputeBackendService(simulatedDelayMs: 1)
        await backend.setCloudflareExposureErrorQueue([
            .cloudflareRateLimited429(detail: "quick tunnel provisioning failed with status 429: [10000] Tunnelstore request failed")
        ])
        let namedURL = URL(string: "https://llm.my-custom.example")!
        await backend.setCloudflarePublicURLQueue([namedURL])

        let (vm, _) = makeFixture(backend: backend)
        await vm.bootstrapIfNeeded()
        vm.setMountDrive(false)
        vm.setCloudflareEnabled(true)
        vm.requestStartRun()

        let cfFailed429 = await waitUntil {
            vm.pipelineMachine.isRunning
                && vm.tunnelMachine.isSSHConnected
                && vm.tunnelMachine.state.cloudflarePhase == .failed
                && vm.lastCloudflareFailureWasRateLimit
        }
        #expect(cfFailed429)
        #expect(!vm.hasCFToken)
        #expect(vm.cloudflareRateLimitRemainingSeconds > 0)
        #expect(vm.lastCloudflareErrorDetails?.contains("429") == true)
        let failedTimeline = vm.diagnosticTimeline.last(where: { $0.stage == "cloudflare_failed" })
        #expect(failedTimeline?.detail?.contains("429") == true)

        let attemptsAfter429 = await backend.recordedCloudflareOpenAttempts()
        #expect(attemptsAfter429 == 1)

        // Rapid manual retry while in Quick Tunnel 429 cooldown MUST NOT hammer backend
        vm.retryOrEnableCloudflareChannel()
        try await Task.sleep(for: .milliseconds(50))
        #expect(await backend.recordedCloudflareOpenAttempts() == attemptsAfter429, "Manual Quick Tunnel retry during active 429 cooldown must not hammer api.trycloudflare.com")

        // Saving a Cloudflare Tunnel Token immediately lifts cooldown so Named Tunnel retry proceeds right away
        vm.saveSecret(kind: .cloudflareTunnel, value: "cloudflared service install \(rawTok)")
        let tokenSaved = await waitUntil { vm.hasCFToken }
        #expect(tokenSaved)
        #expect(!vm.lastCloudflareFailureWasRateLimit)
        #expect(vm.cloudflareRateLimitRemainingSeconds == 0)

        vm.retryOrEnableCloudflareChannel()
        let namedActive = await waitUntil {
            vm.tunnelMachine.state.cloudflarePhase == .active
                && vm.activePublicExposure?.publicURL == namedURL
        }
        #expect(namedActive)
        #expect(await backend.recordedCloudflareOpenAttempts() == attemptsAfter429 + 1)
    }
}
