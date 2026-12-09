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
        case .channelUnavailable(let runID, let endpoint):
            normalizedState = .channelUnavailable(runID: normalizeGen(runID), endpoint: endpoint)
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
        let activeSSH = normalizeGen(machine.activeGeneration)
        let nextSSH: UInt64 = activeSSH == 1 ? 2 : 1
        let activeCF = normalizeGen(machine.activeCloudflareGeneration)
        let nextCF: UInt64 = activeCF == 1 ? 2 : 1
        return ColabTunnelMachine(
            state: machine.state,
            activeGeneration: activeSSH,
            nextGeneration: nextSSH,
            activeCloudflareGeneration: activeCF,
            nextCloudflareGeneration: nextCF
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

    // MARK: - 1. ColabPipelineMachine Exhaustive BFS (15 States + Preserve-GPU-First)

    @Test("BFS 1: ColabPipelineMachine reaches all 15 states, proves Preserve-GPU-First (.channelUnavailable never auto-stops), anti-double-open, cancel-reattach safety, ready-hitstop preemption, no-orphan-billing, stale-runID immunity, deadlock freedom & reverse-BFS liveness")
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
                .retryExpose(runID: rid),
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
        var preserveGPUOnExposeFailedWitnesses = 0
        var channelUnavailableDirectRecoverWitnesses = 0
        var channelUnavailableRetryExposeWitnesses = 0
        var channelUnavailableExplicitStopWitnesses = 0
        var channelUnavailable404Witnesses = 0
        var exposingWindDownWitnesses = 0
        var recoveringExposeSucceededWitnesses = 0
        var readySoleChannelUnavailableWitnesses = 0

        func stateTag(_ s: ColabPipelineMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .preflight: return "preflight"
            case .allocating: return "allocating"
            case .mountingDrive: return "mountingDrive"
            case .bootstrapping: return "bootstrapping"
            case .exposing: return "exposing"
            case .channelUnavailable: return "channelUnavailable"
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

                // Invariant 1d: `.exposing` handles `.exposeFailed` (Preserve-GPU-First!), `.proxyGuardBlockedAssign` & `.tunnelReconnectFailed`
                if case .exposing(let activeID, let activeEP) = current.state {
                    switch event {
                    case .exposeFailed(let rid) where rid == activeID:
                        preserveGPUOnExposeFailedWitnesses += 1
                        let emittedStop = effects.contains {
                            if case .stopAndVerifySession = $0 { return true }
                            return false
                        }
                        if nextMachine.state != .channelUnavailable(runID: activeID, endpoint: activeEP)
                            || emittedStop
                            || !effects.isEmpty
                            || !nextMachine.isBilling
                            || !nextMachine.isRemoteBilled
                            || !nextMachine.isBusy
                            || !nextMachine.isRunning
                            || nextMachine.activeEndpoint != activeEP
                        {
                            violations += 1
                        }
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
                            // Preserve-GPU-First: non-404 tunnel failure moves to .channelUnavailable without killing GPU!
                            if nextMachine.state != .channelUnavailable(runID: activeID, endpoint: activeEP) || !effects.isEmpty {
                                violations += 1
                            }
                        }
                    case .requestWindDown:
                        exposingWindDownWitnesses += 1
                        let hasStop = effects.contains {
                            if case .stopAndVerifySession = $0 { return true }
                            return false
                        }
                        if case .windingDown = nextMachine.state,
                           hasStop,
                           effects.contains(.lockTunnelClosed(endpoint: activeEP)) {
                            // valid
                        } else {
                            violations += 1
                        }
                    default:
                        break
                    }
                }

                // Invariant 1d-ter: `.recoveringTunnel` accepts `.exposeSucceeded` (e.g. CF comes online during SSH reconnect)
                if case .recoveringTunnel(let activeID, let activeEP, _) = current.state,
                   case .exposeSucceeded(let rid) = event, rid == activeID {
                    recoveringExposeSucceededWitnesses += 1
                    if nextMachine.state != .ready(runID: activeID, endpoint: activeEP, readyConfirmationActive: false)
                        || !effects.isEmpty {
                        violations += 1
                    }
                }

                // Invariant 1d-quater: `.ready(_, _, true)` + `.exposeFailed` clears ready hitstop and enters `.channelUnavailable`
                if case .ready(let activeID, let activeEP, true) = current.state,
                   case .exposeFailed(let rid) = event, rid == activeID {
                    readySoleChannelUnavailableWitnesses += 1
                    if nextMachine.state != .channelUnavailable(runID: activeID, endpoint: activeEP)
                        || nextMachine.isReadyConfirmationActive
                        || effects != [.clearReadyConfirmation] {
                        violations += 1
                    }
                }

                // Global Preserve-GPU-First invariant: `.exposeFailed` NEVER emits `.stopAndVerifySession` from ANY state!
                if case .exposeFailed = event {
                    let emittedStop = effects.contains {
                        if case .stopAndVerifySession = $0 { return true }
                        return false
                    }
                    if emittedStop {
                        violations += 1
                    }
                }

                // Invariant 1d-bis: `.channelUnavailable` preserves billed GPU & supports recovery, retryExpose, explicit stop, and 404
                if case .channelUnavailable(let activeID, let activeEP) = current.state {
                    if !current.isBilling || !current.isRemoteBilled || !current.isBusy || !current.isRunning || !current.isChannelUnavailable {
                        violations += 1
                    }
                    switch event {
                    case .exposeSucceeded(let rid) where rid == activeID:
                        channelUnavailableDirectRecoverWitnesses += 1
                        if nextMachine.state != .ready(runID: activeID, endpoint: activeEP, readyConfirmationActive: true)
                            || effects != [.scheduleReadyConfirmationHitstop(runID: activeID)]
                        {
                            violations += 1
                        }
                    case .retryExpose(let rid) where rid == activeID:
                        channelUnavailableRetryExposeWitnesses += 1
                        if nextMachine.state != .exposing(runID: activeID, endpoint: activeEP)
                            || effects != [.openTunnel(runID: activeID, endpoint: activeEP)]
                        {
                            violations += 1
                        }
                    case .requestWindDown, .requestCancel:
                        channelUnavailableExplicitStopWitnesses += 1
                        let hasStop = effects.contains {
                            if case .stopAndVerifySession = $0 { return true }
                            return false
                        }
                        if !hasStop || !effects.contains(.lockTunnelClosed(endpoint: activeEP)) {
                            violations += 1
                        }
                    case .remoteSessionLost404(let rid, _) where rid == activeID:
                        channelUnavailable404Witnesses += 1
                        if case .sessionLost(activeEP, .remoteNotFound404, _) = nextMachine.state,
                           effects.contains(.lockTunnelClosed(endpoint: activeEP)) {
                            // valid
                        } else {
                            violations += 1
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
                   case .tunnelReconnectFailed(let rid, false, _) = event, rid == activeID {
                    reconnectExhaustedWitnesses += 1
                    // Preserve-GPU-First: 5th non-404 reconnect failure moves to .channelUnavailable without killing GPU!
                    if nextMachine.state != .channelUnavailable(runID: activeID, endpoint: activeEP)
                        || !effects.isEmpty
                    {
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
                                 .allocationFailed(let r, _), .driveMountVerified(let r),
                                 .driveMountSkipped(let r), .driveMountTimedOut(let r),
                                 .bootstrapSucceeded(let r), .bootstrapFailed(let r),
                                 .exposeSucceeded(let r), .exposeFailed(let r),
                                 .retryExpose(let r),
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
        #expect(reachedTags.count == 15, "All 15 explicit states must be reachable (found \(reachedTags.count))")
        #expect(queue.count >= 35)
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
        #expect(preserveGPUOnExposeFailedWitnesses > 0)
        #expect(channelUnavailableDirectRecoverWitnesses > 0)
        #expect(channelUnavailableRetryExposeWitnesses > 0)
        #expect(channelUnavailableExplicitStopWitnesses > 0)
        #expect(channelUnavailable404Witnesses > 0)
        #expect(exposingWindDownWitnesses > 0)
        #expect(recoveringExposeSucceededWitnesses > 0)
        #expect(readySoleChannelUnavailableWitnesses > 0)
    }

    // MARK: - 2. ColabTunnelMachine Exhaustive BFS (Independent Dual-Channel SSH x Cloudflare)

    @Test("BFS 2: ColabTunnelMachine proves independent dual-channel SSH x Cloudflare coexistence, first-usable-wins ready, fault isolation, Preserve-GPU-First channelUnavailable, 5-attempt cap, 404/proxyGuard fail-fast, lockedClosed immunity & reverse-BFS liveness")
    func verifyColabTunnelMachineExhaustiveBFS() {
        let ep = "m-s-ep1"
        let gens: [UInt64] = [1, 2]
        var events: [ColabTunnelMachine.Event] = [
            .open(endpoint: ep, enableSSH: true, enableCloudflare: false),
            .open(endpoint: ep, enableSSH: true, enableCloudflare: true),
            .open(endpoint: ep, enableSSH: false, enableCloudflare: true),
            .requestManualReconnect,
            .closeSSH,
            .requestCloudflareEnable,
            .cloudflareExpired(generation: nil),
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
                .sshFailed(generation: gen),
                .proxyGuardBlockedAssign(generation: gen, channel: .ssh),
                .proxyGuardBlockedAssign(generation: gen, channel: .cloudflare),
                .remoteNotFound404(generation: gen, channel: .ssh),
                .remoteNotFound404(generation: gen, channel: .cloudflare),
                .cloudflareReady(generation: gen),
                .cloudflareFailed(generation: gen),
                .cloudflareExpired(generation: gen)
            ]
        }

        let initial = Self.normalizeTunnel(ColabTunnelMachine())
        var stateToID: [ColabTunnelMachine: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var reachedTopTags = Set<String>()
        var violations = 0
        var deadlocks = 0
        var lockedClosedEventsBlocked = 0
        var parallelDualOpenWitnesses = 0
        var cfFirstWinsReadyWitnesses = 0
        var sshFirstWinsReadyWitnesses = 0
        var sshFailPreservedCFWitnesses = 0
        var cfFailPreservedSSHWitnesses = 0
        var cfExpiredPreservedSSHWitnesses = 0
        var bothFailedUnavailableWitnesses = 0
        var retryFromUnavailableRecoveredWitnesses = 0
        var exhaustedSSHToFailedWitnesses = 0
        var http404SSHWitnesses = 0
        var http404CFWitnesses = 0
        var reopenFromActiveUnavailableWitnesses = 0
        var staleOrStartingCFExpiredBlockedWitnesses = 0

        func tag(_ s: ColabTunnelMachine.State) -> String {
            switch s {
            case .disconnected: return "disconnected"
            case .active: return "active"
            case .lockedClosed: return "lockedClosed"
            case .sessionLost: return "sessionLost"
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            reachedTopTags.insert(tag(current.state))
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

                // Invariant 2: Parallel dual-channel open starts BOTH SSH and Cloudflare immediately
                if current.state == .disconnected,
                   event == .open(endpoint: ep, enableSSH: true, enableCloudflare: true) {
                    parallelDualOpenWitnesses += 1
                    let startedSSH = effects.contains { if case .spawnLocalSSHForward = $0 { return true }; return false }
                    let startedCF = effects.contains { if case .startCloudflareTunnel = $0 { return true }; return false }
                    if next.state != .active(endpoint: ep, ssh: .connecting, cloudflare: .starting)
                        || !startedSSH || !startedCF {
                        violations += 1
                    }
                }

                // Invariant 3: Reconnect attempts strictly bounded to 1...5; 5th failure marks SSH `.failed` (NEVER `.sessionLost`!)
                if let attempt = next.state.reconnectAttempt, attempt < 1 || attempt > 5 {
                    violations += 1
                }
                if case .active(_, .reconnecting(5), let cf) = current.state,
                   case .reconnectAttemptFailed(let g, false) = event,
                   g == current.activeGeneration, current.activeGeneration != 0 {
                    exhaustedSSHToFailedWitnesses += 1
                    if next.state != .active(endpoint: ep, ssh: .failed, cloudflare: cf)
                        || next.isSessionLost
                        || effects.contains(.closeCloudflareTunnel) {
                        violations += 1
                    }
                }

                // Invariant 4: First-usable-wins readiness (CF active while SSH non-connected OR SSH connected while CF non-active)
                if case .active(_, let ssh, .starting) = current.state,
                   !ssh.isConnected,
                   case .cloudflareReady(let g) = event,
                   g == current.activeCloudflareGeneration, current.activeCloudflareGeneration != 0 {
                    cfFirstWinsReadyWitnesses += 1
                    if !next.isAnyChannelUsable || effects != [.notifyTunnelReady(endpoint: ep)] {
                        violations += 1
                    }
                }
                if case .active(_, let ssh, let cf) = current.state,
                   (ssh == .connecting || ssh.isReconnecting),
                   !cf.isActive,
                   case .connectionEstablished(let g) = event,
                   g == current.activeGeneration, current.activeGeneration != 0 {
                    sshFirstWinsReadyWitnesses += 1
                    if !next.isAnyChannelUsable || effects != [.notifyTunnelReady(endpoint: ep)] {
                        violations += 1
                    }
                }

                // Invariant 5: Fault isolation — SSH fail/drop/close while CF is active NEVER closes CF or disrupts readiness
                if case .active(_, let ssh, .active) = current.state {
                    let isSSHFault: Bool = switch event {
                    case .sshFailed(let g) where g == current.activeGeneration && current.activeGeneration != 0: true
                    case .connectionDropped(let g) where ssh == .connected && g == current.activeGeneration && current.activeGeneration != 0: true
                    case .closeSSH where ssh == .connecting || ssh == .connected || ssh.isReconnecting: true
                    default: false
                    }
                    if isSSHFault {
                        sshFailPreservedCFWitnesses += 1
                        let disrupted = effects.contains {
                            switch $0 {
                            case .closeCloudflareTunnel, .notifySessionLost, .notifyAllChannelsUnavailable, .notifyAllChannelsRecovering:
                                return true
                            default:
                                return false
                            }
                        }
                        if !next.isCloudflareActive || !next.isAnyChannelUsable || disrupted {
                            violations += 1
                        }
                    }
                }

                // Invariant 6: Fault isolation — CF fail/expire/close while SSH is connected NEVER terminates SSH or disrupts readiness
                if case .active(_, .connected, .active) = current.state {
                    if case .cloudflareExpired(let g) = event,
                       (g == nil || g == current.activeCloudflareGeneration) {
                        cfExpiredPreservedSSHWitnesses += 1
                        if !next.isSSHConnected || next.state.cloudflarePhase != .expired || effects != [.closeCloudflareTunnel] {
                            violations += 1
                        }
                    }
                }
                if case .active(_, .connected, let cf) = current.state,
                   (cf == .starting || cf == .active),
                   case .cloudflareFailed(let g) = event,
                   g == current.activeCloudflareGeneration, current.activeCloudflareGeneration != 0 {
                    cfFailPreservedSSHWitnesses += 1
                    if !next.isSSHConnected || next.state.cloudflarePhase != .failed || effects != [.closeCloudflareTunnel] {
                        violations += 1
                    }
                }

                // Invariant 6b: `.cloudflareExpired` MUST NOT kill `.starting` or mismatched CF generation!
                if case .active(_, _, let cf) = current.state,
                   case .cloudflareExpired(let g) = event {
                    let isStarting = (cf == .starting)
                    let isStaleGen = (cf == .active && g != nil && g != current.activeCloudflareGeneration)
                    if isStarting || isStaleGen {
                        staleOrStartingCFExpiredBlockedWitnesses += 1
                        if next.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    }
                }

                // Invariant 6c: `.open` directly from `.active` (e.g. `areAllChannelsUnavailable`) restarts requested channels without `.resetForNewSession`!
                if current.areAllChannelsUnavailable,
                   event == .open(endpoint: ep, enableSSH: true, enableCloudflare: true) {
                    reopenFromActiveUnavailableWitnesses += 1
                    let startedSSH = effects.contains { if case .spawnLocalSSHForward = $0 { return true }; return false }
                    let startedCF = effects.contains { if case .startCloudflareTunnel = $0 { return true }; return false }
                    if next.state != .active(endpoint: ep, ssh: .connecting, cloudflare: .starting)
                        || !startedSSH || !startedCF {
                        violations += 1
                    }
                }

                // Invariant 7: Both channels failing -> `.active` with `areAllChannelsUnavailable == true` + `.notifyAllChannelsUnavailable` (NEVER `.sessionLost`!)
                if current.isAnyChannelUsable || current.isAnyChannelInFlight,
                   next.areAllChannelsUnavailable {
                    bothFailedUnavailableWitnesses += 1
                    if next.isSessionLost || !effects.contains(.notifyAllChannelsUnavailable(endpoint: ep)) {
                        violations += 1
                    }
                }

                // Invariant 8: Independent retry from `areAllChannelsUnavailable` restarts either channel
                if current.areAllChannelsUnavailable,
                   (event == .requestManualReconnect || event == .requestCloudflareEnable) {
                    retryFromUnavailableRecoveredWitnesses += 1
                    if !next.isAnyChannelInFlight {
                        violations += 1
                    }
                }

                // Invariant 9: HTTP 404 on EITHER SSH or Cloudflare enters `.sessionLost(.http404NotFound)` and cleans up both channels
                if case .active = current.state,
                   case .remoteNotFound404(let g, let ch) = event {
                    let matched = (ch == .ssh && g == current.activeGeneration && current.activeGeneration != 0)
                        || (ch == .cloudflare && g == current.activeCloudflareGeneration && current.activeCloudflareGeneration != 0)
                    if matched {
                        if ch == .ssh { http404SSHWitnesses += 1 } else { http404CFWitnesses += 1 }
                        if next.state != .sessionLost(endpoint: ep, reason: .http404NotFound)
                            || !effects.contains(.notifySessionLost(endpoint: ep, reason: .http404NotFound)) {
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
        #expect(reachedTopTags.count == 4)
        #expect(queue.count >= 75)
        #expect(lockedClosedEventsBlocked > 0)
        #expect(parallelDualOpenWitnesses > 0)
        #expect(cfFirstWinsReadyWitnesses > 0)
        #expect(sshFirstWinsReadyWitnesses > 0)
        #expect(sshFailPreservedCFWitnesses > 0)
        #expect(cfFailPreservedSSHWitnesses > 0)
        #expect(cfExpiredPreservedSSHWitnesses > 0)
        #expect(bothFailedUnavailableWitnesses > 0)
        #expect(retryFromUnavailableRecoveredWitnesses > 0)
        #expect(exhaustedSSHToFailedWitnesses > 0)
        #expect(http404SSHWitnesses > 0)
        #expect(http404CFWitnesses > 0)
        #expect(reopenFromActiveUnavailableWitnesses > 0)
        #expect(staleOrStartingCFExpiredBlockedWitnesses > 0)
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
        case exposePassSSH
        case exposePassCF
        case exposeFailSSH
        case exposeFailCF
        case exposeProxyGuardBlocked
        case channelUnavailableRetryExpose
        case channelUnavailableRecoverSSH
        case channelUnavailableRecoverCF
        case channelUnavailable404
        case readyConfirmElapsed
        case readyDropSSHWhileCFActive
        case readyDropCFWhileSSHConnected
        case readyLoseSoleChannel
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

        func normalizeCoupledTunnel(_ machine: ColabTunnelMachine) -> ColabTunnelMachine {
            // In the joint product, step() always delivers matching active generations (stale-generation
            // immunity is exhaustively proven in BFS 2), so collapse bisimilar {1, 2} generation tags.
            let activeSSH: UInt64 = machine.activeGeneration > 0 ? 1 : 0
            let activeCF: UInt64 = machine.activeCloudflareGeneration > 0 ? 1 : 0
            return ColabTunnelMachine(
                state: machine.state,
                activeGeneration: activeSSH,
                nextGeneration: activeSSH == 1 ? 2 : 1,
                activeCloudflareGeneration: activeCF,
                nextCloudflareGeneration: activeCF == 1 ? 2 : 1
            )
        }

        var initOrphan = OrphanInstancesBannerMachine()
        _ = initOrphan.transition(.sessionsRefreshed(endpoints: [ep1, ep2]))
        let initial = CoupledColabState(
            pipeline: Self.normalizePipeline(ColabPipelineMachine()),
            tunnel: normalizeCoupledTunnel(ColabTunnelMachine()),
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
        var coupledExposeCFReadyWhileSSHFailsWitnesses = 0
        var coupledExposeBothFailPreservesGPUWitnesses = 0
        var coupledChannelUnavailableRecoverWitnesses = 0
        var coupledChannelUnavailableExplicitStopWitnesses = 0
        var coupledReadyDualChannelIsolationWitnesses = 0
        var coupledReadySoleChannelToUnavailableWitnesses = 0
        var coupledRetryExposeWithoutResetWitnesses = 0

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
                    // Only reset when coming from lockedClosed/sessionLost; from `.active` (e.g. retryExpose) `.open` MUST re-open directly!
                    if t.isLockedClosed || t.isSessionLost {
                        _ = t.transition(.resetForNewSession)
                    }
                    _ = t.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: true))
                case .reattachTunnel(_, let endpoint, _):
                    _ = t.transition(.resetForNewSession)
                    _ = t.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false))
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

            case .exposePassSSH:
                if case .exposing = p.state {
                    let tEffs = t.transition(.connectionEstablished(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.exposeSucceeded(runID: rid))
                    }
                }

            case .exposePassCF:
                if case .exposing = p.state {
                    let tEffs = t.transition(.cloudflareReady(generation: t.activeCloudflareGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.exposeSucceeded(runID: rid))
                    }
                }

            case .exposeFailSSH:
                if case .exposing = p.state {
                    let tEffs = t.transition(.sshFailed(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyAllChannelsUnavailable = $0 { return true }; return false }) {
                        let pEffs = p.transition(.exposeFailed(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .exposeFailCF:
                if case .exposing = p.state {
                    let tEffs = t.transition(.cloudflareFailed(generation: t.activeCloudflareGeneration))
                    if tEffs.contains(where: { if case .notifyAllChannelsUnavailable = $0 { return true }; return false }) {
                        let pEffs = p.transition(.exposeFailed(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .exposeProxyGuardBlocked:
                if case .exposing = p.state {
                    let tEffs = t.transition(.proxyGuardBlockedAssign(generation: t.activeGeneration, channel: .ssh))
                    if tEffs.contains(where: { if case .notifySessionLost(_, .proxyGuardBlockedAssign) = $0 { return true }; return false }) {
                        let pEffs = p.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 1.0))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .channelUnavailableRetryExpose:
                if case .channelUnavailable = p.state {
                    let pEffs = p.transition(.retryExpose(runID: rid))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .channelUnavailableRecoverSSH:
                if case .channelUnavailable = p.state {
                    _ = t.transition(.requestManualReconnect)
                    let tEffs = t.transition(.connectionEstablished(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.exposeSucceeded(runID: rid))
                    }
                }

            case .channelUnavailableRecoverCF:
                if case .channelUnavailable = p.state {
                    _ = t.transition(.requestCloudflareEnable)
                    let tEffs = t.transition(.cloudflareReady(generation: t.activeCloudflareGeneration))
                    if tEffs.contains(where: { if case .notifyTunnelReady = $0 { return true }; return false }) {
                        _ = p.transition(.exposeSucceeded(runID: rid))
                    }
                }

            case .channelUnavailable404:
                if case .channelUnavailable = p.state {
                    let pEffs = p.transition(.remoteSessionLost404(runID: rid, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .readyConfirmElapsed:
                _ = p.transition(.readyConfirmationElapsed(runID: rid))

            case .readyDropSSHWhileCFActive:
                if case .ready = p.state, t.isCloudflareActive {
                    _ = t.transition(.sshFailed(generation: t.activeGeneration))
                }

            case .readyDropCFWhileSSHConnected:
                if case .ready = p.state, t.isSSHConnected {
                    _ = t.transition(.cloudflareFailed(generation: t.activeCloudflareGeneration))
                }

            case .readyLoseSoleChannel:
                if case .ready = p.state {
                    var tEffs: [ColabTunnelMachine.Effect] = []
                    if t.isSSHConnected && !t.isCloudflareActive && t.state.cloudflarePhase != .starting {
                        tEffs = t.transition(.sshFailed(generation: t.activeGeneration))
                    } else if t.isCloudflareActive && !t.isSSHConnected && !t.state.sshPhase.isInFlight {
                        tEffs = t.transition(.cloudflareFailed(generation: t.activeCloudflareGeneration))
                    }
                    if tEffs.contains(where: { if case .notifyAllChannelsUnavailable = $0 { return true }; return false }) {
                        let pEffs = p.transition(.exposeFailed(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .ready404:
                if case .ready = p.state {
                    if t.activeGeneration != 0 {
                        _ = t.transition(.remoteNotFound404(generation: t.activeGeneration, channel: .ssh))
                    } else if t.activeCloudflareGeneration != 0 {
                        _ = t.transition(.remoteNotFound404(generation: t.activeCloudflareGeneration, channel: .cloudflare))
                    }
                    let pEffs = p.transition(.remoteSessionLost404(runID: rid, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .readyProxyGuardBlocked:
                if case .ready = p.state {
                    if t.activeGeneration != 0 {
                        _ = t.transition(.proxyGuardBlockedAssign(generation: t.activeGeneration, channel: .ssh))
                    } else if t.activeCloudflareGeneration != 0 {
                        _ = t.transition(.proxyGuardBlockedAssign(generation: t.activeCloudflareGeneration, channel: .cloudflare))
                    }
                    let pEffs = p.transition(.proxyGuardBlockedAssign(runID: rid, costCU: 1.0))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .tunnelDrop:
                if case .ready = p.state, t.isSSHConnected, !t.isCloudflareActive {
                    let tEffs = t.transition(.connectionDropped(generation: t.activeGeneration))
                    if tEffs.contains(where: { if case .notifyAllChannelsRecovering = $0 { return true }; return false }) {
                        _ = p.transition(.tunnelDropped(runID: rid, manual: false))
                    }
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
                tunnel: normalizeCoupledTunnel(t),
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
                if event == .exposeProxyGuardBlocked, case .exposing(_, let ep) = current.pipeline.state,
                   current.tunnel.activeGeneration != 0 {
                    coupledExposeProxyGuardWitnesses += 1
                    if case .sessionLost(_, .proxyGuardBlockedAssign, _) = next.pipeline.state,
                       next.tunnel.isLockedClosed,
                       next.orphan.rowPhase(for: ep) == .idle {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                // Joint Invariant 1c (Dual-Channel & Preserve-GPU-First):
                if event == .exposePassCF, case .exposing = current.pipeline.state,
                   current.tunnel.state.sshPhase == .failed,
                   current.tunnel.state.cloudflarePhase == .starting {
                    coupledExposeCFReadyWhileSSHFailsWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isCloudflareActive { } else { violations += 1 }
                }
                if (event == .exposeFailSSH || event == .exposeFailCF),
                   case .exposing = current.pipeline.state,
                   case .channelUnavailable = next.pipeline.state {
                    coupledExposeBothFailPreservesGPUWitnesses += 1
                    if !next.pipeline.isBilling || !next.pipeline.isRemoteBilled || next.tunnel.isLockedClosed {
                        violations += 1
                    }
                }
                if (event == .channelUnavailableRecoverSSH || event == .channelUnavailableRecoverCF),
                   case .channelUnavailable = current.pipeline.state {
                    coupledChannelUnavailableRecoverWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isAnyChannelUsable { } else { violations += 1 }
                }
                if event == .requestWindDown, case .channelUnavailable = current.pipeline.state {
                    coupledChannelUnavailableExplicitStopWitnesses += 1
                    if case .windingDown = next.pipeline.state, next.tunnel.isLockedClosed { } else { violations += 1 }
                }
                if (event == .readyDropSSHWhileCFActive || event == .readyDropCFWhileSSHConnected),
                   case .ready = current.pipeline.state,
                   next != current {
                    coupledReadyDualChannelIsolationWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isAnyChannelUsable { } else { violations += 1 }
                }
                if event == .readyLoseSoleChannel,
                   case .ready = current.pipeline.state,
                   next != current {
                    coupledReadySoleChannelToUnavailableWitnesses += 1
                    if case .channelUnavailable = next.pipeline.state,
                       !next.pipeline.isReadyConfirmationActive,
                       next.pipeline.isRemoteBilled,
                       next.tunnel.areAllChannelsUnavailable,
                       !next.tunnel.isLockedClosed {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                if event == .channelUnavailableRetryExpose,
                   case .channelUnavailable = current.pipeline.state {
                    coupledRetryExposeWithoutResetWitnesses += 1
                    if case .exposing = next.pipeline.state,
                       case .active(_, .connecting, .starting) = next.tunnel.state {
                        // valid: re-opened directly from `.active` without `.resetForNewSession`!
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
                if event == .tunnelDrop, case .ready(_, _, true) = current.pipeline.state,
                   current.tunnel.isSSHConnected, !current.tunnel.isCloudflareActive {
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
                    if case .exposing = next.pipeline.state,
                       case .active(_, .connecting, .starting) = next.tunnel.state {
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
        #expect(coupledExposeCFReadyWhileSSHFailsWitnesses > 0)
        #expect(coupledExposeBothFailPreservesGPUWitnesses > 0)
        #expect(coupledChannelUnavailableRecoverWitnesses > 0)
        #expect(coupledChannelUnavailableExplicitStopWitnesses > 0)
        #expect(coupledReadyDualChannelIsolationWitnesses > 0)
        #expect(coupledReadySoleChannelToUnavailableWitnesses > 0)
        #expect(coupledRetryExposeWithoutResetWitnesses > 0)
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

    @Test("Exhaustive BFS verifies coupled ComputeSniperMachine x ColabPipelineMachine invariants, circuit breakers, window guard, and liveness")
    func verifyCoupledSniperPipelineExhaustiveBFS() throws {
        // Discrete abstract clock epochs mapped onto concrete Dates relative to fixed anchor.
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))

        // 01:00 -> 03:00 daily/once window in UTC; epoch is 22:13:20 UTC, so anchor a deterministic midnight day.
        let baseDay = utc.startOfDay(for: epoch)
        let preWindowNow = baseDay.addingTimeInterval(30 * 60)      // 00:30 (before 01:00)
        let inWindowEarly = baseDay.addingTimeInterval(90 * 60)     // 01:30 (inside 01:00..03:00)
        let inWindowLate = baseDay.addingTimeInterval(150 * 60)     // 02:30 (inside 01:00..03:00)
        let postWindowNow = baseDay.addingTimeInterval(200 * 60)    // 03:20 (past 03:00)

        let scheduleOnce = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .once))
        let scheduleDaily = try #require(SniperWindowSchedule(startMinute: 60, endMinute: 180, recurrence: .daily))
        let tomorrowStart = baseDay.addingTimeInterval(25 * 60 * 60)
        let tomorrowEnd = baseDay.addingTimeInterval(27 * 60 * 60)
        let candidates = [
            SniperCandidate(accelerator: .h100),
            SniperCandidate(accelerator: .a100, require80GB: false)
        ]

        struct JointState: Hashable {
            var sniper: ComputeSniperMachine
            var pipeline: ColabPipelineMachine
            var clockPhase: Int // 0=pre, 1=inEarly, 2=inLate, 3=post
        }

        func dateForPhase(_ phase: Int) -> Date {
            switch phase {
            case 0: return preWindowNow
            case 1: return inWindowEarly
            case 2: return inWindowLate
            default: return postWindowNow
            }
        }

        func bucketDate(_ d: Date) -> Date {
            if d < baseDay.addingTimeInterval(60 * 60) { return preWindowNow }
            if d < baseDay.addingTimeInterval(120 * 60) { return inWindowEarly }
            if d < baseDay.addingTimeInterval(180 * 60) { return inWindowLate }
            return postWindowNow
        }

        func normalizeSniper(_ m: ComputeSniperMachine) -> ComputeSniperMachine {
            let normState: ComputeSniperMachine.State
            switch m.state {
            case .idle:
                normState = .idle
            case .armed(let gen, let sched, let cad, let cands, let maxA, let awake, let s, let e, _):
                let isFutureDay = s > postWindowNow
                normState = .armed(
                    generation: Self.normalizeGen(gen),
                    schedule: sched,
                    cadence: cad,
                    candidates: cands,
                    maxAttempts: maxA,
                    keepMacAwake: awake,
                    windowStartAt: isFutureDay ? tomorrowStart : s,
                    windowEndAt: isFutureDay ? tomorrowEnd : e,
                    remainingToStartSeconds: 1
                )
            case .waiting(let gen, let mode, let cad, let cands, let idx, let att, let maxA, let c429, let c412, let cProxy, let awake, let nextP, let endAt, _, let backoff):
                normState = .waiting(
                    generation: Self.normalizeGen(gen),
                    mode: mode,
                    cadence: cad,
                    candidates: cands,
                    candidateIndex: idx,
                    attempt: min(att, 3),
                    maxAttempts: maxA,
                    consecutive429: min(c429, 3),
                    consecutive412: min(c412, 3),
                    consecutiveProxyErr: min(cProxy, 5),
                    keepMacAwake: awake,
                    nextProbeAt: bucketDate(nextP),
                    windowEndAt: endAt,
                    remainingSeconds: 1,
                    backoff: backoff
                )
            case .probing(let gen, let mode, let cad, let cands, let idx, let att, let maxA, let c429, let c412, let cProxy, let awake, let endAt, let exp):
                normState = .probing(
                    generation: Self.normalizeGen(gen),
                    mode: mode,
                    cadence: cad,
                    candidates: cands,
                    candidateIndex: idx,
                    attempt: min(att, 3),
                    maxAttempts: maxA,
                    consecutive429: min(c429, 3),
                    consecutive412: min(c412, 3),
                    consecutiveProxyErr: min(cProxy, 5),
                    keepMacAwake: awake,
                    windowEndAt: endAt,
                    windowExpiredDuringProbe: exp
                )
            case .stopped(let reason):
                let normReason: ComputeSniperMachine.StopReason = switch reason {
                case .acquired: .acquired
                case .windowExpired: .windowExpired(attempts: 1)
                case .exhausted: .exhausted(attempts: 3)
                case .hardBlocked(let r): .hardBlocked(r)
                case .cancelled: .cancelled
                }
                normState = .stopped(reason: normReason)
            }
            let nextGen: UInt64 = normState.activeGeneration == 1 ? 2 : 1
            return ComputeSniperMachine(state: normState, nextGeneration: nextGen)
        }

        func normalizeJoint(_ j: JointState) -> JointState {
            JointState(
                sniper: normalizeSniper(j.sniper),
                pipeline: Self.normalizePipeline(j.pipeline),
                clockPhase: j.clockPhase
            )
        }

        let initial = normalizeJoint(
            JointState(
                sniper: ComputeSniperMachine(),
                pipeline: ColabPipelineMachine(),
                clockPhase: 0
            )
        )

        var stateToID: [JointState: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var violations = 0
        var deadlocks = 0
        var mutexWitnesses = 0
        var windowExpiryWitnesses = 0
        var circuit429Witnesses = 0
        var cancelingWaitWitnesses = 0
        var busyStartRejectedWitnesses = 0
        var dailyRolloverWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let cur = queue[cursor]
            cursor += 1
            var hasProgress = false

            // Invariant 1 (SniperPipelineMutex): armed/waiting NEVER overlap with busy pipeline
            if (cur.sniper.state.isArmed || cur.sniper.state.isWaiting) && cur.pipeline.isBusy {
                violations += 1
            }
            // Invariant 2 (SniperWindowGuard): windowed mode past windowEndAt is NEVER waiting
            if cur.clockPhase == 3,
               case .waiting(_, .windowed, _, _, _, _, _, _, _, _, _, _, _, _, _) = cur.sniper.state
            {
                violations += 1
            }

            func enqueue(_ nextRaw: JointState, checkLaunchEffect: Bool = false, launched: Bool = false) {
                let next = normalizeJoint(nextRaw)
                if next != cur { hasProgress = true }
                if checkLaunchEffect && launched && next.clockPhase == 3,
                   case .probing(_, .windowed, _, _, _, _, _, _, _, _, _, _, _) = next.sniper.state
                {
                    violations += 1
                }
                if (next.sniper.state.isArmed || next.sniper.state.isWaiting) && next.pipeline.isBusy {
                    violations += 1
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

            // Advance clock monotonically within finite abstract phases (0 -> 1 -> 2 -> 3) and reset at idle
            if cur.clockPhase < 3 {
                var s = cur.sniper
                let nextPhase = cur.clockPhase + 1
                let effs = s.transition(
                    .reconcileClock(
                        generation: nil,
                        now: dateForPhase(nextPhase),
                        pipelineBusy: cur.pipeline.isBusy,
                        calendar: utc
                    )
                )
                var p = cur.pipeline
                var launched = false
                for eff in effs {
                    if case .launchProbe = eff {
                        launched = true
                        _ = p.transition(.startNewRun)
                    }
                }
                if cur.sniper.state.isProbing && nextPhase == 3 {
                    windowExpiryWitnesses += 1
                }
                if case .armed(_, let sched, _, _, _, _, let sStart, _, _) = s.state,
                   sched.recurrence == .daily,
                   sStart > postWindowNow
                {
                    dailyRolloverWitnesses += 1
                }
                enqueue(JointState(sniper: s, pipeline: p, clockPhase: nextPhase), checkLaunchEffect: true, launched: launched)
            }

            // Start immediate, windowed-once, and windowed-daily regardless of pipeline.isBusy
            // (verifies busy pipeline rejects start as safe no-op without violating SniperPipelineMutex).
            if !cur.sniper.state.isActive {
                var sImm = cur.sniper
                let immEffs = sImm.transition(
                    .startImmediate(
                        cadence: .balanced,
                        candidates: candidates,
                        maxAttempts: 3,
                        now: dateForPhase(cur.clockPhase),
                        pipelineBusy: cur.pipeline.isBusy
                    )
                )
                if cur.pipeline.isBusy && immEffs.isEmpty && sImm.state == cur.sniper.state {
                    busyStartRejectedWitnesses += 1
                }
                enqueue(JointState(sniper: sImm, pipeline: cur.pipeline, clockPhase: cur.clockPhase))

                for sched in [scheduleOnce, scheduleDaily] {
                    var sWin = cur.sniper
                    let winEffs = sWin.transition(
                        .startWindowed(
                            schedule: sched,
                            cadence: .balanced,
                            candidates: candidates,
                            maxAttempts: 3,
                            pipelineBusy: cur.pipeline.isBusy,
                            now: dateForPhase(cur.clockPhase),
                            calendar: utc
                        )
                    )
                    if cur.pipeline.isBusy && winEffs.isEmpty && sWin.state == cur.sniper.state {
                        busyStartRejectedWitnesses += 1
                    }
                    var pWin = cur.pipeline
                    var launched = false
                    for eff in winEffs {
                        if case .launchProbe = eff {
                            launched = true
                            _ = pWin.transition(.startNewRun)
                        }
                    }
                    enqueue(JointState(sniper: sWin, pipeline: pWin, clockPhase: cur.clockPhase), checkLaunchEffect: true, launched: launched)
                }
            }

            // Trigger probe when waiting and pipeline is not busy
            if cur.sniper.state.isWaiting {
                var sTrig = cur.sniper
                let effs = sTrig.transition(
                    .triggerNow(
                        now: dateForPhase(cur.clockPhase),
                        pipelineBusy: cur.pipeline.isBusy,
                        calendar: utc
                    )
                )
                var pTrig = cur.pipeline
                var launched = false
                for eff in effs {
                    if case .launchProbe = eff {
                        launched = true
                        _ = pTrig.transition(.startNewRun)
                    }
                }
                enqueue(JointState(sniper: sTrig, pipeline: pTrig, clockPhase: cur.clockPhase), checkLaunchEffect: true, launched: launched)
            }

            // Step pipeline while probing
            if cur.sniper.state.isProbing, let probeGen = cur.sniper.state.activeGeneration {
                let pState = cur.pipeline.state
                switch pState {
                case .preflight(let rid):
                    var pPass = cur.pipeline
                    _ = pPass.transition(.preflightPassed(runID: rid))
                    enqueue(JointState(sniper: cur.sniper, pipeline: pPass, clockPhase: cur.clockPhase))

                    var pFail = cur.pipeline
                    _ = pFail.transition(.preflightFailed(runID: rid))
                    enqueue(JointState(sniper: cur.sniper, pipeline: pFail, clockPhase: cur.clockPhase))

                case .allocating(let rid, let allocAttempt):
                    // Succeed allocation -> drive/bootstrap/ready -> probeSucceeded
                    var pOk = cur.pipeline
                    _ = pOk.transition(.allocationSucceeded(runID: rid, endpoint: "m-s-1", requiresDriveMount: false))
                    _ = pOk.transition(.bootstrapSucceeded(runID: rid))
                    _ = pOk.transition(.exposeSucceeded(runID: rid))
                    var sOk = cur.sniper
                    _ = sOk.transition(.probeSucceeded(generation: probeGen))
                    enqueue(JointState(sniper: sOk, pipeline: pOk, clockPhase: cur.clockPhase))

                    // Succeed allocation -> bootstrap -> exposeFailed -> channelUnavailable (GPU acquired, stays busy & billed!)
                    var pUnavail = cur.pipeline
                    _ = pUnavail.transition(.allocationSucceeded(runID: rid, endpoint: "m-s-1", requiresDriveMount: false))
                    _ = pUnavail.transition(.bootstrapSucceeded(runID: rid))
                    _ = pUnavail.transition(.exposeFailed(runID: rid))
                    var sUnavail = cur.sniper
                    _ = sUnavail.transition(.probeSucceeded(generation: probeGen))
                    enqueue(JointState(sniper: sUnavail, pipeline: pUnavail, clockPhase: cur.clockPhase))

                    // Reject 3rd 40GB VRAM -> .canceling(.newRunBilled, .allocationExhausted)
                    if allocAttempt == 3 {
                        var pCancel = cur.pipeline
                        _ = pCancel.transition(.allocationInsufficientVRAM(runID: rid, rejectedEndpoint: "m-s-40"))
                        cancelingWaitWitnesses += 1
                        enqueue(JointState(sniper: cur.sniper, pipeline: pCancel, clockPhase: cur.clockPhase))
                    } else {
                        var pRetryVRAM = cur.pipeline
                        _ = pRetryVRAM.transition(.allocationInsufficientVRAM(runID: rid, rejectedEndpoint: "m-s-40"))
                        enqueue(JointState(sniper: cur.sniper, pipeline: pRetryVRAM, clockPhase: cur.clockPhase))
                    }

                    // Allocation failures -> pipeline enters .failed(...)
                    for reason in [
                        ColabPipelineFailureReason.allocationCapacity503,
                        .allocationRateLimit429(retryAfterSeconds: nil),
                        .allocationAcceleratorRejected400,
                        .allocationAuthRequired,
                        .allocationProxyTransient
                    ] {
                        var pErr = cur.pipeline
                        _ = pErr.transition(.allocationFailed(runID: rid, reason: reason))
                        enqueue(JointState(sniper: cur.sniper, pipeline: pErr, clockPhase: cur.clockPhase))
                    }

                case .canceling(let rid, _):
                    // Must finish canceling BEFORE sniper consumes outcome (mutex witness)
                    mutexWitnesses += 1
                    var pSettled = cur.pipeline
                    _ = pSettled.transition(.cancelVerified(runID: rid, failureAfterCleanup: nil))
                    enqueue(JointState(sniper: cur.sniper, pipeline: pSettled, clockPhase: cur.clockPhase))

                case .failed(let reason):
                    let outcome = SniperProbeOutcome.fromPipelineFailureReason(reason)
                    var sOut = cur.sniper
                    _ = sOut.transition(
                        .probeOutcome(
                            generation: probeGen,
                            outcome: outcome,
                            now: dateForPhase(cur.clockPhase),
                            calendar: utc
                        )
                    )
                    if case .stopped(reason: .hardBlocked(.rateLimit429CircuitBroken)) = sOut.state {
                        circuit429Witnesses += 1
                    }
                    if case .armed(_, let sched, _, _, _, _, let sStart, _, _) = sOut.state,
                       sched.recurrence == .daily,
                       sStart > postWindowNow
                    {
                        dailyRolloverWitnesses += 1
                    }
                    enqueue(JointState(sniper: sOut, pipeline: cur.pipeline, clockPhase: cur.clockPhase))

                case .ready(let rid, _, _):
                    var pWind = cur.pipeline
                    _ = pWind.transition(.requestWindDown(reason: .manualStop, saveToDrive: false))
                    let wRid = pWind.activeRunID
                    _ = pWind.transition(.windDownVerified(runID: wRid, durationSeconds: 10, costCU: 0.1))
                    _ = pWind.transition(.receiptDismissed)
                    _ = rid
                    enqueue(JointState(sniper: cur.sniper, pipeline: pWind, clockPhase: cur.clockPhase))

                default:
                    break
                }
            }

            // Cancel / Reset / Dismiss liveness paths
            if cur.sniper.state.isActive {
                var sCancel = cur.sniper
                _ = sCancel.transition(.cancel)
                enqueue(JointState(sniper: sCancel, pipeline: cur.pipeline, clockPhase: cur.clockPhase))
            }
            if case .stopped = cur.sniper.state {
                var sIdle = cur.sniper
                _ = sIdle.transition(.dismissToIdle)
                enqueue(JointState(sniper: sIdle, pipeline: cur.pipeline, clockPhase: cur.clockPhase))
            }
            if cur.pipeline.isBusy {
                var pClean = cur.pipeline
                switch pClean.state {
                case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching:
                    _ = pClean.transition(.requestCancel)
                case .ready, .recoveringTunnel, .channelUnavailable:
                    _ = pClean.transition(.requestWindDown(reason: .manualStop, saveToDrive: false))
                case .windingDown(let rid, _, _):
                    _ = pClean.transition(.windDownVerified(runID: rid, durationSeconds: 5, costCU: 0.1))
                case .canceling(let rid, _):
                    _ = pClean.transition(.cancelVerified(runID: rid, failureAfterCleanup: nil))
                case .receipt:
                    _ = pClean.transition(.receiptDismissed)
                case .idle, .sessionLost, .failed:
                    break
                }
                enqueue(JointState(sniper: cur.sniper, pipeline: pClean, clockPhase: cur.clockPhase))
            } else if cur.pipeline.state != .idle {
                var pReset = cur.pipeline
                _ = pReset.transition(.resetToIdle)
                enqueue(JointState(sniper: cur.sniper, pipeline: pReset, clockPhase: cur.clockPhase))
            }
            if !cur.sniper.state.isActive && cur.pipeline.state == .idle && cur.clockPhase > 0 {
                enqueue(JointState(sniper: cur.sniper, pipeline: cur.pipeline, clockPhase: 0))
            }

            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness: every reachable state can return to (sniper == .idle, pipeline == .idle)
        var canReachClean = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.sniper.state == .idle && st.pipeline.state == .idle {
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
        #expect(canReachClean.count == queue.count, "Every reachable coupled Sniper x Pipeline state must reach clean idle")
        #expect(queue.count >= 50)
        #expect(mutexWitnesses > 0)
        #expect(windowExpiryWitnesses > 0)
        #expect(circuit429Witnesses > 0)
        #expect(cancelingWaitWitnesses > 0)
        #expect(busyStartRejectedWitnesses > 0)
        #expect(dailyRolloverWitnesses > 0)
    }

    // MARK: - 11. ColabModelSwapMachine Exhaustive BFS (Preserve-GPU-First & Orthogonal Safety)

    private static func normalizeModelSwap(_ machine: ColabModelSwapMachine) -> ColabModelSwapMachine {
        let normalizedState: ColabModelSwapMachine.State
        switch machine.state {
        case .idle:
            normalizedState = .idle
        case .swapping(let rid, let sid, let target, let stage, let still, let prev):
            normalizedState = .swapping(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target,
                stage: stage,
                oldModelStillServing: still,
                previousConfig: prev
            )
        case .canceling(let rid, let sid, let target, let still, let prev):
            normalizedState = .canceling(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target,
                oldModelStillServing: still,
                previousConfig: prev
            )
        case .succeeded(let rid, let sid, let target):
            normalizedState = .succeeded(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target
            )
        case .failed(let rid, let sid, let target, let reason, let still, let prev):
            normalizedState = .failed(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target,
                reason: reason,
                oldModelStillServing: still,
                previousConfig: prev
            )
        }
        let next: UInt64 = normalizedState.activeSwapID == 1 ? 2 : 1
        return ColabModelSwapMachine(state: normalizedState, nextSwapID: next)
    }

    @Test("BFS 11: ColabModelSwapMachine reaches all 5 states, 3 stages & 8 failure reasons, proves SwapNeverStopsGPU, OldModelServingMonotonic, SwapOnlyWhenPipelineRunning, NoStuckCanceling, stale-(runID,swapID) isolation, deadlock freedom & reverse-BFS liveness")
    func verifyColabModelSwapMachineExhaustiveBFS() {
        let prevConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        let targetNew = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            customModelRepoID: nil,
            quantization: .q6_K,
            displayName: "Qwen2.5-14B"
        )
        let notebookConfig = ComputeDraftConfig.defaultConfig(for: .notebook)
        let comfyTarget = ComputeModelSwapTarget(
            recipe: .comfyui,
            modelID: "sdxl",
            customModelRepoID: nil,
            quantization: .auto,
            displayName: "SDXL 1.0"
        )

        let ids: [UInt64] = [1, 2]
        var events: [ColabModelSwapMachine.Event] = [
            .requestCancel,
            .dismissFailure,
            .abortForPipelineExit,
            // Guard-rejection probes (must always be strict no-ops)
            .startSwap(runID: 0, target: targetNew, previousConfig: prevConfig, pipelineIsRunning: true),
            .startSwap(runID: 1, target: targetNew, previousConfig: prevConfig, pipelineIsRunning: false),
            .startSwap(runID: 1, target: comfyTarget, previousConfig: prevConfig, pipelineIsRunning: true),
            .startSwap(runID: 1, target: ComputeModelSwapTarget.fromConfig(notebookConfig), previousConfig: notebookConfig, pipelineIsRunning: true)
        ]

        for rid in ids {
            events.append(.startSwap(runID: rid, target: targetNew, previousConfig: prevConfig, pipelineIsRunning: true))
            events.append(.restorePreviousModel(runID: rid, pipelineIsRunning: true))
            events.append(.restorePreviousModel(runID: rid, pipelineIsRunning: false))
            for sid in ids {
                for stage in ColabModelSwapMachine.Stage.allCases {
                    events.append(.progressUpdated(runID: rid, swapID: sid, stage: stage, oldServerStopped: false))
                    events.append(.progressUpdated(runID: rid, swapID: sid, stage: stage, oldServerStopped: true))
                }
                events.append(.swapSucceeded(runID: rid, swapID: sid))
                for reason in ColabModelSwapMachine.FailureReason.allCases {
                    events.append(.swapFailed(runID: rid, swapID: sid, reason: reason, oldServerStopped: false))
                    events.append(.swapFailed(runID: rid, swapID: sid, reason: reason, oldServerStopped: true))
                }
                events.append(.cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: true))
                events.append(.cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: false))
                events.append(.successHitstopElapsed(runID: rid, swapID: sid))
            }
        }

        let initial = Self.normalizeModelSwap(ColabModelSwapMachine())
        var stateToID: [ColabModelSwapMachine: Int] = [initial: 0]
        var queue: [ColabModelSwapMachine] = [initial]
        var reverseAdj: [[Int]] = [[]]

        var reachedStateTags = Set<String>()
        var reachedStages = Set<ColabModelSwapMachine.Stage>()
        var reachedReasons = Set<ColabModelSwapMachine.FailureReason>()
        var edges = 0
        var violations = 0
        var deadlocks = 0

        // Anti-vacuous witness counters
        var staleCallbacksDropped = 0
        var concurrentStartRejected = 0
        var invalidStartRejected = 0
        var monotonicOldStoppedWitnesses = 0
        var cancelToIdleWitnesses = 0
        var cancelToFailedRestoreWitnesses = 0
        var restoreStartedWitnesses = 0
        var swapSucceededWitnesses = 0
        var cancelLateCommitWitnesses = 0
        var pipelineExitAbortBusyWitnesses = 0
        var cancelingEscapeWitnesses = 0

        func stateTag(_ s: ColabModelSwapMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .swapping: return "swapping"
            case .canceling: return "canceling"
            case .succeeded: return "succeeded"
            case .failed: return "failed"
            }
        }

        func verifyEffectNeverReleasesGPUOrTunnel(_ effect: ColabModelSwapMachine.Effect) -> Bool {
            // Exhaustive switch guarantees at compile time that NO GPU stop / unassign / tunnel close effect exists.
            switch effect {
            case .executeModelSwap,
                 .cancelSwapTask,
                 .commitSwappedConfig,
                 .rebindCodingAgents,
                 .scheduleSuccessHitstop:
                return true
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            reachedStateTags.insert(stateTag(current.state))

            if case .swapping(_, _, _, let stage, let still, _) = current.state {
                reachedStages.insert(stage)
                // Structural invariant: non-downloading stages NEVER claim oldModelStillServing == true
                if stage != .downloading && still {
                    violations += 1
                }
            }
            if case .failed(_, _, _, let reason, let still, _) = current.state {
                reachedReasons.insert(reason)
                if reason == .sessionLost404 && current.canRestorePreviousModel {
                    violations += 1
                }
                if still && current.canRestorePreviousModel {
                    violations += 1
                }
            }

            var hasProgress = false
            var cancelingHasEscape = false

            for event in events {
                edges += 1
                var nextMachine = current
                let effects = nextMachine.transition(event)
                let normalizedNext = Self.normalizeModelSwap(nextMachine)

                if normalizedNext.state != current.state {
                    hasProgress = true
                }

                // Invariant 1 (SwapNeverStopsGPU): Every effect is strictly non-destructive to GPU & tunnels
                for effect in effects where !verifyEffectNeverReleasesGPUOrTunnel(effect) {
                    violations += 1
                }

                // Invariant 2 (OldModelServingMonotonic): Within the same swapID, oldModelStillServing NEVER flips false -> true
                if current.activeSwapID > 0,
                   nextMachine.activeSwapID == current.activeSwapID,
                   current.isBusy || current.failureReason != nil,
                   nextMachine.isBusy || nextMachine.failureReason != nil
                {
                    if !current.oldModelStillServing {
                        monotonicOldStoppedWitnesses += 1
                        if nextMachine.oldModelStillServing {
                            violations += 1
                        }
                    }
                }

                // Stage monotonicity within the same swap
                if case .swapping(_, let curSID, _, let curStage, _, _) = current.state,
                   case .swapping(_, let nextSID, _, let nextStage, _, _) = nextMachine.state,
                   curSID == nextSID
                {
                    let stageRank: (ColabModelSwapMachine.Stage) -> Int = { s in
                        switch s {
                        case .downloading: return 0
                        case .restartingServer: return 1
                        case .healthChecking: return 2
                        }
                    }
                    if stageRank(nextStage) < stageRank(curStage) {
                        violations += 1
                    }
                }

                // Invariant 3: Concurrent swap prevention & invalid start rejection
                if case .startSwap(let rid, let target, let prev, let running) = event {
                    if !running || rid == 0 || !prev.recipe.supportsModelHotSwap || target.recipe != prev.recipe {
                        invalidStartRejected += 1
                        if nextMachine.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    } else if current.isBusy {
                        concurrentStartRejected += 1
                        if nextMachine.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    }
                }

                // Invariant 4: Stale (runID, swapID) isolation
                let isStaleCallback: Bool = {
                    switch event {
                    case .progressUpdated(let r, let s, _, _),
                         .swapSucceeded(let r, let s),
                         .swapFailed(let r, let s, _, _),
                         .cancelCompleted(let r, let s, _),
                         .successHitstopElapsed(let r, let s):
                        return current.activeSwapID == 0 || r != current.activeRunID || s != current.activeSwapID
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

                // Invariant 5: swapSucceeded (from .swapping OR .canceling late-commit) emits exact commit + rebind + hitstop effects
                if case .swapSucceeded(let r, let s) = event {
                    let matched: (UInt64, UInt64, ComputeModelSwapTarget, Bool)? = switch current.state {
                    case .swapping(let curRID, let curSID, let curTarget, _, _, _) where r == curRID && s == curSID:
                        (curRID, curSID, curTarget, false)
                    case .canceling(let curRID, let curSID, let curTarget, _, _) where r == curRID && s == curSID:
                        (curRID, curSID, curTarget, true)
                    default:
                        nil
                    }
                    if let (curRID, curSID, curTarget, fromCanceling) = matched {
                        swapSucceededWitnesses += 1
                        if fromCanceling {
                            cancelLateCommitWitnesses += 1
                            cancelingHasEscape = true
                        }
                        let expected: [ColabModelSwapMachine.Effect] = [
                            .commitSwappedConfig(runID: curRID, target: curTarget),
                            .rebindCodingAgents(runID: curRID),
                            .scheduleSuccessHitstop(runID: curRID, swapID: curSID)
                        ]
                        if nextMachine.state != .succeeded(runID: curRID, swapID: curSID, target: curTarget)
                            || effects != expected
                        {
                            violations += 1
                        }
                    }
                }

                // Invariant 6: NoStuckCanceling & accurate cancelCompleted outcome
                if case .canceling(let curRID, let curSID, _, let recStill, _) = current.state {
                    if case .cancelCompleted(let r, let s, let reportedStill) = event, r == curRID && s == curSID {
                        cancelingHasEscape = true
                        let effectiveStill = recStill && reportedStill
                        if effectiveStill {
                            cancelToIdleWitnesses += 1
                            if nextMachine.state != .idle || !effects.isEmpty {
                                violations += 1
                            }
                        } else {
                            cancelToFailedRestoreWitnesses += 1
                            if case .failed(curRID, curSID, _, .canceledAfterOldStopped, false, _) = nextMachine.state,
                               nextMachine.canRestorePreviousModel,
                               effects.isEmpty
                            {
                                // valid
                            } else {
                                violations += 1
                            }
                        }
                    }
                    if case .abortForPipelineExit = event {
                        cancelingHasEscape = true
                    }
                }

                // Invariant 7: restorePreviousModel starts with oldModelStillServing == false
                if case .restorePreviousModel(let r, let running) = event {
                    if current.canRestorePreviousModel && running && r == current.activeRunID {
                        restoreStartedWitnesses += 1
                        if case .swapping(r, _, _, .downloading, false, _) = nextMachine.state,
                           effects.count == 1,
                           case .executeModelSwap(r, _, _, _) = effects[0]
                        {
                            // valid
                        } else {
                            violations += 1
                        }
                    } else if nextMachine.state != current.state || !effects.isEmpty {
                        violations += 1
                    }
                }

                // Invariant 8: abortForPipelineExit always returns to .idle and cancels iff busy
                if case .abortForPipelineExit = event {
                    if nextMachine.state != .idle {
                        violations += 1
                    }
                    if current.isBusy {
                        pipelineExitAbortBusyWitnesses += 1
                        if effects != [.cancelSwapTask(runID: current.activeRunID, swapID: current.activeSwapID)] {
                            violations += 1
                        }
                    } else if !effects.isEmpty {
                        violations += 1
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

            if current.isCanceling {
                if cancelingHasEscape {
                    cancelingEscapeWitnesses += 1
                } else {
                    violations += 1
                }
            }
            if !hasProgress {
                deadlocks += 1
            }
        }

        // Reverse-BFS liveness: EVERY reachable state can return to `.idle` in bounded steps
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
        #expect(canReachIdle.count == queue.count, "Every reachable ColabModelSwapMachine state must have a bounded path back to .idle")
        #expect(reachedStateTags.count == 5, "All 5 explicit swap states must be reachable (found \(reachedStateTags.count))")
        #expect(reachedStages.count == ColabModelSwapMachine.Stage.allCases.count, "All 3 swap stages must be reachable")
        #expect(reachedReasons.count == ColabModelSwapMachine.FailureReason.allCases.count, "All 8 swap failure reasons must be reachable")
        #expect(queue.count >= 25, "Anti-vacuous guard: expected >= 25 reachable swap states (got \(queue.count))")
        #expect(edges >= 1_000, "Anti-vacuous guard: expected >= 1000 explored edges (got \(edges))")
        #expect(staleCallbacksDropped > 0)
        #expect(concurrentStartRejected > 0)
        #expect(invalidStartRejected > 0)
        #expect(monotonicOldStoppedWitnesses > 0)
        #expect(cancelToIdleWitnesses > 0)
        #expect(cancelToFailedRestoreWitnesses > 0)
        #expect(restoreStartedWitnesses > 0)
        #expect(swapSucceededWitnesses > 0)
        #expect(cancelLateCommitWitnesses > 0)
        #expect(pipelineExitAbortBusyWitnesses > 0)
        #expect(cancelingEscapeWitnesses > 0)
    }

    @Test("BFS 12: Coupled ColabPipelineMachine x ColabModelSwapMachine proves SwapOnlyWhenPipelineRunning, orthogonal Preserve-GPU-First across ready/recoveringTunnel/channelUnavailable, and clean pipeline-exit abort liveness")
    func verifyCoupledColabPipelineAndModelSwapBFS() {
        struct JointState: Hashable {
            let pipeline: ColabPipelineMachine
            let swap: ColabModelSwapMachine
        }

        let prevConfig = ComputeDraftConfig.defaultConfig(for: .llm)
        let targetNew = ComputeModelSwapTarget(
            recipe: .llm,
            modelID: "qwen25-14b",
            customModelRepoID: nil,
            quantization: .q4_K_M,
            displayName: "Qwen2.5-14B"
        )

        func normalizeJoint(_ j: JointState) -> JointState {
            JointState(
                pipeline: Self.normalizePipeline(j.pipeline),
                swap: Self.normalizeModelSwap(j.swap)
            )
        }

        let initial = normalizeJoint(JointState(pipeline: ColabPipelineMachine(), swap: ColabModelSwapMachine()))
        var stateToID: [JointState: Int] = [initial: 0]
        var queue = [initial]
        var reverseAdj: [[Int]] = [[]]
        var violations = 0
        var deadlocks = 0

        var swapWhileReadyWitnesses = 0
        var swapWhileChannelUnavailableWitnesses = 0
        var swapWhileRecoveringWitnesses = 0
        var abortOnWindDownWitnesses = 0
        var abortOnSessionLostWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let cur = queue[cursor]
            cursor += 1
            var hasProgress = false

            // Joint invariant: swap is NEVER busy when pipeline is not running!
            if cur.swap.isBusy && (!cur.pipeline.isRunning || cur.swap.activeRunID != cur.pipeline.activeRunID) {
                violations += 1
            }

            func enqueue(_ nextRaw: JointState) {
                let next = normalizeJoint(nextRaw)
                if next != cur { hasProgress = true }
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

            func stepPipeline(_ event: ColabPipelineMachine.Event) {
                var p = cur.pipeline
                let wasRunning = p.isRunning
                _ = p.transition(event)
                var s = cur.swap
                if wasRunning && !p.isRunning && s.state != .idle {
                    let abortEffs = s.transition(.abortForPipelineExit)
                    if cur.swap.isBusy && abortEffs.isEmpty {
                        violations += 1
                    }
                    if case .windingDown = p.state {
                        abortOnWindDownWitnesses += 1
                    }
                    if case .sessionLost = p.state {
                        abortOnSessionLostWitnesses += 1
                    }
                }
                enqueue(JointState(pipeline: p, swap: s))
            }

            // Pipeline transitions covering startup -> running (ready / recoveringTunnel / channelUnavailable) -> teardown
            switch cur.pipeline.state {
            case .idle:
                stepPipeline(.startNewRun)
            case .preflight(let rid):
                stepPipeline(.preflightPassed(runID: rid))
            case .allocating(let rid, _):
                stepPipeline(.allocationSucceeded(runID: rid, endpoint: "m-s-swap-gpu", requiresDriveMount: false))
            case .bootstrapping(let rid, _, _):
                stepPipeline(.bootstrapSucceeded(runID: rid))
            case .exposing(let rid, _):
                stepPipeline(.exposeSucceeded(runID: rid))
                stepPipeline(.exposeFailed(runID: rid))
            case .ready(let rid, _, let confirm):
                if confirm { stepPipeline(.readyConfirmationElapsed(runID: rid)) }
                stepPipeline(.tunnelDropped(runID: rid, manual: false))
                stepPipeline(.exposeFailed(runID: rid))
                stepPipeline(.requestWindDown(reason: .manualStop, saveToDrive: false))
                stepPipeline(.remoteSessionLost404(runID: rid, costCU: 1.0))
            case .recoveringTunnel(let rid, _, _):
                stepPipeline(.tunnelRecovered(runID: rid))
                stepPipeline(.requestWindDown(reason: .manualStop, saveToDrive: false))
            case .channelUnavailable(let rid, _):
                stepPipeline(.exposeSucceeded(runID: rid))
                stepPipeline(.requestWindDown(reason: .manualStop, saveToDrive: false))
            case .windingDown(let rid, _, _):
                stepPipeline(.windDownVerified(runID: rid, durationSeconds: 30, costCU: 0.2))
            case .receipt:
                stepPipeline(.receiptDismissed)
            case .sessionLost, .failed:
                stepPipeline(.resetToIdle)
            default:
                break
            }

            // Model swap transitions (pipeline MUST remain completely untouched by every swap event!)
            let rid = cur.pipeline.activeRunID
            let sid = cur.swap.activeSwapID
            let swapEvents: [ColabModelSwapMachine.Event] = [
                .startSwap(runID: rid, target: targetNew, previousConfig: prevConfig, pipelineIsRunning: cur.pipeline.isRunning),
                .progressUpdated(runID: rid, swapID: sid, stage: .restartingServer, oldServerStopped: true),
                .progressUpdated(runID: rid, swapID: sid, stage: .healthChecking, oldServerStopped: true),
                .swapSucceeded(runID: rid, swapID: sid),
                .swapFailed(runID: rid, swapID: sid, reason: .downloadFailed, oldServerStopped: false),
                .swapFailed(runID: rid, swapID: sid, reason: .serverStartOrOOMFailed, oldServerStopped: true),
                .requestCancel,
                .cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: true),
                .cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: false),
                .restorePreviousModel(runID: rid, pipelineIsRunning: cur.pipeline.isRunning),
                .successHitstopElapsed(runID: rid, swapID: sid),
                .dismissFailure
            ]
            for ev in swapEvents {
                var s = cur.swap
                let effs = s.transition(ev)
                if cur.pipeline.isRunning && s.isSwapping {
                    switch cur.pipeline.state {
                    case .ready: swapWhileReadyWitnesses += 1
                    case .recoveringTunnel: swapWhileRecoveringWitnesses += 1
                    case .channelUnavailable: swapWhileChannelUnavailableWitnesses += 1
                    default: break
                    }
                }
                // Swap events NEVER emit GPU stop effects or alter pipeline billing state
                if !cur.pipeline.isRunning && !effs.isEmpty && s.isBusy {
                    violations += 1
                }
                enqueue(JointState(pipeline: cur.pipeline, swap: s))
            }

            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS liveness to clean (.idle, .idle)
        var canReachClean = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where st.pipeline.state == .idle && st.swap.state == .idle {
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
        #expect(canReachClean.count == queue.count, "Every reachable coupled Pipeline x ModelSwap state must reach clean (.idle, .idle)")
        #expect(queue.count >= 40)
        #expect(swapWhileReadyWitnesses > 0)
        #expect(swapWhileRecoveringWitnesses > 0)
        #expect(swapWhileChannelUnavailableWitnesses > 0)
        #expect(abortOnWindDownWitnesses > 0)
        #expect(abortOnSessionLostWitnesses > 0)
    }
}
