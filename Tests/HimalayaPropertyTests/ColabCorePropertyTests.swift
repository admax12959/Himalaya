import Foundation
import HimalayaCore
import Testing

@Suite("Colab Compute Core Property & Contract Tests")
struct ColabCorePropertyTests {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    // MARK: - 1. Two-Stage VRAM Estimator & Unknown Degradation

    @Test("VRAM estimator uses conservative 39.5 GiB usable for unlocked A100, 79.3 GiB for strict A100, and real nvidia-smi capacity in stage 2")
    func verifyTwoStageVRAMEstimator() throws {
        let model = try #require(ComputeModelCatalog.model(id: "qwen3-32b"))

        // Stage 1A: A100 without require80GB -> conservative 39.5 GiB usable worst-case!
        var unlockedA100 = ComputeDraftConfig.defaultConfig(for: .llm)
        unlockedA100.accelerator = .a100
        unlockedA100.require80GB = false
        unlockedA100.quantization = .q8_0 // 36 + 8 + roundTenth(1.2 + 0.03*36 = 2.3) = 46.3 GiB > 39.5 GiB

        let unlockedEst = ComputeVRAMEstimator.estimate(config: unlockedA100, model: model)
        let unlockedBreakdown = try #require(unlockedEst.breakdown)
        #expect(unlockedBreakdown.phase == .preAllocationEstimate)
        #expect(unlockedBreakdown.isConservativeWorstCase)
        #expect(unlockedBreakdown.capacityGB == 39.5)
        #expect(unlockedBreakdown.systemOverheadGB == 2.3)
        #expect(unlockedBreakdown.requiredGB == 46.3)
        #expect(!unlockedBreakdown.fits)
        #expect(unlockedBreakdown.overflowGB == 6.8)

        // Suggested quantization fix for 39.5 GiB should recommend Q6_K (28 + 8 + 2.0 = 38.0 <= 39.5)
        let fix = ComputeVRAMEstimator.suggestedQuantizationFix(config: unlockedA100, model: model)
        #expect(fix == .q6_K)

        // Stage 1B: A100 with require80GB -> 79.3 GiB usable capacity, Q8_0 fits cleanly
        var strictA100 = unlockedA100
        strictA100.require80GB = true
        let strictEst = ComputeVRAMEstimator.estimate(config: strictA100, model: model)
        let strictBreakdown = try #require(strictEst.breakdown)
        #expect(strictBreakdown.phase == .preAllocationEstimate)
        #expect(!strictBreakdown.isConservativeWorstCase)
        #expect(strictBreakdown.capacityGB == 79.3)
        #expect(strictBreakdown.fits)
        #expect(strictBreakdown.freeGB == 33.0)

        // Stage 2: Measured nvidia-smi overrides conservative 39.5 GiB when real 80 GB card is allocated
        let measured80 = ComputeVRAMEstimator.estimate(
            config: unlockedA100,
            model: model,
            actualMeasuredVRAMGB: 80.0
        )
        let measuredBreakdown = try #require(measured80.breakdown)
        #expect(measuredBreakdown.phase == .measuredNvidiaSMI)
        #expect(!measuredBreakdown.isConservativeWorstCase)
        #expect(measuredBreakdown.capacityGB == 80.0)
        #expect(measuredBreakdown.fits)

        // Stage 2 with invalid/zero measured value falls back fail-closed to stage 1 conservative estimate
        let invalidMeasured = ComputeVRAMEstimator.estimate(
            config: unlockedA100,
            model: model,
            actualMeasuredVRAMGB: 0.0
        )
        #expect(invalidMeasured.phase == .preAllocationEstimate)
        #expect(invalidMeasured.capacityGB == 39.5)
    }

    @Test("VRAM estimator degrades to .unknown when model metadata is missing or incomplete")
    func verifyUnknownVRAMMetadataDegradation() {
        let cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        let nilModelEst = ComputeVRAMEstimator.estimate(config: cfg, model: nil)
        #expect(nilModelEst.isUnknown)
        #expect(nilModelEst.breakdown == nil)
        #expect(nilModelEst.capacityGB == 79.3)

        let incompleteModel = ComputeModelSpec(
            id: "custom-gguf",
            recipe: .llm,
            displayName: "Custom Model",
            hfRepoID: "org/custom-model",
            requiresHFToken: false,
            weightsGBByQuant: nil,
            kvCacheGB: nil
        )
        let incompleteEst = ComputeVRAMEstimator.estimate(config: cfg, model: incompleteModel)
        #expect(incompleteEst.isUnknown)
    }

    // MARK: - 2. Accelerator --high-mem Contract (L4 / G4 / H100 Strictly Forbidden)

    @Test("L4, G4, and H100 strictly forbid --high-mem across ColabAccelerator, ComputeDraftConfig, and ComputeAllocationRequest")
    func verifyG4AndH100ForbidHighMem() {
        #expect(ColabAccelerator.t4.supportsHighMem)
        #expect(!ColabAccelerator.l4.supportsHighMem)
        #expect(ColabAccelerator.a100.supportsHighMem)
        #expect(!ColabAccelerator.h100.supportsHighMem)
        #expect(!ColabAccelerator.g4.supportsHighMem)

        for gpu in [ColabAccelerator.l4, ColabAccelerator.h100, ColabAccelerator.g4] {
            #expect(!gpu.effectiveHighMemFlag(requested: true))
            #expect(!gpu.effectiveHighMemFlag(requested: false))

            var draft = ComputeDraftConfig.defaultConfig(for: .llm)
            draft.accelerator = gpu
            draft.requestHighMem = true
            draft.require80GB = true
            #expect(!draft.effectiveHighMem)
            #expect(!draft.effectiveRequire80GB)

            let req = ComputeAllocationRequest(
                accountID: "acct-1",
                sessionName: "himalaya-run-1",
                accelerator: gpu,
                requestHighMem: true,
                require80GB: true
            )
            #expect(!req.requestHighMem)
            #expect(!req.require80GB)
            #expect(!req.requiresBlockingVRAMProbe)
        }

        // T4/A100 preserve high-mem when requested; blocking VRAM probe applies ONLY to strict 80GB A100
        for gpu in [ColabAccelerator.t4, ColabAccelerator.a100] {
            let req = ComputeAllocationRequest(
                accountID: "acct-1",
                sessionName: "himalaya-run-2",
                accelerator: gpu,
                requestHighMem: true,
                require80GB: gpu == .a100
            )
            #expect(req.requestHighMem)
            #expect(req.require80GB == (gpu == .a100))
            #expect(req.requiresBlockingVRAMProbe == (gpu == .a100))
        }
        let nonStrictA100 = ComputeAllocationRequest(
            accountID: "acct-1",
            sessionName: "himalaya-run-3",
            accelerator: .a100,
            requestHighMem: false,
            require80GB: false
        )
        #expect(!nonStrictA100.requiresBlockingVRAMProbe)
    }

    // MARK: - 3. Monotonic runID Storm Isolation

    @Test("Monotonic runID drops 100 stale async callbacks across pipeline lifecycle with zero state corruption")
    func verifyMonotonicRunIDStormDropsAllStaleCallbacks() {
        var machine = ColabPipelineMachine()
        _ = machine.transition(.startNewRun)
        let firstRunID = machine.activeRunID
        #expect(firstRunID == 1)

        // Cancel first run and start a second run
        _ = machine.transition(.requestCancel)
        let cancelRunID = machine.activeRunID
        #expect(cancelRunID == 2)
        _ = machine.transition(.cancelVerified(runID: cancelRunID, failureAfterCleanup: nil))
        #expect(machine.state == .idle)

        _ = machine.transition(.startNewRun)
        let secondRunID = machine.activeRunID
        #expect(secondRunID == 3)
        _ = machine.transition(.preflightPassed(runID: secondRunID))
        _ = machine.transition(.allocationSucceeded(runID: secondRunID, endpoint: "m-s-live", requiresDriveMount: false))
        _ = machine.transition(.bootstrapSucceeded(runID: secondRunID))
        _ = machine.transition(.exposeSucceeded(runID: secondRunID))
        #expect(machine.state == .ready(runID: secondRunID, endpoint: "m-s-live", readyConfirmationActive: true))

        // Inject 100 stale callbacks from old/future runIDs
        let snapshot = machine.state
        for offset in 0..<100 {
            let staleID: UInt64 = (offset % 2 == 0) ? firstRunID : (secondRunID + UInt64(offset + 1))
            #expect(machine.transition(.tunnelDropped(runID: staleID, manual: false)).isEmpty)
            #expect(machine.transition(.remoteSessionLost404(runID: staleID, costCU: 9.9)).isEmpty)
            #expect(machine.transition(.readyConfirmationElapsed(runID: staleID)).isEmpty)
            #expect(machine.transition(.proxyGuardBlockedAssign(runID: staleID, costCU: 9.9)).isEmpty)
            // Late stale allocationSucceeded keeps state unchanged while emitting immediate orphan release!
            let lateEP = "m-s-late-orphan-\(offset)"
            let lateEffs = machine.transition(.allocationSucceeded(runID: staleID, endpoint: lateEP, requiresDriveMount: false))
            #expect(lateEffs == [.releaseRejectedEndpoint(endpoint: lateEP)])
            #expect(machine.state == snapshot)
        }
        #expect(machine.isReadyConfirmationActive)

        // Verify canceling during `.allocating` emits `.abortAllocationAndReconcile` and late arrival releases orphan
        var allocCancel = ColabPipelineMachine()
        _ = allocCancel.transition(.startNewRun)
        let allocRunID = allocCancel.activeRunID
        _ = allocCancel.transition(.preflightPassed(runID: allocRunID))
        let cancelEffs = allocCancel.transition(.requestCancel)
        let cancelRun = allocCancel.activeRunID
        #expect(allocCancel.state == .canceling(runID: cancelRun, kind: .inFlightAllocation))
        #expect(cancelEffs == [.abortAllocationAndReconcile(runID: cancelRun)])
        let orphanEffs = allocCancel.transition(.allocationSucceeded(runID: allocRunID, endpoint: "m-s-late-1", requiresDriveMount: true))
        #expect(orphanEffs == [.releaseRejectedEndpoint(endpoint: "m-s-late-1")])
        #expect(allocCancel.state == .canceling(runID: cancelRun, kind: .inFlightAllocation))
    }

    // MARK: - 4. Fail-Closed Launch Gate Priority & Port 8080 Guard

    @Test("ComputeLaunchGateEvaluator enforces fail-closed priority across offline, PySocks, keyring, account, SSH, HF token, port 8080, balance floor, VRAM, and unknown metadata")
    func verifyFailClosedLaunchGatePriorities() throws {
        let qwen = try #require(ComputeModelCatalog.model(id: "qwen3-32b"))
        let fluxDev = try #require(ComputeModelCatalog.model(id: "flux-dev"))
        let activeAccount = ComputeAccountSummary(
            id: "a1",
            email: "dev@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: 50.0,
            lastSyncedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let guards = ComputeGuardsConfig(maxRunMinutes: 120, balanceFloorCU: 5.0)
        let validLLM = ComputeDraftConfig.defaultConfig(for: .llm, guards: guards)

        // 1. Offline blocks first
        let offline = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: false, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(offline == .blocked(.networkOffline))

        // 2. socks5Only without PySocks fails closed
        let noPySocks = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, requiresPySocksForProxy: true, hasPySocks: false,
                isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(noPySocks == .blocked(.socks5MissingPySocks))

        // 3. Keyring locked
        let locked = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: false, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(locked == .blocked(.keyringLocked))

        // 4. RSA-only SSH key blocked
        let rsaOnly = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .rsaOnly, hasHFToken: true
            )
        )
        #expect(rsaOnly == .blocked(.sshKeyUnsupported(.rsaOnly)))

        // 5. Gated model without HF token blocked
        var comfyDraft = ComputeDraftConfig.defaultConfig(for: .comfyui, guards: guards)
        comfyDraft.modelID = "flux-dev"
        let missingHF = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: comfyDraft, model: fluxDev, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: false
            )
        )
        #expect(missingHF == .blocked(.missingHFToken(modelName: "FLUX.1-dev")))

        // 6. Port 8080 forbidden
        var port8080Draft = validLLM
        port8080Draft.localPort = 8080
        let badPort = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: port8080Draft, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(badPort == .blocked(.invalidPort(.reservedByColab8080)))

        // 7a. Unknown balance (lastKnownBalanceCU == nil) fails closed when balanceFloorCU > 0
        var unknownBalanceAcct = activeAccount
        unknownBalanceAcct.lastKnownBalanceCU = nil
        let unknownBalance = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: unknownBalanceAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(unknownBalance == .blocked(.balanceUnknown(floorCU: 5.0)))

        // 7b. Unknown balance is allowed ONLY when balanceFloorCU == 0 (floor guard explicitly disabled)
        let zeroFloorGuards = ComputeGuardsConfig(maxRunMinutes: 120, balanceFloorCU: 0.0)
        let unknownBalanceZeroFloor = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: zeroFloorGuards, activeAccount: unknownBalanceAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        if case .ready(let rate, let runnable) = unknownBalanceZeroFloor {
            #expect(rate == ColabAccelerator.a100.estimatedCUPerHour)
            #expect(runnable == nil)
        } else {
            Issue.record("Expected ready with nil runnableSeconds when floorCU == 0, got \(unknownBalanceZeroFloor)")
        }

        // 7c. Balance at or below floor blocked
        var lowAcct = activeAccount
        lowAcct.lastKnownBalanceCU = 5.0
        let lowBalance = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: lowAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(lowBalance == .blocked(.balanceBelowFloor(balanceCU: 5.0, floorCU: 5.0)))

        // 8. Unknown VRAM metadata requires confirmation (does not silently claim ready)
        let unknownVerdict = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: nil, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(unknownVerdict.requiresConfirmation)
        #expect(!unknownVerdict.isBlocked)

        // 9. Happy path ready with usable CU = 50 - 5 = 45 CU at A100 rate (13.10 CU/h -> ~12,366s)
        let ok = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: activeAccount,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        guard case .ready(let rate, let runnableSec) = ok else {
            Issue.record("Expected ready verdict, got \(ok)")
            return
        }
        #expect(rate == ColabAccelerator.a100.estimatedCUPerHour)
        let seconds = try #require(runnableSec)
        #expect(seconds > 12_000 && seconds < 13_000)
    }

    // MARK: - 5. Session Provenance, History Takeover Flag & TLA+ Spec Contract

    @Test("ColabServerSession classifies unnamed [?] and external sessions accurately and ComputeRunHistoryEntry blocks takeover loading")
    func verifySessionProvenanceAndHistoryTakeoverContract() {
        let unnamed = ColabServerSession(
            endpoint: "m-s-999",
            sessionName: nil,
            accelerator: .t4,
            hardwareLabel: "T4",
            isHighMem: false,
            origin: .unnamedExternal,
            estimatedCUPerHour: 1.9,
            ageMinutes: 15,
            accountID: "acct-1"
        )
        #expect(unnamed.isExternal)
        #expect(unnamed.isUnnamed)

        let managed = ColabServerSession(
            endpoint: "m-s-100",
            sessionName: "himalaya-llm-1",
            accelerator: .a100,
            hardwareLabel: "A100",
            isHighMem: true,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 11.8,
            ageMinutes: 5,
            accountID: "acct-1"
        )
        #expect(!managed.isExternal)
        #expect(!managed.isUnnamed)

        let draft = ComputeDraftConfig.defaultConfig(for: .notebook)
        let takeoverEntry = ComputeRunHistoryEntry(
            title: "Takeover T4",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 300,
            estimatedCostCU: 0.16,
            outcome: .stoppedWithoutSaving,
            recipe: .notebook,
            draftSnapshot: draft,
            wasExternalTakeover: true,
            externalEndpoint: "m-s-999"
        )
        #expect(!takeoverEntry.canLoadIntoComposer)

        let normalEntry = ComputeRunHistoryEntry(
            title: "Qwen3-32B",
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            durationSeconds: 1800,
            estimatedCostCU: 5.9,
            outcome: .stoppedAndSaved,
            recipe: .llm,
            draftSnapshot: ComputeDraftConfig.defaultConfig(for: .llm),
            wasExternalTakeover: false
        )
        #expect(normalEntry.canLoadIntoComposer)

        // Empty fuse.drive mount without MyDrive fails closed
        let emptyMount = ComputeDriveMountResult(
            isMounted: true,
            mountPoint: "/content/drive",
            verifiedViaProcMounts: true,
            hasMyDriveDirectory: false
        )
        #expect(!emptyMount.isMounted)
        #expect(emptyMount.mountPoint == nil)

        let validMount = ComputeDriveMountResult(
            isMounted: true,
            mountPoint: "/content/drive",
            verifiedViaProcMounts: true,
            hasMyDriveDirectory: true
        )
        #expect(validMount.isMounted)
        #expect(validMount.mountPoint == "/content/drive")

        // Verify activeAccountNotAdopted error case & confirmingStop -> idle -> attaching supersede & restart detach surfacing
        #expect(ComputeBackendError.activeAccountNotAdopted != .keyringUnavailable)

        var banner = OrphanInstancesBannerMachine()
        _ = banner.transition(.sessionsRefreshed(endpoints: ["m-s-1", "m-s-2"]))
        _ = banner.transition(.armStop(endpoint: "m-s-1"))
        #expect(banner.rowPhase(for: "m-s-1")?.isConfirmingStop == true)
        let attachEffs = banner.transition(.requestAttach(endpoint: "m-s-1", pipelineBusy: false))
        #expect(attachEffs == [.cancelRowConfirmExpiry(endpoint: "m-s-1"), .startPipelineExternalTakeover(endpoint: "m-s-1")])
        #expect(banner.rowPhase(for: "m-s-1") == .attaching)

        // Detaching an untracked appRestartRecovery endpoint surfaces it into the banner as `.idle` and expands
        var restartBanner = OrphanInstancesBannerMachine()
        #expect(restartBanner.bannerPhase == .hidden)
        _ = restartBanner.transition(.surfaceDetachedSession(endpoint: "m-s-prev-42"))
        #expect(restartBanner.bannerPhase == .expanded)
        #expect(restartBanner.rowPhase(for: "m-s-prev-42") == .idle)
    }

    @Test("specs/HimalayaMachines.tla contains active CombinedColabSpec with hardened transitions and zero vacuous => TRUE tautologies")
    func verifyTLAPlusCombinedColabSpecSync() throws {
        let tlaPath = repoRoot.appendingPathComponent("specs/HimalayaMachines.tla")
        let tla = try String(contentsOf: tlaPath, encoding: .utf8)
        #expect(!tla.contains("=> TRUE"))
        #expect(tla.contains("CombinedColabInit =="))
        #expect(tla.contains("CombinedColabNext =="))
        #expect(tla.contains("CombinedColabSpec =="))
        #expect(tla.contains("CombinedColabSafetyInvariant =="))
        #expect(tla.contains("colabPendingDriveMount"))
        #expect(tla.contains("colabDriveAfterBootstrap"))
        #expect(tla.contains("ColabAllocationExhaustedVRAM("))
        #expect(tla.contains("ColabExposeProxyGuardBlocked("))
        #expect(tla.contains("ColabExposeTunnelReconnectFailed("))
        #expect(tla.contains("ColabReattachFailed404("))
        #expect(tla.contains("ColabReattachProxyGuardBlocked("))
        #expect(tla.contains("ColabCancelUnverified("))
        #expect(tla.contains("ColabDriveSkipped =="))
        #expect(tla.contains("CombinedSniperColabSpec =="))
        #expect(tla.contains("SniperPipelineMutex =="))
        #expect(tla.contains("SniperWindowGuard =="))
        #expect(tla.contains("SniperCircuitBreaker =="))
        #expect(tla.contains("SniperLiveness =="))
        #expect(tla.contains("SniperSafetyInvariant =="))
        #expect(tla.contains("\"channelUnavailable\""))
        #expect(tla.contains("ColabTunnelSSHPhases =="))
        #expect(tla.contains("ColabTunnelCFPhases =="))
        #expect(tla.contains("ColabRetryExpose("))
        #expect(tla.contains("ColabChannelUnavailableRecovered("))
        #expect(tla.contains("ColabChannelUnavailable404("))
        #expect(tla.contains("ColabDualChannelIsolateFault("))
        #expect(tla.contains("ColabReadySoleChannelUnavailable("))
        #expect(tla.contains("ModelSwapInit =="))
        #expect(tla.contains("ModelSwapNext =="))
        #expect(tla.contains("ModelSwapSpec =="))
        #expect(tla.contains("SwapNeverStopsGPU =="))
        #expect(tla.contains("OldModelServingMonotonic =="))
        #expect(tla.contains("SwapOnlyWhenPipelineRunning =="))
        #expect(tla.contains("NoStuckCanceling =="))
        #expect(tla.contains("ModelSwapSafetyInvariant =="))
        #expect(tla.contains("PreflightSpec =="))
        #expect(tla.contains("PreflightSafetyInvariant =="))
        #expect(tla.contains("OrphanSessionsRefreshedDuringReattach =="))
        #expect(tla.contains("ColabReadyChannelRestart("))
        #expect(tla.contains("SniperUpdateCadenceExpired =="))
        #expect(tla.contains("sniperConsecutiveThrottleOr412"))
        // Phase 0/1/2 HA TLA+ sync guards
        #expect(tla.contains("\"workloadFailed\""))
        #expect(tla.contains("ColabRetryBootstrap("))
        #expect(tla.contains("ColabRetryDriveMount("))
        #expect(tla.contains("ColabDualChannelSingleRecovery("))
        #expect(tla.contains("ColabNetworkOrWakeForceReconnect("))
        #expect(tla.contains("ColabBackgroundReconnectTick("))
        #expect(tla.contains("ColabPrepareForAppTermination =="))
        #expect(tla.contains("CombinedColabFairSpec =="))
        #expect(tla.contains("CombinedColabRecoveryLiveness =="))
        #expect(tla.contains("\"reconciling\""))
        #expect(tla.contains("swapRolledBack"))
        #expect(tla.contains("SwapReconcileCompleted("))
    }

    // MARK: - 6. ColabPipelineMachine P0/P1/P2 Hardening Regressions

    @Test("Deadlock A & B regressions: .startReattach succeeds from .failed/.sessionLost and .reattaching failures release orphan banner lock")
    func verifyPipelineDeadlockAAndBFixes() {
        // Deadlock A: startReattach from .failed and .sessionLost (matches !isBusy)
        for terminalState in [
            ColabPipelineMachine.State.failed(reason: .allocationCapacity503),
            ColabPipelineMachine.State.sessionLost(endpoint: "m-s-old", reason: .remoteNotFound404, costCU: 1.2)
        ] {
            var machine = ColabPipelineMachine(state: terminalState)
            #expect(!machine.isBusy)
            let effs = machine.transition(.startReattach(endpoint: "m-s-ext-1", origin: .externalTakeover))
            #expect(effs == [.reattachTunnel(runID: machine.activeRunID, endpoint: "m-s-ext-1", origin: .externalTakeover)])
            #expect(machine.state == .reattaching(runID: machine.activeRunID, endpoint: "m-s-ext-1", origin: .externalTakeover))
        }

        // Deadlock B1: externalTakeover 404 (via reattachFailed & remoteSessionLost404) releases banner row
        do {
            var m = ColabPipelineMachine()
            _ = m.transition(.startReattach(endpoint: "m-s-ext-1", origin: .externalTakeover))
            let rid = m.activeRunID
            let effs = m.transition(.reattachFailed(runID: rid, isNotFound404: true))
            #expect(m.state == .sessionLost(endpoint: "m-s-ext-1", reason: .remoteNotFound404, costCU: 0.0))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-ext-1"),
                .markExternalSessionTakenOver(endpoint: "m-s-ext-1"),
                .recordSessionLost(endpoint: "m-s-ext-1", reason: .remoteNotFound404, costCU: 0.0)
            ])
        }
        do {
            var m = ColabPipelineMachine()
            _ = m.transition(.startReattach(endpoint: "m-s-ext-2", origin: .externalTakeover))
            let rid = m.activeRunID
            let effs = m.transition(.remoteSessionLost404(runID: rid, costCU: 0.0))
            #expect(m.state == .sessionLost(endpoint: "m-s-ext-2", reason: .remoteNotFound404, costCU: 0.0))
            #expect(effs.contains(.markExternalSessionTakenOver(endpoint: "m-s-ext-2")))
        }

        // Deadlock B2: externalTakeover proxyGuardBlockedAssign releases `.attaching` back to `.idle` via restoreExternalSessionAfterDetach
        do {
            var m = ColabPipelineMachine()
            _ = m.transition(.startReattach(endpoint: "m-s-ext-3", origin: .externalTakeover))
            let rid = m.activeRunID
            let effs = m.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 0.5))
            #expect(m.state == .sessionLost(endpoint: "m-s-ext-3", reason: .proxyGuardBlockedAssign, costCU: 0.5))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-ext-3"),
                .restoreExternalSessionAfterDetach(endpoint: "m-s-ext-3", origin: .externalTakeover, costCU: 0.0),
                .recordSessionLost(endpoint: "m-s-ext-3", reason: .proxyGuardBlockedAssign, costCU: 0.5)
            ])
        }
    }

    @Test("Pipeline P0 regressions: .exposing loss handling, .canceling isStarting/isCanceling + all 4 cancelUnverified branches, 3rd VRAM verified stop, same-runID late allocation, 5x reconnect cost & banner surfacing, empty endpoint & driveMountTimedOut")
    func verifyPipelineHardeningRegressions() {
        // 1. .exposing handles .proxyGuardBlockedAssign & .tunnelReconnectFailed (never freezes billed VM)
        do {
            var m = ColabPipelineMachine(state: .exposing(runID: 10, endpoint: "m-s-exp-1"))
            let effs = m.transition(.proxyGuardBlockedAssign(runID: 10, costCU: 2.25))
            #expect(m.state == .sessionLost(endpoint: "m-s-exp-1", reason: .proxyGuardBlockedAssign, costCU: 2.25))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-exp-1"),
                .restoreExternalSessionAfterDetach(endpoint: "m-s-exp-1", origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: "m-s-exp-1", reason: .proxyGuardBlockedAssign, costCU: 2.25)
            ])
        }
        do {
            var m = ColabPipelineMachine(state: .exposing(runID: 11, endpoint: "m-s-exp-2"))
            let effs = m.transition(.tunnelReconnectFailed(runID: 11, isNotFound404: false, costCU: 1.75))
            // Preserve-GPU-First: non-404 tunnel failure moves to .channelUnavailable without killing GPU!
            #expect(m.state == .channelUnavailable(runID: 11, endpoint: "m-s-exp-2"))
            #expect(effs.isEmpty)
            #expect(m.isBilling && m.isRemoteBilled && m.isBusy && m.isRunning && m.isChannelUnavailable)
            #expect(m.activeEndpoint == "m-s-exp-2")
        }

        // 2. .canceling is NOT isStarting, IS isCanceling, and exits on .cancelUnverified across all 4 kinds
        let cancelCases: [(ColabCancelKind, ColabPipelineMachine.State, Bool)] = [
            (.newRunPreBilling, .idle, false),
            (.inFlightAllocation, .failed(reason: .stopUnverified(endpoint: "")), false),
            (.newRunBilled(endpoint: "m-s-billed", failureAfterCleanup: .bootstrapFailed), .failed(reason: .stopUnverified(endpoint: "m-s-billed")), false),
            (.reattachDetachment(endpoint: "m-s-ext", origin: .externalTakeover), .idle, true)
        ]
        for (kind, expectedState, expectsRestore) in cancelCases {
            var m = ColabPipelineMachine(state: .canceling(runID: 20, kind: kind))
            #expect(!m.isStarting, ".canceling must not be isStarting so double-Esc never kills stop verification")
            #expect(m.isCanceling)
            let effs = m.transition(.cancelUnverified(runID: 20))
            #expect(m.state == expectedState)
            if expectsRestore {
                #expect(effs == [.restoreExternalSessionAfterDetach(endpoint: "m-s-ext", origin: .externalTakeover, costCU: 0.0)])
            } else {
                #expect(effs.isEmpty)
            }
        }

        // 3. 3rd 40GB VRAM rejection routes through verified stop in .canceling(.newRunBilled(..., .allocationExhausted))
        do {
            var m = ColabPipelineMachine(state: .allocating(runID: 30, attempt: 3))
            let effs = m.transition(.allocationInsufficientVRAM(runID: 30, rejectedEndpoint: "m-s-40gb-3"))
            let cancelRunID = m.activeRunID
            #expect(m.state == .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: "m-s-40gb-3", failureAfterCleanup: .allocationExhausted)))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-40gb-3"),
                .stopAndVerifySession(runID: cancelRunID, endpoint: "m-s-40gb-3", saveToDrive: false, reason: .errorCleanup)
            ])
            _ = m.transition(.cancelVerified(runID: cancelRunID, failureAfterCleanup: nil))
            #expect(m.state == .failed(reason: .allocationExhausted))
        }

        // 4. Same-runID late allocation in non-.allocating active state immediately releases distinct orphan endpoint
        do {
            var m = ColabPipelineMachine(state: .bootstrapping(runID: 40, endpoint: "m-s-primary"))
            let orphanEffs = m.transition(.allocationSucceeded(runID: 40, endpoint: "m-s-duplicate", requiresDriveMount: false))
            #expect(orphanEffs == [.releaseRejectedEndpoint(endpoint: "m-s-duplicate")])
            #expect(m.state == .bootstrapping(runID: 40, endpoint: "m-s-primary"))
            // Duplicate for the ALREADY-active endpoint is a safe no-op (never kills active VM)
            let sameEpEffs = m.transition(.allocationSucceeded(runID: 40, endpoint: "m-s-primary", requiresDriveMount: false))
            #expect(sameEpEffs.isEmpty)
        }

        // 5. 5th non-404 SSH reconnect exhaustion preserves GPU in .channelUnavailable; 404 enters .sessionLost sanitizing NaN
        do {
            var m = ColabPipelineMachine(state: .recoveringTunnel(runID: 50, endpoint: "m-s-live-gpu", attempt: 5))
            let effs = m.transition(.tunnelReconnectFailed(runID: 50, isNotFound404: false, costCU: 7.4))
            #expect(m.state == .channelUnavailable(runID: 50, endpoint: "m-s-live-gpu"))
            #expect(effs.isEmpty)
            #expect(m.isRemoteBilled && m.isBusy && m.activeEndpoint == "m-s-live-gpu")

            var nanMachine = ColabPipelineMachine(state: .recoveringTunnel(runID: 51, endpoint: "m-s-nan", attempt: 5))
            let nanEffs = nanMachine.transition(.tunnelReconnectFailed(runID: 51, isNotFound404: true, costCU: .nan))
            #expect(nanMachine.state == .sessionLost(endpoint: "m-s-nan", reason: .remoteNotFound404, costCU: 0.0))
            #expect(nanEffs.contains(.recordSessionLost(endpoint: "m-s-nan", reason: .remoteNotFound404, costCU: 0.0)))
        }

        // 6. Empty/whitespace endpoint in .allocating fails closed instead of deadlocking
        do {
            var m = ColabPipelineMachine(state: .allocating(runID: 60, attempt: 1))
            let effs = m.transition(.allocationSucceeded(runID: 60, endpoint: "   ", requiresDriveMount: false))
            #expect(effs.isEmpty)
            #expect(m.state == .failed(reason: .allocationCapacity503))
        }

        // 7. Phase 0 Preserve-GPU-First: .driveMountTimedOut enters .workloadFailed keeping GPU alive (NEVER auto-unassigns!)
        do {
            var m = ColabPipelineMachine(state: .mountingDrive(runID: 70, endpoint: "m-s-drv"))
            let effs = m.transition(.driveMountTimedOut(runID: 70))
            #expect(m.state == .workloadFailed(runID: 70, endpoint: "m-s-drv", reason: .driveMountTimedOut))
            #expect(effs.isEmpty)
            #expect(m.isBilling && m.isWorkloadFailed && m.activeEndpoint == "m-s-drv")
        }
    }

    // MARK: - 7. ColabTunnelMachine Dual-Channel Independence & Isolation Regressions

    @Test("ColabTunnelMachine starts SSH and Cloudflare in parallel, notifies ready on first usable channel, isolates single-channel faults, and allows independent retry from channelUnavailable")
    func verifyTunnelDualChannelIndependenceAndIsolation() {
        // Case A: Parallel open -> Cloudflare succeeds FIRST even while SSH fails -> immediately ready!
        do {
            var tunnel = ColabTunnelMachine()
            let openEffs = tunnel.transition(.open(endpoint: "m-s-dual-1", enableSSH: true, enableCloudflare: true))
            let sshGen1 = tunnel.activeGeneration
            let cfGen1 = tunnel.activeCloudflareGeneration
            #expect(sshGen1 >= 1 && cfGen1 >= 1)
            #expect(openEffs == [
                .spawnLocalSSHForward(generation: sshGen1, endpoint: "m-s-dual-1", attempt: 0),
                .startCloudflareTunnel(generation: cfGen1, endpoint: "m-s-dual-1")
            ])
            #expect(tunnel.state == .active(endpoint: "m-s-dual-1", ssh: .connecting, cloudflare: .starting))

            // SSH startup times out/fails immediately while CF is still starting -> CF is untouched, background SSH recovery scheduled
            let sshFailEffs = tunnel.transition(.sshFailed(generation: sshGen1))
            #expect(sshFailEffs == [
                .terminateLocalSSHForward,
                .scheduleBackgroundReconnect(endpoint: "m-s-dual-1", attempt: 1, delaySeconds: 30.0)
            ])
            #expect(tunnel.state == .active(endpoint: "m-s-dual-1", ssh: .failed, cloudflare: .starting))
            #expect(!tunnel.areAllChannelsUnavailable)

            // Cloudflare finishes -> immediately notifies ready!
            let cfReadyEffs = tunnel.transition(.cloudflareReady(generation: cfGen1))
            #expect(cfReadyEffs == [.notifyTunnelReady(endpoint: "m-s-dual-1")])
            #expect(tunnel.isCloudflareActive && tunnel.isAnyChannelUsable && !tunnel.isSSHConnected)

            // User retries Local SSH independently while Cloudflare stays active (resets background reconnect)!
            let retrySSHEffs = tunnel.transition(.requestManualReconnect)
            let sshGen2 = tunnel.activeGeneration
            #expect(sshGen2 > sshGen1)
            #expect(retrySSHEffs == [
                .cancelBackgroundReconnect,
                .spawnLocalSSHForward(generation: sshGen2, endpoint: "m-s-dual-1", attempt: 0)
            ])
            #expect(tunnel.isCloudflareActive)

            // SSH connects -> BOTH channels now live; no duplicate notifyTunnelReady
            let sshUpEffs = tunnel.transition(.connectionEstablished(generation: sshGen2))
            #expect(sshUpEffs.isEmpty)
            #expect(tunnel.isSSHConnected && tunnel.isCloudflareActive)

            // Dropping SSH while CF is active auto-reconnects SSH WITHOUT disrupting CF or notifying all-channels-recovering
            let dropSSHEffs = tunnel.transition(.connectionDropped(generation: sshGen2))
            let sshGen3 = tunnel.activeGeneration
            #expect(dropSSHEffs == [
                .terminateLocalSSHForward,
                .spawnLocalSSHForward(generation: sshGen3, endpoint: "m-s-dual-1", attempt: 1)
            ])
            #expect(tunnel.isCloudflareActive && tunnel.isAnyChannelUsable)

            // Stale cfGeneration failure is dropped; matching CF failure while SSH is reconnecting notifies recovering (not unavailable)
            #expect(tunnel.transition(.cloudflareFailed(generation: cfGen1 + 99)).isEmpty)
            let cfDropEffs = tunnel.transition(.cloudflareFailed(generation: cfGen1))
            #expect(cfDropEffs == [.closeCloudflareTunnel, .notifyAllChannelsRecovering(endpoint: "m-s-dual-1")])
            #expect(tunnel.state == .active(endpoint: "m-s-dual-1", ssh: .reconnecting(attempt: 1), cloudflare: .failed))
        }

        // Case B: Both channels fail -> stays `.active` (`areAllChannelsUnavailable == true`, NEVER `.sessionLost`), then recovers via CF or SSH!
        do {
            var tunnel = ColabTunnelMachine()
            _ = tunnel.transition(.open(endpoint: "m-s-dual-2", enableSSH: true, enableCloudflare: true))
            let sshGen = tunnel.activeGeneration
            let cfGen = tunnel.activeCloudflareGeneration

            _ = tunnel.transition(.cloudflareFailed(generation: cfGen))
            #expect(!tunnel.areAllChannelsUnavailable) // SSH still connecting

            let bothDownEffs = tunnel.transition(.sshFailed(generation: sshGen))
            #expect(bothDownEffs == [
                .terminateLocalSSHForward,
                .notifyAllChannelsUnavailable(endpoint: "m-s-dual-2"),
                .scheduleBackgroundReconnect(endpoint: "m-s-dual-2", attempt: 1, delaySeconds: 30.0)
            ])
            #expect(tunnel.areAllChannelsUnavailable)
            #expect(!tunnel.isSessionLost)

            // Retry Cloudflare from unavailable -> notifies pipeline recovering AND succeeds -> emits `.notifyTunnelReady`!
            let cfRetryEffs = tunnel.transition(.requestCloudflareEnable)
            let cfGen2 = tunnel.activeCloudflareGeneration
            #expect(cfRetryEffs == [
                .startCloudflareTunnel(generation: cfGen2, endpoint: "m-s-dual-2"),
                .notifyAllChannelsRecovering(endpoint: "m-s-dual-2")
            ])
            let recoverEffs = tunnel.transition(.cloudflareReady(generation: cfGen2))
            #expect(recoverEffs == [.notifyTunnelReady(endpoint: "m-s-dual-2")])
            #expect(tunnel.isCloudflareActive && tunnel.isAnyChannelUsable)

            // Closing Cloudflare when SSH is `.failed` emits `.notifyAllChannelsUnavailable`
            let closeCFEffs = tunnel.transition(.closeCloudflare)
            #expect(closeCFEffs == [.closeCloudflareTunnel, .notifyAllChannelsUnavailable(endpoint: "m-s-dual-2")])
            #expect(tunnel.areAllChannelsUnavailable)

            // Re-opening directly from `.active` (`areAllChannelsUnavailable`) without `.resetForNewSession` succeeds cleanly!
            let reopenEffs = tunnel.transition(.open(endpoint: "m-s-dual-2", enableSSH: true, enableCloudflare: true))
            let sshGen3 = tunnel.activeGeneration
            let cfGen3 = tunnel.activeCloudflareGeneration
            #expect(reopenEffs == [
                .cancelBackgroundReconnect,
                .spawnLocalSSHForward(generation: sshGen3, endpoint: "m-s-dual-2", attempt: 0),
                .startCloudflareTunnel(generation: cfGen3, endpoint: "m-s-dual-2")
            ])
            #expect(tunnel.state == .active(endpoint: "m-s-dual-2", ssh: .connecting, cloudflare: .starting))

            // Stale or `.starting`-phase `.cloudflareExpired(generation:)` MUST be dropped!
            #expect(tunnel.transition(.cloudflareExpired(generation: cfGen3)).isEmpty)
            #expect(tunnel.transition(.cloudflareExpired(generation: nil)).isEmpty)
            #expect(tunnel.state.cloudflarePhase == .starting)

            _ = tunnel.transition(.cloudflareReady(generation: cfGen3))
            #expect(tunnel.state.cloudflarePhase == .active)
            #expect(tunnel.transition(.cloudflareExpired(generation: cfGen3 + 99)).isEmpty)
            #expect(tunnel.state.cloudflarePhase == .active)
            let expireEffs = tunnel.transition(.cloudflareExpired(generation: cfGen3))
            // SSH is still `.connecting` (in-flight), so expiring the sole usable channel emits `.notifyAllChannelsRecovering`.
            #expect(expireEffs == [.closeCloudflareTunnel, .notifyAllChannelsRecovering(endpoint: "m-s-dual-2")])
            #expect(tunnel.state.cloudflarePhase == .expired)
        }
    }

    // MARK: - 8. OrphanInstancesBannerMachine TOCTOU & Generation Regressions

    @Test("OrphanInstancesBannerMachine prevents bulk-stop TOCTOU on refresh, enforces target snapshot, and drops stale generation callbacks")
    func verifyOrphanBannerTOCTOUAndGenerationGuards() throws {
        var banner = OrphanInstancesBannerMachine()
        _ = banner.transition(.sessionsRefreshed(endpoints: ["ep-1", "ep-2"]))
        _ = banner.transition(.armStopAll)
        #expect(banner.bulkStop.isConfirming)
        #expect(banner.bulkStop.targetEndpoints == Set(["ep-1", "ep-2"]))

        // Refresh introduces a brand-new GPU "ep-3" -> MUST disarm bulkStop so confirming never kills unconfirmed "ep-3"
        _ = banner.transition(.sessionsRefreshed(endpoints: ["ep-1", "ep-2", "ep-3"]))
        #expect(banner.bulkStop == .idle)
        #expect(banner.transition(.confirmStopAll).isEmpty)

        // Direct target-snapshot enforcement even if armed snapshot is a strict subset of current endpoints
        var snapshotBanner = OrphanInstancesBannerMachine(
            bannerPhase: .expanded,
            endpoints: ["ep-1", "ep-2", "ep-3"],
            rowPhases: ["ep-1": .idle, "ep-2": .idle, "ep-3": .idle],
            bulkStop: .confirming(generation: 1, targetEndpoints: ["ep-1", "ep-2"]),
            nextGeneration: 2
        )
        let stopEffs = snapshotBanner.transition(.confirmStopAll)
        #expect(stopEffs == [.stopExternalSession(endpoint: "ep-1"), .stopExternalSession(endpoint: "ep-2")])
        #expect(snapshotBanner.rowPhase(for: "ep-3") == .idle)

        // When only 1 eligible row remains after refresh (other is verifyingStop), bulkStop disarms
        var eligBanner = OrphanInstancesBannerMachine(
            bannerPhase: .expanded,
            endpoints: ["ep-1", "ep-2"],
            rowPhases: ["ep-1": .verifyingStop, "ep-2": .idle],
            bulkStop: .confirming(generation: 1, targetEndpoints: ["ep-1", "ep-2"]),
            nextGeneration: 2
        )
        _ = eligBanner.transition(.sessionsRefreshed(endpoints: ["ep-1", "ep-2"]))
        #expect(eligBanner.bulkStop == .idle)

        // Generation-guarded stop/attach/settled callbacks drop stale generations
        var genBanner = OrphanInstancesBannerMachine()
        _ = genBanner.transition(.sessionsRefreshed(endpoints: ["ep-1"]))
        _ = genBanner.transition(.armStop(endpoint: "ep-1"))
        _ = genBanner.transition(.confirmStop(endpoint: "ep-1"))
        let stopGen = try #require(genBanner.activeStopGeneration(for: "ep-1"))
        // Wrong stop generation ignored
        #expect(genBanner.transition(.stopVerified(endpoint: "ep-1", generation: stopGen + 1)).isEmpty)
        #expect(genBanner.rowPhase(for: "ep-1") == .verifyingStop)
        // Matching stop generation advances cleanly
        _ = genBanner.transition(.stopVerified(endpoint: "ep-1", generation: stopGen))
        #expect(genBanner.rowPhase(for: "ep-1") == .stopped)
        // Wrong removeStoppedRow generation ignored
        #expect(genBanner.transition(.removeStoppedRow(endpoint: "ep-1", generation: stopGen + 1)).isEmpty)
        #expect(genBanner.rowPhase(for: "ep-1") == .stopped)
        // Matching removeStoppedRow transitions to .settled with fresh settledGeneration
        let settleEffs = genBanner.transition(.removeStoppedRow(endpoint: "ep-1", generation: stopGen))
        #expect(settleEffs == [.scheduleSettledDismiss(delayMs: OrphanInstancesBannerMachine.settledBannerHoldMs)])
        #expect(genBanner.bannerPhase == .settled)
        let settledGen = genBanner.settledGeneration
        #expect(settledGen != 0)
        // Stale settled dismissal ignored; matching generation hides banner
        _ = genBanner.transition(.settledHoldExpiredForGeneration(generation: settledGen + 1))
        #expect(genBanner.bannerPhase == .settled)
        _ = genBanner.transition(.settledHoldExpiredForGeneration(generation: settledGen))
        #expect(genBanner.bannerPhase == .hidden)
    }

    // MARK: - 9. ComputePreflightCheckMachine, ComputeStageUXMachine & ColabDriveConsentMachine Regressions

    @Test("ComputePreflightCheckMachine fans out all 6 checks in parallel and cancels tasks cleanly on last-item invalidate")
    func verifyPreflightParallelFanOutAndInvalidateLiveness() {
        var machine = ComputePreflightCheckMachine()
        let effs = machine.transition(.startCheckAll)
        let gen = machine.probeGeneration
        #expect(effs.count == 6)
        #expect(machine.inFlightItems == Set(ComputeCheckItemID.allCases))

        // Mid-flight invalidate drops late completion for that item without blocking siblings
        let midEffs = machine.transition(.invalidate(item: .proxy))
        #expect(midEffs.isEmpty)
        #expect(machine.status(for: .proxy) == .unchecked)
        #expect(!machine.inFlightItems.contains(.proxy))
        #expect(machine.transition(.itemCompleted(generation: gen, item: .proxy, status: .passed)).isEmpty)
        #expect(machine.status(for: .proxy) == .unchecked)

        // Complete 4 siblings, leaving only .keyring in flight
        for item in [ComputeCheckItemID.account, .hfToken, .sshKey, .cliToolchain] {
            _ = machine.transition(.itemCompleted(generation: gen, item: item, status: .passed))
        }
        #expect(machine.inFlightItems == [.keyring])
        // Invalidating the last in-flight item emits `.cancelAllCheckTasks` and bumps generation
        let lastEffs = machine.transition(.invalidate(item: .keyring))
        #expect(lastEffs == [.cancelAllCheckTasks])
        #expect(!machine.isChecking)
        #expect(machine.probeGeneration > gen)
        #expect(machine.status(for: .keyring) == .unchecked)
    }

    @Test("ComputeStageUXMachine enforces symmetric Popover/BalanceHover mutex and ColabDriveConsentMachine sanitizes invalid init and cross-generation ticks")
    func verifyStageUXMutexAndDriveConsentGuards() {
        var ux = ComputeStageUXMachine()
        _ = ux.transition(.balancePointerEntered)
        guard case .pendingOpen(let balGen) = ux.balanceHoverPhase else {
            Issue.record("Expected pendingOpen balance hover")
            return
        }
        // Opening popover cancels pending balance hover
        let openEffs = ux.transition(.openPopover(.model))
        #expect(openEffs.contains(.cancelBalanceHoverTimer))
        #expect(ux.balanceHoverPhase == .hidden)
        // Stale balance expiry & new balance pointer enter are both suppressed while popover is visible
        #expect(ux.transition(.balanceHoverDelayExpired(generation: balGen)).isEmpty)
        #expect(ux.transition(.balancePointerEntered).isEmpty)
        #expect(ux.balanceHoverPhase == .hidden)

        // ColabDriveConsentMachine init sanitization: generation 0 -> 1; remaining <= 0 -> .timedOut; > 120 -> 120
        let zeroGen = ColabDriveConsentMachine(state: .waitingForAuthLink(generation: 0, remainingSeconds: 999))
        #expect(zeroGen.activeGeneration == 1)
        #expect(zeroGen.isInFlight)
        #expect(zeroGen.remainingSeconds == ColabDriveConsentMachine.consentTimeoutSeconds)
        #expect(zeroGen.nextGeneration >= 2)

        let zeroSec = ColabDriveConsentMachine(state: .awaitingUserConsent(generation: 2, remainingSeconds: 0))
        #expect(zeroSec.state == .timedOut)
        #expect(!zeroSec.isInFlight)

        // Cross-generation tick after renewAuthLink is strictly dropped
        var drive = ColabDriveConsentMachine()
        _ = drive.transition(.startConsent)
        let gen1 = drive.activeGeneration
        _ = drive.transition(.authLinkReceived(generation: gen1))
        _ = drive.transition(.renewAuthLink)
        let gen2 = drive.activeGeneration
        #expect(gen2 != gen1)
        #expect(drive.remainingSeconds == 120)
        // Stale tick from gen1 MUST NOT deduct a second from gen2's fresh 120s window
        #expect(drive.transition(.tickSecondForGeneration(generation: gen1)).isEmpty)
        #expect(drive.remainingSeconds == 120)
        // Matching gen2 tick deducts exactly 1 second
        #expect(drive.transition(.tickSecondForGeneration(generation: gen2)).isEmpty)
        #expect(drive.remainingSeconds == 119)
    }

    // MARK: - 10. Launch Gate NaN/Infinity, G4 Upgrade, Recipe Mismatch, Single-Quant VRAM, Codable Hardening & CodingAgent Models

    @Test("ComputeLaunchGateEvaluator resists NaN/Infinity/overflow, covers G4 upgrades accurately, and rejects cross-recipe model specs")
    func verifyLaunchGateEdgeCasesAndG4Upgrades() throws {
        let qwen = try #require(ComputeModelCatalog.model(id: "qwen3-32b"))
        let flux = try #require(ComputeModelCatalog.model(id: "flux-dev"))
        let guards = ComputeGuardsConfig(maxRunMinutes: 120, balanceFloorCU: 5.0)
        let validLLM = ComputeDraftConfig.defaultConfig(for: .llm, guards: guards)

        // NaN, +Infinity, -Infinity balances fail closed without crashing
        for badBalance in [Double.nan, Double.infinity, -Double.infinity] {
            let acct = ComputeAccountSummary(
                id: "a-bad",
                email: "dev@example.com",
                isActive: true,
                isExpired: false,
                lastKnownBalanceCU: badBalance
            )
            let verdict = ComputeLaunchGateEvaluator.evaluate(
                ComputeGateInput(
                    config: validLLM, model: qwen, guards: guards, activeAccount: acct,
                    isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
                )
            )
            #expect(verdict == .blocked(.balanceBelowFloor(balanceCU: 0.0, floorCU: 5.0)))
        }

        // Huge finite balance saturates `estimatedRunnableSeconds` to `Int.max` instead of trapping Int(...)
        let hugeAcct = ComputeAccountSummary(
            id: "a-huge",
            email: "dev@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: Double.greatestFiniteMagnitude
        )
        let hugeVerdict = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: qwen, guards: guards, activeAccount: hugeAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        guard case .ready(_, let saturatedSeconds) = hugeVerdict else {
            Issue.record("Expected ready verdict for huge finite balance, got \(hugeVerdict)")
            return
        }
        #expect(saturatedSeconds == Int.max)

        // Cross-recipe mismatch (LLM config + ComfyUI flux-dev model) MUST NOT pass as `.ready`
        let okAcct = ComputeAccountSummary(
            id: "a-ok",
            email: "dev@example.com",
            isActive: true,
            isExpired: false,
            lastKnownBalanceCU: 100.0
        )
        let mismatchVerdict = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: validLLM, model: flux, guards: guards, activeAccount: okAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(mismatchVerdict.requiresConfirmation)
        #expect(ComputeVRAMEstimator.estimate(config: validLLM, model: flux).isUnknown)

        // 90.4 GiB model on unlocked A100 (39.5 GiB) MUST NOT claim canLock80GB or canUpgradeToA100, and MUST recommend .g4 (95.0 GiB)!
        let hugeModel = ComputeModelSpec(
            id: "giant-88gb",
            recipe: .llm,
            displayName: "Giant 88GB",
            hfRepoID: "org/giant-gguf",
            requiresHFToken: false,
            weightsGBByQuant: [.q4_K_M: 80.0],
            kvCacheGB: 6.8 // 80 + 6.8 + roundTenth(1.2 + 0.03*80 = 3.6) = 90.4 GiB
        )
        var unlockedA100 = ComputeDraftConfig.defaultConfig(for: .llm, guards: guards)
        unlockedA100.accelerator = .a100
        unlockedA100.require80GB = false
        unlockedA100.quantization = .q4_K_M
        let g4Verdict = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: unlockedA100, model: hugeModel, guards: guards, activeAccount: okAcct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        guard case .blocked(let reason) = g4Verdict,
              case .insufficientVRAM(let req, _, _, let canLock80, let canUpgradeA100) = reason else {
            Issue.record("Expected insufficientVRAM, got \(g4Verdict)")
            return
        }
        #expect(req == 90.4)
        #expect(!canLock80, "80GB A100 (79.3 GiB usable) cannot fit a 90.4 GiB workload")
        #expect(!canUpgradeA100, "A100 80GB cannot fit a 90.4 GiB workload")
        #expect(reason.canUpgradeToG4)
        #expect(reason.recommendedUpgradeAccelerator == .g4)
        #expect(ComputeLaunchGateEvaluator.recommendedUpgradeAccelerator(for: 90.4, current: .a100, require80GB: false) == .g4)
        #expect(ComputeLaunchGateEvaluator.recommendedUpgradeAccelerator(for: 120.0, current: .g4, require80GB: false) == nil)
    }

    @Test("Single-quantization custom GGUF VRAM estimation rejects L4 overflow (>22.5 GiB usable) while Infinity/NaN metadata fails closed")
    func verifySingleQuantizationAndNonFiniteVRAMMetadata() throws {
        let singleQuantModel = ComputeModelSpec(
            id: "bartowski/single-q4-gguf",
            recipe: .llm,
            displayName: "Single Q4",
            hfRepoID: "bartowski/single-q4-gguf",
            requiresHFToken: false,
            weightsGBByQuant: [.q4_K_M: 18.0],
            kvCacheGB: 4.0
        )
        #expect(!singleQuantModel.hasCompleteVRAMMetadata)
        #expect(singleQuantModel.hasVRAMMetadata(for: .q4_K_M))
        #expect(singleQuantModel.hasVRAMMetadata(for: .auto))
        #expect(!singleQuantModel.hasVRAMMetadata(for: .q8_0))

        // L4 usable VRAM is 22.5 GiB; 18.0 + 4.0 + roundTenth(1.2 + 0.54) = 23.7 GiB MUST NOT false-green on L4!
        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.accelerator = .l4
        cfg.quantization = .q4_K_M
        let explicitEst = ComputeVRAMEstimator.estimate(config: cfg, model: singleQuantModel)
        let bd = try #require(explicitEst.breakdown)
        #expect(bd.selectedQuantization == .q4_K_M)
        #expect(bd.capacityGB == 22.5)
        #expect(bd.requiredGB == 23.7)
        #expect(!bd.fits)
        #expect(bd.overflowGB == 1.2)

        // A model whose total fits within L4 22.5 GiB usable (15.0 + 4.0 + 1.7 = 20.7 GiB) DOES fit cleanly!
        let fittingL4Model = ComputeModelSpec(
            id: "bartowski/fit-l4-gguf",
            recipe: .llm,
            displayName: "Fit L4",
            weightsGBByQuant: [.q4_K_M: 15.0],
            kvCacheGB: 4.0
        )
        let fittingBd = try #require(ComputeVRAMEstimator.estimate(config: cfg, model: fittingL4Model).breakdown)
        #expect(fittingBd.requiredGB == 20.7)
        #expect(fittingBd.fits)
        #expect(fittingBd.freeGB == 1.8)

        cfg.quantization = .auto
        let autoEst = ComputeVRAMEstimator.estimate(config: cfg, model: singleQuantModel)
        #expect(autoEst.breakdown?.selectedQuantization == .q4_K_M)

        cfg.quantization = .q8_0
        #expect(ComputeVRAMEstimator.estimate(config: cfg, model: singleQuantModel).isUnknown)

        // Infinity / NaN weights or kvCacheGB MUST fail closed to .unknown
        let infModel = ComputeModelSpec(
            id: "inf",
            recipe: .llm,
            displayName: "Inf",
            weightsGBByQuant: [.q8_0: .infinity, .q6_K: 10.0, .q4_K_M: 8.0],
            kvCacheGB: 2.0
        )
        #expect(!infModel.hasCompleteVRAMMetadata)
        cfg.quantization = .q8_0
        #expect(ComputeVRAMEstimator.estimate(config: cfg, model: infModel).isUnknown)

        let nanKVModel = ComputeModelSpec(
            id: "nankv",
            recipe: .llm,
            displayName: "NaN KV",
            weightsGBByQuant: [.q8_0: 10.0, .q6_K: 8.0, .q4_K_M: 6.0],
            kvCacheGB: .nan
        )
        #expect(!nanKVModel.hasCompleteVRAMMetadata)
        #expect(ComputeVRAMEstimator.estimate(config: cfg, model: nanKVModel).isUnknown)
    }

    @Test("All 8 hardened Codable models enforce safety invariants on corrupted JSON decoding and ComputeHFModelSearchItem round-trips cleanly")
    func verifyHardenedCodableInvariantsAndHFSearchItem() throws {
        let decoder = JSONDecoder()

        // 1. ComputeGuardsConfig clamps <= 0 to 0 (unlimited/never/session-lifetime), 1..<min to min, and > max to max, plus non-negative balanceFloorCU
        let guardsJSON = Data(#"{"maxRunMinutes":999999999999,"balanceFloorCU":-42.5,"defaultIdleMinutes":-5,"defaultCloudflareMinutes":0}"#.utf8)
        let guards = try decoder.decode(ComputeGuardsConfig.self, from: guardsJSON)
        #expect(guards.maxRunMinutes == ComputeGuardsConfig.maxRunMinutesLimit)
        #expect(guards.balanceFloorCU == 0.0)
        #expect(guards.defaultIdleMinutes == ComputeGuardsConfig.neverIdleShutdownMinutes)
        #expect(guards.defaultCloudflareMinutes == ComputeGuardsConfig.sessionLifetimeCloudflareMinutes)
        // Property mutation via didSet also enforces invariants (<=0 -> 0, 1..<min -> min, >max -> max)
        var mutableGuards = guards
        mutableGuards.maxRunMinutes = -10
        mutableGuards.defaultIdleMinutes = 2
        mutableGuards.balanceFloorCU = .nan
        mutableGuards.defaultCloudflareMinutes = 2
        #expect(mutableGuards.maxRunMinutes == ComputeGuardsConfig.unlimitedMaxRunMinutes)
        #expect(mutableGuards.defaultIdleMinutes == ComputeGuardsConfig.minIdleMinutes)
        mutableGuards.maxRunMinutes = 5
        #expect(mutableGuards.maxRunMinutes == ComputeGuardsConfig.minRunMinutes)
        #expect(mutableGuards.balanceFloorCU == 0.0)
        #expect(mutableGuards.defaultCloudflareMinutes == ComputeGuardsConfig.minCloudflareMinutes)
        mutableGuards.defaultCloudflareMinutes = 99999
        #expect(mutableGuards.defaultCloudflareMinutes == ComputeGuardsConfig.maxCloudflareMinutes)
        mutableGuards.defaultCloudflareMinutes = 0
        #expect(mutableGuards.defaultCloudflareMinutes == 0)

        // 2. ComputeDraftConfig normalizes whitespace customModelRepoID to nil, normalizes <=0 CF minutes to 0 (session-lifetime), and clamps positive timed CF minutes
        let draftJSON = Data(#"{"recipe":"llm","accelerator":"a100","require80GB":true,"requestHighMem":false,"modelID":"qwen3-32b","customModelRepoID":"   \n\t ","quantization":"auto","mountDrive":true,"localPort":8000,"enableCloudflareTunnel":false,"cloudflareExposureMinutes":-1,"idleShutdownMinutes":99999,"saveBeforeShutdown":true}"#.utf8)
        let draft = try decoder.decode(ComputeDraftConfig.self, from: draftJSON)
        #expect(draft.customModelRepoID == nil)
        #expect(!draft.enableCloudflareTunnel) // explicit false in persisted JSON is respected!
        #expect(draft.cloudflareExposureMinutes == ComputeGuardsConfig.sessionLifetimeCloudflareMinutes)
        #expect(draft.isCloudflareSessionLifetime)
        #expect(draft.idleShutdownMinutes == ComputeGuardsConfig.maxIdleMinutes)

        // 3. ComputeRunHistoryEntry clamps negative duration & cost and normalizes blank externalEndpoint
        let historyJSON = Data(#"{"id":"00000000-0000-0000-0000-000000000001","title":"Run","startedAt":0,"durationSeconds":-120,"estimatedCostCU":-9.5,"outcome":"sessionLost","recipe":"llm","draftSnapshot":{"recipe":"llm","accelerator":"t4","require80GB":false,"requestHighMem":false,"modelID":"qwen25-7b","quantization":"auto","mountDrive":false,"localPort":8000,"enableCloudflareTunnel":false,"cloudflareExposureMinutes":30,"idleShutdownMinutes":30,"saveBeforeShutdown":false},"wasExternalTakeover":true,"externalEndpoint":"   "}"#.utf8)
        let entry = try decoder.decode(ComputeRunHistoryEntry.self, from: historyJSON)
        #expect(entry.durationSeconds == 0)
        #expect(entry.estimatedCostCU == 0.0)
        #expect(entry.externalEndpoint == nil)
        #expect(!entry.canLoadIntoComposer)

        // 4. ComputeDriveMountResult refuses forged isMounted=true when verifiedViaProcMounts or hasMyDriveDirectory is false
        let mountJSON = Data(#"{"isMounted":true,"mountPoint":"/content/drive","verifiedViaProcMounts":true,"hasMyDriveDirectory":false}"#.utf8)
        let mount = try decoder.decode(ComputeDriveMountResult.self, from: mountJSON)
        #expect(!mount.isMounted)
        #expect(mount.mountPoint == nil)

        // 5. ComputeAllocationRequest strips forbidden --high-mem on H100/G4 and require80GB on non-A100
        let allocJSON = Data(#"{"accountID":"a1","sessionName":"s1","accelerator":"h100","requestHighMem":true,"require80GB":true}"#.utf8)
        let alloc = try decoder.decode(ComputeAllocationRequest.self, from: allocJSON)
        #expect(!alloc.requestHighMem)
        #expect(!alloc.require80GB)

        // 6. ComputeSecretMetadata strips leaked maskedPreview when isPresent == false
        let secretJSON = Data(#"{"kind":"huggingFace","isPresent":false,"maskedPreview":"hf_leaked***"}"#.utf8)
        let secret = try decoder.decode(ComputeSecretMetadata.self, from: secretJSON)
        #expect(!secret.isPresent)
        #expect(secret.maskedPreview == nil)

        // 7. ComputeWorkloadProgress clamps out-of-range fractionCompleted and negative bytes
        let progJSON = Data(#"{"stage":"pullingModel","fractionCompleted":4.5,"downloadedGB":-2.0,"totalGB":0.0}"#.utf8)
        let prog = try decoder.decode(ComputeWorkloadProgress.self, from: progJSON)
        #expect(prog.fractionCompleted == 1.0)
        #expect(prog.downloadedGB == 0.0)
        #expect(prog.totalGB == nil)

        // 8. CodingAgentEndpointDescriptor normalizes URLs, alias, contextWindow, and maxTokens on decode
        let descJSON = Data(#"{"endpointID":"ep-1","baseURLRoot":"http://127.0.0.1:8000/v1/","openAIBaseURL":"http://127.0.0.1:8000","modelAlias":"  Bad Model!! ","modelDisplayName":"   ","contextWindow":512,"maxTokens":99999,"supportsReasoning":false}"#.utf8)
        let desc = try decoder.decode(CodingAgentEndpointDescriptor.self, from: descJSON)
        #expect(desc.baseURLRoot == "http://127.0.0.1:8000")
        #expect(desc.openAIBaseURL == "http://127.0.0.1:8000/v1")
        #expect(desc.modelAlias == "himalaya-bad-model")
        #expect(desc.modelDisplayName == "himalaya-bad-model")
        #expect(desc.contextWindow == 4096)
        #expect(desc.maxTokens == 2048)

        // 9. ComputeHFModelSearchItem trims repoID, clamps negative counts, and round-trips Codable
        let searchJSON = Data(#"{"repoID":"  bartowski/Qwen2.5-14B-Instruct-GGUF  ","downloads":-10,"likes":-3,"isGated":true}"#.utf8)
        let item = try decoder.decode(ComputeHFModelSearchItem.self, from: searchJSON)
        #expect(item.id == "bartowski/Qwen2.5-14B-Instruct-GGUF")
        #expect(item.repoID == "bartowski/Qwen2.5-14B-Instruct-GGUF")
        #expect(item.downloads == 0)
        #expect(item.likes == 0)
        #expect(item.isGated)
    }

    @Test("CodingAgentEndpointDescriptor.detectsReasoningSupport ignores residual modelID when customModelRepoID is set, and recommendedContextWindow covers 40GB ECC A100 (>=38 GiB)")
    func verifyCodingAgentReasoningAndECCA100ContextWindow() {
        // Non-reasoning custom repo must NOT inherit reasoning=true from stale default modelID "qwen3-32b"
        #expect(!CodingAgentEndpointDescriptor.detectsReasoningSupport(
            modelID: "qwen3-32b",
            customModelRepoID: "bartowski/Llama-3.3-70B-Instruct-GGUF"
        ))
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(
            modelID: "llama31-8b",
            customModelRepoID: "Qwen/Qwen3-14B-GGUF"
        ))
        // Whitespace-only customModelRepoID falls back to modelID
        #expect(CodingAgentEndpointDescriptor.detectsReasoningSupport(
            modelID: "qwen3-32b",
            customModelRepoID: "   "
        ))

        // ECC A100-40GB reports 40536 MiB (~39.59 GiB) -> MUST match 65536 fallback for A100!
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 39.59, accelerator: .a100) == 65_536)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 38.0, accelerator: .a100) == 65_536)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 37.9, accelerator: .l4) == 32_768)
        #expect(CodingAgentEndpointDescriptor.recommendedContextWindow(measuredVRAMGB: 19.9, accelerator: .t4) == 16_384)
    }

    @Test("ColabPipelineMachine supports ComfyUI Drive-first path and LLM/Notebook deferred-Drive-after-bootstrap path cleanly")
    func verifyDualDriveMountPathsInPipelineMachine() {
        // Path A (.comfyui): allocating -> mountingDrive(afterBootstrap: false) -> bootstrapping(pendingDriveMount: false) -> exposing -> ready
        do {
            var m = ColabPipelineMachine()
            _ = m.transition(.startNewRun)
            let rid = m.activeRunID
            _ = m.transition(.preflightPassed(runID: rid))

            let allocEffs = m.transition(
                .allocationSucceeded(
                    runID: rid,
                    endpoint: "m-s-comfy",
                    requiresDriveMount: true,
                    deferDriveMountAfterBootstrap: false
                )
            )
            #expect(m.state == .mountingDrive(runID: rid, endpoint: "m-s-comfy", afterBootstrap: false))
            #expect(allocEffs == [.startDriveMount(runID: rid, endpoint: "m-s-comfy")])

            let driveEffs = m.transition(.driveMountVerified(runID: rid))
            #expect(m.state == .bootstrapping(runID: rid, endpoint: "m-s-comfy", pendingDriveMount: false))
            #expect(driveEffs == [.startBootstrapWorkload(runID: rid, endpoint: "m-s-comfy")])

            let bootEffs = m.transition(.bootstrapSucceeded(runID: rid))
            #expect(m.state == .exposing(runID: rid, endpoint: "m-s-comfy"))
            #expect(bootEffs == [.openTunnel(runID: rid, endpoint: "m-s-comfy")])

            _ = m.transition(.exposeSucceeded(runID: rid))
            #expect(m.state == .ready(runID: rid, endpoint: "m-s-comfy", readyConfirmationActive: true))
        }

        // Path B (.llm / .notebook): allocating -> bootstrapping(pendingDriveMount: true) -> mountingDrive(afterBootstrap: true) -> exposing -> ready
        for skipDrive in [false, true] {
            var m = ColabPipelineMachine()
            _ = m.transition(.startNewRun)
            let rid = m.activeRunID
            _ = m.transition(.preflightPassed(runID: rid))

            let allocEffs = m.transition(
                .allocationSucceeded(
                    runID: rid,
                    endpoint: "m-s-llm",
                    requiresDriveMount: true,
                    deferDriveMountAfterBootstrap: true
                )
            )
            #expect(m.state == .bootstrapping(runID: rid, endpoint: "m-s-llm", pendingDriveMount: true))
            #expect(allocEffs == [.startBootstrapWorkload(runID: rid, endpoint: "m-s-llm")])

            let bootEffs = m.transition(.bootstrapSucceeded(runID: rid))
            #expect(m.state == .mountingDrive(runID: rid, endpoint: "m-s-llm", afterBootstrap: true))
            #expect(bootEffs == [.startDriveMount(runID: rid, endpoint: "m-s-llm")])

            let driveEvent: ColabPipelineMachine.Event = skipDrive
                ? .driveMountSkipped(runID: rid)
                : .driveMountVerified(runID: rid)
            let driveEffs = m.transition(driveEvent)
            #expect(m.state == .exposing(runID: rid, endpoint: "m-s-llm"))
            #expect(driveEffs == [.openTunnel(runID: rid, endpoint: "m-s-llm")])

            _ = m.transition(.exposeSucceeded(runID: rid))
            #expect(m.state == .ready(runID: rid, endpoint: "m-s-llm", readyConfirmationActive: true))
        }
    }

    // MARK: - 10. Scheduled Sniper Window Math, Fallback Ladder, FSM & Telemetry Properties

    @Test("SniperWindowSchedule rejects <15m / invalid ranges and SniperWindowMath handles midnight wrap & DST transitions")
    func verifySniperWindowScheduleAndDSTMath() throws {
        // Invalid schedules rejected fail-closed
        #expect(SniperWindowSchedule(startMinute: 60, endMinute: 60) == nil)
        #expect(SniperWindowSchedule(startMinute: 60, endMinute: 74) == nil)
        #expect(SniperWindowSchedule(startMinute: -1, endMinute: 120) == nil)
        #expect(SniperWindowSchedule(startMinute: 0, endMinute: 1440) == nil)
        #expect(SniperWindowSchedule(startMinute: 1435, endMinute: 5) == nil) // 10m wrap < 15m

        // Valid cross-midnight window: 23:00 (1380) -> 06:00 (360), 7h = 420m
        let overnight = try #require(SniperWindowSchedule(startMinute: 23 * 60, endMinute: 6 * 60, recurrence: .daily))
        #expect(overnight.crossesMidnight)
        #expect(overnight.durationMinutes == 420)

        var cal = Calendar(identifier: .gregorian)
        let laTZ = try #require(TimeZone(identifier: "America/Los_Angeles"))
        cal.timeZone = laTZ

        func makeLocal(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) throws -> Date {
            var comps = DateComponents()
            comps.year = y
            comps.month = m
            comps.day = d
            comps.hour = h
            comps.minute = min
            comps.second = 0
            return try #require(cal.date(from: comps))
        }

        // Before 23:00 -> next window starts today 23:00
        let at2230 = try makeLocal(2026, 3, 7, 22, 30)
        let resPre = SniperWindowMath.resolveWindow(for: overnight, at: at2230, calendar: cal)
        #expect(resPre.active == nil)
        #expect(resPre.next?.start == (try makeLocal(2026, 3, 7, 23, 0)))
        #expect(resPre.next?.end == (try makeLocal(2026, 3, 8, 6, 0)))

        // At 01:30 on 2026-03-08 (DST spring-forward night!) -> active window anchored on 2026-03-07 23:00 .. 2026-03-08 06:00
        let at0130 = try makeLocal(2026, 3, 8, 1, 30)
        let resMid = SniperWindowMath.resolveWindow(for: overnight, at: at0130, calendar: cal)
        #expect(resMid.active?.start == (try makeLocal(2026, 3, 7, 23, 0)))
        #expect(resMid.active?.end == (try makeLocal(2026, 3, 8, 6, 0)))

        // At exact end 06:00 -> half-open [start, end) excludes 06:00, next is tonight 23:00
        let at0600 = try makeLocal(2026, 3, 8, 6, 0)
        let resEnd = SniperWindowMath.resolveWindow(for: overnight, at: at0600, calendar: cal)
        #expect(resEnd.active == nil)
        #expect(resEnd.next?.start == (try makeLocal(2026, 3, 8, 23, 0)))

        // Fall-back DST night 2026-11-01 remains valid and strictly ordered
        let atFallBack = try makeLocal(2026, 11, 1, 0, 45)
        let resFall = SniperWindowMath.resolveWindow(for: overnight, at: atFallBack, calendar: cal)
        let activeFall = try #require(resFall.active)
        #expect(activeFall.end > activeFall.start)

        // Fall-back DST repeated hour: 01:20–01:50 on 2026-11-01 when armed during 2nd 01:10 PST (09:10 UTC)
        let repeatedWindow = try #require(SniperWindowSchedule(startMinute: 80, endMinute: 110, recurrence: .once))
        let second0110PST = Date(timeIntervalSince1970: 1793524200) // 2026-11-01T09:10:00Z = 01:10 PST
        let expected0120PST = Date(timeIntervalSince1970: 1793524800) // 2026-11-01T09:20:00Z = 01:20 PST
        let expected0150PST = Date(timeIntervalSince1970: 1793526600) // 2026-11-01T09:50:00Z = 01:50 PST
        let resRepeated = SniperWindowMath.resolveWindow(for: repeatedWindow, at: second0110PST, calendar: cal)
        #expect(resRepeated.active == nil)
        #expect(resRepeated.next == SniperWindowInterval(start: expected0120PST, end: expected0150PST))
        let second0130PST = Date(timeIntervalSince1970: 1793525400) // 2026-11-01T09:30:00Z = 01:30 PST
        let resRepeatedActive = SniperWindowMath.resolveWindow(for: repeatedWindow, at: second0130PST, calendar: cal)
        #expect(resRepeatedActive.active == SniperWindowInterval(start: expected0120PST, end: expected0150PST))

        // CE #15 (Spring-forward 2024-03-10 America/Los_Angeles): skipped hour 02:00..03:00 MUST preserve intended duration
        let springSkippedBoth = try #require(SniperWindowSchedule(startMinute: 2 * 60 + 15, endMinute: 2 * 60 + 45, recurrence: .daily))
        let preSpring = try makeLocal(2024, 3, 10, 1, 30)
        let resSpringBoth = SniperWindowMath.resolveWindow(for: springSkippedBoth, at: preSpring, calendar: cal)
        let springBothNext = try #require(resSpringBoth.next)
        #expect(springBothNext.end.timeIntervalSince(springBothNext.start) == 30 * 60)

        let springSkippedStart = try #require(SniperWindowSchedule(startMinute: 2 * 60 + 15, endMinute: 3 * 60 + 5, recurrence: .daily))
        let resSpringStart = SniperWindowMath.resolveWindow(for: springSkippedStart, at: preSpring, calendar: cal)
        let springStartNext = try #require(resSpringStart.next)
        #expect(springStartNext.end.timeIntervalSince(springStartNext.start) == 50 * 60)

        // CE #15 (Fall-back 2024-11-03 America/Los_Angeles): `.daily` schedule emits ONLY ONE occurrence per local day (no double-fire!)
        let fallBackDaily = try #require(SniperWindowSchedule(startMinute: 1 * 60 + 15, endMinute: 1 * 60 + 45, recurrence: .daily))
        let first0145PDT = Date(timeIntervalSince1970: 1730623500) // 2024-11-03T08:45:00Z = 1st 01:45 PDT
        let nextAfterFirst = try #require(SniperWindowMath.nextWindow(for: fallBackDaily, after: first0145PDT, calendar: cal))
        let nextDayComps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: nextAfterFirst.start)
        #expect(nextDayComps.year == 2024 && nextDayComps.month == 11 && nextDayComps.day == 4 && nextDayComps.hour == 1 && nextDayComps.minute == 15)
    }

    @Test("SniperCadence enforces ±25% jitter & >=15s floor, and SniperCandidate ladder enforces VRAM safety")
    func verifySniperCadenceAndVRAMSafeLadder() throws {
        for cadence in SniperCadence.allCases {
            for r in [0.0, 0.25, 0.5, 0.75, 1.0, .nan, -5.0, 9.0] {
                let d = cadence.jitteredDelaySeconds(unitRandom: r)
                #expect(d >= SniperCadence.minimumJitteredSeconds)
                #expect(d >= Int((Double(cadence.baseSeconds) * 0.75).rounded()))
                #expect(d <= Int((Double(cadence.baseSeconds) * 1.25).rounded()))
            }
        }

        // Qwen3-32B Q8_0 requires 45.2 GB -> H100 fallback includes A100(require80GB: true) and G4 (96GB), excludes L4(24GB), T4(16GB)
        let qwen = try #require(ComputeModelCatalog.model(id: "qwen3-32b"))
        var h100Draft = ComputeDraftConfig.defaultConfig(for: .llm)
        h100Draft.accelerator = .h100
        h100Draft.quantization = .q8_0
        let q8Ladder = SniperCandidate.buildCompatibleLadder(
            from: h100Draft,
            model: qwen,
            allowFallbackTiers: true,
            allowRelaxHighMem: true
        )
        #expect(q8Ladder.map(\.accelerator) == [.h100, .a100, .g4])
        #expect(q8Ladder[1].require80GB)

        // Qwen3-32B Q4_K_M requires 30.2 GB -> A100(40GB) and G4(96GB) fit; L4(24GB) & T4(16GB) stay excluded
        h100Draft.quantization = .q4_K_M
        let q4Ladder = SniperCandidate.buildCompatibleLadder(
            from: h100Draft,
            model: qwen,
            allowFallbackTiers: true,
            allowRelaxHighMem: true
        )
        #expect(q4Ladder.map(\.accelerator) == [.h100, .a100, .g4])

        // Unknown VRAM metadata NEVER silently down-tiers to smaller capacity
        let customModel = ComputeModelSpec(
            id: "unknown-llm",
            recipe: .llm,
            displayName: "Unknown",
            weightsGBByQuant: nil,
            kvCacheGB: nil
        )
        let unknownLadder = SniperCandidate.buildCompatibleLadder(
            from: h100Draft,
            model: customModel,
            allowFallbackTiers: true,
            allowRelaxHighMem: true
        )
        #expect(unknownLadder.allSatisfy { $0.accelerator.conservativeUsableVRAMGiB >= ColabAccelerator.h100.usableVRAMGiB })
    }

    @Test("ComputeSniperMachine enforces 400 pruning, 429/proxy circuit breakers, window-end in-flight settlement, and single-grab no-reentry")
    func verifyComputeSniperMachineContracts() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let base = Date(timeIntervalSince1970: 1_700_006_400) // midnight-aligned epoch
        let day = cal.startOfDay(for: base)
        let schedDaily = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 120, recurrence: .daily))
        let schedOnce = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 120, recurrence: .once))

        let cands = [
            SniperCandidate(accelerator: .h100),
            SniperCandidate(accelerator: .a100, require80GB: false)
        ]

        // 1. 400 prunes rejected GPU, continues with remaining, then hard-blocks when empty
        do {
            var m = ComputeSniperMachine()
            _ = m.transition(.startImmediate(cadence: .balanced, candidates: cands, now: day))
            let gen1 = try #require(m.state.activeGeneration)
            #expect(m.transition(.reconcileClock(generation: gen1 + 99, now: day.addingTimeInterval(60))).isEmpty) // stale dropped

            let launch1 = m.transition(.triggerNow(now: day.addingTimeInterval(1)))
            guard case .launchProbe(let pGen1, let cand1, _) = launch1.last else {
                Issue.record("Expected launchProbe")
                return
            }
            #expect(cand1.accelerator == .h100)

            _ = m.transition(.probeOutcome(generation: pGen1, outcome: .acceleratorRejected400, now: day.addingTimeInterval(5)))
            #expect(m.state.isWaiting)
            #expect(m.state.currentCandidate?.accelerator == .a100)

            let launch2 = m.transition(.triggerNow(now: day.addingTimeInterval(40)))
            guard case .launchProbe(let pGen2, let cand2, _) = launch2.last else {
                Issue.record("Expected second launchProbe")
                return
            }
            #expect(cand2.accelerator == .a100)
            _ = m.transition(.probeOutcome(generation: pGen2, outcome: .acceleratorRejected400, now: day.addingTimeInterval(45)))
            #expect(m.state == .stopped(reason: .hardBlocked(.acceleratorQuotaUnavailable)))
        }

        // 2. 429 3x circuit breaker & Retry-After honored (even when hitting maxAttempts == 3)
        do {
            var m = ComputeSniperMachine()
            _ = m.transition(.startImmediate(cadence: .balanced, candidates: cands, maxAttempts: 3, now: day))
            for i in 1...3 {
                let effs = m.transition(.triggerNow(now: day.addingTimeInterval(TimeInterval(i * 1000))))
                guard case .launchProbe(let pGen, _, _) = effs.last else {
                    Issue.record("Expected probe at \(i)")
                    return
                }
                _ = m.transition(
                    .probeOutcome(
                        generation: pGen,
                        outcome: .rateLimited429(retryAfterSeconds: i == 1 ? 240 : nil),
                        now: day.addingTimeInterval(TimeInterval(i * 1000 + 2))
                    )
                )
                if i == 1 {
                    #expect(m.state.remainingSeconds == 240)
                } else if i == 3 {
                    #expect(m.state == .stopped(reason: .hardBlocked(.rateLimit429CircuitBroken)))
                }
            }
        }

        // 3. Proxy transient error persists across probing <-> waiting and trips at 5 consecutive failures
        do {
            var m = ComputeSniperMachine()
            _ = m.transition(.startImmediate(cadence: .balanced, candidates: cands, now: day))
            for i in 1...5 {
                let effs = m.transition(.triggerNow(now: day.addingTimeInterval(TimeInterval(i * 100))))
                guard case .launchProbe(let pGen, _, _) = effs.last else {
                    Issue.record("Expected probe at \(i)")
                    return
                }
                _ = m.transition(
                    .probeOutcome(
                        generation: pGen,
                        outcome: .proxyOrBalanceTransient,
                        now: day.addingTimeInterval(TimeInterval(i * 100 + 1))
                    )
                )
                if i < 5 {
                    #expect(m.state.isWaiting)
                } else {
                    #expect(m.state == .stopped(reason: .hardBlocked(.proxyUnavailable)))
                }
            }
        }

        // 4. Windowed in-flight probe crossing windowEndAt:
        //    (4a) Once window fails after end -> .stopped(.windowExpired)
        do {
            var m = ComputeSniperMachine()
            let tIn = day.addingTimeInterval(119 * 60) // 01:59
            _ = m.transition(.startWindowed(schedule: schedOnce, cadence: .balanced, candidates: cands, now: tIn, calendar: cal))
            guard case .probing(let pGen, _, _, _, _, _, _, _, _, _, _, _, _) = m.state else {
                Issue.record("Expected immediate probing inside active window")
                return
            }
            let tPast = day.addingTimeInterval(121 * 60) // 02:01 (past 02:00)
            _ = m.transition(.reconcileClock(generation: nil, now: tPast, calendar: cal))
            #expect(m.state.isProbing)
            _ = m.transition(.probeOutcome(generation: pGen, outcome: .capacityMiss503, now: tPast, calendar: cal))
            #expect(m.state == .stopped(reason: .windowExpired(attempts: 1)))
        }

        //    (4b) Daily window fails after end -> rolls forward to next day's .armed
        do {
            var m = ComputeSniperMachine()
            let tIn = day.addingTimeInterval(119 * 60)
            _ = m.transition(.startWindowed(schedule: schedDaily, cadence: .balanced, candidates: cands, now: tIn, calendar: cal))
            let pGen = try #require(m.state.activeGeneration)
            let tPast = day.addingTimeInterval(121 * 60)
            _ = m.transition(.probeOutcome(generation: pGen, outcome: .capacityMiss503, now: tPast, calendar: cal))
            guard case .armed(_, _, _, _, _, _, let nextStart, let nextEnd, _) = m.state else {
                Issue.record("Expected daily rollover to .armed")
                return
            }
            #expect(nextStart > tPast)
            #expect(nextEnd > nextStart)
        }

        //    (4c) Even if windowEndAt passed during probe, probeSucceeded keeps GPU (.acquired) and never re-arms
        do {
            var m = ComputeSniperMachine()
            let tIn = day.addingTimeInterval(119 * 60)
            _ = m.transition(.startWindowed(schedule: schedDaily, cadence: .balanced, candidates: cands, now: tIn, calendar: cal))
            let pGen = try #require(m.state.activeGeneration)
            _ = m.transition(.reconcileClock(generation: nil, now: day.addingTimeInterval(121 * 60), calendar: cal))
            let effs = m.transition(.probeSucceeded(generation: pGen))
            #expect(m.state == .stopped(reason: .acquired))
            #expect(effs.contains(.updateActivityMode(.none)))
        }

        // 5. SniperTelemetryRingBuffer caps at 500 records and computes bestHours accurately
        do {
            var buf = SniperTelemetryRingBuffer()
            for i in 0..<550 {
                let hour = i < 50 ? 1 : (i % 2 == 0 ? 3 : 14)
                let outcome: SniperTelemetryOutcome = (hour == 3 && i % 4 == 0) ? .acquired : .capacityMiss
                buf.record(SniperTelemetryRecord(timestamp: day, hourOfDay: hour, accelerator: .a100, outcome: outcome))
            }
            #expect(buf.records.count == SniperTelemetryRingBuffer.maxRecords)
            let best = buf.bestHours(for: .a100, minSamples: 5, limit: 2)
            #expect(best.first?.hourOfDay == 3)
            #expect((best.first?.winRate ?? 0.0) > 0.4)
        }

        // 6. Slowing cadence (.balanced -> .conservative) lengthens waiting countdown; busy pipeline rejects start
        do {
            var m = ComputeSniperMachine()
            #expect(m.transition(.startImmediate(cadence: .balanced, candidates: cands, now: day, pipelineBusy: true)).isEmpty)
            #expect(m.state == .idle)
            #expect(m.transition(.startWindowed(schedule: schedOnce, cadence: .balanced, candidates: cands, pipelineBusy: true, now: day, calendar: cal)).isEmpty)
            #expect(m.state == .idle)

            _ = m.transition(.startImmediate(cadence: .balanced, candidates: cands, now: day, jitterUnit: 0.5))
            #expect(m.state.remainingSeconds == 30)
            _ = m.transition(.updateCadence(.conservative, now: day, jitterUnit: 0.5))
            #expect(m.state.remainingSeconds == 120)
            _ = m.transition(.updateCadence(.balanced, now: day, jitterUnit: 0.5))
            #expect(m.state.remainingSeconds == 30)
        }

        // 7. Fail-closed ColabPipelineFailureReason.fromAllocationError never retries .stopUnverified/.cancelled/unknown codes
        do {
            #expect(ColabPipelineFailureReason.fromAllocationError(.stopUnverified(endpoint: "m-s-x")) == .stopUnverified(endpoint: "m-s-x"))
            #expect(!ColabPipelineFailureReason.fromAllocationError(.stopUnverified(endpoint: "m-s-x")).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.cancelled).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.localPortInUse(8000)).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.proxyGuardBlockedAssign).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.driveMountUnverified).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.sessionLost404).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.backendFailure(code: "allocate_endpoint_unparsed")).supportsAutoRetry)
            #expect(!ColabPipelineFailureReason.fromAllocationError(.backendFailure(code: "cli_exit_2")).supportsAutoRetry)
            #expect(ColabPipelineFailureReason.fromAllocationError(.backendFailure(code: "http_503_unavailable")) == .allocationCapacity503)
            #expect(ColabPipelineFailureReason.fromAllocationError(.backendFailure(code: "http_502_bad_gateway")) == .allocationCapacity503)
            #expect(ColabPipelineFailureReason.fromAllocationError(.tunnelStartupTimedOut(seconds: 60, detail: "ssh timeout")) == .exposeFailed)
            #expect(ColabPipelineFailureReason.fromAllocationError(.sshTunnelFailed(exitCode: 255, detail: "kex failed")) == .exposeFailed)
            #expect(ColabPipelineFailureReason.fromAllocationError(.cloudflareTunnelFailed(detail: "cloudflared 502")) == .exposeFailed)
            #expect(!ColabPipelineFailureReason.exposeFailed.supportsAutoRetry)
        }

        // 8. Consecutive 503 stepped backoff (<=5 base, 6..12 90s, 13..20 180s, >=21 300s), 30x circuit breaker,
        //    updateCadence floor preservation, and 503 NOT resetting 429/412 combined throttle counters
        do {
            var m = ComputeSniperMachine()
            _ = m.transition(.startImmediate(cadence: .balanced, candidates: cands, maxAttempts: 120, now: day, jitterUnit: 0.5))
            var t = day
            for step in 1...ComputeSniperMachine.maxConsecutiveCapacity503 {
                let effs = m.transition(.triggerNow(now: t, calendar: cal))
                guard case .launchProbe(let pGen, _, _) = effs.last else {
                    Issue.record("Expected launchProbe at 503 step \(step)")
                    return
                }
                _ = m.transition(.probeOutcome(generation: pGen, outcome: .capacityMiss503, now: t, jitterUnit: 0.5, calendar: cal))
                if step < ComputeSniperMachine.maxConsecutiveCapacity503 {
                    #expect(m.consecutiveCapacity503 == step)
                    let expectedDelay: Int = switch step {
                    case 1...5: 30
                    case 6...12: 90
                    case 13...20: 180
                    default: 300
                    }
                    #expect(m.state.remainingSeconds == expectedDelay, "Step \(step) expected \(expectedDelay)s backoff, got \(m.state.remainingSeconds)s")
                    if step == 10 {
                        // Switching conservative -> balanced during escalated 503 streak must keep 90s floor
                        _ = m.transition(.updateCadence(.conservative, now: t, jitterUnit: 0.5, calendar: cal))
                        #expect(m.state.remainingSeconds == 120)
                        _ = m.transition(.updateCadence(.balanced, now: t, jitterUnit: 0.5, calendar: cal))
                        #expect(m.state.remainingSeconds == 90)
                    }
                    t = t.addingTimeInterval(TimeInterval(expectedDelay + 1))
                } else {
                    #expect(m.state == .stopped(reason: .hardBlocked(.capacity503CircuitBroken)))
                    #expect(m.consecutiveCapacity503 == 0)
                }
            }

            // Interleaved 503 MUST NOT clear 429/412 throttle streak
            var m2 = ComputeSniperMachine()
            _ = m2.transition(.startImmediate(cadence: .balanced, candidates: cands, maxAttempts: 20, now: day, jitterUnit: 0.5))
            let mixed: [SniperProbeOutcome] = [
                .rateLimited429(retryAfterSeconds: 120),
                .capacityMiss503,
                .precondition412(activeAssignments: 1),
                .capacityMiss503,
                .rateLimited429(retryAfterSeconds: 120),
                .precondition412(activeAssignments: 1)
            ]
            for (idx, outcome) in mixed.enumerated() {
                let effs = m2.transition(.triggerNow(now: day.addingTimeInterval(TimeInterval(idx * 400)), calendar: cal))
                guard case .launchProbe(let pGen, _, _) = effs.last else {
                    Issue.record("Expected probe at mixed idx \(idx)")
                    return
                }
                _ = m2.transition(.probeOutcome(generation: pGen, outcome: outcome, now: day.addingTimeInterval(TimeInterval(idx * 400 + 1)), jitterUnit: 0.5, calendar: cal))
            }
            #expect(m2.state == .stopped(reason: .hardBlocked(.precondition412Exhausted)))
        }
    }

    // MARK: - 11. Preserve-GPU-First (.channelUnavailable), Session-Lifetime Cloudflare & Diagnostic Bundle Formatter

    @Test("Preserve-GPU-First: .channelUnavailable keeps GPU billed/busy, recovers via .exposeSucceeded or .retryExpose, and only stops on explicit user stop")
    func verifyPreserveGPUChannelUnavailableLifecycle() {
        var machine = ColabPipelineMachine()
        _ = machine.transition(.startNewRun)
        let rid = machine.activeRunID
        _ = machine.transition(.preflightPassed(runID: rid))
        _ = machine.transition(.allocationSucceeded(runID: rid, endpoint: "m-s-gpu-gold", requiresDriveMount: false))
        _ = machine.transition(.bootstrapSucceeded(runID: rid))
        #expect(machine.state == .exposing(runID: rid, endpoint: "m-s-gpu-gold"))

        // 1. All channels fail during .exposing -> NEVER emits .stopAndVerifySession; enters .channelUnavailable!
        let failEffs = machine.transition(.exposeFailed(runID: rid))
        #expect(failEffs.isEmpty)
        #expect(machine.state == .channelUnavailable(runID: rid, endpoint: "m-s-gpu-gold"))
        #expect(machine.activeEndpoint == "m-s-gpu-gold")
        #expect(machine.isBilling && machine.isRemoteBilled && machine.isBusy && machine.isRunning && machine.isChannelUnavailable)

        // Anti-double-open / SniperPipelineMutex preserved while .channelUnavailable
        #expect(machine.transition(.startNewRun).isEmpty)
        #expect(machine.transition(.startReattach(endpoint: "m-s-other", origin: .externalTakeover)).isEmpty)

        // 2. retryExpose re-enters .exposing WITHOUT re-allocating or reloading model
        let retryEffs = machine.transition(.retryExpose(runID: rid))
        #expect(machine.state == .exposing(runID: rid, endpoint: "m-s-gpu-gold"))
        #expect(retryEffs == [.openTunnel(runID: rid, endpoint: "m-s-gpu-gold")])

        // 3. Direct recovery from .channelUnavailable -> .ready via .exposeSucceeded
        _ = machine.transition(.exposeFailed(runID: rid))
        let recoverEffs = machine.transition(.exposeSucceeded(runID: rid))
        #expect(machine.state == .ready(runID: rid, endpoint: "m-s-gpu-gold", readyConfirmationActive: true))
        #expect(recoverEffs == [.scheduleReadyConfirmationHitstop(runID: rid)])

        // 4. Losing last usable channel during ready hitstop clears hitstop and enters .channelUnavailable
        let dropLastEffs = machine.transition(.exposeFailed(runID: rid))
        #expect(machine.state == .channelUnavailable(runID: rid, endpoint: "m-s-gpu-gold"))
        #expect(dropLastEffs == [.clearReadyConfirmation])

        // 5. Explicit user stop from .channelUnavailable locks tunnel & verifies stop -> receipt -> idle
        let stopEffs = machine.transition(.requestWindDown(reason: .manualStop, saveToDrive: true))
        let stopRunID = machine.activeRunID
        #expect(machine.state == .windingDown(runID: stopRunID, endpoint: "m-s-gpu-gold", saveToDrive: true))
        #expect(stopEffs == [
            .lockTunnelClosed(endpoint: "m-s-gpu-gold"),
            .stopAndVerifySession(runID: stopRunID, endpoint: "m-s-gpu-gold", saveToDrive: true, reason: .manualStop)
        ])
        _ = machine.transition(.windDownVerified(runID: stopRunID, durationSeconds: 180, costCU: 0.6))
        #expect(machine.state == .receipt(endpoint: "m-s-gpu-gold", durationSeconds: 180, costCU: 0.6, savedToDrive: true))
        _ = machine.transition(.receiptDismissed)
        #expect(machine.state == .idle)

        // 6. `.recoveringTunnel` accepts `.exposeSucceeded` (e.g. Cloudflare comes online while SSH is reconnecting)
        var rec = ColabPipelineMachine(state: .recoveringTunnel(runID: 88, endpoint: "m-s-rec", attempt: 2))
        let recEffs = rec.transition(.exposeSucceeded(runID: 88))
        #expect(recEffs.isEmpty)
        #expect(rec.state == .ready(runID: 88, endpoint: "m-s-rec", readyConfirmationActive: false))

        // 7. `.exposing` accepts `.requestWindDown` (e.g. balance floor / confirmed Stop right after retryExpose)
        var expStop = ColabPipelineMachine(state: .exposing(runID: 99, endpoint: "m-s-exp-stop"))
        let expStopEffs = expStop.transition(.requestWindDown(reason: .balanceFloorReached, saveToDrive: false))
        let expStopRunID = expStop.activeRunID
        #expect(expStop.state == .windingDown(runID: expStopRunID, endpoint: "m-s-exp-stop", saveToDrive: false))
        #expect(expStopEffs == [
            .lockTunnelClosed(endpoint: "m-s-exp-stop"),
            .stopAndVerifySession(runID: expStopRunID, endpoint: "m-s-exp-stop", saveToDrive: false, reason: .balanceFloorReached)
        ])
    }

    @Test("Cloudflare defaults to enabled + session-lifetime (0 min / nil expiresAt) while preserving persisted timed configs")
    func verifyCloudflareSessionLifetimeDefaultsAndCodable() throws {
        let guards = ComputeGuardsConfig()
        #expect(guards.defaultCloudflareMinutes == 0)

        let draft = ComputeDraftConfig.defaultConfig(for: .llm)
        #expect(draft.enableCloudflareTunnel)
        #expect(draft.cloudflareExposureMinutes == 0)
        #expect(draft.isCloudflareSessionLifetime)

        // Timed value (45 min) is preserved cleanly; small positive (2 min) clamps to 5; overflow clamps to 1440
        var timedDraft = draft
        timedDraft.cloudflareExposureMinutes = 45
        #expect(timedDraft.cloudflareExposureMinutes == 45)
        #expect(!timedDraft.isCloudflareSessionLifetime)
        timedDraft.cloudflareExposureMinutes = 2
        #expect(timedDraft.cloudflareExposureMinutes == 5)
        timedDraft.cloudflareExposureMinutes = 0
        #expect(timedDraft.cloudflareExposureMinutes == 0 && timedDraft.isCloudflareSessionLifetime)

        // Persisted JSON with explicit timed 30 min & disabled CF still decodes accurately; missing keys default to true & 0
        let decoder = JSONDecoder()
        let legacyPersisted = try decoder.decode(
            ComputeDraftConfig.self,
            from: Data(#"{"recipe":"llm","accelerator":"a100","enableCloudflareTunnel":false,"cloudflareExposureMinutes":30}"#.utf8)
        )
        #expect(!legacyPersisted.enableCloudflareTunnel)
        #expect(legacyPersisted.cloudflareExposureMinutes == 30)

        let minimalNew = try decoder.decode(
            ComputeDraftConfig.self,
            from: Data(#"{"recipe":"comfyui","accelerator":"l4"}"#.utf8)
        )
        #expect(minimalNew.enableCloudflareTunnel)
        #expect(minimalNew.cloudflareExposureMinutes == 0)

        // ComputePublicExposureHandle supports nil expiresAt (session-lifetime), timed expiresAt, and legacy JSON decoding
        let url = try #require(URL(string: "https://demo-gpu.trycloudflare.com"))
        let sessionHandle = ComputePublicExposureHandle(publicURL: url, expiresAt: nil)
        #expect(sessionHandle.isSessionLifetime)
        let encoded = try JSONEncoder().encode(sessionHandle)
        let decoded = try decoder.decode(ComputePublicExposureHandle.self, from: encoded)
        #expect(decoded == sessionHandle && decoded.expiresAt == nil && decoded.isSessionLifetime)

        let legacyHandleJSON = Data(#"{"publicURL":"https://demo-gpu.trycloudflare.com","expiresAt":null,"hasQuickAccessKey":false}"#.utf8)
        let decodedLegacyHandle = try decoder.decode(ComputePublicExposureHandle.self, from: legacyHandleJSON)
        #expect(decodedLegacyHandle == sessionHandle)

        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let timedHandle = ComputePublicExposureHandle(publicURL: url, expiresAt: expiry)
        #expect(!timedHandle.isSessionLifetime && timedHandle.expiresAt == expiry)
    }

    @Test("ComputeDiagnosticBundleFormatter redacts secrets, OAuth/API keys, Cloudflare tokens, cookies & public IPs, strips ANSI CSI+OSC, caps stderr tail at 4096 chars, and formats deterministic Markdown report")
    func verifyDiagnosticBundleFormatter() throws {
        let longPrefix = String(repeating: "A", count: 5_000)
        let cfSingleSegmentToken = "eyJhIjoiYWJjZGVmMTIzNDU2Nzg5MCIsInQiOiJ0dW5uZWwtaWQiLCJzIjoic2VjcmV0In0="
        let rawDetail = """
        \u{001B}[31mERROR\u{001B}[0m \u{001B}]0;hidden-osc-title\u{0007}\u{001B}]8;;https://example.com\u{001B}\\ \(longPrefix)
        cloudflared tunnel run --token \(cfSingleSegmentToken) --token="quoted_cli_secret_99"
        CF_TUNNEL_TOKEN="quoted_cf_env_secret"
        {"HF_TOKEN": "hf_JsonSecret12345678", "Authorization": "Basic dXNlcjpwYXNzMTIzNA==", "refresh_token": "1//0gJSON_REFRESH_SECRET", "client_secret": "GOCSPX-myClientSecret"}
        standalone_hf=hf_AbCdEfGhIjKlMnOpQrSt standalone_rt=1//0gREFRESH_SECRET_TOKEN_ABC
        oauth_code=4/0AfJohXlAuthCodeSecret99 api=AIzaSyD1234567890ABCDEFGHIJKL sk-proj-superSecretApiKey123456
        x-himalaya-key: himalaya_quick_secret_42
        Set-Cookie: sessionid=abc123def456; HttpOnly; Secure
        https://colab.example.com/auth?access_token=tok_query_123&code=code_query_456&key=key_query_789
        Authorization: Bearer secret_token_123456789
        http://alice:supersecret@127.0.0.1:7890 listen=0.0.0.0:8000 peer=34.125.88.14
        FINAL_ROOT_CAUSE_LINE
        """
        let sanitized = try #require(ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(rawDetail))
        #expect(sanitized.count <= ComputeDiagnosticBundleFormatter.maxDetailCharacters)

        // CE #11: Redact `*.trycloudflare.com`, `TUNNEL_TOKEN=<non-JWT>`, and caller-supplied `additionalSecrets`
        let ce11Raw = "Quick URL https://quiet-forest-9821.trycloudflare.com/v1 TUNNEL_TOKEN=plain_non_jwt_secret live=MyCustomLiveSecret999"
        let ce11Redacted = ComputeDiagnosticBundleFormatter.redactSecrets(ce11Raw, additionalSecrets: ["MyCustomLiveSecret999"])
        #expect(!ce11Redacted.contains("quiet-forest-9821"))
        #expect(ce11Redacted.contains("https://<redacted>.trycloudflare.com/v1"))
        #expect(!ce11Redacted.contains("plain_non_jwt_secret"))
        #expect(ce11Redacted.contains("TUNNEL_TOKEN=[REDACTED]"))
        #expect(!ce11Redacted.contains("MyCustomLiveSecret999"))
        #expect(ce11Redacted.contains("live=[REDACTED]"))
        #expect(sanitized.hasSuffix("FINAL_ROOT_CAUSE_LINE"))
        // Verify ZERO leaked secrets / tokens / public IPs / ANSI escapes
        for forbidden in [
            cfSingleSegmentToken,
            "quoted_cli_secret_99",
            "quoted_cf_env_secret",
            "hf_JsonSecret12345678",
            "0gJSON_REFRESH_SECRET",
            "hf_AbCdEfGhIjKlMnOpQrSt",
            "dXNlcjpwYXNzMTIzNA==",
            "0gREFRESH_SECRET_TOKEN_ABC",
            "GOCSPX-myClientSecret",
            "0AfJohXlAuthCodeSecret99",
            "AIzaSyD1234567890ABCDEFGHIJKL",
            "sk-proj-superSecretApiKey123456",
            "himalaya_quick_secret_42",
            "sessionid=abc123def456",
            "tok_query_123",
            "code_query_456",
            "key_query_789",
            "secret_token_123456789",
            "alice:supersecret",
            "34.125.88.14",
            "\u{001B}",
            "hidden-osc-title"
        ] {
            #expect(!sanitized.contains(forbidden), "Redaction leaked forbidden token: \(forbidden)")
        }
        // Verify loopback 127.0.0.1 & wildcard 0.0.0.0 stay intact while public IPv4 is redacted
        #expect(sanitized.contains("http://[REDACTED]@127.0.0.1:7890"))
        #expect(sanitized.contains("listen=0.0.0.0:8000"))
        #expect(sanitized.contains("peer=[REDACTED_IP]"))
        #expect(sanitized.contains("Bearer [REDACTED]"))
        #expect(sanitized.contains("hf_[REDACTED]"))
        #expect(sanitized.contains("1//[REDACTED]"))
        #expect(sanitized.contains("4/[REDACTED]"))
        #expect(sanitized.contains("AIza[REDACTED]"))
        #expect(sanitized.contains("sk-[REDACTED]"))

        // Standalone OSC strip verification (short input not truncated by 4096-char cap)
        let oscShort = try #require(
            ComputeDiagnosticBundleFormatter.sanitizeAndTruncate("\u{001B}]0;title\u{0007}ok\u{001B}]8;;url\u{001B}\\done")
        )
        #expect(oscShort == "okdone")

        let ts = Date(timeIntervalSince1970: 1_750_000_000)
        let entry = ComputeDiagnosticTimelineEntry(
            timestamp: ts,
            stage: "exposing",
            durationSeconds: 42.5,
            detail: "SSH timed out; Cloudflare active"
        )
        let input = ComputeDiagnosticBundleInput(
            generatedAt: ts,
            appVersion: "1.2.3 (45)",
            proxyMode: "HTTP",
            proxyPort: 7890,
            pipelineStage: "channelUnavailable",
            endpoint: "m-s-diag-1",
            gpuSummary: "A100 80GB",
            modelSummary: "qwen3-32b (Q6_K)",
            vramSummary: "37.2 / 80.0 GB",
            localSSHStatus: "failed (exit 255)",
            cloudflareStatus: "active (session-lifetime)",
            timeline: [entry],
            errorSummary: "Local SSH timed out after 60s",
            errorDetailTail: rawDetail,
            recentComputeLogs: ["[INFO] Connected with ya29.a0AfH6SMB_SECRET_TOKEN_XYZ"],
            recentProxyLogs: ["[WARN] Upstream reset on http://bob:pass123@127.0.0.1:7890"]
        )
        let report = ComputeDiagnosticBundleFormatter.format(input)
        #expect(report.contains("# Himalaya Compute Diagnostic Report"))
        #expect(report.contains("- App Version: 1.2.3 (45)"))
        #expect(report.contains("- Proxy Routing: HTTP (port 7890)"))
        #expect(report.contains("- Pipeline Stage: channelUnavailable"))
        #expect(report.contains("- Active Endpoint: m-s-diag-1"))
        #expect(report.contains("- Local SSH Tunnel: failed (exit 255)"))
        #expect(report.contains("- Cloudflare Tunnel: active (session-lifetime)"))
        #expect(report.contains("exposing (42.50s) — SSH timed out; Cloudflare active"))
        #expect(report.contains("FINAL_ROOT_CAUSE_LINE"))
        #expect(!report.contains("ya29.a0AfH6SMB_SECRET_TOKEN_XYZ"))
        #expect(!report.contains("bob:pass123"))
        #expect(report.contains("ya29.[REDACTED]"))
    }

    // MARK: - 12. In-Place Model Hot-Swap Planner, Target Isolation & Backward-Compatible Workload Progress

    @Test("ComputeModelSwapPlanner enforces VRAM hard-block (A100 40GB blocks 70B, A100 80GB allows), unknown VRAM confirmation, HF token gating, same-model no-op guard, cross-recipe & Notebook rejection, and target field isolation")
    func verifyModelSwapPlannerAndTargetIsolation() throws {
        var activeA100 = ComputeDraftConfig.defaultConfig(for: .llm)
        activeA100.accelerator = .a100
        activeA100.require80GB = false
        activeA100.requestHighMem = true
        activeA100.modelID = "qwen3-32b"
        activeA100.quantization = .q4_K_M
        activeA100.localPort = 8012
        activeA100.mountDrive = true
        activeA100.enableCloudflareTunnel = true
        activeA100.cloudflareExposureMinutes = 45
        activeA100.idleShutdownMinutes = 60
        activeA100.saveBeforeShutdown = true

        // 70B custom LLM spec (Q4_K_M requires 42 + 12 + 1.2 = 55.2 GB; Q6_K requires 58 + 12 + 1.2 = 71.2 GB)
        let model70BSpec = ComputeModelSpec(
            id: "meta-llama/Llama-3.3-70B-Instruct-GGUF",
            recipe: .llm,
            displayName: "Llama-3.3-70B",
            hfRepoID: "meta-llama/Llama-3.3-70B-Instruct-GGUF",
            requiresHFToken: false,
            weightsGBByQuant: [.q8_0: 74.0, .q6_K: 58.0, .q4_K_M: 42.0],
            kvCacheGB: 12.0
        )
        let target70BQ4 = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            customModelRepoID: "meta-llama/Llama-3.3-70B-Instruct-GGUF",
            quantization: .q4_K_M,
            displayName: "Llama-3.3-70B"
        )

        // 1. A100 40GB hard-blocks 70B Q4_K_M (42 + 12 + 2.5 = 56.5 GiB > 40.0 GiB)
        let blockedOn40 = ComputeModelSwapPlanner.evaluate(
            target: target70BQ4,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 40.0,
            hasHFToken: true,
            confirmedUnknownVRAM: false,
            targetModelSpec: model70BSpec
        )
        guard case .vramOverflow(let overflowEst) = blockedOn40 else {
            Issue.record("Expected .vramOverflow on A100 40GB for 70B, got \(blockedOn40)")
            return
        }
        #expect(blockedOn40.isHardBlocked && !blockedOn40.isAllowed)
        #expect(overflowEst.phase == .measuredNvidiaSMI)
        #expect(overflowEst.capacityGB == 40.0)
        #expect((overflowEst.breakdown?.requiredGB ?? 0) == 56.5)

        // 2. A100 80GB allows 70B Q4_K_M cleanly (56.5 / 80.0 = 70.6%)
        let allowedOn80 = ComputeModelSwapPlanner.evaluate(
            target: target70BQ4,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true,
            confirmedUnknownVRAM: false,
            targetModelSpec: model70BSpec
        )
        guard case .allowed(let okEst) = allowedOn80 else {
            Issue.record("Expected .allowed on A100 80GB for 70B Q4_K_M, got \(allowedOn80)")
            return
        }
        #expect(allowedOn80.isAllowed && !allowedOn80.isHardBlocked && !allowedOn80.isTightWarning)
        #expect(okEst.capacityGB == 80.0)

        // 2b. A100 80GB with 70B Q6_K (58 + 12 + 2.9 = 72.9 / 80.0 = 91.1% >= 88%) -> .allowedWithTightWarning
        let target70BQ6 = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            customModelRepoID: "meta-llama/Llama-3.3-70B-Instruct-GGUF",
            quantization: .q6_K,
            displayName: "Llama-3.3-70B"
        )
        let tightOn80 = ComputeModelSwapPlanner.evaluate(
            target: target70BQ6,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true,
            confirmedUnknownVRAM: false,
            targetModelSpec: model70BSpec
        )
        guard case .allowedWithTightWarning(let tightEst) = tightOn80 else {
            Issue.record("Expected .allowedWithTightWarning on A100 80GB for 70B Q6_K, got \(tightOn80)")
            return
        }
        #expect(tightOn80.isAllowed && tightOn80.isTightWarning && !tightOn80.isHardBlocked)
        #expect((tightEst.breakdown?.requiredGB ?? 0) == 72.9)

        // 3. Unknown custom repo requires confirmation until confirmedUnknownVRAM == true
        let unknownCustom = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            customModelRepoID: "community/Mystery-Model-GGUF",
            quantization: .auto,
            displayName: "Mystery-Model-GGUF"
        )
        let needsConfirm = ComputeModelSwapPlanner.evaluate(
            target: unknownCustom,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true,
            confirmedUnknownVRAM: false
        )
        #expect(needsConfirm.requiresConfirmation && !needsConfirm.isAllowed && !needsConfirm.isHardBlocked)
        #expect(needsConfirm.estimate?.isUnknown == true)

        let confirmedUnknown = ComputeModelSwapPlanner.evaluate(
            target: unknownCustom,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true,
            confirmedUnknownVRAM: true
        )
        #expect(confirmedUnknown.isAllowed && !confirmedUnknown.requiresConfirmation)
        #expect(confirmedUnknown.estimate?.isUnknown == true)

        // 4. Built-in gated model (Llama 3.1 8B) without HF token -> .missingHFToken
        let gatedTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "llama31-8b",
            customModelRepoID: nil,
            quantization: .q8_0,
            displayName: "Llama 3.1 8B"
        )
        let missingTokenVerdict = ComputeModelSwapPlanner.evaluate(
            target: gatedTarget,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: false
        )
        #expect(missingTokenVerdict == .missingHFToken(modelName: "Llama 3.1 8B"))
        #expect(missingTokenVerdict.isHardBlocked)

        let withTokenVerdict = ComputeModelSwapPlanner.evaluate(
            target: gatedTarget,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true
        )
        #expect(withTokenVerdict.isAllowed)

        // 5. Same model + same quantization -> .sameAsCurrent; same model + different quant -> allowed!
        let sameTarget = ComputeModelSwapTarget.fromConfig(activeA100)
        #expect(sameTarget.matches(activeA100))
        let sameVerdict = ComputeModelSwapPlanner.evaluate(
            target: sameTarget,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true
        )
        #expect(sameVerdict == .sameAsCurrent)
        #expect(sameVerdict.isHardBlocked)

        let quantUpgradeTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            customModelRepoID: nil,
            quantization: .q8_0,
            displayName: "Qwen3-32B"
        )
        #expect(!quantUpgradeTarget.matches(activeA100))
        let quantUpgradeVerdict = ComputeModelSwapPlanner.evaluate(
            target: quantUpgradeTarget,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true
        )
        #expect(quantUpgradeVerdict.isAllowed)

        // 6. Cross-recipe swap forbidden (LLM -> ComfyUI)
        let crossRecipeTarget = ComputeModelSwapTarget(
            recipe: .comfyui,
            modelID: "sdxl",
            customModelRepoID: nil,
            quantization: .auto,
            displayName: "SDXL 1.0"
        )
        let crossVerdict = ComputeModelSwapPlanner.evaluate(
            target: crossRecipeTarget,
            activeConfig: activeA100,
            activeMeasuredVRAMGB: 80.0,
            hasHFToken: true
        )
        #expect(crossVerdict == .recipeMismatch(active: .llm, target: .comfyui))
        #expect(crossVerdict.isHardBlocked)

        // 7. Notebook recipe strictly forbids hot-swap
        let notebookConfig = ComputeDraftConfig.defaultConfig(for: .notebook)
        let notebookTarget = ComputeModelSwapTarget(
            recipe: .notebook,
            modelID: "nb-torch",
            customModelRepoID: nil,
            quantization: .auto,
            displayName: "PyTorch 2.6"
        )
        let notebookVerdict = ComputeModelSwapPlanner.evaluate(
            target: notebookTarget,
            activeConfig: notebookConfig,
            activeMeasuredVRAMGB: 16.0,
            hasHFToken: true
        )
        #expect(notebookVerdict == .unsupportedRecipe(.notebook))
        #expect(notebookVerdict.isHardBlocked)

        // 8. ComfyUI supports hot-swap between models (e.g. flux-dev -> sdxl) and blocks same model
        let activeComfy = ComputeDraftConfig.defaultConfig(for: .comfyui)
        let comfySame = ComputeModelSwapTarget.fromConfig(activeComfy)
        #expect(
            ComputeModelSwapPlanner.evaluate(
                target: comfySame,
                activeConfig: activeComfy,
                activeMeasuredVRAMGB: 24.0,
                hasHFToken: true
            ) == .sameAsCurrent
        )
        let comfyToSDXL = ComputeModelSwapPlanner.evaluate(
            target: crossRecipeTarget,
            activeConfig: activeComfy,
            activeMeasuredVRAMGB: 24.0,
            hasHFToken: true
        )
        #expect(comfyToSDXL.isAllowed)

        // 9. ComputeModelSwapTarget.applying(to:) ONLY mutates model/customRepo/quantization and preserves ALL GPU/tunnel/port/guard fields
        let applied = target70BQ4.applying(to: activeA100)
        #expect(target70BQ4.matches(applied))
        #expect(applied.customModelRepoID == "meta-llama/Llama-3.3-70B-Instruct-GGUF")
        #expect(applied.quantization == .q4_K_M)
        #expect(applied.recipe == activeA100.recipe)
        #expect(applied.accelerator == activeA100.accelerator)
        #expect(applied.require80GB == activeA100.require80GB)
        #expect(applied.requestHighMem == activeA100.requestHighMem)
        #expect(applied.mountDrive == activeA100.mountDrive)
        #expect(applied.localPort == activeA100.localPort)
        #expect(applied.enableCloudflareTunnel == activeA100.enableCloudflareTunnel)
        #expect(applied.cloudflareExposureMinutes == activeA100.cloudflareExposureMinutes)
        #expect(applied.idleShutdownMinutes == activeA100.idleShutdownMinutes)
        #expect(applied.saveBeforeShutdown == activeA100.saveBeforeShutdown)

        // Swapping back from custom repo to built-in clears customModelRepoID cleanly
        let backToBuiltIn = quantUpgradeTarget.applying(to: applied)
        #expect(backToBuiltIn.customModelRepoID == nil)
        #expect(backToBuiltIn.modelID == "qwen3-32b")
        #expect(backToBuiltIn.quantization == .q8_0)
        #expect(quantUpgradeTarget.matches(backToBuiltIn))
    }

    @Test("ComputeWorkloadProgress decodes legacy JSON without oldServerStopped as false and round-trips explicit true")
    func verifyWorkloadProgressBackwardCompatibleCodable() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()

        // Legacy payload missing `oldServerStopped` key -> decodes cleanly with `oldServerStopped == false`
        let legacyJSON = Data(
            #"{"stage":"pullingModel","fractionCompleted":0.42,"downloadedGB":8.4,"totalGB":20.0,"measuredVRAMGB":80.0}"#.utf8
        )
        let decodedLegacy = try decoder.decode(ComputeWorkloadProgress.self, from: legacyJSON)
        #expect(decodedLegacy.stage == .pullingModel)
        #expect(decodedLegacy.fractionCompleted == 0.42)
        #expect(decodedLegacy.downloadedGB == 8.4)
        #expect(decodedLegacy.totalGB == 20.0)
        #expect(decodedLegacy.measuredVRAMGB == 80.0)
        #expect(decodedLegacy.oldServerStopped == false)

        // Default init also sets `oldServerStopped == false`
        let defaultInit = ComputeWorkloadProgress(stage: .startingServer, fractionCompleted: 0.75)
        #expect(defaultInit.oldServerStopped == false)

        // Explicit `oldServerStopped: true` encodes and decodes faithfully
        let stoppedProgress = ComputeWorkloadProgress(
            stage: .startingServer,
            fractionCompleted: 0.85,
            downloadedGB: 20.0,
            totalGB: 20.0,
            measuredVRAMGB: 80.0,
            oldServerStopped: true
        )
        let encoded = try encoder.encode(stoppedProgress)
        let decodedNew = try decoder.decode(ComputeWorkloadProgress.self, from: encoded)
        #expect(decodedNew == stoppedProgress)
        #expect(decodedNew.oldServerStopped == true)
    }

    @Test("ComputeDiagnosticBundleFormatter redacts local macOS home paths and ComputeModelSwapPlanner respects explicit activeAccelerator override")
    func verifyHomePathRedactionAndActiveAcceleratorOverride() throws {
        let syntheticHome = "/" + "Users" + "/alice.dev"
        let rawDetail = "Permission denied opening \(syntheticHome)/.ssh/id_ed25519 with hf_SecretToken1234567890"
        let sanitized = try #require(ComputeDiagnosticBundleFormatter.sanitizeAndTruncate(rawDetail))
        #expect(!sanitized.contains(syntheticHome))
        #expect(sanitized.contains("~/.ssh/id_ed25519"))
        #expect(sanitized.contains("hf_[REDACTED]"))

        // Draft config says A100 80GB, but live taken-over GPU is T4 (15 GB) -> 32B Q4_K_M MUST be hard-blocked
        var a100Draft = ComputeDraftConfig.defaultConfig(for: .llm)
        a100Draft.accelerator = .a100
        a100Draft.require80GB = true
        a100Draft.modelID = "qwen25-7b"

        let target32B = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            quantization: .q4_K_M,
            displayName: "Qwen3-32B"
        )
        let verdict = ComputeModelSwapPlanner.evaluate(
            target: target32B,
            activeConfig: a100Draft,
            activeMeasuredVRAMGB: nil,
            hasHFToken: true,
            activeAccelerator: .t4
        )
        if case .vramOverflow(let est) = verdict {
            #expect(est.capacityGB == 15.0)
        } else {
            Issue.record("Expected .vramOverflow when activeAccelerator == .t4, got \(verdict)")
        }
    }

    // MARK: - 12. HA Phase 0–3 Anti-False-Green Core Property Suites

    @Test("HA Phase 0: zero-default watchdog guards, UserReleaseToken gate, ActiveRunLease Codable, and Preserve-GPU-First workloadFailed / termination")
    func verifyPhase0AntiAccidentalReleaseAndLeaseAnchor() throws {
        // 1. Default guards never auto-suicide (maxRunMinutes == 0, defaultIdleMinutes == 0), while explicit persisted values survive!
        let defaultGuards = ComputeGuardsConfig()
        #expect(defaultGuards.maxRunMinutes == 0)
        #expect(defaultGuards.defaultIdleMinutes == 0)
        let defaultDraft = ComputeDraftConfig.defaultConfig(for: .llm)
        #expect(defaultDraft.idleShutdownMinutes == 0)

        let decoder = JSONDecoder()
        let emptyGuards = try decoder.decode(ComputeGuardsConfig.self, from: Data("{}".utf8))
        #expect(emptyGuards.maxRunMinutes == 0 && emptyGuards.defaultIdleMinutes == 0)
        let legacyNonZeroGuards = try decoder.decode(
            ComputeGuardsConfig.self,
            from: Data(#"{"maxRunMinutes":120,"balanceFloorCU":5.0,"defaultIdleMinutes":30}"#.utf8)
        )
        #expect(legacyNonZeroGuards.maxRunMinutes == 120)
        #expect(legacyNonZeroGuards.defaultIdleMinutes == 30)
        let legacyNonZeroDraft = try decoder.decode(
            ComputeDraftConfig.self,
            from: Data(#"{"recipe":"llm","accelerator":"a100","idleShutdownMinutes":45}"#.utf8)
        )
        #expect(legacyNonZeroDraft.idleShutdownMinutes == 45)

        // 2. UserReleaseToken endpoint authorization (fail-closed on mismatch / empty)
        let boundToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: "m-s-gpu-1")
        #expect(boundToken.authorizes(endpoint: "m-s-gpu-1"))
        #expect(!boundToken.authorizes(endpoint: "m-s-gpu-2"))
        #expect(!boundToken.authorizes(endpoint: "   "))
        let wildcardToken = UserReleaseToken(source: .explicitGuardShutdown)
        #expect(wildcardToken.authorizes(endpoint: "m-s-gpu-1"))

        // 3. ActiveRunLease round-trips cleanly and rejects corrupted empty endpoint/accountID
        let acquired = Date(timeIntervalSince1970: 1_750_000_000)
        let lease = ActiveRunLease(
            accountID: "acct-alpha",
            endpoint: "m-s-lease-99",
            sessionName: "himalaya-llm-1",
            accelerator: .a100,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: true,
            acquiredAt: acquired
        )
        #expect(lease.isValid)
        let encodedLease = try JSONEncoder().encode(lease)
        let decodedLease = try decoder.decode(ActiveRunLease.self, from: encodedLease)
        #expect(decodedLease == lease)

        #expect(throws: (any Error).self) {
            _ = try decoder.decode(
                ActiveRunLease.self,
                from: Data(#"{"accountID":" ","endpoint":"m-s-x","accelerator":"t4","localPort":8000,"recipe":"llm"}"#.utf8)
            )
        }

        // 4. ColabPipelineMachine: bootstrapFailed / driveMountTimedOut preserve GPU in .workloadFailed with retry & token-gated stop
        var pipeline = ColabPipelineMachine(state: .bootstrapping(runID: 1, endpoint: "m-s-gold"))
        #expect(pipeline.transition(.requestCancel).isEmpty, "Plain cancel during billing MUST be a no-op")
        #expect(pipeline.transition(.bootstrapFailed(runID: 1)).isEmpty)
        #expect(pipeline.state == .workloadFailed(runID: 1, endpoint: "m-s-gold", reason: .bootstrapFailed))
        #expect(pipeline.isBilling && pipeline.isWorkloadFailed && pipeline.activeEndpoint == "m-s-gold")

        // Mismatched token is rejected; retryBootstrap re-enters bootstrapping without reallocating
        let wrongTok = UserReleaseToken(source: .stopConfirmationSheet, endpoint: "m-s-other")
        #expect(pipeline.transition(.requestExplicitStop(token: wrongTok)).isEmpty)
        #expect(pipeline.transition(.retryBootstrap(runID: 1)) == [.startBootstrapWorkload(runID: 1, endpoint: "m-s-gold")])
        #expect(pipeline.state == .bootstrapping(runID: 1, endpoint: "m-s-gold", pendingDriveMount: false))

        // App termination detaches locally ONLY — zero stopAndVerifySession or lockTunnelClosed!
        let termEffs = pipeline.transition(.prepareForAppTermination)
        #expect(pipeline.state == .idle)
        #expect(termEffs == [.detachLocalOnlyForTermination(endpoint: "m-s-gold")])
    }

    @Test("HA Phase 1: Tunnel fast+background backoff, networkBecameAvailable reset, dual-FSM sync, and reattach non-404 self-heal")
    func verifyPhase1TunnelSelfHealingAndPipelineSync() {
        #expect(ColabTunnelMachine.fastReconnectBackoffSeconds == [1.0, 2.0, 4.0, 8.0, 15.0])
        #expect((1...5).map(ColabTunnelMachine.fastReconnectDelaySeconds(forAttempt:)) == [1.0, 2.0, 4.0, 8.0, 15.0])
        #expect(ColabTunnelMachine.backgroundReconnectDelaySeconds(forAttempt: 1) == 30.0)
        #expect(ColabTunnelMachine.backgroundReconnectDelaySeconds(forAttempt: 2) == 60.0)
        #expect(ColabTunnelMachine.backgroundReconnectDelaySeconds(forAttempt: 9) == 60.0)

        var tunnel = ColabTunnelMachine()
        _ = tunnel.transition(.open(endpoint: "m-s-ha-1", enableSSH: true, enableCloudflare: false))
        _ = tunnel.transition(.connectionEstablished(generation: tunnel.activeGeneration))
        _ = tunnel.transition(.connectionDropped(generation: tunnel.activeGeneration))

        // Exhaust attempts 1..4 -> stays reconnecting
        for expectedNext in 2...5 {
            _ = tunnel.transition(.reconnectAttemptFailed(generation: tunnel.activeGeneration, isHTTP404: false))
            #expect(tunnel.state == .active(endpoint: "m-s-ha-1", ssh: .reconnecting(attempt: expectedNext), cloudflare: .disabled))
        }
        // 5th failure -> `.failed` + `.notifyAllChannelsUnavailable` + 30s background self-heal
        let exhaustEffs = tunnel.transition(.reconnectAttemptFailed(generation: tunnel.activeGeneration, isHTTP404: false))
        #expect(tunnel.areAllChannelsUnavailable)
        #expect(tunnel.backgroundReconnectAttempt == 1)
        #expect(exhaustEffs.contains(.notifyAllChannelsUnavailable(endpoint: "m-s-ha-1")))
        #expect(exhaustEffs.contains(.scheduleBackgroundReconnect(endpoint: "m-s-ha-1", attempt: 1, delaySeconds: 30.0)))

        // Background probe fails -> escalates to 60s cap (never permanently gives up!)
        let tickEffs = tunnel.transition(.backgroundReconnectTick)
        #expect(tickEffs.contains(.notifyAllChannelsRecovering(endpoint: "m-s-ha-1")))
        let bgFailEffs = tunnel.transition(.reconnectAttemptFailed(generation: tunnel.activeGeneration, isHTTP404: false))
        #expect(tunnel.backgroundReconnectAttempt == 2)
        #expect(bgFailEffs.contains(.scheduleBackgroundReconnect(endpoint: "m-s-ha-1", attempt: 2, delaySeconds: 60.0)))

        // Network recovery resets backoff to 0 AND notifies pipeline `.notifyAllChannelsRecovering`!
        let netEffs = tunnel.transition(.networkBecameAvailable)
        #expect(tunnel.backgroundReconnectAttempt == 0)
        #expect(netEffs.contains(.cancelBackgroundReconnect))
        #expect(netEffs.contains(.notifyAllChannelsRecovering(endpoint: "m-s-ha-1")))

        // Reattaching transient error enters `.channelUnavailable` (never drops to `.idle`!)
        var pipeline = ColabPipelineMachine()
        _ = pipeline.transition(.startReattach(endpoint: "m-s-restart-1", origin: .appRestartRecovery))
        let rid = pipeline.activeRunID
        let reattachFailEffs = pipeline.transition(.reattachFailed(runID: rid, isNotFound404: false))
        #expect(reattachFailEffs.isEmpty)
        #expect(pipeline.state == .channelUnavailable(runID: rid, endpoint: "m-s-restart-1"))
        #expect(pipeline.isBilling && pipeline.activeEndpoint == "m-s-restart-1")
        // Unified forceReconnectNow advances pipeline from .channelUnavailable -> .recoveringTunnel(attempt: 1)
        let forceEffs = pipeline.transition(.forceReconnectNow(runID: rid))
        #expect(pipeline.state == .recoveringTunnel(runID: rid, endpoint: "m-s-restart-1", attempt: 1))
        #expect(forceEffs == [.reconnectTunnel(runID: rid, endpoint: "m-s-restart-1", attempt: 1, manual: true)])
    }

    @Test("HA Phase 2: ColabModelSwapMachine reconciling truth path, automatic rollback semantics, cancel timeout, and non-swallowing 404")
    func verifyPhase2TransactionalModelSwapFSM() {
        let prev = ComputeDraftConfig.defaultConfig(for: .llm)
        let target = ComputeModelSwapTarget(recipe: .llm, modelID: "qwen25-14b", quantization: .q6_K, displayName: "Qwen2.5-14B")

        // 1. Cancel + cancelTimedOut enters `.reconciling`, then `.previousModelLive(rolledBack: true)` lands in rolled-back `.failed`
        var swap = ColabModelSwapMachine()
        _ = swap.transition(.startSwap(runID: 1, target: target, previousConfig: prev, pipelineIsRunning: true))
        let sid = swap.activeSwapID
        let cancelEffs = swap.transition(.requestCancel)
        #expect(cancelEffs == [
            .cancelSwapTask(runID: 1, swapID: sid),
            .scheduleCancelTimeout(runID: 1, swapID: sid, timeoutSeconds: ColabModelSwapMachine.cancelTimeoutSeconds)
        ])
        let timeoutEffs = swap.transition(.cancelTimedOut(runID: 1, swapID: sid))
        #expect(swap.isReconciling && swap.reconcileTrigger == .cancelTimedOut)
        #expect(timeoutEffs == [.reconcileRemoteWorkload(runID: 1, swapID: sid)])

        _ = swap.transition(.reconcileCompleted(runID: 1, swapID: sid, outcome: .previousModelLive(rolledBack: true)))
        #expect(swap.wasRolledBack && swap.oldModelStillServing && !swap.canRestorePreviousModel)
        #expect(swap.failureReason == .canceledAfterOldStopped)

        // 2. `.canceling` NEVER swallows 404 `sessionLost404`!
        var swap404 = ColabModelSwapMachine()
        _ = swap404.transition(.startSwap(runID: 2, target: target, previousConfig: prev, pipelineIsRunning: true))
        let sid2 = swap404.activeSwapID
        _ = swap404.transition(.requestCancel)
        _ = swap404.transition(.swapFailed(runID: 2, swapID: sid2, reason: .sessionLost404, oldServerStopped: true))
        #expect(swap404.failureReason == .sessionLost404 && !swap404.isCanceling && !swap404.canRestorePreviousModel)

        // 3. Direct rollback on swap failure sets oldModelStillServing == true & rolledBack == true
        var swapRB = ColabModelSwapMachine()
        _ = swapRB.transition(.startSwap(runID: 3, target: target, previousConfig: prev, pipelineIsRunning: true))
        let sid3 = swapRB.activeSwapID
        _ = swapRB.transition(.progressUpdated(runID: 3, swapID: sid3, stage: .restartingServer, oldServerStopped: true))
        #expect(!swapRB.oldModelStillServing)
        _ = swapRB.transition(.swapFailed(runID: 3, swapID: sid3, reason: .serverStartOrOOMFailed, oldServerStopped: true, rolledBack: true))
        #expect(swapRB.wasRolledBack && swapRB.oldModelStillServing && !swapRB.canRestorePreviousModel)
    }

    @Test("HA Phase 3: CanonicalHFRepoID, usableVRAMGiB, real FLUX weights, decoupled nil-KV estimation, dynamic kvBytesPerToken, and non-GGUF LLM incompatibility")
    func verifyPhase3UnifiedVRAMEstimatorAndCanonicalRepoID() throws {
        // 1. CanonicalHFRepoID normalizes URLs, /tree, /blob, :quant, .git, and case-insensitive cache keys
        let fromURL = try #require(CanonicalHFRepoID("https://huggingface.co/Qwen/Qwen3-32B-GGUF/tree/main?download=true"))
        #expect(fromURL.value == "Qwen/Qwen3-32B-GGUF")
        #expect(fromURL.normalizedKey == "qwen/qwen3-32b-gguf")
        let fromBlobQuant = try #require(CanonicalHFRepoID("hf.co/unsloth/Llama-3.3-70B-GGUF:UD-Q4_K_XL"))
        #expect(fromBlobQuant.value == "unsloth/Llama-3.3-70B-GGUF")
        #expect(CanonicalHFRepoID("https://huggingface.co/org/repo/blob/main/model.gguf")?.value == "org/repo")
        #expect(CanonicalHFRepoID("org/repo.git")?.value == "org/repo")
        #expect(CanonicalHFRepoID("invalid-only-one-segment") == nil)
        #expect(CanonicalHFRepoID("../escape/repo") == nil)

        // 2. Real Colab usable VRAM capacities (binary GiB)
        #expect(ColabAccelerator.t4.usableVRAMGiB == 15.0)
        #expect(ColabAccelerator.l4.usableVRAMGiB == 22.5)
        #expect(ColabAccelerator.a100.usableVRAMGiB == 79.3)
        #expect(ColabAccelerator.a100.conservativeUsableVRAMGiB == 39.5)
        #expect(ColabAccelerator.h100.usableVRAMGiB == 79.5)
        #expect(ColabAccelerator.g4.usableVRAMGiB == 95.0)

        // 3. Built-in FLUX models have real ~22.2 GiB weights (NEVER pass on T4 15.0 GiB or L4 22.5 GiB!)
        for id in ["flux-dev", "flux-schnell"] {
            let flux = try #require(ComputeModelCatalog.model(id: id))
            for gpu in [ColabAccelerator.t4, .l4] {
                var cfg = ComputeDraftConfig.defaultConfig(for: .comfyui)
                cfg.modelID = id
                cfg.accelerator = gpu
                let bd = try #require(ComputeVRAMEstimator.estimate(config: cfg, model: flux).breakdown)
                #expect(!bd.fits, "\(id) must NOT falsely fit on \(gpu.cliFlagValue)")
            }
        }

        // 4. Decoupled kvCacheGB == nil: valid weights NEVER degrade to `.unknown`!
        let nilKVComfy = ComputeModelSpec(
            id: "community/custom-sdxl",
            recipe: .comfyui,
            displayName: "Custom SDXL",
            weightsGBByQuant: [.q4_K_M: 6.5],
            kvCacheGB: nil
        )
        #expect(nilKVComfy.hasVRAMMetadata(for: .auto))
        var comfyCfg = ComputeDraftConfig.defaultConfig(for: .comfyui)
        comfyCfg.accelerator = .t4
        let comfyBD = try #require(ComputeVRAMEstimator.estimate(config: comfyCfg, model: nilKVComfy).breakdown)
        #expect(comfyBD.kvCacheGB == 2.0) // max(2.0, roundTenth(6.5 * 0.25 = 1.6))
        #expect(comfyBD.requiredGB == ComputeVRAMEstimator.totalRequiredVRAMGiB(weightsGiB: 6.5, kvCacheGiB: 2.0))
        #expect(comfyBD.fits)

        let nilKVLLM = ComputeModelSpec(
            id: "unsloth/gemma-3-12b-gguf",
            recipe: .llm,
            displayName: "Gemma-3 12B",
            weightsGBByQuant: [.q4_K_M: 7.5],
            kvCacheGB: nil,
            hasGGUFFiles: true
        )
        var llmL4 = ComputeDraftConfig.defaultConfig(for: .llm)
        llmL4.accelerator = .l4
        llmL4.quantization = .q4_K_M
        let nilKVLLMBD = try #require(ComputeVRAMEstimator.estimate(config: llmL4, model: nilKVLLM).breakdown)
        #expect(nilKVLLMBD.kvCacheGB > 0)
        #expect(nilKVLLMBD.fits)

        // 5. Dynamic kvBytesPerToken scales with target GPU recommended context window & enforces 0.1 GiB small-model floor
        let tinyDynamicModel = ComputeModelSpec(
            id: "org/tiny-0.5b-gguf",
            recipe: .llm,
            displayName: "Tiny 0.5B",
            weightsGBByQuant: [.q4_K_M: 0.4],
            kvCacheGB: nil,
            hasGGUFFiles: true,
            kvBytesPerToken: 1_024.0, // 16K * 1KB = 16 MiB < 0.05 GiB -> floored at 0.1 GiB, NEVER unknown!
            maxContextTokens: 32_768
        )
        var llmT4 = ComputeDraftConfig.defaultConfig(for: .llm)
        llmT4.accelerator = .t4
        llmT4.quantization = .q4_K_M
        let tinyBD = try #require(ComputeVRAMEstimator.estimate(config: llmT4, model: tinyDynamicModel).breakdown)
        #expect(tinyBD.kvCacheGB == 0.1)
        #expect(tinyBD.fits)

        // 6. `.llm` with `hasGGUFFiles == false` returns `.incompatibleFormat(.missingGGUFForLLM)` and hard-blocks gate + swap planner!
        let nonGGUFLLM = ComputeModelSpec(
            id: "org/safetensors-only-llm",
            recipe: .llm,
            displayName: "Safetensors LLM",
            weightsGBByQuant: [.q8_0: 14.0],
            kvCacheGB: 3.0,
            hasGGUFFiles: false
        )
        let incompatibleEst = ComputeVRAMEstimator.estimate(config: llmL4, model: nonGGUFLLM)
        #expect(incompatibleEst.isIncompatibleFormat)
        #expect(incompatibleEst.incompatibilityReason == .missingGGUFForLLM)
        let acct = ComputeAccountSummary(id: "a1", email: "u@example.com", isActive: true, isExpired: false, lastKnownBalanceCU: 50.0)
        let gateVerdict = ComputeLaunchGateEvaluator.evaluate(
            ComputeGateInput(
                config: llmL4, model: nonGGUFLLM, guards: ComputeGuardsConfig(), activeAccount: acct,
                isNetworkOnline: true, isKeyringUnlocked: true, sshKeyStatus: .ed25519Ready, hasHFToken: true
            )
        )
        #expect(gateVerdict == .blocked(.incompatibleModelFormat(.missingGGUFForLLM)))
        let swapVerdict = ComputeModelSwapPlanner.evaluate(
            target: ComputeModelSwapTarget(recipe: .llm, modelID: "qwen3-32b", customModelRepoID: "org/safetensors-only-llm"),
            activeConfig: ComputeDraftConfig.defaultConfig(for: .llm),
            activeMeasuredVRAMGB: 79.3,
            hasHFToken: true,
            targetModelSpec: nonGGUFLLM
        )
        #expect(swapVerdict.isHardBlocked && !swapVerdict.isAllowed)

        // 7. ComputeHFModelMetadata backward-compatible decoding + single-source maxWeightsBudgetGiB alignment
        let decoder = JSONDecoder()
        let legacyMeta = try decoder.decode(
            ComputeHFModelMetadata.self,
            from: Data(#"{"repoID":"org/model","isGated":false,"weightsGBByQuant":["Q4_K_M",8.0],"kvCacheGB":2.0}"#.utf8)
        )
        #expect(legacyMeta.hasGGUFFiles == nil && legacyMeta.kvBytesPerToken == nil && legacyMeta.maxContextTokens == nil)
        let maxW = ComputeVRAMEstimator.maxWeightsBudgetGiB(capacityGiB: 22.5, kvCacheGiB: 4.0)
        #expect(ComputeVRAMEstimator.totalRequiredVRAMGiB(weightsGiB: maxW, kvCacheGiB: 4.0) <= 22.5)
    }

    @Test("Carbon Audit: Same-model quantization swap reconciliation disambiguates alias collision, prioritizes rolledBack, and normalizes ComputeModelSwapTarget case-insensitively")
    func verifyCarbonAuditModelSwapReconcileAndTargetMatching() {
        var prevCfg = ComputeDraftConfig.defaultConfig(for: .llm)
        prevCfg.modelID = "qwen3-32b"
        prevCfg.quantization = .q4_K_M

        let quantSwapTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen3-32b",
            quantization: .q8_0,
            displayName: "Qwen3-32B"
        )
        let sharedAlias = CodingAgentEndpointDescriptor.makeModelAlias(for: prevCfg)
        #expect(CodingAgentEndpointDescriptor.makeModelAlias(for: quantSwapTarget.applying(to: prevCfg)) == sharedAlias)

        // 1. Rolled-back quantization swap on same model alias MUST report `.previousModelLive(rolledBack: true)`, NEVER `.targetLive`!
        let rolledBackSnap = RemoteWorkloadSnapshot(
            epoch: 4,
            phase: "failed",
            oldServerStopped: true,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q4_K_M", alias: sharedAlias, pid: 1001, port: 8000),
            error: "server_start_oom",
            rolledBack: true,
            isProcessAlive: true,
            isHealthy: true
        )
        #expect(rolledBackSnap.toModelSwapReconcileOutcome(target: quantSwapTarget, previousConfig: prevCfg) == .previousModelLive(rolledBack: true))

        // 2. Cancel before swapd overwrote workload.json (phase still "ready" with old Q4_K_M) MUST report `.previousModelLive(rolledBack: false)`!
        let preLockReadySnap = RemoteWorkloadSnapshot(
            epoch: 3,
            phase: "ready",
            oldServerStopped: false,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q4_K_M", alias: sharedAlias, pid: 1001, port: 8000),
            rolledBack: false,
            isProcessAlive: true,
            isHealthy: true
        )
        #expect(preLockReadySnap.toModelSwapReconcileOutcome(target: quantSwapTarget, previousConfig: prevCfg) == .previousModelLive(rolledBack: false))

        // 3. Cancelled while old Q4_K_M server kept serving (`phase == "cancelled"`, `!oldServerStopped`) MUST report `.previousModelLive(rolledBack: false)`!
        let cancelledBeforeStopSnap = RemoteWorkloadSnapshot(
            epoch: 4,
            phase: "cancelled",
            oldServerStopped: false,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q4_K_M", alias: sharedAlias, pid: 1001, port: 8000),
            error: "cancelled",
            rolledBack: false,
            isProcessAlive: true,
            isHealthy: true
        )
        #expect(cancelledBeforeStopSnap.toModelSwapReconcileOutcome(target: quantSwapTarget, previousConfig: prevCfg) == .previousModelLive(rolledBack: false))

        // 4. Target quantization Q8_0 actually finished and is serving healthy -> `.targetLive(quantSwapTarget)`!
        let targetReadySnap = RemoteWorkloadSnapshot(
            epoch: 4,
            phase: "ready",
            oldServerStopped: true,
            serving: RemoteWorkloadServingInfo(recipe: "llm", repo: "Qwen/Qwen3-32B-GGUF", quant: "Q8_0", alias: sharedAlias, pid: 2002, port: 8000),
            rolledBack: false,
            isProcessAlive: true,
            isHealthy: true
        )
        #expect(targetReadySnap.toModelSwapReconcileOutcome(target: quantSwapTarget, previousConfig: prevCfg) == .targetLive(quantSwapTarget))

        // 5. ComputeModelSwapTarget normalizes full URLs / `:quant` suffixes and matches active config case-insensitively!
        var activeCustomCfg = ComputeDraftConfig.defaultConfig(for: .llm)
        activeCustomCfg.modelID = "custom"
        activeCustomCfg.customModelRepoID = "Qwen/Qwen2.5-7B-Instruct-GGUF"
        activeCustomCfg.quantization = .q4_K_M

        let mixedCaseURLTarget = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "custom",
            customModelRepoID: "https://huggingface.co/QWEN/qwen2.5-7b-instruct-gguf:Q4_K_M",
            quantization: .q4_K_M
        )
        #expect(mixedCaseURLTarget.customModelRepoID == "QWEN/qwen2.5-7b-instruct-gguf")
        #expect(mixedCaseURLTarget.matches(activeCustomCfg) == true)
        #expect(
            ComputeModelSwapPlanner.evaluate(
                target: mixedCaseURLTarget,
                activeConfig: activeCustomCfg,
                activeMeasuredVRAMGB: 22.5,
                hasHFToken: true
            ) == .sameAsCurrent
        )
    }

    // MARK: - Phase 2: Multi-Slot Persisted State Migration, Lossy Decoding & ComputeMultiSlotCoordinator Properties

    @Test("ComputePersistedState: lossless legacy single-slot migration (activeRunLease + armedSniperState -> .primary) and multi-slot JSON round-trip")
    func verifyLosslessLegacyMigrationAndMultiSlotRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let tStart = Date(timeIntervalSince1970: 1_800_000_000)
        let tEnd = Date(timeIntervalSince1970: 1_800_007_200)
        let tAcquired = Date(timeIntervalSince1970: 1_799_999_000)
        let draft = ComputeDraftConfig(
            recipe: .llm,
            accelerator: .a100,
            require80GB: true,
            requestHighMem: true,
            modelID: "qwen3-32b",
            quantization: .q6_K,
            mountDrive: true,
            localPort: 8000,
            enableCloudflareTunnel: true
        )
        let guards = ComputeGuardsConfig(maxRunMinutes: 240, balanceFloorCU: 7.5, defaultIdleMinutes: 30, defaultCloudflareMinutes: 60)
        let legacySniper = ArmedSniperPersistedState(
            schedule: try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .daily)),
            cadence: .balanced,
            candidates: [SniperCandidate(accelerator: .a100, requestHighMem: true, require80GB: true)],
            maxAttempts: 90,
            keepMacAwake: true,
            windowStartAt: tStart,
            windowEndAt: tEnd,
            confirmedUnknownVRAM: true
        )

        // Authentic legacy single-slot JSON: NO `slotID`, NO `activeRunLeases`, NO `armedSnipersBySlot`
        let legacyPayload: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: encoder.encode(draft)),
            "guardsConfig": try JSONSerialization.jsonObject(with: encoder.encode(guards)),
            "autoRetryOnAllocationFailure": true,
            "customColabPath": "/opt/homebrew/bin/colab",
            "activeRunLease": [
                "accountID": "acct-legacy-1",
                "endpoint": "m-s-legacy-ep",
                "sessionName": "himalaya-a100",
                "accelerator": "a100",
                "localPort": 8000,
                "recipe": "llm",
                "enableCloudflare": true,
                "acquiredAt": tAcquired.timeIntervalSinceReferenceDate,
                "shuttleState": "parked_keepalive",
                "lastKnownLeaseEpoch": 4,
                "handedOffToDeviceName": "Mac Studio"
            ],
            "armedSniperState": try JSONSerialization.jsonObject(with: encoder.encode(legacySniper))
        ]
        let legacyData = try JSONSerialization.data(withJSONObject: legacyPayload, options: [.sortedKeys])
        let migrated = try decoder.decode(ComputePersistedState.self, from: legacyData)

        // Every legacy lease field migrated losslessly under `.primary`
        #expect(migrated.activeRunLeases.count == 1)
        let lease = try #require(migrated.activeRunLeases.first)
        #expect(lease.slotID == .primary)
        #expect(lease.accountID == "acct-legacy-1")
        #expect(lease.endpoint == "m-s-legacy-ep")
        #expect(lease.sessionName == "himalaya-a100")
        #expect(lease.accelerator == .a100)
        #expect(lease.localPort == 8000)
        #expect(lease.recipe == .llm)
        #expect(lease.enableCloudflare == true)
        #expect(abs(lease.acquiredAt.timeIntervalSince(tAcquired)) < 0.001)
        #expect(lease.shuttleState == .parkedKeepalive)
        #expect(lease.lastKnownLeaseEpoch == 4)
        #expect(lease.handedOffToDeviceName == "Mac Studio")
        #expect(migrated.activeRunLease == lease)

        // Every legacy armed sniper field migrated losslessly under `.primary`
        #expect(migrated.armedSnipersBySlot.count == 1)
        #expect(migrated.armedSnipersBySlot[.primary] == legacySniper)
        #expect(migrated.armedSniperState == legacySniper)
        #expect(migrated.customColabPath == "/opt/homebrew/bin/colab")
        #expect(migrated.autoRetryOnAllocationFailure == true)

        // Multi-slot round-trip: verify `armedSnipersBySlot` encodes as JSON dictionary object keyed by slotID string
        let slot2 = try #require(ComputeSlotID("slot-notebook-2"))
        let lease2 = ActiveRunLease(
            slotID: slot2,
            accountID: "acct-b",
            endpoint: "m-s-nb-2",
            sessionName: "himalaya-nb",
            accelerator: .t4,
            localPort: 8888,
            recipe: .notebook,
            acquiredAt: tAcquired
        )
        let multi = ComputePersistedState(
            draftConfig: draft,
            guardsConfig: guards,
            armedSnipersBySlot: [.primary: legacySniper, slot2: legacySniper],
            activeRunLeases: [lease, lease2],
            slotDescriptors: [
                ComputeSlotPersistedDescriptor(slotID: .primary, draftConfig: draft, accountID: "acct-legacy-1"),
                ComputeSlotPersistedDescriptor(slotID: slot2, draftConfig: .defaultConfig(for: .notebook), accountID: "acct-b")
            ],
            codingAgentOwnerSlotID: .primary,
            selectedSlotID: slot2
        )
        let encodedMulti = try encoder.encode(multi)
        let jsonObj = try #require(try JSONSerialization.jsonObject(with: encodedMulti) as? [String: Any])
        let snipersJSON = try #require(jsonObj["armedSnipersBySlot"] as? [String: Any])
        #expect(snipersJSON["primary"] != nil)
        #expect(snipersJSON["slot-notebook-2"] != nil)

        let decodedMulti = try decoder.decode(ComputePersistedState.self, from: encodedMulti)
        #expect(decodedMulti == multi)
        #expect(decodedMulti.codingAgentOwnerSlotID == ComputeSlotID.primary)
        #expect(decodedMulti.selectedSlotID == slot2)
    }

    @Test("ComputePersistedState: per-element lossy recovery isolates corrupt leases/snipers without dropping healthy siblings and respects explicit empty multi-slot collections")
    func verifyPerElementLossyRecoveryForMultiSlotLeasesAndSnipers() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let slotA = ComputeSlotID.primary
        let slotB = try #require(ComputeSlotID("slot-b"))
        let slotC = try #require(ComputeSlotID("slot-c"))
        let healthyA = ActiveRunLease(slotID: slotA, accountID: "acct-a", endpoint: "m-s-healthy-a", accelerator: .a100, localPort: 8000, recipe: .llm)
        let healthyB = ActiveRunLease(slotID: slotB, accountID: "acct-b", endpoint: "m-s-healthy-b", accelerator: .t4, localPort: 8888, recipe: .notebook)
        // Distinct endpoint with colliding port 8000 MUST still be preserved on decode (remapped on restore, never silently dropped!)
        let collidingPortC = ActiveRunLease(slotID: slotC, accountID: "acct-b", endpoint: "m-s-healthy-c", accelerator: .l4, localPort: 8000, recipe: .comfyui)
        // Duplicate endpoint claiming m-s-healthy-a MUST be dropped on decode
        let dupEndpoint = ActiveRunLease(slotID: try #require(ComputeSlotID("slot-dup-ep")), accountID: "acct-b", endpoint: "m-s-healthy-a", accelerator: .t4, localPort: 8005, recipe: .llm)

        let tStart = Date(timeIntervalSince1970: 1_800_010_000)
        let tEnd = Date(timeIntervalSince1970: 1_800_020_000)
        let validSniper = ArmedSniperPersistedState(
            schedule: try #require(SniperWindowSchedule(startMinute: 120, endMinute: 240, recurrence: .once)),
            cadence: .steady,
            candidates: [SniperCandidate(accelerator: .l4)],
            maxAttempts: 40,
            keepMacAwake: false,
            windowStartAt: tStart,
            windowEndAt: tEnd,
            confirmedUnknownVRAM: false
        )

        let payload: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeDraftConfig.defaultConfig(for: .llm))),
            "guardsConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeGuardsConfig())),
            "activeRunLeases": [
                try JSONSerialization.jsonObject(with: encoder.encode(healthyA)),
                ["slotID": "", "accountID": "acct-x", "endpoint": "m-s-bad-slot", "accelerator": "a100", "localPort": 8002, "recipe": "llm"],
                ["accountID": "acct-x", "endpoint": "m-s-bad-port", "accelerator": "a100", "localPort": 8080, "recipe": "llm"],
                ["corrupt": "completely-invalid-lease"],
                try JSONSerialization.jsonObject(with: encoder.encode(dupEndpoint)),
                try JSONSerialization.jsonObject(with: encoder.encode(healthyB)),
                try JSONSerialization.jsonObject(with: encoder.encode(collidingPortC))
            ],
            "armedSnipersBySlot": [
                "primary": try JSONSerialization.jsonObject(with: encoder.encode(validSniper)),
                "slot-corrupt": ["broken": true],
                "   ": try JSONSerialization.jsonObject(with: encoder.encode(validSniper)),
                "slot-empty-cands": [
                    "schedule": try JSONSerialization.jsonObject(with: encoder.encode(validSniper.schedule)),
                    "cadence": "steady",
                    "candidates": [],
                    "maxAttempts": 10,
                    "keepMacAwake": false,
                    "windowStartAt": tStart.timeIntervalSinceReferenceDate,
                    "windowEndAt": tEnd.timeIntervalSinceReferenceDate,
                    "confirmedUnknownVRAM": false
                ],
                "slot-b": try JSONSerialization.jsonObject(with: encoder.encode(validSniper))
            ],
            "codingAgentOwnerSlotID": "",
            "selectedSlotID": 999
        ]

        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        let decoded = try decoder.decode(ComputePersistedState.self, from: data)

        // All 3 healthy leases survive (including distinct-endpoint port-collision lease), corrupt & duplicate-endpoint leases dropped!
        #expect(decoded.activeRunLeases.map(\.endpoint) == ["m-s-healthy-a", "m-s-healthy-b", "m-s-healthy-c"])
        #expect(decoded.armedSnipersBySlot.keys.sorted(by: { $0.rawValue < $1.rawValue }) == [slotA, slotB])
        #expect(decoded.codingAgentOwnerSlotID == nil)
        #expect(decoded.selectedSlotID == nil)

        // Restoring into ComputeMultiSlotCoordinator MUST remap colliding port 8000 on slotC without dropping its live GPU lease!
        var coord = ComputeMultiSlotCoordinator()
        let report = coord.restoreFromPersistedState(decoded)
        #expect(report.restoredLeaseSlotIDs == [slotA, slotB, slotC])
        #expect(report.skippedLeaseEndpoints.isEmpty)
        #expect(report.remappedPortsBySlotID[slotC] == 8001)
        #expect(coord.slot(for: slotA)?.localPort == 8000)
        #expect(coord.slot(for: slotB)?.localPort == 8888)
        #expect(coord.slot(for: slotC)?.localPort == 8001)
        #expect(Set(coord.slots.map(\.localPort)).count == 3)

        // Explicit empty multi-slot arrays/maps MUST NOT resurrect stale legacy singular entries
        let emptyOverridePayload: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeDraftConfig.defaultConfig(for: .llm))),
            "guardsConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeGuardsConfig())),
            "activeRunLeases": [],
            "activeRunLease": try JSONSerialization.jsonObject(with: encoder.encode(healthyA)),
            "armedSnipersBySlot": [:],
            "armedSniperState": try JSONSerialization.jsonObject(with: encoder.encode(validSniper))
        ]
        let decodedEmpty = try decoder.decode(
            ComputePersistedState.self,
            from: try JSONSerialization.data(withJSONObject: emptyOverridePayload, options: [])
        )
        #expect(decodedEmpty.activeRunLeases.isEmpty)
        #expect(decodedEmpty.armedSnipersBySlot.isEmpty)
    }

    @Test("ComputeMultiSlotCoordinator: port mutex skipping 8080 + wrap/exhaustion, endpoint 1-to-1 + orphan filter, Coding Agent single-owner transfer & non-owner stop isolation, billing aggregation & max sleep assertion")
    func verifyMultiSlotCoordinatorCoreInvariants() throws {
        // 1. Local port allocation skipping 8080, excluding custom proxy ports, wrapping 65535 -> 1024, and failing closed when exhausted
        var portCoord = ComputeMultiSlotCoordinator()
        #expect(portCoord.allocateLocalPort(preferred: 8080) == 8081)
        #expect(portCoord.allocateLocalPort(preferred: 8079, excluding: [8079]) == 8081)
        #expect(portCoord.allocateLocalPort(preferred: 65535, excluding: [65535]) == 1024)
        #expect(portCoord.allocateLocalPort(preferred: 7897, excluding: [7897]) == 7898)

        let p1 = try portCoord.createSlot(recipe: .llm, accountID: "acct-a", preferredPort: 8000).get()
        let p2 = try portCoord.createSlot(recipe: .llm, accountID: "acct-a", preferredPort: 8000).get()
        let p3 = try portCoord.createSlot(recipe: .llm, accountID: "acct-b", preferredPort: 8079).get()
        let p4 = try portCoord.createSlot(recipe: .notebook, accountID: "acct-b", preferredPort: 8079).get()
        #expect(p1.localPort == 8000 && p1.displayAlias == "LLM")
        #expect(p2.localPort == 8001 && p2.displayAlias == "LLM #2")
        #expect(p3.localPort == 8079 && p3.displayAlias == "LLM #3")
        #expect(p4.localPort == 8081 && p4.displayAlias == "Notebook") // skipped 8080!
        #expect(portCoord.validateLocalPort(8080, for: p1.id) == .invalidPort(.reservedByColab8080))
        #expect(portCoord.validateLocalPort(1023, for: p1.id) == .invalidPort(.outOfRange))
        #expect(portCoord.validateLocalPort(8001, for: p1.id) == .conflictWithSlot(p2.id))

        // Gap reuse for aliases after closing idle LLM #2
        try portCoord.closeIdleSlot(p2.id).get()
        let p2Reborn = try portCoord.createSlot(recipe: .llm, accountID: "acct-a", preferredPort: 8000).get()
        #expect(p2Reborn.displayAlias == "LLM #2")
        #expect(p2Reborn.localPort == 8001)

        // Bounded range exhaustion fails closed (`nil` / `.noAvailableLocalPort`)
        var tinyCoord = ComputeMultiSlotCoordinator(allowedPortRange: 8079...8081)
        let t1 = try tinyCoord.createSlot(recipe: .llm, preferredPort: 8079).get()
        let t2 = try tinyCoord.createSlot(recipe: .llm, preferredPort: 8079).get()
        #expect(t1.localPort == 8079)
        #expect(t2.localPort == 8081) // skipped 8080!
        #expect(tinyCoord.allocateLocalPort(preferred: 8079) == nil)
        #expect(tinyCoord.createSlot(recipe: .notebook) == .failure(.noAvailableLocalPort))

        // 2. Endpoint 1-to-1 collision rejection & external orphan filtering
        var coord = ComputeMultiSlotCoordinator()
        let idLLM2 = try #require(ComputeSlotID("slot-llm-2"))
        let idNB = try #require(ComputeSlotID("slot-nb"))
        let sLLM1 = try coord.createSlot(id: .primary, recipe: .llm, accelerator: .a100, accountID: "acct-a").get()
        let sLLM2 = try coord.createSlot(id: idLLM2, recipe: .llm, accelerator: .l4, accountID: "acct-a").get()
        let sNB = try coord.createSlot(id: idNB, recipe: .notebook, accelerator: .t4, accountID: "acct-b").get()

        #expect(coord.canAttachEndpoint("m-s-1", for: sLLM1.id) == true)
        #expect(coord.canAttachEndpoint("   ", for: sLLM1.id) == false)
        _ = try coord.attachEndpoint("m-s-1", to: sLLM1.id, phase: .running).get()
        #expect(coord.canAttachEndpoint("m-s-1", for: sLLM2.id) == false)
        #expect(coord.attachEndpoint("m-s-1", to: sLLM2.id, phase: .starting) == .failure(.endpointAlreadyOwned(endpoint: "m-s-1", ownerSlotID: sLLM1.id)))
        #expect(coord.attachEndpoint("m-s-other", to: sLLM1.id, phase: .running) == .failure(.slotAlreadyOwnsDifferentEndpoint(slotID: sLLM1.id, currentEndpoint: "m-s-1", requestedEndpoint: "m-s-other")))

        _ = try coord.attachEndpoint("m-s-2", to: sLLM2.id, phase: .running).get()
        _ = try coord.attachEndpoint("m-s-3", to: sNB.id, phase: .running).get()
        #expect(coord.filterUnmanagedExternalEndpoints(["m-s-1", "m-s-2", "m-s-3", "m-s-ext-1", "m-s-ext-2"]) == ["m-s-ext-1", "m-s-ext-2"])

        let mockSessions = [
            ColabServerSession(endpoint: "m-s-1", sessionName: "s1", accelerator: .a100, hardwareLabel: "A100", isHighMem: true, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 5, accountID: "acct-a"),
            ColabServerSession(endpoint: "m-s-ext-9", sessionName: "ext", accelerator: .t4, hardwareLabel: "T4", isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 1.9, ageMinutes: 12, accountID: "acct-b")
        ]
        #expect(coord.filterUnmanagedExternalSessions(mockSessions).map(\.endpoint) == ["m-s-ext-9"])

        // 3. Single-owner Coding Agent binding, non-LLM rejection, atomic transfer & non-owner stop isolation
        #expect(coord.claimCodingAgentOwnership(for: sNB.id) == .failure(.codingAgentRequiresLLMSlot(sNB.id, actualRecipe: .notebook)))
        let claim1 = try coord.claimCodingAgentOwnership(for: sLLM1.id).get()
        #expect(claim1.previousOwnerSlotID == nil && claim1.newOwnerSlotID == sLLM1.id)
        #expect(claim1.shouldRewriteGlobalCodingAgentConfig == true && claim1.shouldClearGlobalCodingAgentConfig == false)

        // Stopping Notebook slot MUST NOT clear global Coding Agent config or affect LLM slots
        let stopNB = try coord.beginStop(slotID: sNB.id).get()
        #expect(stopNB.shouldClearGlobalCodingAgentConfig == false)
        #expect(coord.codingAgentOwnerSlotID == sLLM1.id)
        let doneNB = try coord.completeStop(slotID: sNB.id).get()
        #expect(doneNB.shouldClearGlobalCodingAgentConfig == false)
        #expect(coord.codingAgentOwnerSlotID == sLLM1.id)
        #expect(coord.slot(for: sLLM1.id)?.endpoint == "m-s-1")
        #expect(coord.slot(for: sLLM2.id)?.endpoint == "m-s-2")

        // Atomic transfer sLLM1 -> sLLM2
        let transfer = try coord.claimCodingAgentOwnership(for: sLLM2.id).get()
        #expect(transfer.previousOwnerSlotID == sLLM1.id && transfer.newOwnerSlotID == sLLM2.id)
        #expect(transfer.shouldRewriteGlobalCodingAgentConfig == true && transfer.shouldClearGlobalCodingAgentConfig == false)

        // Stopping non-owner sLLM1 MUST NOT clear sLLM2's global Coding Agent ownership
        let stopNonOwner = try coord.completeStop(slotID: sLLM1.id).get()
        #expect(stopNonOwner.shouldClearGlobalCodingAgentConfig == false)
        #expect(coord.codingAgentOwnerSlotID == sLLM2.id)

        // Closing running slot sLLM2 is forbidden (fail-closed!)
        if case .failure(let err) = coord.closeIdleSlot(sLLM2.id) {
            #expect(err == .cannotCloseNonIdleSlot(sLLM2.id, phase: .running))
        } else {
            Issue.record("Expected closeIdleSlot on running slot to fail closed")
        }

        // Stopping owner sLLM2 MUST signal shouldClearGlobalCodingAgentConfig == true
        let stopOwner = try coord.beginStop(slotID: sLLM2.id).get()
        #expect(stopOwner.previousCodingAgentOwnerWasThisSlot == true)
        #expect(stopOwner.shouldClearGlobalCodingAgentConfig == true)
        #expect(coord.codingAgentOwnerSlotID == nil)
        // Completing stop after beginStop does NOT double-signal clear
        let completeOwner = try coord.completeStop(slotID: sLLM2.id).get()
        #expect(completeOwner.shouldClearGlobalCodingAgentConfig == false)

        // 4. Per-account billing aggregation & single-card burn-rate calibration disablement
        _ = try coord.attachEndpoint("m-s-a1", to: sLLM1.id, phase: .running).get()
        _ = try coord.attachEndpoint("m-s-b1", to: sNB.id, phase: .running).get()
        let tNow = Date(timeIntervalSince1970: 1_800_100_000)
        let calibratedA100 = MeasuredBurnRateSnapshot(
            accelerator: .a100,
            measuredCUPerHour: 12.5,
            sampleDurationSeconds: 1800,
            deltaCU: 6.25,
            measuredAt: tNow
        )

        // Single slot on acct-a + single slot on acct-b -> BOTH allow single-card calibration
        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a", observedActiveAssignments: 1) == true)
        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-b", observedActiveAssignments: 1) == true)
        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a", observedActiveAssignments: 2) == false)

        let singleAgg = coord.evaluateAccountBillingAggregate(
            forAccount: "acct-a",
            usageSnapshot: ComputeUsageSnapshot(balanceCU: 20.0, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: tNow),
            balanceFloorCU: 5.0,
            slotIncrementalCostsCU: [sLLM1.id: 2.0],
            measuredBurnRate: calibratedA100
        )
        #expect(singleAgg.allowsSingleCardBurnRateCalibration == true)
        #expect(abs(singleAgg.totalEstimatedBurnRateCUPerHour - 12.5) < 0.001)
        #expect(singleAgg.isBalanceFloorAlertTriggered == false)

        // Attach 2nd slot on acct-a (L4 = 4.8 CU/h) -> calibration DISABLED, static rates summed (13.10 + 4.80 = 17.90), combined delta triggers balance floor!
        _ = try coord.attachEndpoint("m-s-a2", to: sLLM2.id, phase: .running).get()
        #expect(coord.activeBillingSlotCount(forAccount: "acct-a") == 2)
        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a", observedActiveAssignments: 1) == false)
        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-b", observedActiveAssignments: 1) == true)

        let multiAgg = coord.evaluateAccountBillingAggregate(
            forAccount: "acct-a",
            usageSnapshot: ComputeUsageSnapshot(balanceCU: 12.0, usageRateCUPerHour: 17.9, activeAssignments: 2, fetchedAt: tNow),
            balanceFloorCU: 5.0,
            slotIncrementalCostsCU: [sLLM1.id: 4.5, sLLM2.id: 3.0, sNB.id: 99.0],
            measuredBurnRate: calibratedA100
        )
        #expect(multiAgg.allowsSingleCardBurnRateCalibration == false)
        #expect(abs(multiAgg.totalEstimatedBurnRateCUPerHour - (ColabAccelerator.a100.estimatedCUPerHour + ColabAccelerator.l4.estimatedCUPerHour)) < 0.001)
        #expect(abs(multiAgg.totalIncrementalCostCU - 7.5) < 0.001) // sNB on acct-b MUST NOT contaminate acct-a!
        #expect(abs((multiAgg.estimatedRemainingBalanceCU ?? -1) - 4.5) < 0.001)
        #expect(multiAgg.isBalanceFloorAlertTriggered == true)

        // 5. Max-level SystemActivityAssertionMode aggregation
        #expect(ComputeMultiSlotCoordinator.aggregateSystemActivityMode([]) == .none)
        #expect(ComputeMultiSlotCoordinator.aggregateSystemActivityMode([.none, .preventAppNap]) == .preventAppNap)
        #expect(ComputeMultiSlotCoordinator.aggregateSystemActivityMode([.preventAppNap, .preventAppNapAndIdleSleep, .none]) == .preventAppNapAndIdleSleep)

        let sSniper = try coord.createSlot(recipe: .comfyui, accountID: "acct-b").get()
        _ = try coord.armSniper(slotID: sSniper.id, keepMacAwake: true).get()
        #expect(coord.aggregatedSystemActivityMode == .preventAppNapAndIdleSleep)
        // Closing sniper-active slot is forbidden!
        if case .failure(let err) = coord.closeIdleSlot(sSniper.id) {
            #expect(err == .cannotCloseNonIdleSlot(sSniper.id, phase: .sniperActive))
        } else {
            Issue.record("Expected closeIdleSlot on sniperActive slot to fail closed")
        }
        // Canceling sniper drops back to `.preventAppNap` from running slots
        _ = try coord.beginStop(slotID: sSniper.id).get()
        #expect(coord.slot(for: sSniper.id)?.phase == .idle)
        #expect(coord.aggregatedSystemActivityMode == .preventAppNap)
        // Stopping all running slots drops assertion back to `.none`
        _ = try coord.completeStop(slotID: sLLM1.id).get()
        _ = try coord.completeStop(slotID: sLLM2.id).get()
        _ = try coord.completeStop(slotID: sNB.id).get()
        #expect(coord.aggregatedSystemActivityMode == .none)
    }

    @Test("ComputeMultiSlotCoordinator: 120 randomized multi-slot trials preserve all 6 invariants across 5 slots, 3 accounts, and 3 recipes")
    func verifyMultiSlotCoordinatorRandomizedInvariants() throws {
        var rng = SplitMix64(seed: 0xC01A_B202_6002)
        let slotPool = try (1...5).map { try #require(ComputeSlotID("rand-slot-\($0)")) }
        let accountPool = ["acct-1", "acct-2", "acct-3"]
        let endpointPool = ["m-s-r1", "m-s-r2", "m-s-r3", "m-s-r4"]
        let portCandidates = [80, 1024, 7999, 8000, 8001, 8079, 8080, 8081, 8188, 8888, 65535, 70000]

        var totalSteps = 0
        var totalTransfers = 0
        var totalOwnerClears = 0
        var totalNonOwnerStopPreserves = 0
        var totalRejectedNonIdleCloses = 0
        var totalMultiCardCalibDisabled = 0

        for _ in 0..<120 {
            var coord = ComputeMultiSlotCoordinator()
            _ = coord.createSlot(id: slotPool[0], recipe: .llm, accountID: accountPool[0])
            _ = coord.createSlot(id: slotPool[1], recipe: .llm, accountID: accountPool[0])
            _ = coord.createSlot(id: slotPool[2], recipe: .notebook, accountID: accountPool[1])
            for _ in 0..<60 {
                totalSteps += 1
                let s = slotPool[rng.nextInt(in: 0...(slotPool.count - 1))]
                let action = rng.nextInt(in: 0...17)
                let before = coord

                switch action {
                case 0, 1:
                    let recipes: [ComputeRecipe] = [.llm, .llm, .comfyui, .notebook]
                    let recipe = recipes[rng.nextInt(in: 0...(recipes.count - 1))]
                    let acct = accountPool[rng.nextInt(in: 0...(accountPool.count - 1))]
                    let pref = portCandidates[rng.nextInt(in: 0...(portCandidates.count - 1))]
                    _ = coord.createSlot(id: s, recipe: recipe, accountID: acct, preferredPort: pref)
                case 2:
                    let targetPort = portCandidates[rng.nextInt(in: 0...(portCandidates.count - 1))]
                    _ = coord.updateSlotLocalPort(targetPort, for: s)
                case 3:
                    let recipe = ComputeRecipe.allCases[rng.nextInt(in: 0...(ComputeRecipe.allCases.count - 1))]
                    let acct = accountPool[rng.nextInt(in: 0...(accountPool.count - 1))]
                    _ = coord.updateIdleSlotConfiguration(slotID: s, recipe: recipe, accountID: .some(acct))
                case 4:
                    _ = coord.armSniper(slotID: s, keepMacAwake: rng.nextBool())
                case 5:
                    _ = coord.beginStarting(slotID: s)
                case 6, 7, 8:
                    let targetSlot: ComputeSlotID
                    if let idleOrStarting = coord.slots.first(where: { $0.endpoint == nil && $0.phase != .stopping }), rng.nextBool() {
                        targetSlot = idleOrStarting.id
                    } else {
                        targetSlot = s
                    }
                    let ep: String
                    if let freeEp = endpointPool.first(where: { coord.ownerSlotID(forEndpoint: $0) == nil }), rng.nextBool() {
                        ep = freeEp
                    } else {
                        ep = endpointPool[rng.nextInt(in: 0...(endpointPool.count - 1))]
                    }
                    let phases: [ComputeSlotLifecyclePhase] = [.running, .running, .running, .starting, .parkedForShuttle, .idle, .stopping]
                    let ph = phases[rng.nextInt(in: 0...(phases.count - 1))]
                    _ = coord.attachEndpoint(ep, to: targetSlot, phase: ph)
                case 9:
                    _ = coord.parkSlotForShuttle(slotID: s, keepaliveActive: rng.nextBool())
                case 10:
                    _ = coord.detachEndpoint(from: s)
                case 11, 12:
                    let claimTarget: ComputeSlotID
                    let runningLLMs = coord.slots.filter { $0.recipe == .llm && $0.phase == .running }
                    if !runningLLMs.isEmpty, rng.nextBool() {
                        claimTarget = runningLLMs[rng.nextInt(in: 0...(runningLLMs.count - 1))].id
                    } else {
                        claimTarget = s
                    }
                    let prevOwner = coord.codingAgentOwnerSlotID
                    if case .success(let ch) = coord.claimCodingAgentOwnership(for: claimTarget),
                       let prev = prevOwner, prev != claimTarget, ch.newOwnerSlotID == claimTarget {
                        totalTransfers += 1
                    }
                case 13:
                    let stopTarget: ComputeSlotID
                    if let owner = coord.codingAgentOwnerSlotID, rng.nextInt(in: 0...2) == 0 {
                        stopTarget = owner
                    } else {
                        stopTarget = s
                    }
                    let isComplete = rng.nextBool()
                    let prevOwner = coord.codingAgentOwnerSlotID
                    let res = isComplete ? coord.completeStop(slotID: stopTarget) : coord.beginStop(slotID: stopTarget)
                    if case .success(let outcome) = res {
                        // StopIsolation across ALL sibling slots
                        for sibling in slotPool where sibling != stopTarget {
                            #expect(before.slot(for: sibling) == coord.slot(for: sibling))
                        }
                        if prevOwner == stopTarget {
                            #expect(coord.codingAgentOwnerSlotID == nil)
                            #expect(outcome.shouldClearGlobalCodingAgentConfig == true)
                            totalOwnerClears += 1
                        } else {
                            #expect(coord.codingAgentOwnerSlotID == prevOwner)
                            #expect(outcome.shouldClearGlobalCodingAgentConfig == false)
                            if prevOwner != nil { totalNonOwnerStopPreserves += 1 }
                        }
                    }
                case 14:
                    let acct = accountPool[rng.nextInt(in: 0...(accountPool.count - 1))]
                    let sessNames = ["rand-alloc-1", "rand-alloc-2", "rand-alloc-3"]
                    let sess = sessNames[rng.nextInt(in: 0...(sessNames.count - 1))]
                    let res = coord.reservePendingAllocation(slotID: s, accountID: acct, sessionName: sess)
                    if case .failure = res {
                        #expect(coord == before)
                    }
                case 15:
                    _ = coord.clearPendingAllocation(slotID: s)
                case 16:
                    let acct = accountPool[rng.nextInt(in: 0...(accountPool.count - 1))]
                    let ep = endpointPool[rng.nextInt(in: 0...(endpointPool.count - 1))]
                    let sess: String? = rng.nextBool() ? "rand-alloc-1" : nil
                    let allowed = coord.canAutoRecoverSession(sessionName: sess, endpoint: ep, accountID: acct)
                    let epOwned = coord.ownerSlotID(forEndpoint: ep) != nil
                    let sessPending = sess.map { coord.isSessionNamePendingAllocation($0) } ?? false
                    let acctPending = coord.hasPendingAllocation(forAccount: acct)
                    #expect(allowed == (!epOwned && !sessPending && !acctPending))
                default:
                    let wasIdle = before.slot(for: s)?.isIdle ?? false
                    let res = coord.closeIdleSlot(s)
                    if case .success = res {
                        #expect(wasIdle, "ClosedSlotMustBeIdle violated")
                    } else {
                        #expect(coord == before)
                        if case .failure(.cannotCloseNonIdleSlot) = res {
                            totalRejectedNonIdleCloses += 1
                        }
                    }
                }

                // Verify ALL 6 invariants after every single random operation
                let endpoints = coord.slots.compactMap(\.endpoint)
                #expect(Set(endpoints).count == endpoints.count, "EndpointDisjoint violated")
                let ports = coord.slots.map(\.localPort)
                #expect(Set(ports).count == ports.count, "LocalPortDisjoint violated")
                #expect(!ports.contains(8080), "Reserved port 8080 allocated")
                #expect(ports.allSatisfy { ComputeDraftConfig.validatePort($0) == nil })

                if let ownerID = coord.codingAgentOwnerSlotID {
                    let owner = try #require(coord.slot(for: ownerID))
                    #expect(owner.recipe == .llm && owner.phase == .running && owner.endpoint != nil)
                }

                for acct in accountPool {
                    let billingCount = coord.activeBillingSlotCount(forAccount: acct)
                    if billingCount != 1 {
                        #expect(coord.shouldAllowSingleCardBurnRateCalibration(forAccount: acct) == false)
                        if billingCount >= 2 { totalMultiCardCalibDisabled += 1 }
                    }
                }

                let expectedMode = ComputeMultiSlotCoordinator.aggregateSystemActivityMode(coord.slots.map(\.activityMode))
                #expect(coord.aggregatedSystemActivityMode == expectedMode)
                #expect(coord.invariantsHold(), "ComputeMultiSlotCoordinator.invariantsHold() violated")

                // Carbon P1 anti-double-count invariant: every pending reservation aligns with slot.accountID
                // and sum of pendingOrSnipingSlotCount across accounts equals distinct non-billing starting/sniper/pending slots.
                for (pendingSlotID, reservation) in coord.pendingAllocationsBySlot {
                    #expect(coord.slot(for: pendingSlotID)?.accountID == reservation.accountID)
                }
                let summedPendingOrSniping = accountPool.reduce(0) { $0 + coord.pendingOrSnipingSlotCount(forAccount: $1) }
                let expectedPendingOrSniping = coord.slots.filter { rec in
                    guard let acct = rec.accountID, accountPool.contains(acct), !rec.isBillingRemoteVM else { return false }
                    return rec.phase == .starting || rec.phase == .sniperActive || coord.pendingAllocation(for: rec.id) != nil
                }.count
                #expect(summedPendingOrSniping == expectedPendingOrSniping, "Single slot must never be double-counted across accounts")
            }
        }

        #expect(totalSteps == 7_200)
        #expect(totalTransfers >= 10)
        #expect(totalOwnerClears >= 10)
        #expect(totalNonOwnerStopPreserves >= 10)
        #expect(totalRejectedNonIdleCloses >= 10)
        #expect(totalMultiCardCalibDisabled >= 50)
    }

    @Test("Carbon Audit Phase 2 regressions: duplicate slotDescriptors non-trapping restore, sanitizeLeases no seenSlotIDs poisoning, armed-sniper port remap reporting, and fail-closed invalid activeRunLease setter")
    func verifyCarbonAuditPhase2Regressions() throws {
        let s1 = ComputeSlotID.primary
        let s2 = try #require(ComputeSlotID("slot-2"))
        let sSniper = try #require(ComputeSlotID("slot-sniper"))

        // 1. P0-2: sanitizeLeases MUST NOT poison `seenSlotIDs` when rejecting a duplicate-endpoint entry!
        // Sequence: [(s1, ep1), (s2, ep1), (s2, ep2)] -> (s2, ep1) rejected without poisoning s2, so valid (s2, ep2) MUST survive!
        let l1 = ActiveRunLease(slotID: s1, accountID: "acct-a", endpoint: "m-s-ep1", accelerator: .a100, localPort: 8000, recipe: .llm)
        let lCorruptDupEP = ActiveRunLease(slotID: s2, accountID: "acct-a", endpoint: "m-s-ep1", accelerator: .l4, localPort: 8001, recipe: .llm)
        let lValidS2 = ActiveRunLease(slotID: s2, accountID: "acct-b", endpoint: "m-s-ep2", accelerator: .t4, localPort: 8888, recipe: .notebook)

        let stateFromInit = ComputePersistedState(activeRunLeases: [l1, lCorruptDupEP, lValidS2])
        #expect(stateFromInit.activeRunLeases == [l1, lValidS2])

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let rawPayload: [String: Any] = [
            "draftConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeDraftConfig.defaultConfig(for: .llm))),
            "guardsConfig": try JSONSerialization.jsonObject(with: encoder.encode(ComputeGuardsConfig())),
            "activeRunLeases": [
                try JSONSerialization.jsonObject(with: encoder.encode(l1)),
                try JSONSerialization.jsonObject(with: encoder.encode(lCorruptDupEP)),
                try JSONSerialization.jsonObject(with: encoder.encode(lValidS2))
            ]
        ]
        let decodedSanitized = try decoder.decode(
            ComputePersistedState.self,
            from: try JSONSerialization.data(withJSONObject: rawPayload, options: [])
        )
        #expect(decodedSanitized.activeRunLeases == [l1, lValidS2])

        // 2. P0-1 & P1: Duplicate `slotDescriptors` on mutated `ComputePersistedState` MUST NOT trap,
        // and an armed sniper whose preferred port `:8000` collides with a restored lease on `:8000` MUST appear in `remappedPortsBySlotID`!
        let tStart = Date(timeIntervalSince1970: 1_800_050_000)
        let tEnd = Date(timeIntervalSince1970: 1_800_060_000)
        let validSniper = ArmedSniperPersistedState(
            schedule: try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .daily)),
            cadence: .balanced,
            candidates: [SniperCandidate(accelerator: .l4)],
            maxAttempts: 30,
            keepMacAwake: true,
            windowStartAt: tStart,
            windowEndAt: tEnd,
            confirmedUnknownVRAM: false
        )
        var persisted = ComputePersistedState(
            draftConfig: .defaultConfig(for: .llm),
            guardsConfig: ComputeGuardsConfig(),
            armedSnipersBySlot: [sSniper: validSniper],
            activeRunLeases: [l1]
        )
        let descFirst = ComputeSlotPersistedDescriptor(slotID: sSniper, draftConfig: .defaultConfig(for: .llm), accountID: "acct-first")
        let descDuplicate = ComputeSlotPersistedDescriptor(slotID: sSniper, draftConfig: .defaultConfig(for: .notebook), accountID: "acct-second")
        persisted.slotDescriptors = [descFirst, descDuplicate]

        var coord = ComputeMultiSlotCoordinator()
        let report = coord.restoreFromPersistedState(persisted)
        #expect(report.restoredLeaseSlotIDs == [s1])
        #expect(report.restoredSniperSlotIDs == [sSniper])
        #expect(coord.slot(for: s1)?.localPort == 8000)
        #expect(coord.slot(for: sSniper)?.localPort == 8001)
        #expect(coord.slot(for: sSniper)?.accountID == "acct-first")
        #expect(report.remappedPortsBySlotID[sSniper] == 8001)

        // 3. P2: Setting an invalid `activeRunLease` (port 8080) fails closed by clearing that slot's lease, symmetric with `armedSniperState`
        var bridged = ComputePersistedState(activeRunLeases: [l1, lValidS2])
        let invalidPrimary = ActiveRunLease(slotID: s1, accountID: "acct-a", endpoint: "m-s-bad", accelerator: .a100, localPort: 8080, recipe: .llm)
        #expect(!invalidPrimary.isValid)
        bridged.activeRunLease = invalidPrimary
        #expect(bridged.activeRunLeases == [lValidS2])
        #expect(bridged.activeRunLease == lValidS2)

        // Legacy descriptor JSON containing removed `displayAlias` key still decodes cleanly without error
        let legacyDescJSON = Data(#"{"slotID":"slot-legacy","draftConfig":{"recipe":"llm","accelerator":"a100","localPort":8000},"accountID":"acct-z","displayAlias":"LLM"}"#.utf8)
        let decodedLegacyDesc = try decoder.decode(ComputeSlotPersistedDescriptor.self, from: legacyDescJSON)
        #expect(decodedLegacyDesc.slotID == ComputeSlotID("slot-legacy"))
        #expect(decodedLegacyDesc.accountID == "acct-z")
    }

    // MARK: - 14. Carbon Wave A: PendingAllocationReservation, Account Load Profile Ranking, .account Popover Mutex & account_sync Protocol

    @Test("PendingAllocationReservation blocks sibling auto-recovery across starting & stopping phases, preserves cross-account isolation, and auto-clears on attach/completeStop")
    func verifyPendingAllocationReservationBlocksSiblingHijack() throws {
        var coord = ComputeMultiSlotCoordinator()
        let idA1 = try #require(ComputeSlotID("slot-a1"))
        let idA2 = try #require(ComputeSlotID("slot-a2"))
        let idB1 = try #require(ComputeSlotID("slot-b1"))
        let s1 = try coord.createSlot(id: idA1, recipe: .llm, accountID: "acct-a").get()
        let s2 = try coord.createSlot(id: idA2, recipe: .llm, accountID: "acct-a").get()
        let s3 = try coord.createSlot(id: idB1, recipe: .notebook, accountID: "acct-b").get()
        #expect(coord.invariantsHold())

        // Fail-closed: cannot reserve while slot is `.idle`, or with invalid/blank tokens
        #expect(coord.reservePendingAllocation(slotID: s1.id, accountID: "acct-a", sessionName: "himalaya-llm-s1-r1")
            == .failure(.slotCannotReservePendingAllocation(s1.id, phase: .idle)))
        #expect(coord.reservePendingAllocation(slotID: s1.id, accountID: "   ", sessionName: "himalaya-llm-s1-r1")
            == .failure(.invalidPendingAllocation))
        #expect(coord.reservePendingAllocation(slotID: s1.id, accountID: "acct-a", sessionName: "\n")
            == .failure(.invalidPendingAllocation))
        #expect(coord.invariantsHold())

        // Before reservation, unmanaged sessions on acct-a and acct-b can auto-recover
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-llm-s1-r1", endpoint: "ep-new-a", accountID: "acct-a") == true)
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-nb-s3-r1", endpoint: "ep-new-b", accountID: "acct-b") == true)
        // Fail-closed on blank endpoint or accountID
        #expect(coord.canAutoRecoverSession(sessionName: nil, endpoint: "  ", accountID: "acct-a") == false)
        #expect(coord.canAutoRecoverSession(sessionName: nil, endpoint: "ep-new-a", accountID: "") == false)

        // Slot 1 enters `.starting` and reserves pending allocation on `acct-a`
        try coord.beginStarting(slotID: s1.id, accountID: "acct-a").get()
        let reservation = try coord.reservePendingAllocation(
            slotID: s1.id,
            accountID: "acct-a",
            sessionName: "himalaya-llm-s1-r1"
        ).get()
        #expect(reservation == PendingAllocationReservation(slotID: s1.id, accountID: "acct-a", sessionName: "himalaya-llm-s1-r1"))
        #expect(coord.invariantsHold())
        #expect(coord.isSessionNamePendingAllocation("himalaya-llm-s1-r1") == true)
        #expect(coord.pendingAllocationOwnerSlotID(forSessionName: "himalaya-llm-s1-r1") == s1.id)
        #expect(coord.hasPendingAllocation(forAccount: "acct-a") == true)
        #expect(coord.hasPendingAllocation(forAccount: "acct-b") == false)
        #expect(coord.pendingOrSnipingSlotCount(forAccount: "acct-a") == 1)

        // P0-3 Sibling hijack prevention: idle Slot 2 on `acct-a` MUST NOT auto-recover ANY session on `acct-a`
        // (matching name, different name, or unnamed `nil`!) while Slot 1 holds a pending allocation!
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-llm-s1-r1", endpoint: "ep-new-a", accountID: "acct-a") == false)
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-other", endpoint: "ep-new-a", accountID: "acct-a") == false)
        #expect(coord.canAutoRecoverSession(sessionName: nil, endpoint: "ep-new-a", accountID: "acct-a") == false)
        // Even cross-account, the exact reserved session name is blocked fail-closed!
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-llm-s1-r1", endpoint: "ep-new-b", accountID: "acct-b") == false)
        // Unrelated session on `acct-b` remains unblocked (cross-account isolation)!
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-nb-s3-r1", endpoint: "ep-new-b", accountID: "acct-b") == true)

        // Pending session is also excluded from unmanaged external orphan views while genuine external VMs remain visible!
        let scanDuringAlloc = [
            ColabServerSession(endpoint: "ep-new-a", sessionName: "himalaya-llm-s1-r1", accelerator: .a100, hardwareLabel: "A100", isHighMem: true, origin: .managedByHimalaya, estimatedCUPerHour: 13.1, ageMinutes: 0, accountID: "acct-a"),
            ColabServerSession(endpoint: "ep-real-ext", sessionName: nil, accelerator: .t4, hardwareLabel: "T4", isHighMem: false, origin: .externalBrowser, estimatedCUPerHour: 1.9, ageMinutes: 15, accountID: "acct-a")
        ]
        #expect(coord.filterUnmanagedExternalSessions(scanDuringAlloc).map(\.endpoint) == ["ep-real-ext"])

        // PendingAllocationDisjoint: sibling Slot 2 entering `.starting` CANNOT reserve the same session name!
        try coord.beginStarting(slotID: s2.id, accountID: "acct-a").get()
        #expect(coord.reservePendingAllocation(slotID: s2.id, accountID: "acct-a", sessionName: "himalaya-llm-s1-r1")
            == .failure(.pendingAllocationSessionAlreadyReserved(sessionName: "himalaya-llm-s1-r1", ownerSlotID: s1.id)))
        // Return s2 to idle via completeStop — MUST NOT disturb s1's pending allocation (StopIsolation)!
        _ = try coord.completeStop(slotID: s2.id).get()
        #expect(coord.pendingAllocation(for: s1.id) == reservation)
        #expect(coord.invariantsHold())

        // User cancels Slot 1 mid-allocation (`beginStop` -> `.stopping`): reservation AND App Nap suppression MUST stay active until `completeStop`!
        _ = try coord.beginStop(slotID: s1.id).get()
        #expect(coord.slot(for: s1.id)?.phase == .stopping)
        #expect(coord.slot(for: s1.id)?.activityMode == .preventAppNap)
        #expect(coord.aggregatedSystemActivityMode == .preventAppNap)
        #expect(coord.pendingAllocation(for: s1.id) == reservation)
        #expect(coord.canAutoRecoverSession(sessionName: nil, endpoint: "ep-new-a", accountID: "acct-a") == false)
        #expect(coord.invariantsHold())

        // `completeStop` auto-clears Slot 1's pending reservation, releases App Nap, and unblocks `acct-a`
        _ = try coord.completeStop(slotID: s1.id).get()
        #expect(coord.pendingAllocation(for: s1.id) == nil)
        #expect(coord.slot(for: s1.id)?.activityMode == SystemActivityAssertionMode.none)
        #expect(coord.aggregatedSystemActivityMode == .none)
        #expect(coord.hasPendingAllocation(forAccount: "acct-a") == false)
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-llm-s1-r1", endpoint: "ep-new-a", accountID: "acct-a") == true)
        #expect(coord.invariantsHold())

        // Carbon P1 regression: reserving on an unbound (`nil`) slot or switching account during `.starting`
        // aligns `slot.accountID == reservation.accountID` with ZERO cross-account double-counting!
        let idUnbound = try #require(ComputeSlotID("slot-unbound"))
        let sUnbound = try coord.createSlot(id: idUnbound, recipe: .llm, accountID: nil).get()
        try coord.beginStarting(slotID: sUnbound.id).get()
        #expect(coord.slot(for: sUnbound.id)?.accountID == nil)
        _ = try coord.reservePendingAllocation(slotID: sUnbound.id, accountID: "acct-a", sessionName: "himalaya-unbound-r1").get()
        #expect(coord.slot(for: sUnbound.id)?.accountID == "acct-a")
        #expect(coord.pendingOrSnipingSlotCount(forAccount: "acct-a") == 1)
        #expect(coord.pendingOrSnipingSlotCount(forAccount: "acct-b") == 0)
        #expect(coord.invariantsHold())
        // Re-reserving the same `.starting` slot on `"acct-b"` realigns `slot.accountID` to `"acct-b"` with 0 load left on `"acct-a"`
        _ = try coord.reservePendingAllocation(slotID: sUnbound.id, accountID: "acct-b", sessionName: "himalaya-unbound-r2").get()
        #expect(coord.slot(for: sUnbound.id)?.accountID == "acct-b")
        #expect(coord.pendingOrSnipingSlotCount(forAccount: "acct-a") == 0)
        #expect(coord.pendingOrSnipingSlotCount(forAccount: "acct-b") == 1)
        #expect(coord.hasBusySlot(forAccount: "acct-a") == false)
        #expect(coord.hasBusySlot(forAccount: "acct-b") == true)
        #expect(coord.invariantsHold())
        // Clearing pending reservation during `.stopping` (with nil endpoint) releases App Nap cleanly
        _ = try coord.beginStop(slotID: sUnbound.id).get()
        #expect(coord.slot(for: sUnbound.id)?.activityMode == .preventAppNap)
        #expect(coord.clearPendingAllocation(slotID: sUnbound.id)?.sessionName == "himalaya-unbound-r2")
        #expect(coord.slot(for: sUnbound.id)?.activityMode == SystemActivityAssertionMode.none)
        _ = try coord.completeStop(slotID: sUnbound.id).get()
        try coord.closeIdleSlot(sUnbound.id).get()
        #expect(coord.invariantsHold())

        // Normal allocation completion: `attachEndpoint` auto-clears pending reservation on s1 while owning `ep-new-a`
        try coord.beginStarting(slotID: s1.id, accountID: "acct-a").get()
        _ = try coord.reservePendingAllocation(slotID: s1.id, accountID: "acct-a", sessionName: "himalaya-llm-s1-r2").get()
        _ = try coord.attachEndpoint("ep-new-a", to: s1.id, phase: .running, accountID: "acct-a").get()
        #expect(coord.pendingAllocation(for: s1.id) == nil)
        #expect(coord.isSessionNamePendingAllocation("himalaya-llm-s1-r2") == false)
        #expect(coord.invariantsHold())
        // Attached endpoint itself is still blocked by endpoint ownership, while another endpoint on acct-a is unblocked
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-llm-s1-r2", endpoint: "ep-new-a", accountID: "acct-a") == false)
        #expect(coord.canAutoRecoverSession(sessionName: "himalaya-other", endpoint: "ep-other-a", accountID: "acct-a") == true)
        // Slot holding an attached endpoint CANNOT reserve a pending allocation
        #expect(coord.reservePendingAllocation(slotID: s1.id, accountID: "acct-a", sessionName: "himalaya-stale")
            == .failure(.slotAlreadyOwnsEndpoint(slotID: s1.id, currentEndpoint: "ep-new-a")))

        // Explicit `clearPendingAllocation` is idempotent and closing an idle slot succeeds cleanly
        try coord.beginStarting(slotID: s3.id, accountID: "acct-b").get()
        _ = try coord.reservePendingAllocation(slotID: s3.id, accountID: "acct-b", sessionName: "himalaya-nb-s3-r2").get()
        #expect(coord.clearPendingAllocation(slotID: s3.id)?.sessionName == "himalaya-nb-s3-r2")
        #expect(coord.clearPendingAllocation(slotID: s3.id) == nil)
        _ = try coord.completeStop(slotID: s3.id).get()
        try coord.closeIdleSlot(s3.id).get()
        #expect(coord.invariantsHold())
    }

    @Test("ComputeAccountLoadProfile & rankAlternateAccountsForLaunch rank idle funded > busy > unknown > low-balance > expired deterministically")
    func verifyAccountLoadProfileRanking() {
        let floor = 5.0
        let idleHigh = ComputeAccountLoadProfile(
            accountID: "acct-idle-hi", isExpired: false, balanceCU: 80.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let idleTieA = ComputeAccountLoadProfile(
            accountID: "acct-idle-a", isExpired: false, balanceCU: 25.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let idleTieB = ComputeAccountLoadProfile(
            accountID: "acct-idle-b", isExpired: false, balanceCU: 25.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let busyActive1 = ComputeAccountLoadProfile(
            accountID: "acct-busy-active1", isExpired: false, balanceCU: 95.0, balanceFloorCU: floor,
            activeBillingSlots: 1, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let busyPending1 = ComputeAccountLoadProfile(
            accountID: "acct-busy-pending1", isExpired: false, balanceCU: 90.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 1, externalActiveSessions: 0
        )
        let busyExternal1 = ComputeAccountLoadProfile(
            accountID: "acct-busy-ext1", isExpired: false, balanceCU: 85.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 1
        )
        let busyTwo = ComputeAccountLoadProfile(
            accountID: "acct-busy-2", isExpired: false, balanceCU: 200.0, balanceFloorCU: floor,
            activeBillingSlots: 1, pendingOrSnipingSlots: 0, externalActiveSessions: 1
        )
        let unknownIdle = ComputeAccountLoadProfile(
            accountID: "acct-unknown", isExpired: false, balanceCU: nil, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let atFloorIdle = ComputeAccountLoadProfile(
            accountID: "acct-at-floor", isExpired: false, balanceCU: 5.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let zeroIdle = ComputeAccountLoadProfile(
            accountID: "acct-zero", isExpired: false, balanceCU: 0.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let expiredRich = ComputeAccountLoadProfile(
            accountID: "acct-expired", isExpired: true, balanceCU: 500.0, balanceFloorCU: floor,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )

        let expectedOrder = [
            idleHigh,
            idleTieA,
            idleTieB,
            busyActive1,
            busyPending1,
            busyExternal1,
            busyTwo,
            unknownIdle,
            atFloorIdle,
            zeroIdle,
            expiredRich
        ]

        // Permutation invariance across 50 deterministic shuffles proves strict weak ordering
        var rng = SplitMix64(seed: 0xAC01_2026_0001)
        for _ in 0..<50 {
            var shuffled = expectedOrder
            for i in stride(from: shuffled.count - 1, through: 1, by: -1) {
                let j = rng.nextInt(in: 0...i)
                shuffled.swapAt(i, j)
            }
            let ranked = rankAlternateAccountsForLaunch(shuffled)
            #expect(ranked.map(\.accountID) == expectedOrder.map(\.accountID))
        }

        // HTTP 412 alternate filtering: exclude failed account and expired accounts
        let alternates = rankAlternateAccountsForLaunch(
            expectedOrder.reversed(),
            excludingAccountID: "acct-idle-hi",
            includeExpired: false
        )
        #expect(alternates.first?.accountID == "acct-idle-a")
        #expect(!alternates.contains(where: { $0.accountID == "acct-idle-hi" || $0.isExpired }))

        // Floor disabled (`balanceFloorCU == 0`): `balanceCU > 0` is funded, `balanceCU == 0` is insufficient
        let floorOffPositive = ComputeAccountLoadProfile(
            accountID: "acct-pos", isExpired: false, balanceCU: 0.1, balanceFloorCU: 0.0,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        let floorOffZero = ComputeAccountLoadProfile(
            accountID: "acct-zero-off", isExpired: false, balanceCU: 0.0, balanceFloorCU: 0.0,
            activeBillingSlots: 0, pendingOrSnipingSlots: 0, externalActiveSessions: 0
        )
        #expect(floorOffPositive.isEligibleForLaunch == true)
        #expect(floorOffZero.isEligibleForLaunch == false)
        #expect(rankAlternateAccountsForLaunch([floorOffZero, floorOffPositive]).map(\.accountID) == ["acct-pos", "acct-zero-off"])

        // NaN / Infinity / negative inputs sanitize cleanly without crashing
        let sanitized = ComputeAccountLoadProfile(
            accountID: "acct-nan", isExpired: false, balanceCU: .nan, balanceFloorCU: -.infinity,
            activeBillingSlots: -3, pendingOrSnipingSlots: -1, externalActiveSessions: -2
        )
        #expect(sanitized.balanceCU == nil)
        #expect(sanitized.balanceFloorCU == 0.0)
        #expect(sanitized.totalSessionLoad == 0)
        #expect(sanitized.fundingTier == .unknownBalance)
    }

    @Test("ComputePopoverToken.account shares ComputeStageUXMachine single-popover & balance-hovercard mutex")
    func verifyAccountPopoverTokenMutex() {
        #expect(ComputePopoverToken.allCases.contains(.account))
        var ux = ComputeStageUXMachine()

        // 1. Opening `.account` dismisses an active balance hovercard symmetrically
        _ = ux.transition(.balancePointerEntered)
        guard case .pendingOpen(let balGen) = ux.balanceHoverPhase else {
            Issue.record("Expected pendingOpen balance hover")
            return
        }
        _ = ux.transition(.balanceHoverDelayExpired(generation: balGen))
        #expect(ux.balanceHoverPhase == .visible)

        let openAccountEffs = ux.transition(.openPopover(.account))
        #expect(openAccountEffs.contains(.cancelBalanceHoverTimer))
        #expect(ux.balanceHoverPhase == .hidden)
        #expect(ux.popoverPhase == .open(token: .account))

        // 2. While `.account` is open or lingering, balance hovercard stays strictly suppressed
        #expect(ux.transition(.balancePointerEntered).isEmpty)
        #expect(ux.balanceHoverPhase == .hidden)
        let leaveEffs = ux.transition(.pointerLeftPopoverAndAnchor)
        guard case .lingering(.account, let lingerGen) = ux.popoverPhase else {
            Issue.record("Expected lingering .account popover phase")
            return
        }
        #expect(leaveEffs == [.schedulePopoverClose(generation: lingerGen, delayMs: ComputeStageUXMachine.popoverCoyoteMs)])
        #expect(ux.transition(.balancePointerEntered).isEmpty)
        #expect(ux.balanceHoverPhase == .hidden)

        // 3. Re-entry cancels coyote close; switching to `.gpu` or `.sniperSchedule` replaces `.account` atomically
        #expect(ux.transition(.pointerEnteredPopoverOrAnchor(.account)) == [.cancelPopoverTimer])
        #expect(ux.popoverPhase == .open(token: .account))
        _ = ux.transition(.openPopover(.sniperSchedule))
        #expect(ux.popoverPhase == .open(token: .sniperSchedule))
        _ = ux.transition(.openPopover(.account))
        #expect(ux.popoverPhase == .open(token: .account))
        // Toggling `.account` again closes it cleanly
        _ = ux.transition(.openPopover(.account))
        #expect(ux.popoverPhase == .closed)
    }

    @Test("ComputeBackendService default syncAccountUsageAndSessions combines fetchUsage and listServerSessions")
    func verifyDefaultSyncAccountUsageAndSessions() async throws {
        struct MinimalSyncBackendStub: ComputeBackendService {
            let expectedUsage: ComputeUsageSnapshot
            let expectedSessions: [ColabServerSession]

            func listAccounts() async throws -> [ComputeAccountSummary] { [] }
            func adoptActiveKeyringAccount() async throws -> ComputeAccountSummary? { nil }
            func beginAccountAuthorization(reauthorizingAccountID: String?) async throws -> ComputeOAuthBeginResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func completeAccountAuthorization(authorizationCode: String, reauthorizingAccountID: String?) async throws -> ComputeAccountSummary {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func cancelAccountAuthorization() async {}
            func switchActiveAccount(accountID: String) async throws {}
            func removeAccount(accountID: String) async throws {}
            func fetchUsage(accountID: String) async throws -> ComputeUsageSnapshot { expectedUsage }
            func listServerSessions(accountID: String) async throws -> [ColabServerSession] { expectedSessions }
            func allocateSession(request: ComputeAllocationRequest) async throws -> ComputeAllocationResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func adoptExternalSession(accountID: String, endpoint: String) async throws -> String { "" }
            func releaseAdoptedExternalBinding(accountID: String, endpoint: String) async {}
            func stopAndVerifySession(accountID: String, endpoint: String, sessionName: String?, saveToDrive: Bool) async throws -> ComputeStopVerificationResult {
                ComputeStopVerificationResult(endpoint: endpoint, verifiedStopped: true)
            }
            func requestDriveMount(accountID: String, sessionName: String) async throws -> ComputeDriveMountChallenge {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func confirmDriveMountAndVerify(accountID: String, sessionName: String) async throws -> ComputeDriveMountResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func cancelPendingDriveMount(accountID: String, sessionName: String) async {}
            @discardableResult
            func bootstrapWorkload(accountID: String, sessionName: String, config: ComputeDraftConfig, maxRunMinutesOverride: Int?, preserveWatchdogDeadline: Bool, onProgress: @Sendable (ComputeWorkloadProgress) -> Void) async throws -> RemoteWorkloadSnapshot? { nil }
            func extendWatchdogDeadline(accountID: String, sessionName: String, additionalSeconds: Int) async throws {}
            func sendKernelHeartbeat(accountID: String, sessionName: String, endpoint: String) async throws -> ComputeKernelHeartbeatResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func syncRemoteArtifacts(request: ComputeArtifactSyncRequest) async throws -> ComputeArtifactSyncResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func openLocalTunnel(accountID: String, sessionName: String?, endpoint: String, localPort: Int, remotePort: Int) async throws -> ComputeTunnelHandle {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func reapStaleRemoteSSHSessions(accountID: String, sessionName: String, endpoint: String, device: ColabDeviceIdentity, expectedEpoch: Int?) async throws -> RemoteSSHReapResult {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func closeLocalTunnel(endpoint: String) async {}
            func isLocalTunnelAlive(endpoint: String) async -> Bool { false }
            func openCloudflareExposure(accountID: String, sessionName: String, remotePort: Int, exposureMinutes: Int) async throws -> ComputePublicExposureHandle {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func closeCloudflareExposure(accountID: String, sessionName: String) async {}
            func shutdownLocalSubprocessesOnly() async {}
            func loadSecretMetadata() async throws -> [ComputeSecretMetadata] { [] }
            func saveSecret(kind: ComputeSecretKind, value: String) async throws -> ComputeSecretMetadata {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func removeSecret(kind: ComputeSecretKind) async throws {}
            func ensureEd25519SSHKey(regenerate: Bool) async throws -> ComputeSSHKeyStatus {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func fetchHFModelMetadata(repoID: String) async throws -> ComputeHFModelMetadata {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func searchHFModels(query: String, limit: Int) async throws -> [ComputeHFModelSearchItem] { [] }
            func inspectToolchain(requiresPySocks: Bool) async throws -> ComputeToolchainReport {
                throw ComputeBackendError.backendFailure(code: "unused")
            }
            func runCheckItem(_ item: ComputeCheckItemID, accountID: String?, requiresPySocks: Bool) async -> ComputeCheckStatus {
                .passed
            }
        }

        let usage = ComputeUsageSnapshot(balanceCU: 77.5, usageRateCUPerHour: 4.8, activeAssignments: 1, fetchedAt: Date(timeIntervalSince1970: 1_800_200_000))
        let session = ColabServerSession(
            endpoint: "m-s-sync1",
            sessionName: "himalaya-llm-sync",
            accelerator: .l4,
            hardwareLabel: "L4",
            isHighMem: false,
            origin: .managedByHimalaya,
            estimatedCUPerHour: 4.8,
            ageMinutes: 3,
            accountID: "acct-sync"
        )
        let stub = MinimalSyncBackendStub(expectedUsage: usage, expectedSessions: [session])
        let synced = try await stub.syncAccountUsageAndSessions(accountID: "acct-sync")
        #expect(synced.usage == usage)
        #expect(synced.sessions == [session])
    }
}
