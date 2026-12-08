import Foundation
import HimalayaCore
import Testing

@Suite("Colab Compute Formal BFS Model Checks (CombinedColabSpec)")
struct ColabFormalTests {

    private static func normalizeGen(_ gen: UInt64) -> UInt64 {
        guard gen > 0 else { return 0 }
        return ((gen - 1) % 2) + 1
    }

    private static func normalizeNextGen(_ next: UInt64) -> UInt64 {
        normalizeGen(next == 0 ? 1 : next)
    }

    private static func normalizePipeline(_ machine: ColabPipelineMachine) -> ColabPipelineMachine {
        let normalizedState: ColabPipelineMachine.State
        switch machine.state {
        case .idle:
            normalizedState = .idle
        case .preflight(let runID):
            normalizedState = .preflight(runID: normalizeGen(runID))
        case .allocating(let runID, let attempt):
            normalizedState = .allocating(runID: normalizeGen(runID), attempt: attempt)
        case .mountingDrive(let runID, let endpoint, let afterBootstrap):
            normalizedState = .mountingDrive(
                runID: normalizeGen(runID),
                endpoint: endpoint,
                afterBootstrap: afterBootstrap
            )
        case .bootstrapping(let runID, let endpoint, let pendingDriveMount):
            normalizedState = .bootstrapping(
                runID: normalizeGen(runID),
                endpoint: endpoint,
                pendingDriveMount: pendingDriveMount
            )
        case .exposing(let runID, let endpoint):
            normalizedState = .exposing(runID: normalizeGen(runID), endpoint: endpoint)
        case .ready(let runID, let endpoint, let confirm):
            normalizedState = .ready(runID: normalizeGen(runID), endpoint: endpoint, readyConfirmationActive: confirm)
        case .recoveringTunnel(let runID, let endpoint, let attempt):
            normalizedState = .recoveringTunnel(runID: normalizeGen(runID), endpoint: endpoint, attempt: attempt)
        case .reattaching(let runID, let endpoint, let origin):
            normalizedState = .reattaching(runID: normalizeGen(runID), endpoint: endpoint, origin: origin)
        case .windingDown(let runID, let endpoint, let save):
            normalizedState = .windingDown(runID: normalizeGen(runID), endpoint: endpoint, saveToDrive: save)
        case .canceling(let runID, let kind):
            normalizedState = .canceling(runID: normalizeGen(runID), kind: kind)
        case .receipt(let endpoint, let duration, let cost, let saved):
            normalizedState = .receipt(endpoint: endpoint, durationSeconds: duration, costCU: cost, savedToDrive: saved)
        case .sessionLost(let endpoint, let reason, let cost):
            normalizedState = .sessionLost(endpoint: endpoint, reason: reason, costCU: cost)
        case .failed(let reason):
            normalizedState = .failed(reason: reason)
        }
        let next: UInt64 = normalizedState.activeRunID == 1 ? 2 : 1
        return ColabPipelineMachine(state: normalizedState, nextRunID: next)
    }

    private static func normalizeTunnel(_ machine: ColabTunnelMachine) -> ColabTunnelMachine {
        let normalizedState: ColabTunnelMachine.State
        switch machine.state {
        case .disconnected:
            normalizedState = .disconnected
        case .connecting(let gen, let endpoint, let enableCF):
            normalizedState = .connecting(generation: normalizeGen(gen), endpoint: endpoint, enableCloudflare: enableCF)
        case .connected(let gen, let endpoint, let cf):
            normalizedState = .connected(generation: normalizeGen(gen), endpoint: endpoint, cloudflare: cf)
        case .reconnecting(let gen, let endpoint, let attempt, let cf):
            normalizedState = .reconnecting(generation: normalizeGen(gen), endpoint: endpoint, attempt: attempt, cloudflare: cf)
        case .lockedClosed:
            normalizedState = .lockedClosed
        case .sessionLost(let endpoint, let reason):
            normalizedState = .sessionLost(endpoint: endpoint, reason: reason)
        }
        let next: UInt64 = normalizedState.activeGeneration == 1 ? 2 : 1
        let activeCF = normalizeGen(machine.activeCloudflareGeneration)
        let nextCF: UInt64 = activeCF == 1 ? 2 : 1
        return ColabTunnelMachine(
            state: normalizedState,
            nextGeneration: next,
            activeCloudflareGeneration: activeCF,
            nextCloudflareGeneration: nextCF,
            pendingCloudflareEnable: machine.pendingCloudflareEnable
        )
    }

    private static func normalizeDrive(_ machine: ColabDriveConsentMachine) -> ColabDriveConsentMachine {
        // Compress remainingSeconds to {0, 1, 2} for exhaustive BFS while preserving full 120->0 countdown semantics.
        func bucket(_ sec: Int) -> Int {
            if sec <= 0 { return 0 }
            if sec == 1 { return 1 }
            return 2
        }
        let normalizedState: ColabDriveConsentMachine.State
        switch machine.state {
        case .idle:
            normalizedState = .idle
        case .waitingForAuthLink(let gen, let sec):
            normalizedState = .waitingForAuthLink(generation: normalizeGen(gen), remainingSeconds: bucket(sec))
        case .awaitingUserConsent(let gen, let sec):
            normalizedState = .awaitingUserConsent(generation: normalizeGen(gen), remainingSeconds: bucket(sec))
        case .linkExpired(let gen, let sec):
            normalizedState = .linkExpired(generation: normalizeGen(gen), remainingSeconds: bucket(sec))
        case .verifyingMount(let gen, let sec):
            normalizedState = .verifyingMount(generation: normalizeGen(gen), remainingSeconds: bucket(sec))
        case .mounted:
            normalizedState = .mounted
        case .skipped:
            normalizedState = .skipped
        case .timedOut:
            normalizedState = .timedOut
        case .cancelled:
            normalizedState = .cancelled
        }
        let next: UInt64 = normalizedState.activeGeneration == 1 ? 2 : 1
        return ColabDriveConsentMachine(state: normalizedState, nextGeneration: next)
    }

    private static func normalizeOrphan(_ machine: OrphanInstancesBannerMachine) -> OrphanInstancesBannerMachine {
        var rows: [String: OrphanRowPhase] = [:]
        for (ep, phase) in machine.rowPhases {
            if case .confirmingStop(let gen) = phase {
                rows[ep] = .confirmingStop(generation: normalizeGen(gen))
            } else {
                rows[ep] = phase
            }
        }
        let bulk: OrphanBulkStopState
        if case .confirming(let gen, let targets) = machine.bulkStop {
            bulk = .confirming(generation: normalizeGen(gen), targetEndpoints: targets)
        } else {
            bulk = .idle
        }
        var stopGens: [String: UInt64] = [:]
        for (ep, g) in machine.stopGenerations {
            stopGens[ep] = normalizeGen(g)
        }
        var usedGens = Set<UInt64>()
        for phase in rows.values {
            if case .confirmingStop(let g) = phase { usedGens.insert(g) }
        }
        if case .confirming(let g, _) = bulk { usedGens.insert(g) }
        for g in stopGens.values { usedGens.insert(g) }
        let normAttach = normalizeGen(machine.attachGeneration)
        let normSettled = normalizeGen(machine.settledGeneration)
        if normAttach > 0 { usedGens.insert(normAttach) }
        if normSettled > 0 { usedGens.insert(normSettled) }

        let canonicalNextGen: UInt64
        if !usedGens.contains(1) {
            canonicalNextGen = 1
        } else if !usedGens.contains(2) {
            canonicalNextGen = 2
        } else {
            canonicalNextGen = normalizeNextGen(machine.nextGeneration)
        }

        return OrphanInstancesBannerMachine(
            bannerPhase: machine.bannerPhase,
            endpoints: machine.endpoints,
            rowPhases: rows,
            bulkStop: bulk,
            nextGeneration: canonicalNextGen,
            stopGenerations: stopGens,
            attachGeneration: normAttach,
            settledGeneration: normSettled
        )
    }

    // MARK: - 1. ColabPipelineMachine Exhaustive BFS (14 States)

    @Test("BFS 1: ColabPipelineMachine reaches all 14 states, proves anti-double-open, cancel-reattach safety, ready-hitstop preemption, no-orphan-billing, stale-runID immunity, deadlock freedom & reverse-BFS liveness")
    func verifyColabPipelineMachineExhaustiveBFS() {
        let ep = "m-s-ep1"
        let runIDs: [UInt64] = [1, 2]
        var events: [ColabPipelineMachine.Event] = [
            .startNewRun,
            .startReattach(endpoint: ep, origin: .externalTakeover),
            .startReattach(endpoint: ep, origin: .appRestartRecovery),
            .requestWindDown(reason: .manualStop, saveToDrive: true),
            .requestWindDown(reason: .balanceFloorReached, saveToDrive: false),
            .requestCancel,
            .receiptDismissed,
            .resetToIdle
        ]
        for rid in runIDs {
            events += [
                .preflightPassed(runID: rid),
                .preflightFailed(runID: rid),
                .allocationInsufficientVRAM(runID: rid, rejectedEndpoint: ep),
                .allocationSucceeded(runID: rid, endpoint: ep, requiresDriveMount: true, deferDriveMountAfterBootstrap: false),
                .allocationSucceeded(runID: rid, endpoint: ep, requiresDriveMount: true, deferDriveMountAfterBootstrap: true),
                .allocationSucceeded(runID: rid, endpoint: ep, requiresDriveMount: false, deferDriveMountAfterBootstrap: false),
                .allocationFailed(runID: rid),
                .driveMountVerified(runID: rid),
                .driveMountSkipped(runID: rid),
                .driveMountTimedOut(runID: rid),
                .bootstrapSucceeded(runID: rid),
                .bootstrapFailed(runID: rid),
                .exposeSucceeded(runID: rid),
                .exposeFailed(runID: rid),
                .reattachSucceeded(runID: rid),
                .reattachFailed(runID: rid, isNotFound404: false),
                .reattachFailed(runID: rid, isNotFound404: true),
                .readyConfirmationElapsed(runID: rid),
                .tunnelDropped(runID: rid, manual: false),
                .tunnelRecovered(runID: rid),
                .tunnelReconnectFailed(runID: rid, isNotFound404: false, costCU: 1.5),
                .tunnelReconnectFailed(runID: rid, isNotFound404: true, costCU: 1.5),
                .proxyGuardBlockedAssign(runID: rid, costCU: 1.0),
                .remoteSessionLost404(runID: rid, costCU: 1.0),
                .windDownVerified(runID: rid, durationSeconds: 60, costCU: 1.0),
                .windDownUnverified(runID: rid),
                .cancelVerified(runID: rid, failureAfterCleanup: nil),
                .cancelUnverified(runID: rid)
            ]
        }

        let initial = Self.normalizePipeline(ColabPipelineMachine())
        var stateToID: [ColabPipelineMachine: Int] = [initial: 0]
        var queue: [ColabPipelineMachine] = [initial]
        var reverseAdj: [[Int]] = [[]]

        var reachedTags = Set<String>()
        var edges = 0
        var violations = 0
        var deadlocks = 0

        // Witness counters (anti-vacuous-truth guards)
        var staleCallbacksDropped = 0
        var staleAllocationCleanedUpWitnesses = 0
        var cancelInFlightAllocWitnesses = 0
        var cancelReattachWitnesses = 0
        var cancelBilledWitnesses = 0
        var readyHitstopPreemptedWitnesses = 0
        var reconnectExhaustedWitnesses = 0
        var doubleOpenRejectedWitnesses = 0
        var preStopTunnelLockWitnesses = 0
        var reattachFromTerminalWitnesses = 0
        var reattachBannerReleaseWitnesses = 0
        var exposingLossWitnesses = 0
        var cancelUnverifiedKindsWitnessed = Set<String>()
        var thirdVRAMVerifiedStopWitnesses = 0
        var sameRunIDLateAllocWitnesses = 0
        var driveTimeoutCleanupWitnesses = 0
        var comfyDriveFirstWitnesses = 0
        var deferredDriveBootstrapWitnesses = 0
        var deferredDriveMountEnterWitnesses = 0
        var deferredDriveMountExitWitnesses = 0

        func stateTag(_ s: ColabPipelineMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .preflight: return "preflight"
            case .allocating: return "allocating"
            case .mountingDrive: return "mountingDrive"
            case .bootstrapping: return "bootstrapping"
            case .exposing: return "exposing"
            case .ready: return "ready"
            case .recoveringTunnel: return "recoveringTunnel"
            case .reattaching: return "reattaching"
            case .windingDown: return "windingDown"
            case .canceling: return "canceling"
            case .receipt: return "receipt"
            case .sessionLost: return "sessionLost"
            case .failed: return "failed"
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            reachedTags.insert(stateTag(current.state))

            var hasProgress = false

            // Side-probe invariant: ANY non-`.allocating` state receiving a SAME-runID late `.allocationSucceeded`
            // for a distinct endpoint `"m-s-ep2"` MUST immediately emit `.releaseRejectedEndpoint` without mutating state.
            if case .allocating = current.state {
                // active allocating is the sole legal consumer
            } else if current.activeRunID > 0 {
                var probe = current
                let probeEffects = probe.transition(
                    .allocationSucceeded(runID: current.activeRunID, endpoint: "m-s-ep2", requiresDriveMount: false)
                )
                sameRunIDLateAllocWitnesses += 1
                if probe.state != current.state || probeEffects != [.releaseRejectedEndpoint(endpoint: "m-s-ep2")] {
                    violations += 1
                }
            }

            // `.canceling` MUST NOT be flagged as `isStarting` (prevents double-Esc killing stop verification).
            if case .canceling = current.state {
                if current.isStarting || !current.isCanceling {
                    violations += 1
                }
            } else if current.isCanceling {
                violations += 1
            }

            for event in events {
                edges += 1
                var nextMachine = current
                let effects = nextMachine.transition(event)
                let normalizedNext = Self.normalizePipeline(nextMachine)

                if normalizedNext.state != current.state {
                    hasProgress = true
                }

                // Invariant 1: Anti-double-open
                if case .startNewRun = event, current.isBusy {
                    doubleOpenRejectedWitnesses += 1
                    if nextMachine.state != current.state || !effects.isEmpty {
                        violations += 1
                    }
                }
                if effects.contains(where: { if case .allocateSession = $0 { return true }; return false }) {
                    if case .preflight = current.state, case .allocating = nextMachine.state {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Invariant 1b: Deadlock A fix — `.startReattach` succeeds from `.sessionLost` and `.failed`
                if case .startReattach = event {
                    if case .sessionLost = current.state {
                        reattachFromTerminalWitnesses += 1
                        if case .reattaching = nextMachine.state { } else { violations += 1 }
                    } else if case .failed = current.state {
                        reattachFromTerminalWitnesses += 1
                        if case .reattaching = nextMachine.state { } else { violations += 1 }
                    }
                }

                // Invariant 1c: Deadlock B fix — `.reattaching(.externalTakeover)` encountering 404 or proxyGuard
                // MUST emit an explicit effect releasing/removing the orphan banner `.attaching` row.
                if case .reattaching(let activeID, let activeEP, .externalTakeover) = current.state {
                    switch event {
                    case .reattachFailed(let rid, true) where rid == activeID,
                         .remoteSessionLost404(let rid, _) where rid == activeID:
                        reattachBannerReleaseWitnesses += 1
                        if !effects.contains(.markExternalSessionTakenOver(endpoint: activeEP)) {
                            violations += 1
                        }
                    case .proxyGuardBlockedAssign(let rid, _) where rid == activeID:
                        reattachBannerReleaseWitnesses += 1
                        if !effects.contains(.restoreExternalSessionAfterDetach(endpoint: activeEP, origin: .externalTakeover, costCU: 0.0)) {
                            violations += 1
                        }
                    default:
                        break
                    }
                }

                // Invariant 1d: `.exposing` handles `.proxyGuardBlockedAssign` & `.tunnelReconnectFailed`
                if case .exposing(let activeID, let activeEP) = current.state {
                    switch event {
                    case .proxyGuardBlockedAssign(let rid, _) where rid == activeID:
                        exposingLossWitnesses += 1
                        if case .sessionLost(_, .proxyGuardBlockedAssign, _) = nextMachine.state,
                           effects.contains(.lockTunnelClosed(endpoint: activeEP)),
                           effects.contains(.restoreExternalSessionAfterDetach(endpoint: activeEP, origin: .appRestartRecovery, costCU: 0.0)) {
                            // valid
                        } else {
                            violations += 1
                        }
                    case .tunnelReconnectFailed(let rid, let is404, let cost) where rid == activeID:
                        exposingLossWitnesses += 1
                        if is404 {
                            if case .sessionLost(_, .remoteNotFound404, let recorded) = nextMachine.state, recorded == cost {
                                // valid
                            } else {
                                violations += 1
                            }
                        } else {
                            if case .sessionLost(_, .tunnelReconnectExhausted, let recorded) = nextMachine.state,
                               recorded == cost,
                               effects.contains(.restoreExternalSessionAfterDetach(endpoint: activeEP, origin: .appRestartRecovery, costCU: 0.0)) {
                                // valid
                            } else {
                                violations += 1
                            }
                        }
                    default:
                        break
                    }
                }

                // Invariant 1e: 3rd VRAM allocation exhaustion routes through `.canceling(.newRunBilled)` verified stop
                if case .allocating(let activeID, ColabPipelineMachine.maxAllocationAttempts) = current.state,
                   case .allocationInsufficientVRAM(let rid, let rejectedEP) = event,
                   rid == activeID {
                    thirdVRAMVerifiedStopWitnesses += 1
                    if case .canceling(_, .newRunBilled(let ep, .allocationExhausted)) = nextMachine.state,
                       ep == rejectedEP,
                       effects.contains(.lockTunnelClosed(endpoint: rejectedEP)) {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Invariant 1f: `.driveMountTimedOut` uses `.errorCleanup` + `.driveMountTimedOut` (NOT `.manualStop`)
                if case .mountingDrive(let activeID, _, _) = current.state,
                   case .driveMountTimedOut(let rid) = event,
                   rid == activeID {
                    driveTimeoutCleanupWitnesses += 1
                    let hasErrorCleanup = effects.contains {
                        if case .stopAndVerifySession(_, _, false, .errorCleanup) = $0 { return true }
                        return false
                    }
                    if case .canceling(_, .newRunBilled(_, .driveMountTimedOut)) = nextMachine.state, hasErrorCleanup {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Invariant 1h: Dual Drive-mount ordering (ComfyUI Drive-first vs LLM/Notebook deferred Drive after bootstrap)
                if case .allocating(let activeID, _) = current.state,
                   case .allocationSucceeded(let rid, let allocEP, true, let deferDrive) = event,
                   rid == activeID, !allocEP.isEmpty {
                    if deferDrive {
                        deferredDriveBootstrapWitnesses += 1
                        if nextMachine.state != .bootstrapping(runID: activeID, endpoint: allocEP, pendingDriveMount: true)
                            || effects != [.startBootstrapWorkload(runID: activeID, endpoint: allocEP)]
                        {
                            violations += 1
                        }
                    } else {
                        comfyDriveFirstWitnesses += 1
                        if nextMachine.state != .mountingDrive(runID: activeID, endpoint: allocEP, afterBootstrap: false)
                            || effects != [.startDriveMount(runID: activeID, endpoint: allocEP)]
                        {
                            violations += 1
                        }
                    }
                }
                if case .bootstrapping(let activeID, let activeEP, true) = current.state,
                   case .bootstrapSucceeded(let rid) = event, rid == activeID {
                    deferredDriveMountEnterWitnesses += 1
                    if nextMachine.state != .mountingDrive(runID: activeID, endpoint: activeEP, afterBootstrap: true)
                        || effects != [.startDriveMount(runID: activeID, endpoint: activeEP)]
                    {
                        violations += 1
                    }
                }
                if case .mountingDrive(let activeID, let activeEP, true) = current.state,
                   (event == .driveMountVerified(runID: activeID) || event == .driveMountSkipped(runID: activeID)) {
                    deferredDriveMountExitWitnesses += 1
                    if nextMachine.state != .exposing(runID: activeID, endpoint: activeEP)
                        || effects != [.openTunnel(runID: activeID, endpoint: activeEP)]
                    {
                        violations += 1
                    }
                }
                if case .mountingDrive(let activeID, let activeEP, false) = current.state,
                   (event == .driveMountVerified(runID: activeID) || event == .driveMountSkipped(runID: activeID)) {
                    if nextMachine.state != .bootstrapping(runID: activeID, endpoint: activeEP, pendingDriveMount: false)
                        || effects != [.startBootstrapWorkload(runID: activeID, endpoint: activeEP)]
                    {
                        violations += 1
                    }
                }

                // Invariant 1g: `.cancelUnverified` MUST exit `.canceling` across ALL 4 `ColabCancelKind` branches
                if case .canceling(let activeID, let kind) = current.state,
                   case .cancelUnverified(let rid) = event,
                   rid == activeID {
                    switch kind {
                    case .newRunPreBilling:
                        cancelUnverifiedKindsWitnessed.insert("preBilling")
                        if nextMachine.state != .idle { violations += 1 }
                    case .inFlightAllocation:
                        cancelUnverifiedKindsWitnessed.insert("inFlightAlloc")
                        if case .failed(.stopUnverified) = nextMachine.state { } else { violations += 1 }
                    case .newRunBilled(let ep, _):
                        cancelUnverifiedKindsWitnessed.insert("billed")
                        if nextMachine.state != .failed(reason: .stopUnverified(endpoint: ep)) { violations += 1 }
                    case .reattachDetachment(let ep, let origin):
                        cancelUnverifiedKindsWitnessed.insert("reattach")
                        if nextMachine.state != .idle
                            || !effects.contains(.restoreExternalSessionAfterDetach(endpoint: ep, origin: origin, costCU: 0.0)) {
                            violations += 1
                        }
                    }
                }

                // Invariant 2: Cancel-reattach NEVER unassigns remote VM & restores external list with cost == 0
                if case .reattaching = current.state, event == .requestCancel {
                    cancelReattachWitnesses += 1
                    let emitsStop = effects.contains {
                        if case .stopAndVerifySession = $0 { return true }
                        return false
                    }
                    let emitsDetach = effects.contains {
                        if case .detachReattachWithoutUnassign = $0 { return true }
                        return false
                    }
                    if emitsStop || !emitsDetach {
                        violations += 1
                    }
                }
                if case .canceling(_, .reattachDetachment) = current.state,
                   case .cancelVerified(let rid, _) = event, rid == current.activeRunID {
                    let restoredZeroCost = effects.contains {
                        if case .restoreExternalSessionAfterDetach(_, _, let costCU) = $0 {
                            return costCU == 0.0
                        }
                        return false
                    }
                    if !restoredZeroCost || nextMachine.state != .idle {
                        violations += 1
                    }
                }

                // Invariant 3: Pre-stop tunnel lock ALWAYS precedes stopAndVerifySession
                if let stopIndex = effects.firstIndex(where: {
                    if case .stopAndVerifySession = $0 { return true }
                    return false
                }) {
                    preStopTunnelLockWitnesses += 1
                    guard let lockIndex = effects.firstIndex(where: {
                        if case .lockTunnelClosed = $0 { return true }
                        return false
                    }), lockIndex < stopIndex else {
                        violations += 1
                        continue
                    }
                }
                if case .mountingDrive = current.state, event == .requestCancel {
                    cancelBilledWitnesses += 1
                }

                // Invariant 4: Ready hitstop preemption on tunnelDropped (#16 Red Line 5)
                if case .ready(let activeID, _, true) = current.state,
                   case .tunnelDropped(let rid, _) = event, rid == activeID {
                    readyHitstopPreemptedWitnesses += 1
                    if nextMachine.isReadyConfirmationActive
                        || !effects.contains(.clearReadyConfirmation)
                    {
                        violations += 1
                    }
                }
                if case .recoveringTunnel(_, _, let attempt) = nextMachine.state {
                    if nextMachine.isReadyConfirmationActive || attempt < 1 || attempt > 5 {
                        violations += 1
                    }
                }
                if case .recoveringTunnel(let activeID, let activeEP, 5) = current.state,
                   case .tunnelReconnectFailed(let rid, false, let cost) = event, rid == activeID {
                    reconnectExhaustedWitnesses += 1
                    if case .sessionLost(_, .tunnelReconnectExhausted, let recorded) = nextMachine.state,
                       recorded == cost,
                       effects.contains(.restoreExternalSessionAfterDetach(endpoint: activeEP, origin: .appRestartRecovery, costCU: 0.0)) {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Invariant 2b: Canceling during `.allocating` enters `.inFlightAllocation` and emits `.abortAllocationAndReconcile`
                if case .allocating = current.state, event == .requestCancel {
                    cancelInFlightAllocWitnesses += 1
                    if case .canceling(_, .inFlightAllocation) = nextMachine.state,
                       effects.contains(where: { if case .abortAllocationAndReconcile = $0 { return true }; return false }) {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Invariant 5: Stale runID isolation (with anti-orphan late-allocation release!)
                if current.activeRunID > 0 {
                    let staleID: UInt64 = current.activeRunID == 1 ? 2 : 1
                    if case .allocationSucceeded(let r, let allocEP, _, _) = event, r == staleID {
                        if allocEP != current.activeEndpoint {
                            staleAllocationCleanedUpWitnesses += 1
                            if nextMachine.state != current.state || effects != [.releaseRejectedEndpoint(endpoint: allocEP)] {
                                violations += 1
                            }
                        } else {
                            staleCallbacksDropped += 1
                            if nextMachine.state != current.state || !effects.isEmpty {
                                violations += 1
                            }
                        }
                    } else {
                        let isStaleCallback: Bool = {
                            switch event {
                            case .preflightPassed(let r), .preflightFailed(let r),
                                 .allocationInsufficientVRAM(let r, _),
                                 .allocationFailed(let r), .driveMountVerified(let r),
                                 .driveMountSkipped(let r), .driveMountTimedOut(let r),
                                 .bootstrapSucceeded(let r), .bootstrapFailed(let r),
                                 .exposeSucceeded(let r), .exposeFailed(let r),
                                 .reattachSucceeded(let r), .reattachFailed(let r, _),
                                 .readyConfirmationElapsed(let r), .tunnelDropped(let r, _),
                                 .tunnelRecovered(let r), .tunnelReconnectFailed(let r, _, _),
                                 .proxyGuardBlockedAssign(let r, _), .remoteSessionLost404(let r, _),
                                 .windDownVerified(let r, _, _), .windDownUnverified(let r),
                                 .cancelVerified(let r, _), .cancelUnverified(let r):
                                return r == staleID
                            default:
                                return false
                            }
                        }()
                        if isStaleCallback {
                            staleCallbacksDropped += 1
                            if nextMachine.state != current.state || !effects.isEmpty {
                                violations += 1
                            }
                        }
                    }
                } else if case .allocationSucceeded(_, let allocEP, _, _) = event, !allocEP.isEmpty {
                    // Late allocation arriving after returning to `.idle` / `.receipt` / `.failed` / `.sessionLost`
                    staleAllocationCleanedUpWitnesses += 1
                    if nextMachine.state != current.state || effects != [.releaseRejectedEndpoint(endpoint: allocEP)] {
                        violations += 1
                    }
                }

                // Invariant 6: Zero orphan billing (cannot jump directly from billed state to idle/receipt/failed without cancel/windDown/sessionLost/reattach-fail)
                if current.isBilling {
                    switch nextMachine.state {
                    case .receipt:
                        if case .windingDown = current.state { } else { violations += 1 }
                    case .failed:
                        if case .windingDown = current.state { }
                        else if case .canceling(_, .newRunBilled) = current.state { }
                        else { violations += 1 }
                    case .idle:
                        if case .canceling(_, .newRunBilled) = current.state { }
                        else if case .reattaching = current.state { }
                        else { violations += 1 }
                    default:
                        break
                    }
                }

                let nextID: Int
                if let existing = stateToID[normalizedNext] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[normalizedNext] = nextID
                    queue.append(normalizedNext)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }

            if !hasProgress {
                deadlocks += 1
            }
        }

        // Reverse BFS liveness: EVERY reachable state can return to `.idle` in bounded steps!
        var canReachIdle = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.state == .idle {
            canReachIdle.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachIdle.contains(pred) {
                canReachIdle.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachIdle.count == queue.count, "Every reachable ColabPipelineMachine state must have a bounded path back to .idle")
        #expect(reachedTags.count == 14, "All 14 explicit states must be reachable (found \(reachedTags.count))")
        #expect(queue.count >= 30)
        #expect(edges >= 1500)
        #expect(staleCallbacksDropped > 0)
        #expect(staleAllocationCleanedUpWitnesses > 0)
        #expect(cancelInFlightAllocWitnesses > 0)
        #expect(cancelReattachWitnesses > 0)
        #expect(cancelBilledWitnesses > 0)
        #expect(readyHitstopPreemptedWitnesses > 0)
        #expect(reconnectExhaustedWitnesses > 0)
        #expect(doubleOpenRejectedWitnesses > 0)
        #expect(preStopTunnelLockWitnesses > 0)
        #expect(reattachFromTerminalWitnesses > 0)
        #expect(reattachBannerReleaseWitnesses > 0)
        #expect(exposingLossWitnesses > 0)
        #expect(cancelUnverifiedKindsWitnessed.count == 4, "All 4 cancel kinds must exit .canceling on .cancelUnverified")
        #expect(thirdVRAMVerifiedStopWitnesses > 0)
        #expect(sameRunIDLateAllocWitnesses > 0)
        #expect(driveTimeoutCleanupWitnesses > 0)
        #expect(comfyDriveFirstWitnesses > 0)
        #expect(deferredDriveBootstrapWitnesses > 0)
        #expect(deferredDriveMountEnterWitnesses > 0)
        #expect(deferredDriveMountExitWitnesses > 0)
    }

    // MARK: - 2. ColabTunnelMachine Exhaustive BFS

    @Test("BFS 2: ColabTunnelMachine proves 5-attempt cap, HTTP 404 & proxy-guard fail-fast, lockedClosed immunity, independent cfGeneration, pendingCloudflareEnable preservation, active CF failure handling, and reverse-BFS liveness")
    func verifyColabTunnelMachineExhaustiveBFS() {
        let ep = "m-s-ep1"
        let gens: [UInt64] = [1, 2]
        var events: [ColabTunnelMachine.Event] = [
            .open(endpoint: ep, enableCloudflare: false),
            .open(endpoint: ep, enableCloudflare: true),
            .requestManualReconnect,
            .requestCloudflareEnable,
            .cloudflareExpired,
            .closeCloudflare,
            .lockForShutdown,
            .resetForNewSession
        ]
        for gen in gens {
            events += [
                .connectionEstablished(generation: gen),
                .connectionDropped(generation: gen),
                .reconnectAttemptFailed(generation: gen, isHTTP404: false),
                .reconnectAttemptFailed(generation: gen, isHTTP404: true),
                .proxyGuardBlockedAssign(generation: gen),
                .remoteNotFound404(generation: gen),
                .cloudflareReady(generation: gen),
                .cloudflareFailed(generation: gen)
            ]
        }

        let initial = Self.normalizeTunnel(ColabTunnelMachine())
        var stateToID: [ColabTunnelMachine: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var reachedTags = Set<String>()
        var violations = 0
        var deadlocks = 0
        var lockedClosedEventsBlocked = 0
        var cfExpiredPreservedSSH = 0
        var exhaustedAttemptsWitnesses = 0
        var http404Witnesses = 0
        var cfSurvivesSSHReconnectWitnesses = 0
        var pendingCFEnablePreservedWitnesses = 0
        var activeCFFailedWitnesses = 0
        var reconnectingCFFailedWitnesses = 0

        func tag(_ s: ColabTunnelMachine.State) -> String {
            switch s {
            case .disconnected: return "disconnected"
            case .connecting: return "connecting"
            case .connected: return "connected"
            case .reconnecting: return "reconnecting"
            case .lockedClosed: return "lockedClosed"
            case .sessionLost: return "sessionLost"
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            reachedTags.insert(tag(current.state))
            var hasProgress = false

            for event in events {
                var next = current
                let effects = next.transition(event)
                let norm = Self.normalizeTunnel(next)
                if norm.state != current.state { hasProgress = true }

                // Invariant 1: lockedClosed ignores EVERYTHING except resetForNewSession
                if current.isLockedClosed && event != .resetForNewSession && event != .lockForShutdown {
                    lockedClosedEventsBlocked += 1
                    if next.state != .lockedClosed || !effects.isEmpty {
                        violations += 1
                    }
                }

                // Invariant 2: Reconnect attempts strictly bounded to 1...5
                if let attempt = next.state.reconnectAttempt, attempt < 1 || attempt > 5 {
                    violations += 1
                }
                if case .reconnecting(let activeGen, _, 5, _) = current.state,
                   case .reconnectAttemptFailed(let g, false) = event, g == activeGen {
                    exhaustedAttemptsWitnesses += 1
                    if case .sessionLost(_, .reconnectAttemptsExhausted) = next.state { } else { violations += 1 }
                }

                // Invariant 3: HTTP 404 immediately enters sessionLost(.http404NotFound)
                if case .reconnecting(let activeGen, _, _, _) = current.state,
                   case .reconnectAttemptFailed(let g, true) = event, g == activeGen {
                    http404Witnesses += 1
                    if case .sessionLost(_, .http404NotFound) = next.state { } else { violations += 1 }
                }

                // Invariant 4: Cloudflare expiry NEVER kills local SSH tunnel
                if case .connected(_, _, let cf) = current.state,
                   (cf == .active || cf == .starting),
                   event == .cloudflareExpired {
                    cfExpiredPreservedSSH += 1
                    if !next.isConnected
                        || next.state.cloudflarePhase != .expired
                        || effects != [.closeCloudflareTunnel]
                    {
                        violations += 1
                    }
                }

                // Invariant 5: Independent cfGeneration lets Cloudflare finish `.starting -> .active` during SSH reconnect
                if case .reconnecting(_, _, _, .starting) = current.state,
                   case .cloudflareReady(let g) = event,
                   g == current.activeCloudflareGeneration,
                   current.activeCloudflareGeneration != 0 {
                    cfSurvivesSSHReconnectWitnesses += 1
                    if next.state.cloudflarePhase != .active {
                        violations += 1
                    }
                }

                // Invariant 6: Initial `.connecting(..., enableCloudflare: true)` preserves pending CF across reconnect
                if case .reconnecting(let activeGen, _, _, .disabled) = current.state,
                   current.pendingCloudflareEnable,
                   case .connectionEstablished(let g) = event, g == activeGen {
                    pendingCFEnablePreservedWitnesses += 1
                    let startedCF = effects.contains {
                        if case .startCloudflareTunnel = $0 { return true }
                        return false
                    }
                    if next.state.cloudflarePhase != .starting || !startedCF || next.pendingCloudflareEnable {
                        violations += 1
                    }
                }

                // Invariant 7: `.cloudflareFailed` handled in `.connected(.active)` and `.reconnecting(.starting/.active)`
                if case .connected(_, _, .active) = current.state,
                   case .cloudflareFailed(let g) = event,
                   g == current.activeCloudflareGeneration,
                   current.activeCloudflareGeneration != 0 {
                    activeCFFailedWitnesses += 1
                    if !next.isConnected || next.state.cloudflarePhase != .disabled || effects != [.closeCloudflareTunnel] {
                        violations += 1
                    }
                }
                if case .reconnecting(_, _, _, let cf) = current.state,
                   (cf == .starting || cf == .active),
                   case .cloudflareFailed(let g) = event,
                   g == current.activeCloudflareGeneration,
                   current.activeCloudflareGeneration != 0 {
                    reconnectingCFFailedWitnesses += 1
                    if !next.isReconnecting || next.state.cloudflarePhase != .disabled || effects != [.closeCloudflareTunnel] {
                        violations += 1
                    }
                }

                let nextID: Int
                if let existing = stateToID[norm] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[norm] = nextID
                    queue.append(norm)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }
            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness: EVERY reachable tunnel state has a bounded path back to `.disconnected`
        var canReachDisconnected = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.state == .disconnected {
            canReachDisconnected.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachDisconnected.contains(pred) {
                canReachDisconnected.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachDisconnected.count == queue.count, "Every reachable ColabTunnelMachine state must return to .disconnected")
        #expect(reachedTags.count == 6)
        #expect(queue.count >= 40)
        #expect(lockedClosedEventsBlocked > 0)
        #expect(cfExpiredPreservedSSH > 0)
        #expect(exhaustedAttemptsWitnesses > 0)
        #expect(http404Witnesses > 0)
        #expect(cfSurvivesSSHReconnectWitnesses > 0)
        #expect(pendingCFEnablePreservedWitnesses > 0)
        #expect(activeCFFailedWitnesses > 0)
        #expect(reconnectingCFFailedWitnesses > 0)
    }

    // MARK: - 3. ColabDriveConsentMachine Exhaustive BFS

    @Test("BFS 3: ColabDriveConsentMachine proves anti-vacuous /proc/mounts fuse.drive gate, 120s bounded timeout, generation-scoped ticks, link renewal, deadlock freedom & reverse-BFS liveness")
    func verifyColabDriveConsentMachineExhaustiveBFS() {
        let gens: [UInt64] = [1, 2]
        var events: [ColabDriveConsentMachine.Event] = [
            .startConsent,
            .userConfirmedConsent,
            .renewAuthLink,
            .tickSecond,
            .skipDrive,
            .cancel,
            .reset
        ]
        for gen in gens {
            events += [
                .authLinkReceived(generation: gen),
                .authLinkExpired(generation: gen),
                .mountVerificationCompleted(generation: gen, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: true),
                .mountVerificationCompleted(generation: gen, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: false),
                .mountVerificationCompleted(generation: gen, hasFuseDriveInProcMounts: false, hasMyDriveDirectory: false),
                .tickSecondForGeneration(generation: gen),
                .countdownExpired(generation: gen)
            ]
        }

        let initial = Self.normalizeDrive(ColabDriveConsentMachine())
        var stateToID: [ColabDriveConsentMachine: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var reachedTags = Set<String>()
        var violations = 0
        var deadlocks = 0
        var unverifiedMountRejectedWitnesses = 0
        var verifiedMountWitnesses = 0
        var timedOutWitnesses = 0
        var staleTickDroppedWitnesses = 0
        var validGenTickWitnesses = 0

        func tag(_ s: ColabDriveConsentMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .waitingForAuthLink: return "waitingForAuthLink"
            case .awaitingUserConsent: return "awaitingUserConsent"
            case .linkExpired: return "linkExpired"
            case .verifyingMount: return "verifyingMount"
            case .mounted: return "mounted"
            case .skipped: return "skipped"
            case .timedOut: return "timedOut"
            case .cancelled: return "cancelled"
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            reachedTags.insert(tag(current.state))
            var hasProgress = false

            for event in events {
                var next = current
                let effects = next.transition(event)
                let norm = Self.normalizeDrive(next)
                if norm.state != current.state { hasProgress = true }

                // Invariant 1: `.mounted` is ONLY reachable via verified `/proc/mounts` `fuse.drive` AND `MyDrive`
                if next.state == .mounted && current.state != .mounted {
                    verifiedMountWitnesses += 1
                    if case .verifyingMount(let activeGen, _) = current.state,
                       case .mountVerificationCompleted(let g, true, true) = event,
                       g == activeGen,
                       effects == [.notifyDriveMounted] {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                if case .verifyingMount(let activeGen, _) = current.state,
                   case .mountVerificationCompleted(let g, let hasFuse, let hasMyDrive) = event,
                   g == activeGen, !(hasFuse && hasMyDrive) {
                    unverifiedMountRejectedWitnesses += 1
                    if next.state == .mounted {
                        violations += 1
                    }
                }

                // Invariant 2: Timeout always emits abortDriveMountAndCancelPipeline
                if next.state == .timedOut && current.state != .timedOut {
                    timedOutWitnesses += 1
                    if effects != [.abortDriveMountAndCancelPipeline] {
                        violations += 1
                    }
                }

                // Invariant 3: Cross-generation `.tickSecondForGeneration` is strictly dropped
                if case .tickSecondForGeneration(let g) = event, current.isInFlight {
                    if g != current.activeGeneration {
                        staleTickDroppedWitnesses += 1
                        if next.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    } else {
                        validGenTickWitnesses += 1
                        if next.remainingSeconds >= current.remainingSeconds && next.state != .timedOut {
                            violations += 1
                        }
                    }
                }

                let nextID: Int
                if let existing = stateToID[norm] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[norm] = nextID
                    queue.append(norm)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }
            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness: EVERY reachable drive consent state has a bounded path back to `.idle`
        var canReachIdle = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.state == .idle {
            canReachIdle.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachIdle.contains(pred) {
                canReachIdle.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachIdle.count == queue.count, "Every reachable ColabDriveConsentMachine state must return to .idle")
        #expect(reachedTags.count == 9)
        #expect(queue.count >= 20)
        #expect(unverifiedMountRejectedWitnesses > 0)
        #expect(verifiedMountWitnesses > 0)
        #expect(timedOutWitnesses > 0)
        #expect(staleTickDroppedWitnesses > 0)
        #expect(validGenTickWitnesses > 0)
    }

    // MARK: - 4. OrphanInstancesBannerMachine Exhaustive BFS (Red Line 5)

    @Test("BFS 4: OrphanInstancesBannerMachine proves attach/stop mutual exclusion, anti-TOCTOU bulk stop snapshot, generation-guarded callbacks, scanFailed fail-closed & reverse-BFS liveness")
    func verifyOrphanInstancesBannerMachineExhaustiveBFS() {
        let ep1 = "m-s-ext-1"
        let ep2 = "m-s-ext-2"
        let gens: [UInt64] = [1, 2]
        var events: [OrphanInstancesBannerMachine.Event] = [
            .sessionsRefreshed(endpoints: [ep1, ep2]),
            .sessionsRefreshed(endpoints: [ep1]),
            .sessionsRefreshed(endpoints: []),
            .scanFailed,
            .toggleExpanded,
            .settledHoldExpired,
            .armStopAll,
            .confirmStopAll,
            .accountSignedOut
        ]
        for ep in [ep1, ep2] {
            events += [
                .armStop(endpoint: ep),
                .cancelStopConfirm(endpoint: ep),
                .confirmStop(endpoint: ep),
                .retryStop(endpoint: ep),
                .stopVerified(endpoint: ep),
                .stopUnverified(endpoint: ep),
                .removeStoppedRow(endpoint: ep),
                .requestAttach(endpoint: ep, pipelineBusy: false),
                .requestAttach(endpoint: ep, pipelineBusy: true),
                .attachSucceeded(endpoint: ep),
                .attachCancelledOrFailed(endpoint: ep),
                .surfaceDetachedSession(endpoint: ep)
            ]
            for g in gens {
                events += [
                    .confirmStopExpired(endpoint: ep, generation: g),
                    .stopVerified(endpoint: ep, generation: g),
                    .stopUnverified(endpoint: ep, generation: g),
                    .removeStoppedRow(endpoint: ep, generation: g),
                    .attachSucceeded(endpoint: ep, generation: g),
                    .attachCancelledOrFailed(endpoint: ep, generation: g)
                ]
            }
        }
        for g in gens {
            events += [
                .bulkStopExpired(generation: g),
                .settledHoldExpiredForGeneration(generation: g)
            ]
        }

        var initial = OrphanInstancesBannerMachine()
        _ = initial.transition(.sessionsRefreshed(endpoints: [ep1, ep2]))
        initial = Self.normalizeOrphan(initial)

        var stateToID: [OrphanInstancesBannerMachine: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var violations = 0
        var deadlocks = 0

        var blockedStopsWhileAttaching = 0
        var confirmSupersededByAttachWitnesses = 0
        var blockedVerifyingToAttachJumps = 0
        var bulkClearedOnAttach = 0
        var bulkClearedOnRefreshWitnesses = 0
        var staleGenEventDroppedWitnesses = 0
        var scanFailedWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            var hasProgress = false

            for event in events {
                var next = current
                let effects = next.transition(event)
                let norm = Self.normalizeOrphan(next)
                if norm != current { hasProgress = true }

                // Invariant 1: Whenever ANY row is `.attaching`, bulkStop is `.idle` and NO row is `.confirmingStop`
                if next.isAnyRowAttaching {
                    if next.bulkStop.isConfirming {
                        violations += 1
                    }
                    if next.rowPhases.values.contains(where: { $0.isConfirmingStop }) {
                        violations += 1
                    }
                    if next.rowPhases.values.filter({ $0.isAttaching }).count > 1 {
                        violations += 1
                    }
                }

                // Invariant 1b: Anti-TOCTOU — changing endpoints in `.sessionsRefreshed` MUST clear armed `bulkStop`
                if case .sessionsRefreshed(let incoming) = event,
                   current.bulkStop.isConfirming,
                   incoming != current.endpoints {
                    bulkClearedOnRefreshWitnesses += 1
                    if next.bulkStop != .idle {
                        violations += 1
                    }
                }

                // Invariant 1c: Stale generation-guarded callbacks MUST be dropped cleanly
                switch event {
                case .stopVerified(let ep, let g?),
                     .stopUnverified(let ep, let g?):
                    if current.rowPhase(for: ep) == .verifyingStop,
                       let activeG = current.activeStopGeneration(for: ep),
                       g != activeG {
                        staleGenEventDroppedWitnesses += 1
                        if next != current || !effects.isEmpty { violations += 1 }
                    }
                case .settledHoldExpiredForGeneration(let g):
                    if current.bannerPhase == .settled,
                       current.settledGeneration != 0,
                       g != current.settledGeneration {
                        staleGenEventDroppedWitnesses += 1
                        if next != current || !effects.isEmpty { violations += 1 }
                    }
                default:
                    break
                }

                // Invariant 2: While attaching, ALL stop / confirmStop / armStopAll / confirmStopAll are locked out
                if current.isAnyRowAttaching {
                    switch event {
                    case .armStop, .confirmStop, .retryStop, .armStopAll, .confirmStopAll:
                        blockedStopsWhileAttaching += 1
                        if next != current || !effects.isEmpty {
                            violations += 1
                        }
                    default:
                        break
                    }
                }

                // Invariant 3a: Clicking Attach on `.confirmingStop` legally cancels its 3s timer (reset->idle->attaching)
                if case .requestAttach(let target, false) = event,
                   !current.isAnyRowAttaching,
                   current.rowPhase(for: target)?.isConfirmingStop == true {
                    confirmSupersededByAttachWitnesses += 1
                    if next.rowPhase(for: target) != .attaching
                        || !effects.contains(.cancelRowConfirmExpiry(endpoint: target))
                        || !effects.contains(.startPipelineExternalTakeover(endpoint: target))
                        || next.bulkStop != .idle
                    {
                        violations += 1
                    }
                }

                // Invariant 3b: `.verifyingStop` / `.stopped` / `.unverifiedStop` NEVER allow attach
                if case .requestAttach(let target, false) = event,
                   let ph = current.rowPhase(for: target),
                   ph == .verifyingStop || ph == .stopped || ph == .unverifiedStop {
                    blockedVerifyingToAttachJumps += 1
                    if next.rowPhase(for: target) == .attaching || !effects.isEmpty {
                        violations += 1
                    }
                }

                // Invariant 4: Attaching an idle or confirming row clears armed bulkStop
                if case .requestAttach(let target, false) = event,
                   !current.isAnyRowAttaching,
                   (current.rowPhase(for: target) == .idle || current.rowPhase(for: target)?.isConfirmingStop == true),
                   current.bulkStop.isConfirming {
                    bulkClearedOnAttach += 1
                    if next.bulkStop != .idle || next.rowPhase(for: target) != .attaching {
                        violations += 1
                    }
                }

                // Invariant 5: scanFailed NEVER collapses to `.hidden`
                if event == .scanFailed {
                    scanFailedWitnesses += 1
                    if next.bannerPhase != .scanFailed {
                        violations += 1
                    }
                }

                let nextID: Int
                if let existing = stateToID[norm] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[norm] = nextID
                    queue.append(norm)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }
            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness: EVERY reachable orphan banner state has a bounded path back to `.hidden`
        var canReachHidden = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.bannerPhase == .hidden {
            canReachHidden.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachHidden.contains(pred) {
                canReachHidden.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachHidden.count == queue.count, "Every reachable OrphanInstancesBannerMachine state must reach .hidden")
        #expect(queue.count >= 40)
        #expect(blockedStopsWhileAttaching > 0)
        #expect(confirmSupersededByAttachWitnesses > 0)
        #expect(blockedVerifyingToAttachJumps > 0)
        #expect(bulkClearedOnAttach > 0)
        #expect(bulkClearedOnRefreshWitnesses > 0)
        #expect(staleGenEventDroppedWitnesses > 0)
        #expect(scanFailedWitnesses > 0)
    }

    // MARK: - 5. Joint Coupled BFS (CombinedColabSpec: Pipeline + Tunnel + Drive + OrphanBanner)

    private struct CoupledColabState: Hashable {
        var pipeline: ColabPipelineMachine
        var tunnel: ColabTunnelMachine
        var drive: ColabDriveConsentMachine
        var orphan: OrphanInstancesBannerMachine
    }

    private enum CoupledColabEvent: CaseIterable {
        case startNewRun
        case preflightPass
        case preflightFail
        case allocRetryVRAM
        case allocFail
        case allocSuccessWithDrive
        case allocSuccessDeferredDrive
        case allocSuccessNoDrive
        case driveReceiveLink
        case driveConfirm
        case driveVerifyPass
        case driveVerifyFail
        case driveSkip
        case driveTimeout
        case bootstrapPass
        case bootstrapFail
        case exposePass
        case exposeFail
        case exposeProxyGuardBlocked
        case readyConfirmElapsed
        case ready404
        case readyProxyGuardBlocked
        case tunnelDrop
        case tunnelRecover
        case tunnelReconnectFailTransient
        case tunnelReconnectFail404
        case requestWindDown
        case windDownVerified
        case windDownUnverified
        case receiptDismissed
        case requestTakeoverRow1
        case startAppRestartRecovery
        case takeoverSucceeded
        case reattachFail404
        case reattachFailTransient
        case reattachProxyGuardBlocked
        case cancelActive
        case cancelVerified
        case cancelUnverified
        case resetFromTerminal
        case orphanArmStopRow2
        case orphanArmBulkStop
        case orphanScanFailed
    }

    @Test("BFS 5: CombinedColabSpec joint product BFS proves Deadlock A/B impossibility, failure/404/proxyGuard/cancelUnverified safety, tunnel-lock, cancel-reattach restoration, and reverse-BFS liveness")
    func verifyCombinedColabSpecJointBFS() {
        let ep1 = "m-s-ext-1"
        let ep2 = "m-s-ext-2"
        let epManaged = "m-s-managed"
        let epRestart = "m-s-prev-restart"

        var initOrphan = OrphanInstancesBannerMachine()
        _ = initOrphan.transition(.sessionsRefreshed(endpoints: [ep1, ep2]))
        let initial = CoupledColabState(
            pipeline: Self.normalizePipeline(ColabPipelineMachine()),
            tunnel: Self.normalizeTunnel(ColabTunnelMachine()),
            drive: Self.normalizeDrive(ColabDriveConsentMachine()),
            orphan: Self.normalizeOrphan(initOrphan)
        )

        var stateToID: [CoupledColabState: Int] = [initial: 0]
        var queue: [CoupledColabState] = [initial]
        var reverseAdj: [[Int]] = [[]]

        var edges = 0
        var violations = 0
        var deadlocks = 0
        var coupledWindDownLockWitnesses = 0
        var coupledCancelTakeoverRestoreWitnesses = 0
        var coupledCancelRestartRecoverySurfacedWitnesses = 0
        var coupledDriveTimeoutTeardownWitnesses = 0
        var coupledTunnelDropPreemptWitnesses = 0
        var coupledTakeoverFromTerminalWitnesses = 0
        var coupledReattach404ReleasedWitnesses = 0
        var coupledReattachProxyGuardReleasedWitnesses = 0
        var coupledExposeProxyGuardWitnesses = 0
        var coupledCancelUnverifiedWitnesses = 0
        var coupledThirdVRAMStopWitnesses = 0
        var coupledDeferredDriveAfterBootstrapWitnesses = 0

        func applyCoupledPipelineEffects(
            _ effects: [ColabPipelineMachine.Effect],
            tunnel t: inout ColabTunnelMachine,
            drive d: inout ColabDriveConsentMachine,
            orphan o: inout OrphanInstancesBannerMachine
        ) {
            for eff in effects {
                switch eff {
                case .startDriveMount:
                    _ = d.transition(.reset)
                    _ = d.transition(.startConsent)
                case .openTunnel(_, let endpoint):
                    _ = t.transition(.resetForNewSession)
                    _ = t.transition(.open(endpoint: endpoint, enableCloudflare: false))
                case .reattachTunnel(_, let endpoint, _):
                    _ = t.transition(.resetForNewSession)
                    _ = t.transition(.open(endpoint: endpoint, enableCloudflare: false))
                case .lockTunnelClosed:
                    _ = t.transition(.lockForShutdown)
                case .markExternalSessionTakenOver(let endpoint):
                    _ = o.transition(.attachSucceeded(endpoint: endpoint))
                case .restoreExternalSessionAfterDetach(let endpoint, let origin, _):
                    if origin == .externalTakeover {
                        _ = o.transition(.attachCancelledOrFailed(endpoint: endpoint))
                    } else {
                        _ = o.transition(.surfaceDetachedSession(endpoint: endpoint))
                    }
                default:
                    break
                }
            }
        }

        func step(_ state: CoupledColabState, _ event: CoupledColabEvent) -> CoupledColabState {
            var p = state.pipeline
            var t = state.tunnel
            var d = state.drive
            var o = state.orphan
            let rid = p.activeRunID

            switch event {
            case .startNewRun:
                let effs = p.transition(.startNewRun)
                if !effs.isEmpty {
                    _ = t.transition(.resetForNewSession)
                    _ = d.transition(.reset)
                }

            case .preflightPass:
                _ = p.transition(.preflightPassed(runID: rid))

            case .preflightFail:
                _ = p.transition(.preflightFailed(runID: rid))

            case .allocRetryVRAM:
                let effs = p.transition(.allocationInsufficientVRAM(runID: rid, rejectedEndpoint: epManaged))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .allocFail:
                _ = p.transition(.allocationFailed(runID: rid))

            case .allocSuccessWithDrive:
                let effs = p.transition(
                    .allocationSucceeded(
                        runID: rid,
                        endpoint: epManaged,
                        requiresDriveMount: true,
                        deferDriveMountAfterBootstrap: false
                    )
                )
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .allocSuccessDeferredDrive:
                let effs = p.transition(
                    .allocationSucceeded(
                        runID: rid,
                        endpoint: epManaged,
                        requiresDriveMount: true,
                        deferDriveMountAfterBootstrap: true
                    )
                )
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .allocSuccessNoDrive:
                _ = p.transition(
                    .allocationSucceeded(
                        runID: rid,
                        endpoint: epManaged,
                        requiresDriveMount: false,
                        deferDriveMountAfterBootstrap: false
                    )
                )

            case .driveReceiveLink:
                _ = d.transition(.authLinkReceived(generation: d.activeGeneration))

            case .driveConfirm:
                _ = d.transition(.userConfirmedConsent)

            case .driveVerifyPass:
                let effs = d.transition(
                    .mountVerificationCompleted(
                        generation: d.activeGeneration,
                        hasFuseDriveInProcMounts: true,
                        hasMyDriveDirectory: true
                    )
                )
                if effs.contains(.notifyDriveMounted) {
                    let pEffs = p.transition(.driveMountVerified(runID: rid))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .driveVerifyFail:
                _ = d.transition(
                    .mountVerificationCompleted(
                        generation: d.activeGeneration,
                        hasFuseDriveInProcMounts: true,
                        hasMyDriveDirectory: false
                    )
                )

            case .driveSkip:
                let effs = d.transition(.skipDrive)
                if effs.contains(.continuePipelineWithoutDrive) {
                    let pEffs = p.transition(.driveMountSkipped(runID: rid))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .driveTimeout:
                let effs = d.transition(.countdownExpired(generation: d.activeGeneration))
                if effs.contains(.abortDriveMountAndCancelPipeline) {
                    let pEffs = p.transition(.driveMountTimedOut(runID: rid))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .bootstrapPass:
                let effs = p.transition(.bootstrapSucceeded(runID: rid))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .bootstrapFail:
                let effs = p.transition(.bootstrapFailed(runID: rid))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .exposePass:
                if case .exposing = p.state {
                    let tEffs = t.transition(.connectionEstablished(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.exposeSucceeded(runID: rid))
                    }
                }

            case .exposeFail:
                let effs = p.transition(.exposeFailed(runID: rid))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .exposeProxyGuardBlocked:
                if case .exposing = p.state {
                    let tEffs = t.transition(.proxyGuardBlockedAssign(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifySessionLost(_, .proxyGuardBlockedAssign) = $0 { return true }; return false }) {
                        let pEffs = p.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 1.0))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .readyConfirmElapsed:
                _ = p.transition(.readyConfirmationElapsed(runID: rid))

            case .ready404:
                if case .ready = p.state {
                    _ = t.transition(.remoteNotFound404(generation: t.activeGeneration))
                    let pEffs = p.transition(.remoteSessionLost404(runID: rid, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .readyProxyGuardBlocked:
                if case .ready = p.state {
                    _ = t.transition(.proxyGuardBlockedAssign(generation: t.activeGeneration))
                    let pEffs = p.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .tunnelDrop:
                if case .ready = p.state {
                    _ = t.transition(.connectionDropped(generation: t.activeGeneration))
                    _ = p.transition(.tunnelDropped(runID: rid, manual: false))
                }

            case .tunnelRecover:
                if case .recoveringTunnel = p.state {
                    let tEffs = t.transition(.connectionEstablished(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.tunnelRecovered(runID: rid))
                    }
                }

            case .tunnelReconnectFailTransient:
                if case .recoveringTunnel = p.state {
                    _ = t.transition(.reconnectAttemptFailed(generation: t.activeGeneration, isHTTP404: false))
                    let pEffs = p.transition(.tunnelReconnectFailed(runID: rid, isNotFound404: false, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .tunnelReconnectFail404:
                if case .recoveringTunnel = p.state {
                    _ = t.transition(.reconnectAttemptFailed(generation: t.activeGeneration, isHTTP404: true))
                    let pEffs = p.transition(.tunnelReconnectFailed(runID: rid, isNotFound404: true, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .requestWindDown:
                let effs = p.transition(.requestWindDown(reason: .manualStop, saveToDrive: false))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .windDownVerified:
                _ = p.transition(.windDownVerified(runID: rid, durationSeconds: 60, costCU: 1.0))

            case .windDownUnverified:
                _ = p.transition(.windDownUnverified(runID: rid))

            case .receiptDismissed:
                _ = p.transition(.receiptDismissed)

            case .requestTakeoverRow1:
                let oEffs = o.transition(.requestAttach(endpoint: ep1, pipelineBusy: p.isBusy))
                if oEffs.contains(.startPipelineExternalTakeover(endpoint: ep1)) {
                    let pEffs = p.transition(.startReattach(endpoint: ep1, origin: .externalTakeover))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .startAppRestartRecovery:
                if o.rowPhase(for: epRestart) == nil {
                    let pEffs = p.transition(.startReattach(endpoint: epRestart, origin: .appRestartRecovery))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .takeoverSucceeded:
                if case .reattaching = p.state {
                    let tEffs = t.transition(.connectionEstablished(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        let pEffs = p.transition(.reattachSucceeded(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .reattachFail404:
                if case .reattaching = p.state {
                    _ = t.transition(.remoteNotFound404(generation: t.activeGeneration))
                    let pEffs = p.transition(.reattachFailed(runID: rid, isNotFound404: true))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .reattachFailTransient:
                if case .reattaching = p.state {
                    let pEffs = p.transition(.reattachFailed(runID: rid, isNotFound404: false))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .reattachProxyGuardBlocked:
                if case .reattaching = p.state {
                    _ = t.transition(.proxyGuardBlockedAssign(generation: t.activeGeneration))
                    let pEffs = p.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 0.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .cancelActive:
                let pEffs = p.transition(.requestCancel)
                applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                if d.isInFlight {
                    _ = d.transition(.cancel)
                }

            case .cancelVerified:
                let pEffs = p.transition(.cancelVerified(runID: rid, failureAfterCleanup: nil))
                applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)

            case .cancelUnverified:
                let pEffs = p.transition(.cancelUnverified(runID: rid))
                applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)

            case .resetFromTerminal:
                _ = p.transition(.resetToIdle)

            case .orphanArmStopRow2:
                _ = o.transition(.armStop(endpoint: ep2))

            case .orphanArmBulkStop:
                _ = o.transition(.armStopAll)

            case .orphanScanFailed:
                _ = o.transition(.scanFailed)
            }

            return CoupledColabState(
                pipeline: Self.normalizePipeline(p),
                tunnel: Self.normalizeTunnel(t),
                drive: Self.normalizeDrive(d),
                orphan: Self.normalizeOrphan(o)
            )
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            var hasProgress = false

            for event in CoupledColabEvent.allCases {
                edges += 1
                let next = step(current, event)
                if next != current { hasProgress = true }

                // Joint Invariant 1: windingDown & billed cancel ALWAYS hold tunnel in `.lockedClosed`
                if case .windingDown = next.pipeline.state {
                    coupledWindDownLockWitnesses += 1
                    if !next.tunnel.isLockedClosed { violations += 1 }
                }
                if case .canceling(_, .newRunBilled) = next.pipeline.state {
                    if !next.tunnel.isLockedClosed { violations += 1 }
                }
                if event == .driveTimeout, case .mountingDrive = current.pipeline.state {
                    coupledDriveTimeoutTeardownWitnesses += 1
                    if !next.tunnel.isLockedClosed { violations += 1 }
                }
                if event == .allocRetryVRAM,
                   case .allocating(_, ColabPipelineMachine.maxAllocationAttempts) = current.pipeline.state {
                    coupledThirdVRAMStopWitnesses += 1
                    if case .canceling(_, .newRunBilled(_, .allocationExhausted)) = next.pipeline.state,
                       next.tunnel.isLockedClosed {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                // Joint Invariant 1b (Deadlock A & B Impossibility!):
                // Whenever orphan banner holds ANY `.attaching` row, pipeline MUST actively be in
                // `.reattaching(..., .externalTakeover)` or `.canceling(_, .reattachDetachment(..., .externalTakeover))`!
                if let attachingEP = next.orphan.attachingEndpoint {
                    let pipelineOwnsTakeover: Bool
                    switch next.pipeline.state {
                    case .reattaching(_, let ep, .externalTakeover) where ep == attachingEP,
                         .canceling(_, .reattachDetachment(let ep, .externalTakeover)) where ep == attachingEP:
                        pipelineOwnsTakeover = true
                    default:
                        pipelineOwnsTakeover = false
                    }
                    if !pipelineOwnsTakeover {
                        violations += 1
                    }
                }
                if event == .requestTakeoverRow1,
                   current.orphan.rowPhase(for: ep1) == .idle,
                   !current.orphan.isAnyRowAttaching {
                    if case .failed = current.pipeline.state {
                        coupledTakeoverFromTerminalWitnesses += 1
                        if case .reattaching(_, ep1, .externalTakeover) = next.pipeline.state { } else { violations += 1 }
                    } else if case .sessionLost = current.pipeline.state {
                        coupledTakeoverFromTerminalWitnesses += 1
                        if case .reattaching(_, ep1, .externalTakeover) = next.pipeline.state { } else { violations += 1 }
                    }
                }
                if event == .reattachFail404, case .reattaching(_, ep1, .externalTakeover) = current.pipeline.state {
                    coupledReattach404ReleasedWitnesses += 1
                    if next.orphan.isAnyRowAttaching || next.orphan.rowPhase(for: ep1) != nil {
                        violations += 1
                    }
                }
                if event == .reattachProxyGuardBlocked, case .reattaching(_, ep1, .externalTakeover) = current.pipeline.state {
                    coupledReattachProxyGuardReleasedWitnesses += 1
                    if next.orphan.isAnyRowAttaching || next.orphan.rowPhase(for: ep1) != .idle {
                        violations += 1
                    }
                }
                if event == .exposeProxyGuardBlocked, case .exposing(_, let ep) = current.pipeline.state {
                    coupledExposeProxyGuardWitnesses += 1
                    if case .sessionLost(_, .proxyGuardBlockedAssign, _) = next.pipeline.state,
                       next.tunnel.isLockedClosed,
                       next.orphan.rowPhase(for: ep) == .idle {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                if event == .cancelUnverified, case .canceling = current.pipeline.state {
                    coupledCancelUnverifiedWitnesses += 1
                    if next.pipeline.isCanceling {
                        violations += 1
                    }
                }

                // Joint Invariant 2: Cancel-reattach restores external row (both takeover AND appRestartRecovery!)
                if event == .cancelVerified,
                   case .canceling(_, .reattachDetachment(let ep, let origin)) = current.pipeline.state {
                    if origin == .externalTakeover {
                        coupledCancelTakeoverRestoreWitnesses += 1
                    } else {
                        coupledCancelRestartRecoverySurfacedWitnesses += 1
                    }
                    let expectedExpanded = current.orphan.bannerPhase == .scanFailed || next.orphan.bannerPhase == .expanded
                    if next.pipeline.state != .idle
                        || next.orphan.rowPhase(for: ep) != .idle
                        || !expectedExpanded
                    {
                        violations += 1
                    }
                }

                // Joint Invariant 3: Ready hitstop preemption in joint product
                if event == .tunnelDrop, case .ready(_, _, true) = current.pipeline.state {
                    coupledTunnelDropPreemptWitnesses += 1
                    if next.pipeline.isReadyConfirmationActive || !next.tunnel.isReconnecting {
                        violations += 1
                    }
                }

                // Joint Invariant 4: Orphan attach/stop mutex holds globally across all coupled steps
                if next.orphan.isAnyRowAttaching {
                    if next.orphan.bulkStop.isConfirming
                        || next.orphan.rowPhases.values.contains(where: { $0.isConfirmingStop }) {
                        violations += 1
                    }
                }

                // Joint Invariant 5: Drive mounted requires pipeline to have exited mountingDrive
                if next.drive.state == .mounted, case .mountingDrive = next.pipeline.state {
                    violations += 1
                }

                // Joint Invariant 6: Deferred Drive path transitions bootstrapping(pendingDriveMount: true) -> mountingDrive(afterBootstrap: true) -> exposing
                if event == .bootstrapPass, case .bootstrapping(_, _, true) = current.pipeline.state {
                    coupledDeferredDriveAfterBootstrapWitnesses += 1
                    if case .mountingDrive(_, _, true) = next.pipeline.state, next.drive.isInFlight {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                if (event == .driveVerifyPass || event == .driveSkip),
                   case .mountingDrive(_, _, true) = current.pipeline.state,
                   next.pipeline.state != current.pipeline.state {
                    if case .exposing = next.pipeline.state, case .connecting = next.tunnel.state {
                        // valid
                    } else {
                        violations += 1
                    }
                }

                let nextID: Int
                if let existing = stateToID[next] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[next] = nextID
                    queue.append(next)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }

            if !hasProgress { deadlocks += 1 }
        }

        // Reverse BFS liveness: every coupled state can reach pipeline `.idle`
        var canReachPipelineIdle = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.pipeline.state == .idle {
            canReachPipelineIdle.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachPipelineIdle.contains(pred) {
                canReachPipelineIdle.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachPipelineIdle.count == queue.count, "Every coupled state must be able to return to pipeline .idle")
        #expect(queue.count >= 120, "Expected rich non-trivial coupled state space (visited \(queue.count))")
        #expect(edges >= 4000)
        #expect(coupledWindDownLockWitnesses > 0)
        #expect(coupledCancelTakeoverRestoreWitnesses > 0)
        #expect(coupledCancelRestartRecoverySurfacedWitnesses > 0)
        #expect(coupledDriveTimeoutTeardownWitnesses > 0)
        #expect(coupledTunnelDropPreemptWitnesses > 0)
        #expect(coupledTakeoverFromTerminalWitnesses > 0)
        #expect(coupledReattach404ReleasedWitnesses > 0)
        #expect(coupledReattachProxyGuardReleasedWitnesses > 0)
        #expect(coupledExposeProxyGuardWitnesses > 0)
        #expect(coupledCancelUnverifiedWitnesses > 0)
        #expect(coupledThirdVRAMStopWitnesses > 0)
        #expect(coupledDeferredDriveAfterBootstrapWitnesses > 0)
    }

    // MARK: - 6. ComputePreflightCheckMachine & ComputeStageUXMachine BFS

    @Test("BFS 6: ComputePreflightCheckMachine proves parallel fan-out, fail-closed unchecked start, optionalUnset anti-false-green, invalidate cancellation liveness, and 10s timeout progression")
    func verifyComputePreflightCheckMachine() {
        var machine = ComputePreflightCheckMachine(hasCloudflareToken: false)
        // Initial fail-closed state: 6 unchecked + 1 optionalUnset -> NEVER .allReady
        #expect(machine.status(for: .cfToken) == .optionalUnset)
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 6))
        #expect(!machine.readinessSummary.isAllReady)

        // Start parallel fan-out check all -> emits all 6 applicable items immediately under one generation!
        let startEffects = machine.transition(.startCheckAll(hasCloudflareToken: false))
        let gen = machine.probeGeneration
        #expect(gen == 1)
        let expectedItems: [ComputeCheckItemID] = [.account, .hfToken, .sshKey, .proxy, .cliToolchain, .keyring]
        #expect(startEffects == expectedItems.map { .runCheckItem(generation: 1, item: $0, timeoutSeconds: 10) })
        #expect(machine.inFlightItems == Set(expectedItems))
        #expect(machine.pendingQueue.isEmpty)
        #expect(machine.readinessSummary == .checking(completedCount: 0, totalCount: 6))

        // Stale generation completion is strictly ignored
        let staleEffects = machine.transition(.itemCompleted(generation: 99, item: .account, status: .passed))
        #expect(staleEffects.isEmpty)
        #expect(machine.status(for: .account) == .checking)

        // Complete 5 items OUT OF ORDER and timeout the 6th (.keyring)
        for item in [ComputeCheckItemID.cliToolchain, .proxy, .account, .sshKey, .hfToken] {
            let effs = machine.transition(.itemCompleted(generation: gen, item: item, status: .passed))
            #expect(effs.isEmpty)
        }
        #expect(machine.inFlightItems == [.keyring])
        #expect(machine.activeItem == .keyring)
        let afterTimeout = machine.transition(.itemTimedOut(generation: gen, item: .keyring))
        #expect(afterTimeout.isEmpty)
        #expect(!machine.isChecking)
        #expect(machine.status(for: .keyring) == .failed(.timeout))
        #expect(machine.readinessSummary == .hasProblems(problemItems: [.keyring]))
        #expect(!machine.readinessSummary.isAllReady)

        // Re-run and pass all 6 required items (cfToken remains optionalUnset) -> NOW .allReady
        let secondStart = machine.transition(.startCheckAll(hasCloudflareToken: false))
        let gen2 = machine.probeGeneration
        #expect(gen2 == 2)
        #expect(secondStart.count == 6)
        for item in expectedItems {
            _ = machine.transition(.itemCompleted(generation: gen2, item: item, status: .passed))
        }
        #expect(machine.readinessSummary == .allReady)
        #expect(machine.status(for: .cfToken) == .optionalUnset)

        // Invalidating a single required item immediately drops .allReady back to .incompleteUnchecked(1)
        _ = machine.transition(.invalidate(item: .sshKey, hasCloudflareToken: false))
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 1))
        #expect(!machine.readinessSummary.isAllReady)

        // Invalidating the LAST in-flight item MUST emit `.cancelAllCheckTasks` and bump `probeGeneration`
        _ = machine.transition(.startCheckAll(hasCloudflareToken: false))
        let gen3 = machine.probeGeneration
        for item in [ComputeCheckItemID.account, .hfToken, .sshKey, .proxy, .cliToolchain] {
            _ = machine.transition(.itemCompleted(generation: gen3, item: item, status: .passed))
        }
        #expect(machine.inFlightItems == [.keyring])
        let lastInvalidateEffects = machine.transition(.invalidate(item: .keyring, hasCloudflareToken: false))
        #expect(lastInvalidateEffects == [.cancelAllCheckTasks])
        #expect(!machine.isChecking)
        #expect(machine.probeGeneration > gen3)
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 1))
    }

    @Test("BFS 7: ComputeStageUXMachine proves 180ms popover coyote, 350ms balance delay, symmetric popover/balance mutex, 600pt±7pt hysteresis, hitstop timings & exhaustive BFS liveness")
    func verifyComputeStageUXMachine() {
        #expect(ComputeWidthZone.classify(592.9) == .below593)
        #expect(ComputeWidthZone.classify(593.0) == .hysteresisBand)
        #expect(ComputeWidthZone.classify(600.0) == .hysteresisBand)
        #expect(ComputeWidthZone.classify(606.99) == .hysteresisBand)
        #expect(ComputeWidthZone.classify(607.0) == .above607)

        var ux = ComputeStageUXMachine()
        #expect(!ux.isCompactLayout)

        // Width hysteresis deadband [593, 607) never mutates state
        _ = ux.transition(.widthZoneChanged(.hysteresisBand))
        #expect(!ux.isCompactLayout)
        _ = ux.transition(.widthZoneChanged(.below593))
        #expect(ux.isCompactLayout)
        _ = ux.transition(.widthZoneChanged(.hysteresisBand))
        #expect(ux.isCompactLayout)
        _ = ux.transition(.widthZoneChanged(.above607))
        #expect(!ux.isCompactLayout)

        // Popover 180ms coyote + re-entry cancels close
        _ = ux.transition(.openPopover(.gpu))
        #expect(ux.popoverPhase == .open(token: .gpu))
        let leaveEffs = ux.transition(.pointerLeftPopoverAndAnchor)
        guard case .lingering(.gpu, let popGen) = ux.popoverPhase else {
            Issue.record("Expected lingering popover phase")
            return
        }
        #expect(leaveEffs == [.schedulePopoverClose(generation: popGen, delayMs: 180)])
        let reenterEffs = ux.transition(.pointerEnteredPopoverOrAnchor(.gpu))
        #expect(reenterEffs == [.cancelPopoverTimer])
        #expect(ux.popoverPhase == .open(token: .gpu))
        // Stale expiry ignored
        _ = ux.transition(.popoverLingerExpired(generation: popGen))
        #expect(ux.popoverPhase == .open(token: .gpu))

        // Symmetric mutual exclusion: while popover is visible, balance hovercard MUST be suppressed!
        let suppressedBal = ux.transition(.balancePointerEntered)
        #expect(suppressedBal.isEmpty)
        #expect(ux.balanceHoverPhase == .hidden)

        // Close popover -> balance hovercard 350ms open delay + 180ms leave coyote now works normally
        _ = ux.transition(.closePopover)
        #expect(ux.popoverPhase == .closed)
        let balEffs = ux.transition(.balancePointerEntered)
        guard case .pendingOpen(let balGen) = ux.balanceHoverPhase else {
            Issue.record("Expected pendingOpen balance hover phase")
            return
        }
        #expect(balEffs == [.scheduleBalanceHoverOpen(generation: balGen, delayMs: 350)])
        #expect(!ux.balanceHoverPhase.isVisible)
        _ = ux.transition(.balanceHoverDelayExpired(generation: balGen))
        #expect(ux.balanceHoverPhase == .visible)

        // Opening popover while balance hovercard is visible cancels balance hovercard symmetrically
        let openWithBalEffs = ux.transition(.openPopover(.model))
        #expect(openWithBalEffs.contains(.cancelBalanceHoverTimer))
        #expect(ux.balanceHoverPhase == .hidden)
        #expect(ux.popoverPhase == .open(token: .model))

        // 220ms load-preset flash + 2000ms receipt hitstops
        let flashEffs = ux.transition(.triggerPresetLoadedFlash)
        guard case .presetLoadedFlash(let flashGen) = ux.hitstopPhase else {
            Issue.record("Expected presetLoadedFlash hitstop")
            return
        }
        #expect(flashEffs == [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: flashGen, delayMs: 220)])
        let receiptEffs = ux.transition(.triggerReceiptHold)
        guard case .receiptHold(let receiptGen) = ux.hitstopPhase else {
            Issue.record("Expected receiptHold hitstop")
            return
        }
        #expect(receiptEffs == [.cancelHitstopTimer, .scheduleHitstopExpiry(generation: receiptGen, delayMs: 2000)])
        // Stale flash expiry does NOT clear receipt hold
        _ = ux.transition(.hitstopExpired(generation: flashGen))
        #expect(ux.hitstopPhase.isReceiptHoldActive)
        _ = ux.transition(.hitstopExpired(generation: receiptGen))
        #expect(ux.hitstopPhase == .none)

        // Disappear cleans up every active timer cleanly
        let cleanup = ux.transition(.disappear)
        #expect(cleanup.contains(.cancelPopoverTimer))
        #expect(ux.popoverPhase == .closed)
        #expect(ux.balanceHoverPhase == .hidden)

        // Exhaustive BFS over ComputeStageUXMachine (popover, balance hover, hitstop, and width hysteresis)
        func normalizeUX(_ m: ComputeStageUXMachine) -> ComputeStageUXMachine {
            let normPopover: ComputePopoverPhase = switch m.popoverPhase {
            case .closed: .closed
            case .open(let tok): .open(token: tok)
            case .lingering(let tok, let g): .lingering(token: tok, generation: Self.normalizeGen(g))
            }
            let normBalance: ComputeBalanceHoverPhase = switch m.balanceHoverPhase {
            case .hidden: .hidden
            case .pendingOpen(let g): .pendingOpen(generation: Self.normalizeGen(g))
            case .visible: .visible
            case .lingering(let g): .lingering(generation: Self.normalizeGen(g))
            }
            let normHitstop: ComputeHitstopPhase = switch m.hitstopPhase {
            case .none: .none
            case .presetLoadedFlash(let g): .presetLoadedFlash(generation: Self.normalizeGen(g))
            case .receiptHold(let g): .receiptHold(generation: Self.normalizeGen(g))
            case .copiedConfirmation(let g): .copiedConfirmation(generation: Self.normalizeGen(g))
            }
            return ComputeStageUXMachine(
                isCompactLayout: m.isCompactLayout,
                popoverPhase: normPopover,
                balanceHoverPhase: normBalance,
                hitstopPhase: normHitstop,
                nextGeneration: Self.normalizeNextGen(m.nextGeneration)
            )
        }

        let uxEvents: [ComputeStageUXMachine.Event] = [
            .widthZoneChanged(.below593),
            .widthZoneChanged(.hysteresisBand),
            .widthZoneChanged(.above607),
            .openPopover(.gpu),
            .openPopover(.model),
            .pointerEnteredPopoverOrAnchor(.gpu),
            .pointerLeftPopoverAndAnchor,
            .popoverLingerExpired(generation: 1),
            .popoverLingerExpired(generation: 2),
            .closePopover,
            .balancePointerEntered,
            .balanceHoverDelayExpired(generation: 1),
            .balanceHoverDelayExpired(generation: 2),
            .balancePointerLeft,
            .balanceLeaveLingerExpired(generation: 1),
            .balanceLeaveLingerExpired(generation: 2),
            .dismissBalanceHover,
            .triggerPresetLoadedFlash,
            .triggerReceiptHold,
            .triggerCopiedConfirmation,
            .hitstopExpired(generation: 1),
            .hitstopExpired(generation: 2),
            .clearHitstop,
            .disappear
        ]

        let initial = normalizeUX(ComputeStageUXMachine())
        var stateToID: [ComputeStageUXMachine: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var violations = 0
        var deadlocks = 0
        var mutexWitnesses = 0
        var hysteresisWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            var hasProgress = false

            // Safety invariant: popover and balance hovercard are NEVER simultaneously active
            if current.popoverPhase.isVisible && current.balanceHoverPhase != .hidden {
                violations += 1
            }

            for event in uxEvents {
                var next = current
                let _ = next.transition(event)
                let norm = normalizeUX(next)
                if norm != current { hasProgress = true }

                if event == .widthZoneChanged(.hysteresisBand) {
                    hysteresisWitnesses += 1
                    if next.isCompactLayout != current.isCompactLayout {
                        violations += 1
                    }
                }
                if current.popoverPhase.isVisible, event == .balancePointerEntered {
                    mutexWitnesses += 1
                    if next.balanceHoverPhase != .hidden {
                        violations += 1
                    }
                }
                if next.popoverPhase.isVisible && next.balanceHoverPhase != .hidden {
                    violations += 1
                }

                let nextID: Int
                if let existing = stateToID[norm] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[norm] = nextID
                    queue.append(norm)
                    reverseAdj.append([])
                }
                reverseAdj[nextID].append(currentID)
            }
            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness: every reachable UX state returns to clean settled state (popover closed, balance hidden, hitstop none)
        var canReachClean = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated()
            where st.popoverPhase == .closed && st.balanceHoverPhase == .hidden && st.hitstopPhase == .none
        {
            canReachClean.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachClean.contains(pred) {
                canReachClean.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachClean.count == queue.count, "Every reachable ComputeStageUXMachine state must reach clean settled state")
        #expect(queue.count >= 60)
        #expect(mutexWitnesses > 0)
        #expect(hysteresisWitnesses > 0)
    }
}
