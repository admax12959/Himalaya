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

    @Test("VRAM estimator uses conservative 40 GB for unlocked A100, 80 GB for strict A100, and real nvidia-smi capacity in stage 2")
    func verifyTwoStageVRAMEstimator() throws {
        let model = try #require(ComputeModelCatalog.model(id: "qwen3-32b"))

        // Stage 1A: A100 without require80GB -> conservative 40 GB worst-case!
        var unlockedA100 = ComputeDraftConfig.defaultConfig(for: .llm)
        unlockedA100.accelerator = .a100
        unlockedA100.require80GB = false
        unlockedA100.quantization = .q8_0 // 36 + 8 + 1.2 = 45.2 GB > 40 GB

        let unlockedEst = ComputeVRAMEstimator.estimate(config: unlockedA100, model: model)
        let unlockedBreakdown = try #require(unlockedEst.breakdown)
        #expect(unlockedBreakdown.phase == .preAllocationEstimate)
        #expect(unlockedBreakdown.isConservativeWorstCase)
        #expect(unlockedBreakdown.capacityGB == 40.0)
        #expect(unlockedBreakdown.requiredGB == 45.2)
        #expect(!unlockedBreakdown.fits)
        #expect(unlockedBreakdown.overflowGB == 5.2)

        // Suggested quantization fix for 40 GB should recommend Q6_K (28 + 8 + 1.2 = 37.2 <= 40.0)
        let fix = ComputeVRAMEstimator.suggestedQuantizationFix(config: unlockedA100, model: model)
        #expect(fix == .q6_K)

        // Stage 1B: A100 with require80GB -> 80 GB capacity, Q8_0 fits cleanly
        var strictA100 = unlockedA100
        strictA100.require80GB = true
        let strictEst = ComputeVRAMEstimator.estimate(config: strictA100, model: model)
        let strictBreakdown = try #require(strictEst.breakdown)
        #expect(strictBreakdown.phase == .preAllocationEstimate)
        #expect(!strictBreakdown.isConservativeWorstCase)
        #expect(strictBreakdown.capacityGB == 80.0)
        #expect(strictBreakdown.fits)
        #expect(strictBreakdown.freeGB == 34.8)

        // Stage 2: Measured nvidia-smi overrides conservative 40 GB when real 80 GB card is allocated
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
        #expect(invalidMeasured.capacityGB == 40.0)
    }

    @Test("VRAM estimator degrades to .unknown when model metadata is missing or incomplete")
    func verifyUnknownVRAMMetadataDegradation() {
        let cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        let nilModelEst = ComputeVRAMEstimator.estimate(config: cfg, model: nil)
        #expect(nilModelEst.isUnknown)
        #expect(nilModelEst.breakdown == nil)
        #expect(nilModelEst.capacityGB == 80.0)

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

    // MARK: - 2. Accelerator --high-mem Contract (G4 / H100 Strictly Forbidden)

    @Test("G4 and H100 strictly forbid --high-mem across ColabAccelerator, ComputeDraftConfig, and ComputeAllocationRequest")
    func verifyG4AndH100ForbidHighMem() {
        #expect(ColabAccelerator.t4.supportsHighMem)
        #expect(ColabAccelerator.l4.supportsHighMem)
        #expect(ColabAccelerator.a100.supportsHighMem)
        #expect(!ColabAccelerator.h100.supportsHighMem)
        #expect(!ColabAccelerator.g4.supportsHighMem)

        for gpu in [ColabAccelerator.h100, ColabAccelerator.g4] {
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
        }

        // T4/L4/A100 preserve high-mem when requested
        for gpu in [ColabAccelerator.t4, ColabAccelerator.l4, ColabAccelerator.a100] {
            let req = ComputeAllocationRequest(
                accountID: "acct-1",
                sessionName: "himalaya-run-2",
                accelerator: gpu,
                requestHighMem: true,
                require80GB: gpu == .a100
            )
            #expect(req.requestHighMem)
            #expect(req.require80GB == (gpu == .a100))
        }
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
            #expect(rate == 11.8)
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

        // 9. Happy path ready with usable CU = 50 - 5 = 45 CU at 11.8 CU/h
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
        #expect(rate == 11.8)
        let seconds = try #require(runnableSec)
        #expect(seconds > 13_000 && seconds < 14_000)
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
    }

    // MARK: - 6. ColabPipelineMachine P0/P1/P2 Hardening Regressions

    @Test("Deadlock A & B regressions: .startReattach succeeds from .failed/.sessionLost and .reattaching failures release orphan banner lock")
    func verifyPipelineDeadlockAAndBFixes() {
        // Deadlock A: startReattach from .failed and .sessionLost (matches !isBusy)
        for terminalState in [
            ColabPipelineMachine.State.failed(reason: .allocationRefused),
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
            #expect(m.state == .sessionLost(endpoint: "m-s-exp-2", reason: .tunnelReconnectExhausted, costCU: 1.75))
            #expect(effs.contains(.restoreExternalSessionAfterDetach(endpoint: "m-s-exp-2", origin: .appRestartRecovery, costCU: 0.0)))
            #expect(effs.contains(.recordSessionLost(endpoint: "m-s-exp-2", reason: .tunnelReconnectExhausted, costCU: 1.75)))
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

        // 5. 5th SSH reconnect exhaustion retains real costCU (sanitizing NaN/negative) and surfaces live VM to external banner
        do {
            var m = ColabPipelineMachine(state: .recoveringTunnel(runID: 50, endpoint: "m-s-live-gpu", attempt: 5))
            let effs = m.transition(.tunnelReconnectFailed(runID: 50, isNotFound404: false, costCU: 7.4))
            #expect(m.state == .sessionLost(endpoint: "m-s-live-gpu", reason: .tunnelReconnectExhausted, costCU: 7.4))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-live-gpu"),
                .restoreExternalSessionAfterDetach(endpoint: "m-s-live-gpu", origin: .appRestartRecovery, costCU: 0.0),
                .recordSessionLost(endpoint: "m-s-live-gpu", reason: .tunnelReconnectExhausted, costCU: 7.4)
            ])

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
            #expect(m.state == .failed(reason: .allocationRefused))
        }

        // 7. .driveMountTimedOut uses .errorCleanup + .driveMountTimedOut (NOT .manualStop)
        do {
            var m = ColabPipelineMachine(state: .mountingDrive(runID: 70, endpoint: "m-s-drv"))
            let effs = m.transition(.driveMountTimedOut(runID: 70))
            let cancelRunID = m.activeRunID
            #expect(m.state == .canceling(runID: cancelRunID, kind: .newRunBilled(endpoint: "m-s-drv", failureAfterCleanup: .driveMountTimedOut)))
            #expect(effs == [
                .lockTunnelClosed(endpoint: "m-s-drv"),
                .stopAndVerifySession(runID: cancelRunID, endpoint: "m-s-drv", saveToDrive: false, reason: .errorCleanup)
            ])
        }
    }

    // MARK: - 7. ColabTunnelMachine Cloudflare Triple Fix Regressions

    @Test("ColabTunnelMachine isolates cfGeneration across SSH reconnects, preserves pendingCloudflareEnable on initial retry, and handles .cloudflareFailed in .active and .reconnecting")
    func verifyTunnelCloudflareTripleFixes() {
        // Fix A: Independent cfGeneration — SSH reconnect does NOT freeze Cloudflare in `.starting`
        do {
            var tunnel = ColabTunnelMachine()
            _ = tunnel.transition(.open(endpoint: "m-s-cf-1", enableCloudflare: true))
            let sshGen1 = tunnel.activeGeneration
            let estEffs = tunnel.transition(.connectionEstablished(generation: sshGen1))
            let cfGen1 = tunnel.activeCloudflareGeneration
            #expect(cfGen1 >= 1)
            #expect(estEffs.contains(.startCloudflareTunnel(generation: cfGen1, endpoint: "m-s-cf-1")))
            #expect(tunnel.state.cloudflarePhase == .starting)

            // SSH drops -> activeGeneration increments, cfGeneration stays intact!
            _ = tunnel.transition(.connectionDropped(generation: sshGen1))
            let sshGen2 = tunnel.activeGeneration
            #expect(sshGen2 != sshGen1)
            #expect(tunnel.activeCloudflareGeneration == cfGen1)
            #expect(tunnel.state.cloudflarePhase == .starting)

            // Cloudflare finishes starting WHILE SSH is reconnecting -> transitions cleanly to `.active`
            let cfReadyEffs = tunnel.transition(.cloudflareReady(generation: cfGen1))
            #expect(cfReadyEffs.isEmpty)
            #expect(tunnel.state.cloudflarePhase == .active)

            // Stale cfGeneration failure is ignored; matching cfGeneration failure in `.reconnecting(.active)` closes CF
            #expect(tunnel.transition(.cloudflareFailed(generation: cfGen1 + 99)).isEmpty)
            #expect(tunnel.state.cloudflarePhase == .active)
            let cfFailReconnEffs = tunnel.transition(.cloudflareFailed(generation: cfGen1))
            #expect(cfFailReconnEffs == [.closeCloudflareTunnel])
            #expect(tunnel.state.cloudflarePhase == .disabled)
            #expect(tunnel.isReconnecting)
        }

        // Fix B: Initial `.connecting(..., enableCloudflare: true)` retry preserves `pendingCloudflareEnable`
        do {
            var tunnel = ColabTunnelMachine()
            _ = tunnel.transition(.open(endpoint: "m-s-cf-2", enableCloudflare: true))
            let gen1 = tunnel.activeGeneration
            _ = tunnel.transition(.reconnectAttemptFailed(generation: gen1, isHTTP404: false))
            #expect(tunnel.isReconnecting)
            #expect(tunnel.pendingCloudflareEnable)
            let gen2 = tunnel.activeGeneration
            let estEffs = tunnel.transition(.connectionEstablished(generation: gen2))
            let cfGen = tunnel.activeCloudflareGeneration
            #expect(cfGen != 0)
            #expect(!tunnel.pendingCloudflareEnable)
            #expect(tunnel.state.cloudflarePhase == .starting)
            #expect(estEffs == [
                .notifyTunnelReady(endpoint: "m-s-cf-2"),
                .startCloudflareTunnel(generation: cfGen, endpoint: "m-s-cf-2")
            ])

            // Fix C: `.cloudflareFailed` while `.connected(.active)` cleanly tears down public exposure
            _ = tunnel.transition(.cloudflareReady(generation: cfGen))
            #expect(tunnel.state.cloudflarePhase == .active)
            let activeFailEffs = tunnel.transition(.cloudflareFailed(generation: cfGen))
            #expect(activeFailEffs == [.closeCloudflareTunnel])
            #expect(tunnel.isConnected)
            #expect(tunnel.state.cloudflarePhase == .disabled)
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

    @Test("ComputePreflightCheckMachine fans out all 7 checks in parallel and cancels tasks cleanly on last-item invalidate")
    func verifyPreflightParallelFanOutAndInvalidateLiveness() {
        var machine = ComputePreflightCheckMachine(hasCloudflareToken: true)
        let effs = machine.transition(.startCheckAll(hasCloudflareToken: true))
        let gen = machine.probeGeneration
        #expect(effs.count == 7)
        #expect(machine.inFlightItems == Set(ComputeCheckItemID.allCases))

        // Mid-flight invalidate drops late completion for that item without blocking siblings
        let midEffs = machine.transition(.invalidate(item: .proxy, hasCloudflareToken: true))
        #expect(midEffs.isEmpty)
        #expect(machine.status(for: .proxy) == .unchecked)
        #expect(!machine.inFlightItems.contains(.proxy))
        #expect(machine.transition(.itemCompleted(generation: gen, item: .proxy, status: .passed)).isEmpty)
        #expect(machine.status(for: .proxy) == .unchecked)

        // Complete 5 siblings, leaving only .cfToken in flight
        for item in [ComputeCheckItemID.account, .hfToken, .sshKey, .cliToolchain, .keyring] {
            _ = machine.transition(.itemCompleted(generation: gen, item: item, status: .passed))
        }
        #expect(machine.inFlightItems == [.cfToken])
        // Invalidating the last in-flight item (removing CF token) emits `.cancelAllCheckTasks` and bumps generation
        let lastEffs = machine.transition(.invalidate(item: .cfToken, hasCloudflareToken: false))
        #expect(lastEffs == [.cancelAllCheckTasks])
        #expect(!machine.isChecking)
        #expect(machine.probeGeneration > gen)
        #expect(machine.status(for: .cfToken) == .optionalUnset)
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

        // 88 GB model on unlocked A100 (40 GB) MUST NOT claim canLock80GB or canUpgradeToA100, and MUST recommend .g4 (96 GB)!
        let hugeModel = ComputeModelSpec(
            id: "giant-88gb",
            recipe: .llm,
            displayName: "Giant 88GB",
            hfRepoID: "org/giant-gguf",
            requiresHFToken: false,
            weightsGBByQuant: [.q4_K_M: 80.0],
            kvCacheGB: 6.8 // 80 + 6.8 + 1.2 = 88.0 GB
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
        #expect(req == 88.0)
        #expect(!canLock80, "80GB A100 cannot fit an 88GB workload")
        #expect(!canUpgradeA100, "A100 80GB cannot fit an 88GB workload")
        #expect(reason.canUpgradeToG4)
        #expect(reason.recommendedUpgradeAccelerator == .g4)
        #expect(ComputeLaunchGateEvaluator.recommendedUpgradeAccelerator(for: 88.0, current: .a100, require80GB: false) == .g4)
        #expect(ComputeLaunchGateEvaluator.recommendedUpgradeAccelerator(for: 120.0, current: .g4, require80GB: false) == nil)
    }

    @Test("Single-quantization custom GGUF VRAM estimation works while Infinity/NaN metadata fails closed")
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

        var cfg = ComputeDraftConfig.defaultConfig(for: .llm)
        cfg.accelerator = .l4 // 24 GB
        cfg.quantization = .q4_K_M
        let explicitEst = ComputeVRAMEstimator.estimate(config: cfg, model: singleQuantModel)
        let bd = try #require(explicitEst.breakdown)
        #expect(bd.selectedQuantization == .q4_K_M)
        #expect(bd.requiredGB == 23.2)
        #expect(bd.fits)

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

        // 1. ComputeGuardsConfig clamps negative/overflowing minutes and negative balanceFloorCU
        let guardsJSON = Data(#"{"maxRunMinutes":999999999999,"balanceFloorCU":-42.5,"defaultIdleMinutes":-5,"defaultCloudflareMinutes":0}"#.utf8)
        let guards = try decoder.decode(ComputeGuardsConfig.self, from: guardsJSON)
        #expect(guards.maxRunMinutes == ComputeGuardsConfig.maxRunMinutesLimit)
        #expect(guards.balanceFloorCU == 0.0)
        #expect(guards.defaultIdleMinutes == ComputeGuardsConfig.minIdleMinutes)
        #expect(guards.defaultCloudflareMinutes == ComputeGuardsConfig.minCloudflareMinutes)
        // Property mutation via didSet also enforces invariants
        var mutableGuards = guards
        mutableGuards.maxRunMinutes = -10
        mutableGuards.balanceFloorCU = .nan
        #expect(mutableGuards.maxRunMinutes == ComputeGuardsConfig.minRunMinutes)
        #expect(mutableGuards.balanceFloorCU == 0.0)

        // 2. ComputeDraftConfig normalizes whitespace customModelRepoID to nil and clamps minutes
        let draftJSON = Data(#"{"recipe":"llm","accelerator":"a100","require80GB":true,"requestHighMem":false,"modelID":"qwen3-32b","customModelRepoID":"   \n\t ","quantization":"auto","mountDrive":true,"localPort":8000,"enableCloudflareTunnel":false,"cloudflareExposureMinutes":-1,"idleShutdownMinutes":99999,"saveBeforeShutdown":true}"#.utf8)
        let draft = try decoder.decode(ComputeDraftConfig.self, from: draftJSON)
        #expect(draft.customModelRepoID == nil)
        #expect(draft.cloudflareExposureMinutes == ComputeGuardsConfig.minCloudflareMinutes)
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
}
