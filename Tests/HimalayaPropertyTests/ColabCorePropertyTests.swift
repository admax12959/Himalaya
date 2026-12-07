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

        // 7. Balance at or below floor blocked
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

    @Test("specs/HimalayaMachines.tla contains active CombinedColabSpec with zero vacuous => TRUE tautologies")
    func verifyTLAPlusCombinedColabSpecSync() throws {
        let tlaPath = repoRoot.appendingPathComponent("specs/HimalayaMachines.tla")
        let tla = try String(contentsOf: tlaPath, encoding: .utf8)
        #expect(!tla.contains("=> TRUE"))
        #expect(tla.contains("CombinedColabInit =="))
        #expect(tla.contains("CombinedColabNext =="))
        #expect(tla.contains("CombinedColabSpec =="))
        #expect(tla.contains("CombinedColabSafetyInvariant =="))
    }
}
