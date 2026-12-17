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
        case .workloadFailed(let runID, let endpoint, let reason, let afterBootstrap):
            normalizedState = .workloadFailed(
                runID: normalizeGen(runID),
                endpoint: endpoint,
                reason: reason,
                afterBootstrap: afterBootstrap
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
        case .parkedForShuttle(let endpoint, let keepaliveActive, let leaseEpoch):
            normalizedState = .parkedForShuttle(
                endpoint: endpoint,
                keepaliveActive: keepaliveActive,
                leaseEpoch: min(max(leaseEpoch, 0), 2)
            )
        case .handedOff(let endpoint, let toDeviceName, let leaseEpoch):
            normalizedState = .handedOff(
                endpoint: endpoint,
                toDeviceName: toDeviceName,
                leaseEpoch: min(max(leaseEpoch, 0), 2)
            )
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
            nextCloudflareGeneration: nextCF,
            backgroundReconnectAttempt: machine.backgroundReconnectAttempt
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

    // MARK: - 1. ColabPipelineMachine Exhaustive BFS (18 States + Preserve-GPU-First + HA Phase 0/1 + Mode A Shuttle)

    @Test("BFS 1: ColabPipelineMachine reaches all 18 states, proves Preserve-GPU-First, Mode A shuttle non-destructive park/handoff fencing (zero guard stop, zero handedOff stop, zero auto-reconnect), anti-double-open, cancel-reattach safety, ready-hitstop preemption, no-orphan-billing, stale-runID immunity, deadlock freedom & reverse-BFS liveness")
    func verifyColabPipelineMachineExhaustiveBFS() {
        let ep = "m-s-ep1"
        let validStopToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep)
        let guardStopToken = UserReleaseToken(source: .explicitGuardShutdown, endpoint: ep)
        let wrongEndpointToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: "m-s-other")
        let runIDs: [UInt64] = [1, 2]
        var events: [ColabPipelineMachine.Event] = [
            .startNewRun,
            .startReattach(endpoint: ep, origin: .externalTakeover),
            .startReattach(endpoint: ep, origin: .appRestartRecovery),
            .parkForShuttle(keepaliveActive: true, leaseEpoch: 1),
            .parkForShuttle(keepaliveActive: false, leaseEpoch: 2),
            .yieldToRemoteOwner(toDeviceName: "Mac-B", leaseEpoch: 2),
            .yieldToRemoteOwner(toDeviceName: "Mac-Stale", leaseEpoch: 1),
            .resumeFromShuttle(endpoint: ep),
            .takeoverFromShuttle(endpoint: ep),
            .remoteSessionLost404(runID: 0, costCU: 1.0),
            .requestExplicitStop(token: validStopToken, reason: .manualStop, saveToDrive: true),
            .requestExplicitStop(token: guardStopToken, reason: .maxRunLimitReached, saveToDrive: false),
            .requestExplicitStop(token: wrongEndpointToken, reason: .manualStop, saveToDrive: false),
            .requestWindDown(reason: .balanceFloorReached, saveToDrive: false),
            .requestWindDown(reason: .errorCleanup, saveToDrive: false),
            .requestCancel,
            .prepareForAppTermination,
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
                .retryBootstrap(runID: rid),
                .retryDriveMount(runID: rid),
                .exposeSucceeded(runID: rid),
                .exposeFailed(runID: rid),
                .retryExpose(runID: rid),
                .forceReconnectNow(runID: rid),
                .backgroundReconnectTick(runID: rid),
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
        var billedPlainCancelBlockedWitnesses = 0
        var wrongTokenStopBlockedWitnesses = 0
        var errorCleanupWindDownBlockedWitnesses = 0
        var appTerminationLocalOnlyWitnesses = 0
        var readyHitstopPreemptedWitnesses = 0
        var reconnectExhaustedWitnesses = 0
        var doubleOpenRejectedWitnesses = 0
        var preStopTunnelLockWitnesses = 0
        var reattachFromTerminalWitnesses = 0
        var reattachBannerReleaseWitnesses = 0
        var reattachTransientToUnavailableWitnesses = 0
        var exposingLossWitnesses = 0
        var cancelUnverifiedKindsWitnessed = Set<String>()
        var thirdVRAMVerifiedStopWitnesses = 0
        var sameRunIDLateAllocWitnesses = 0
        var driveTimeoutPreservedGPUWitnesses = 0
        var bootstrapFailedPreservedGPUWitnesses = 0
        var workloadFailedRetryBootstrapWitnesses = 0
        var workloadFailedRetryDriveWitnesses = 0
        var workloadFailedRetryDriveAfterBootstrapWitnesses = 0
        var workloadFailedSkipDriveBeforeBootstrapWitnesses = 0
        var workloadFailedSkipDriveAfterBootstrapWitnesses = 0
        var workloadFailedExplicitStopWitnesses = 0
        var comfyDriveFirstWitnesses = 0
        var deferredDriveBootstrapWitnesses = 0
        var deferredDriveMountEnterWitnesses = 0
        var deferredDriveMountExitWitnesses = 0
        var preserveGPUOnExposeFailedWitnesses = 0
        var channelUnavailableDirectRecoverWitnesses = 0
        var channelUnavailableRetryExposeWitnesses = 0
        var channelUnavailableForceReconnectWitnesses = 0
        var channelUnavailableBackgroundTickWitnesses = 0
        var channelUnavailableExplicitStopWitnesses = 0
        var channelUnavailable404Witnesses = 0
        var exposingWindDownWitnesses = 0
        var recoveringExposeSucceededWitnesses = 0
        var readySoleChannelUnavailableWitnesses = 0
        var parkForShuttleWitnesses = 0
        var reattachingParkForShuttleWitnesses = 0
        var yieldToRemoteOwnerWitnesses = 0
        var staleShuttleEpochBlockedWitnesses = 0
        var shuttleGuardShutdownBlockedWitnesses = 0
        var handedOffManualStopBlockedWitnesses = 0
        var shuttleResumeWitnesses = 0
        var shuttleTakeoverWitnesses = 0
        var handedOffResetWitnesses = 0

        func stateTag(_ s: ColabPipelineMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .preflight: return "preflight"
            case .allocating: return "allocating"
            case .mountingDrive: return "mountingDrive"
            case .bootstrapping: return "bootstrapping"
            case .workloadFailed: return "workloadFailed"
            case .exposing: return "exposing"
            case .channelUnavailable: return "channelUnavailable"
            case .ready: return "ready"
            case .recoveringTunnel: return "recoveringTunnel"
            case .reattaching: return "reattaching"
            case .parkedForShuttle: return "parkedForShuttle"
            case .handedOff: return "handedOff"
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

            // Mode A shuttle states: non-billing, zero auto-reconnect, zero guard shutdown, activeRunID == 0, non-nil endpoint.
            if current.isParkedForShuttle || current.isHandedOff {
                if current.isBilling
                    || current.isRemoteBilled
                    || current.allowsAutoTunnelReconnect
                    || current.allowsGuardShutdown
                    || current.isStarting
                    || current.isRunning
                    || !current.isBusy
                    || current.activeRunID != 0
                    || current.activeEndpoint != ep
                {
                    violations += 1
                }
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
                    case .requestWindDown(let reason, _) where reason != .errorCleanup:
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
                    case .requestExplicitStop(let token, let reason, _) where reason != .errorCleanup && token.authorizes(endpoint: activeEP):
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

                // Invariant 1c-bis: `.reattaching` non-404 failure enters `.channelUnavailable` preserving GPU & endpoint
                if case .reattaching(let activeID, let activeEP, let origin) = current.state,
                   case .reattachFailed(let rid, false) = event, rid == activeID {
                    reattachTransientToUnavailableWitnesses += 1
                    let expectedEffects: [ColabPipelineMachine.Effect] = origin == .externalTakeover ? [.markExternalSessionTakenOver(endpoint: activeEP)] : []
                    if nextMachine.state != .channelUnavailable(runID: activeID, endpoint: activeEP)
                        || !nextMachine.isBilling
                        || nextMachine.activeEndpoint != activeEP
                        || effects != expectedEffects
                    {
                        violations += 1
                    }
                }

                // Invariant 1c-ter: `.prepareForAppTermination` NEVER emits stop/unassign/lockTunnelClosed
                if case .prepareForAppTermination = event, current.state != .idle {
                    appTerminationLocalOnlyWitnesses += 1
                    let hasDestructive = effects.contains {
                        switch $0 {
                        case .stopAndVerifySession, .lockTunnelClosed, .releaseRejectedEndpoint, .releaseRejectedEndpointAndRetryAllocate, .abortAllocationAndReconcile:
                            return true
                        default:
                            return false
                        }
                    }
                    if nextMachine.state != .idle
                        || hasDestructive
                        || !effects.contains(.detachLocalOnlyForTermination(endpoint: current.activeEndpoint))
                    {
                        violations += 1
                    }
                }

                // Invariant 1c-quater: `.requestWindDown(.errorCleanup)` and mismatched `UserReleaseToken` are ALWAYS rejected
                if case .requestWindDown(.errorCleanup, _) = event {
                    errorCleanupWindDownBlockedWitnesses += 1
                    if nextMachine.state != current.state || !effects.isEmpty {
                        violations += 1
                    }
                }
                if case .requestExplicitStop(let token, _, _) = event,
                   let activeEP = current.activeEndpoint,
                   !token.authorizes(endpoint: activeEP) {
                    wrongTokenStopBlockedWitnesses += 1
                    if nextMachine.state != current.state || !effects.isEmpty {
                        violations += 1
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
                    case .forceReconnectNow(let rid) where rid == activeID:
                        channelUnavailableForceReconnectWitnesses += 1
                        if nextMachine.state != .recoveringTunnel(runID: activeID, endpoint: activeEP, attempt: 1)
                            || effects != [.reconnectTunnel(runID: activeID, endpoint: activeEP, attempt: 1, manual: true)]
                        {
                            violations += 1
                        }
                    case .backgroundReconnectTick(let rid) where rid == activeID:
                        channelUnavailableBackgroundTickWitnesses += 1
                        if nextMachine.state != .recoveringTunnel(runID: activeID, endpoint: activeEP, attempt: ColabPipelineMachine.maxTunnelReconnectAttempts)
                            || effects != [.reconnectTunnel(runID: activeID, endpoint: activeEP, attempt: ColabPipelineMachine.maxTunnelReconnectAttempts, manual: false)]
                        {
                            violations += 1
                        }
                    case .requestWindDown(let reason, _) where reason != .errorCleanup:
                        channelUnavailableExplicitStopWitnesses += 1
                        let hasStop = effects.contains {
                            if case .stopAndVerifySession = $0 { return true }
                            return false
                        }
                        if !hasStop || !effects.contains(.lockTunnelClosed(endpoint: activeEP)) {
                            violations += 1
                        }
                    case .requestExplicitStop(let token, let reason, _) where reason != .errorCleanup && token.authorizes(endpoint: activeEP):
                        channelUnavailableExplicitStopWitnesses += 1
                        let hasStop = effects.contains {
                            if case .stopAndVerifySession = $0 { return true }
                            return false
                        }
                        if !hasStop || !effects.contains(.lockTunnelClosed(endpoint: activeEP)) {
                            violations += 1
                        }
                    case .requestCancel:
                        billedPlainCancelBlockedWitnesses += 1
                        if nextMachine.state != current.state || !effects.isEmpty {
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

                // Invariant 1f (Phase 0 Preserve-GPU-First): `.driveMountTimedOut` & `.bootstrapFailed` enter `.workloadFailed` (NEVER auto-unassign GPU!)
                // and preserve `afterBootstrap` across Drive mount timeout, retry, and skip so running workloads are never killed!
                if case .mountingDrive(let activeID, let activeEP, let afterBootstrap) = current.state,
                   case .driveMountTimedOut(let rid) = event,
                   rid == activeID {
                    driveTimeoutPreservedGPUWitnesses += 1
                    if nextMachine.state != .workloadFailed(runID: activeID, endpoint: activeEP, reason: .driveMountTimedOut, afterBootstrap: afterBootstrap)
                        || !effects.isEmpty
                        || !nextMachine.isBilling
                        || nextMachine.activeEndpoint != activeEP
                    {
                        violations += 1
                    }
                }
                if case .bootstrapping(let activeID, let activeEP, _) = current.state,
                   case .bootstrapFailed(let rid) = event,
                   rid == activeID {
                    bootstrapFailedPreservedGPUWitnesses += 1
                    if nextMachine.state != .workloadFailed(runID: activeID, endpoint: activeEP, reason: .bootstrapFailed, afterBootstrap: false)
                        || !effects.isEmpty
                        || !nextMachine.isBilling
                        || nextMachine.activeEndpoint != activeEP
                    {
                        violations += 1
                    }
                }
                if case .workloadFailed(let activeID, let activeEP, let failReason, let afterBootstrap) = current.state {
                    if !current.isBilling || !current.isBusy || !current.isWorkloadFailed || current.isRunning {
                        violations += 1
                    }
                    switch event {
                    case .retryBootstrap(let rid) where rid == activeID:
                        workloadFailedRetryBootstrapWitnesses += 1
                        if nextMachine.state != .bootstrapping(runID: activeID, endpoint: activeEP, pendingDriveMount: false)
                            || effects != [.startBootstrapWorkload(runID: activeID, endpoint: activeEP)]
                        {
                            violations += 1
                        }
                    case .retryDriveMount(let rid) where rid == activeID && failReason == .driveMountTimedOut:
                        workloadFailedRetryDriveWitnesses += 1
                        if afterBootstrap { workloadFailedRetryDriveAfterBootstrapWitnesses += 1 }
                        if nextMachine.state != .mountingDrive(runID: activeID, endpoint: activeEP, afterBootstrap: afterBootstrap)
                            || effects != [.startDriveMount(runID: activeID, endpoint: activeEP)]
                        {
                            violations += 1
                        }
                    case .driveMountSkipped(let rid) where rid == activeID && failReason == .driveMountTimedOut:
                        if afterBootstrap {
                            workloadFailedSkipDriveAfterBootstrapWitnesses += 1
                            if nextMachine.state != .exposing(runID: activeID, endpoint: activeEP)
                                || effects != [.openTunnel(runID: activeID, endpoint: activeEP)]
                            {
                                violations += 1
                            }
                        } else {
                            workloadFailedSkipDriveBeforeBootstrapWitnesses += 1
                            if nextMachine.state != .bootstrapping(runID: activeID, endpoint: activeEP, pendingDriveMount: false)
                                || effects != [.startBootstrapWorkload(runID: activeID, endpoint: activeEP)]
                            {
                                violations += 1
                            }
                        }
                    case .requestExplicitStop(let token, let reason, _) where reason != .errorCleanup && token.authorizes(endpoint: activeEP):
                        workloadFailedExplicitStopWitnesses += 1
                        if case .windingDown = nextMachine.state,
                           effects.contains(.lockTunnelClosed(endpoint: activeEP)),
                           effects.contains(where: { if case .stopAndVerifySession = $0 { return true }; return false }) {
                            // valid
                        } else {
                            violations += 1
                        }
                    default:
                        break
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
                if current.isBilling && event == .requestCancel {
                    switch current.state {
                    case .reattaching:
                        break // handled by cancelReattachWitnesses above (non-destructive detach)
                    default:
                        billedPlainCancelBlockedWitnesses += 1
                        if nextMachine.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    }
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

                // Mode A shuttle invariants: guard shutdown strictly rejected when `!allowsGuardShutdown`,
                // `.handedOff` rejects EVEN explicit manual stop, and park/yield never emit stop or lockTunnelClosed.
                if !current.allowsGuardShutdown {
                    let isGuardEvent: Bool = switch event {
                    case .requestWindDown: true
                    case .requestExplicitStop(let tok, let reason, _) where tok.source == .explicitGuardShutdown || reason == .maxRunLimitReached || reason == .balanceFloorReached || reason == .idleTimeout: true
                    default: false
                    }
                    if isGuardEvent {
                        if current.isParkedForShuttle || current.isHandedOff || current.state.activeEndpoint != nil {
                            shuttleGuardShutdownBlockedWitnesses += 1
                        }
                        if nextMachine.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    }
                }
                if current.isHandedOff, case .requestExplicitStop = event {
                    handedOffManualStopBlockedWitnesses += 1
                    if nextMachine.state != current.state || !effects.isEmpty {
                        violations += 1
                    }
                }
                if case .parkForShuttle = event {
                    switch current.state {
                    case .ready(_, let activeEP, let hadConf):
                        parkForShuttleWitnesses += 1
                        let expected: [ColabPipelineMachine.Effect] = hadConf
                            ? [.clearReadyConfirmation, .detachLocalTunnelForShuttle(endpoint: activeEP)]
                            : [.detachLocalTunnelForShuttle(endpoint: activeEP)]
                        if !nextMachine.isParkedForShuttle || effects != expected { violations += 1 }
                    case .reattaching(_, let activeEP, let origin):
                        parkForShuttleWitnesses += 1
                        reattachingParkForShuttleWitnesses += 1
                        var expected: [ColabPipelineMachine.Effect] = [.detachLocalTunnelForShuttle(endpoint: activeEP)]
                        if origin == .externalTakeover { expected.append(.markExternalSessionTakenOver(endpoint: activeEP)) }
                        if !nextMachine.isParkedForShuttle || effects != expected { violations += 1 }
                    case .channelUnavailable(_, let activeEP), .recoveringTunnel(_, let activeEP, _):
                        parkForShuttleWitnesses += 1
                        if !nextMachine.isParkedForShuttle || effects != [.detachLocalTunnelForShuttle(endpoint: activeEP)] { violations += 1 }
                    default:
                        break
                    }
                }
                if case .yieldToRemoteOwner(_, let incomingEpoch) = event {
                    switch current.state {
                    case .ready(_, let activeEP, let hadConf):
                        yieldToRemoteOwnerWitnesses += 1
                        let expected: [ColabPipelineMachine.Effect] = hadConf
                            ? [.clearReadyConfirmation, .detachLocalTunnelForShuttle(endpoint: activeEP)]
                            : [.detachLocalTunnelForShuttle(endpoint: activeEP)]
                        if !nextMachine.isHandedOff || effects != expected { violations += 1 }
                    case .reattaching(_, let activeEP, let origin):
                        yieldToRemoteOwnerWitnesses += 1
                        var expected: [ColabPipelineMachine.Effect] = [.detachLocalTunnelForShuttle(endpoint: activeEP)]
                        if origin == .externalTakeover { expected.append(.markExternalSessionTakenOver(endpoint: activeEP)) }
                        if !nextMachine.isHandedOff || effects != expected { violations += 1 }
                    case .channelUnavailable(_, let activeEP), .recoveringTunnel(_, let activeEP, _), .exposing(_, let activeEP):
                        yieldToRemoteOwnerWitnesses += 1
                        if !nextMachine.isHandedOff || effects != [.detachLocalTunnelForShuttle(endpoint: activeEP)] { violations += 1 }
                    case .parkedForShuttle(_, _, let curEpoch):
                        if incomingEpoch < curEpoch {
                            staleShuttleEpochBlockedWitnesses += 1
                            if nextMachine.state != current.state || !effects.isEmpty { violations += 1 }
                        } else {
                            yieldToRemoteOwnerWitnesses += 1
                            if !nextMachine.isHandedOff || effects != [.detachLocalTunnelForShuttle(endpoint: ep)] { violations += 1 }
                        }
                    case .handedOff(_, _, let curEpoch):
                        if incomingEpoch <= curEpoch {
                            staleShuttleEpochBlockedWitnesses += 1
                            if nextMachine.state != current.state || !effects.isEmpty { violations += 1 }
                        }
                    default:
                        break
                    }
                }
                if case .parkedForShuttle = current.state, case .resumeFromShuttle(let targetEP) = event, targetEP == ep {
                    shuttleResumeWitnesses += 1
                    if case .reattaching(let rid, ep, .appRestartRecovery) = nextMachine.state,
                       effects == [.reattachTunnel(runID: rid, endpoint: ep, origin: .appRestartRecovery)] {
                        // skips assign & bootstrap cleanly
                    } else {
                        violations += 1
                    }
                }
                if case .handedOff = current.state, case .takeoverFromShuttle(let targetEP) = event, targetEP == ep {
                    shuttleTakeoverWitnesses += 1
                    if case .reattaching(let rid, ep, .appRestartRecovery) = nextMachine.state,
                       effects == [.reattachTunnel(runID: rid, endpoint: ep, origin: .appRestartRecovery)] {
                        // skips assign & bootstrap cleanly
                    } else {
                        violations += 1
                    }
                }
                if case .handedOff = current.state, event == .resetToIdle {
                    handedOffResetWitnesses += 1
                    if nextMachine.state != .idle || !effects.isEmpty { violations += 1 }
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
                                 .retryBootstrap(let r), .retryDriveMount(let r),
                                 .exposeSucceeded(let r), .exposeFailed(let r),
                                 .retryExpose(let r), .forceReconnectNow(let r), .backgroundReconnectTick(let r),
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
                    // Late allocation arriving when activeRunID == 0 (`.idle` / `.receipt` / `.failed` / `.sessionLost` / `.parkedForShuttle` / `.handedOff`).
                    // Never release an endpoint currently held by `.parkedForShuttle` / `.handedOff`!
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
                        else if case .prepareForAppTermination = event { }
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

        // Reverse-BFS recovery liveness: EVERY recoveringTunnel / channelUnavailable state can reach {ready, sessionLost, windingDown, receipt}!
        var canReachRecoveredOrSettled = Set<Int>()
        var recQueue: [Int] = []
        for (idx, st) in queue.enumerated() {
            switch st.state {
            case .ready, .sessionLost, .windingDown, .receipt:
                canReachRecoveredOrSettled.insert(idx)
                recQueue.append(idx)
            default:
                break
            }
        }
        var recCursor = 0
        while recCursor < recQueue.count {
            let target = recQueue[recCursor]
            recCursor += 1
            for pred in reverseAdj[target] where !canReachRecoveredOrSettled.contains(pred) {
                canReachRecoveredOrSettled.insert(pred)
                recQueue.append(pred)
            }
        }
        var recoveringStatesChecked = 0
        for (idx, st) in queue.enumerated() {
            switch st.state {
            case .recoveringTunnel, .channelUnavailable:
                recoveringStatesChecked += 1
                #expect(canReachRecoveredOrSettled.contains(idx), "State \(st.state) must satisfy recovery liveness")
            default:
                break
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachIdle.count == queue.count, "Every reachable ColabPipelineMachine state must have a bounded path back to .idle")
        #expect(recoveringStatesChecked > 0)
        #expect(reachedTags.count == 18, "All 18 explicit states must be reachable (found \(reachedTags.count))")
        #expect(queue.count >= 45)
        #expect(edges >= 2000)
        #expect(parkForShuttleWitnesses > 0)
        #expect(reattachingParkForShuttleWitnesses > 0)
        #expect(yieldToRemoteOwnerWitnesses > 0)
        #expect(staleShuttleEpochBlockedWitnesses > 0)
        #expect(shuttleGuardShutdownBlockedWitnesses > 0)
        #expect(handedOffManualStopBlockedWitnesses > 0)
        #expect(shuttleResumeWitnesses > 0)
        #expect(shuttleTakeoverWitnesses > 0)
        #expect(handedOffResetWitnesses > 0)
        #expect(staleCallbacksDropped > 0)
        #expect(staleAllocationCleanedUpWitnesses > 0)
        #expect(cancelInFlightAllocWitnesses > 0)
        #expect(cancelReattachWitnesses > 0)
        #expect(billedPlainCancelBlockedWitnesses > 0)
        #expect(wrongTokenStopBlockedWitnesses > 0)
        #expect(errorCleanupWindDownBlockedWitnesses > 0)
        #expect(appTerminationLocalOnlyWitnesses > 0)
        #expect(readyHitstopPreemptedWitnesses > 0)
        #expect(reconnectExhaustedWitnesses > 0)
        #expect(doubleOpenRejectedWitnesses > 0)
        #expect(preStopTunnelLockWitnesses > 0)
        #expect(reattachFromTerminalWitnesses > 0)
        #expect(reattachBannerReleaseWitnesses > 0)
        #expect(reattachTransientToUnavailableWitnesses > 0)
        #expect(exposingLossWitnesses > 0)
        #expect(cancelUnverifiedKindsWitnessed.count == 4, "All 4 cancel kinds must exit .canceling on .cancelUnverified")
        #expect(thirdVRAMVerifiedStopWitnesses > 0)
        #expect(sameRunIDLateAllocWitnesses > 0)
        #expect(driveTimeoutPreservedGPUWitnesses > 0)
        #expect(bootstrapFailedPreservedGPUWitnesses > 0)
        #expect(workloadFailedRetryBootstrapWitnesses > 0)
        #expect(workloadFailedRetryDriveWitnesses > 0)
        #expect(workloadFailedRetryDriveAfterBootstrapWitnesses > 0)
        #expect(workloadFailedSkipDriveBeforeBootstrapWitnesses > 0)
        #expect(workloadFailedSkipDriveAfterBootstrapWitnesses > 0)
        #expect(workloadFailedExplicitStopWitnesses > 0)
        #expect(comfyDriveFirstWitnesses > 0)
        #expect(deferredDriveBootstrapWitnesses > 0)
        #expect(deferredDriveMountEnterWitnesses > 0)
        #expect(deferredDriveMountExitWitnesses > 0)
        #expect(preserveGPUOnExposeFailedWitnesses > 0)
        #expect(channelUnavailableDirectRecoverWitnesses > 0)
        #expect(channelUnavailableRetryExposeWitnesses > 0)
        #expect(channelUnavailableForceReconnectWitnesses > 0)
        #expect(channelUnavailableBackgroundTickWitnesses > 0)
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
            .forceReconnectNow,
            .networkBecameAvailable,
            .backgroundReconnectTick,
            .closeSSH,
            .requestCloudflareEnable,
            .cloudflareExpired(generation: nil),
            .closeCloudflare,
            .detachLocalOnly,
            .suspendForShuttle,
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
        var backgroundReconnectScheduledWitnesses = 0
        var backgroundReconnectTickWitnesses = 0
        var networkBecameAvailableResetWitnesses = 0
        var unavailableNotifyRecoveringSyncWitnesses = 0
        var detachLocalOnlyPreservedCFWitnesses = 0
        var suspendForShuttlePreservedCFWitnesses = 0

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

                // Invariant 1: lockedClosed ignores EVERYTHING except resetForNewSession, lockForShutdown, detachLocalOnly, suspendForShuttle
                if current.isLockedClosed && event != .resetForNewSession && event != .lockForShutdown && event != .detachLocalOnly && event != .suspendForShuttle {
                    lockedClosedEventsBlocked += 1
                    if next.state != .lockedClosed || !effects.isEmpty {
                        violations += 1
                    }
                }

                // Invariant 1b: detachLocalOnly NEVER closes remote Cloudflare tunnel
                if event == .detachLocalOnly {
                    if current.isCloudflareActive { detachLocalOnlyPreservedCFWitnesses += 1 }
                    if next.state != .disconnected || effects.contains(.closeCloudflareTunnel) {
                        violations += 1
                    }
                }

                // Invariant 1c: suspendForShuttle locks closed, disables auto-reconnect, and NEVER closes remote Cloudflare tunnel
                if event == .suspendForShuttle {
                    if current.isCloudflareActive { suspendForShuttlePreservedCFWitnesses += 1 }
                    if next.state != .lockedClosed || next.allowsAutoReconnect || effects.contains(.closeCloudflareTunnel) {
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
                    let scheduledBG = effects.contains {
                        if case .scheduleBackgroundReconnect(endpoint: ep, attempt: _, delaySeconds: let d) = $0 {
                            return d == 30.0 || d == 60.0
                        }
                        return false
                    }
                    if scheduledBG { backgroundReconnectScheduledWitnesses += 1 }
                    if next.state != .active(endpoint: ep, ssh: .failed, cloudflare: cf)
                        || next.isSessionLost
                        || !scheduledBG
                        || effects.contains(.closeCloudflareTunnel) {
                        violations += 1
                    }
                }

                // Invariant 3b: backgroundReconnectTick probes from `.failed`; networkBecameAvailable / forceReconnectNow resets backoff
                if case .active(_, .failed, _) = current.state, event == .backgroundReconnectTick {
                    backgroundReconnectTickWitnesses += 1
                    if !next.state.sshPhase.isReconnecting {
                        violations += 1
                    }
                }
                if case .active(_, let ssh, _) = current.state, ssh != .disabled,
                   (event == .networkBecameAvailable || event == .forceReconnectNow) {
                    if current.backgroundReconnectAttempt > 0 { networkBecameAvailableResetWitnesses += 1 }
                    if next.backgroundReconnectAttempt != 0 || !next.state.sshPhase.isInFlight {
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
                    let expected: [ColabTunnelMachine.Effect] = current.backgroundReconnectAttempt > 0
                        ? [.cancelBackgroundReconnect, .notifyTunnelReady(endpoint: ep)]
                        : [.notifyTunnelReady(endpoint: ep)]
                    if !next.isAnyChannelUsable || effects != expected {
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

                // Invariant 8: Independent retry / forceReconnectNow / networkBecameAvailable from `areAllChannelsUnavailable`
                // restarts channel AND emits `.notifyAllChannelsRecovering` so pipeline stays in sync!
                if current.areAllChannelsUnavailable,
                   (event == .requestManualReconnect || event == .forceReconnectNow || event == .requestCloudflareEnable) {
                    retryFromUnavailableRecoveredWitnesses += 1
                    unavailableNotifyRecoveringSyncWitnesses += 1
                    if !next.isAnyChannelInFlight || !effects.contains(.notifyAllChannelsRecovering(endpoint: ep)) {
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
        #expect(suspendForShuttlePreservedCFWitnesses > 0)
        #expect(http404CFWitnesses > 0)
        #expect(reopenFromActiveUnavailableWitnesses > 0)
        #expect(staleOrStartingCFExpiredBlockedWitnesses > 0)
        #expect(backgroundReconnectScheduledWitnesses > 0)
        #expect(backgroundReconnectTickWitnesses > 0)
        #expect(networkBecameAvailableResetWitnesses > 0)
        #expect(unavailableNotifyRecoveringSyncWitnesses > 0)
        #expect(detachLocalOnlyPreservedCFWitnesses > 0)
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
                .authCompletedImmediately(generation: gen),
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
        var verifyingTickPausedWitnesses = 0
        var immediateCompleteWitnesses = 0
        var timedOutSkippedWitnesses = 0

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

                // Invariant 3: Cross-generation `.tickSecondForGeneration` is strictly dropped,
                // and `.verifyingMount` pauses countdown ticks & countdownExpired so active verification is never killed mid-flight.
                if case .tickSecondForGeneration(let g) = event, current.isInFlight {
                    if g != current.activeGeneration {
                        staleTickDroppedWitnesses += 1
                        if next.state != current.state || !effects.isEmpty {
                            violations += 1
                        }
                    } else if case .verifyingMount = current.state {
                        verifyingTickPausedWitnesses += 1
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
                if case .verifyingMount(let activeGen, _) = current.state,
                   case .countdownExpired(let g) = event, g == activeGen {
                    if next.state != current.state || !effects.isEmpty {
                        violations += 1
                    }
                }
                if case .waitingForAuthLink(let activeGen, _) = current.state,
                   case .authCompletedImmediately(let g) = event, g == activeGen {
                    immediateCompleteWitnesses += 1
                    if case .verifyingMount(let vg, _) = next.state, vg == activeGen,
                       effects == [.verifyProcMountsFuseDrive(generation: activeGen)] {
                        // valid
                    } else {
                        violations += 1
                    }
                }
                if case .timedOut = current.state, case .skipDrive = event {
                    timedOutSkippedWitnesses += 1
                    if next.state != .skipped || !effects.isEmpty {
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
        #expect(verifyingTickPausedWitnesses > 0)
        #expect(immediateCompleteWitnesses > 0)
        #expect(timedOutSkippedWitnesses > 0)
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
        var attachingPreservedOnRefreshWitnesses = 0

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
                // Invariant 1b-CE1: `.sessionsRefreshed` MUST NEVER drop an actively `.attaching` endpoint or its `attachGeneration`
                if case .sessionsRefreshed(let incoming) = event,
                   let attachingEP = current.attachingEndpoint,
                   !incoming.contains(attachingEP) {
                    attachingPreservedOnRefreshWitnesses += 1
                    if next.rowPhase(for: attachingEP) != .attaching
                        || !next.endpoints.contains(attachingEP)
                        || next.attachGeneration != current.attachGeneration
                    {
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
        #expect(attachingPreservedOnRefreshWitnesses > 0)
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
        case retryBootstrap
        case retryDriveMount
        case skipDriveAfterTimeout
        case exposePassSSH
        case exposePassCF
        case exposeFailSSH
        case exposeFailCF
        case exposeProxyGuardBlocked
        case channelUnavailableRetryExpose
        case channelUnavailableForceReconnect
        case channelUnavailableBackgroundTick
        case channelUnavailableRecoverSSH
        case channelUnavailableRecoverCF
        case channelUnavailable404
        case readyConfirmElapsed
        case readyDropSSHWhileCFActive
        case readyDropCFWhileSSHConnected
        case readyRestartSSHWhileCFActive
        case readyForceReconnectNow
        case readyEnableCFWhileSSHConnected
        case readyRecoverSSHWhileCFActive
        case readyRecoverCFWhileSSHConnected
        case readyLoseSoleChannel
        case ready404
        case readyProxyGuardBlocked
        case tunnelDrop
        case tunnelRecover
        case tunnelReconnectFailTransient
        case tunnelReconnectFail404
        case requestWindDown
        case prepareForAppTermination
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
        case orphanRefreshExcludingActive
        case orphanRefreshEmpty
    }

    @Test("BFS 5: CombinedColabSpec joint product BFS proves Deadlock A/B impossibility, CE #1 refresh-during-reattach safety, ready=>AnyUsable on channel restart, failure/404/proxyGuard/cancelUnverified safety, tunnel-lock, cancel-reattach restoration, and reverse-BFS liveness")
    func verifyCombinedColabSpecJointBFS() {
        let ep1 = "m-s-ext-1"
        let ep2 = "m-s-ext-2"
        let epManaged = "m-s-managed"
        let epRestart = "m-s-prev-restart"

        @inline(__always)
        func epCode(_ ep: String?) -> UInt64 {
            guard let ep else { return 0 }
            if ep == ep1 { return 1 }
            if ep == ep2 { return 2 }
            if ep == epManaged { return 3 }
            if ep == epRestart { return 4 }
            return 5
        }

        struct PackedCoupledKey: Hashable {
            let lo: UInt64
            let hi: UInt64
        }

        @inline(__always)
        func packKey(_ s: CoupledColabState) -> PackedCoupledKey {
            // Pack pipeline (16 bits) + tunnel (16 bits) + drive (10 bits) into lo (42 bits)
            let pTag: UInt64
            let pAux: UInt64
            let pEp: UInt64
            switch s.pipeline.state {
            case .idle: pTag = 0; pEp = 0; pAux = 0
            case .preflight: pTag = 1; pEp = 0; pAux = 0
            case .allocating(_, let att): pTag = 2; pEp = 0; pAux = UInt64(att)
            case .mountingDrive(_, let ep, let after): pTag = 3; pEp = epCode(ep); pAux = after ? 1 : 0
            case .bootstrapping(_, let ep, let pend): pTag = 4; pEp = epCode(ep); pAux = pend ? 1 : 0
            case .workloadFailed(_, let ep, let reason, let after):
                pTag = 15; pEp = epCode(ep); pAux = (reason == .driveMountTimedOut ? 1 : 0) | (after ? 2 : 0)
            case .exposing(_, let ep): pTag = 5; pEp = epCode(ep); pAux = 0
            case .channelUnavailable(_, let ep): pTag = 6; pEp = epCode(ep); pAux = 0
            case .ready(_, let ep, let conf): pTag = 7; pEp = epCode(ep); pAux = conf ? 1 : 0
            case .recoveringTunnel(_, let ep, let att): pTag = 8; pEp = epCode(ep); pAux = UInt64(att)
            case .reattaching(_, let ep, let orig): pTag = 9; pEp = epCode(ep); pAux = orig == .externalTakeover ? 0 : 1
            case .parkedForShuttle(let ep, let ka, let epoch):
                pTag = 16; pEp = epCode(ep); pAux = (ka ? 1 : 0) | (UInt64(min(max(epoch, 0), 3)) << 1)
            case .handedOff(let ep, _, let epoch):
                pTag = 17; pEp = epCode(ep); pAux = UInt64(min(max(epoch, 0), 3))
            case .windingDown(_, let ep, let save): pTag = 10; pEp = epCode(ep); pAux = save ? 1 : 0
            case .canceling(_, let kind):
                pTag = 11
                switch kind {
                case .newRunPreBilling: pEp = 0; pAux = 0
                case .inFlightAllocation: pEp = 0; pAux = 1
                case .newRunBilled(let ep, let fail):
                    pEp = epCode(ep)
                    switch fail {
                    case nil: pAux = 2
                    case .allocationExhausted: pAux = 3
                    case .driveMountTimedOut: pAux = 4
                    case .bootstrapFailed: pAux = 5
                    default: pAux = 6
                    }
                case .reattachDetachment(let ep, let orig):
                    pEp = epCode(ep); pAux = orig == .externalTakeover ? 7 : 8
                }
            case .receipt(let ep, _, _, let saved): pTag = 12; pEp = epCode(ep); pAux = saved ? 1 : 0
            case .sessionLost(let ep, let r, let c):
                pTag = 13; pEp = epCode(ep)
                let rc: UInt64 = r == .remoteNotFound404 ? 0 : (r == .tunnelReconnectExhausted ? 1 : 2)
                pAux = rc * 2 + (c == 0.0 ? 0 : 1)
            case .failed(let r):
                pTag = 14
                switch r {
                case .preflightRejected: pEp = 0; pAux = 0
                case .allocationCapacity503: pEp = 0; pAux = 1
                case .allocationExhausted: pEp = 0; pAux = 2
                case .driveMountTimedOut: pEp = 0; pAux = 3
                case .bootstrapFailed: pEp = 0; pAux = 4
                case .exposeFailed: pEp = 0; pAux = 5
                case .stopUnverified(let ep): pEp = epCode(ep); pAux = 6
                default: pEp = 0; pAux = 7
                }
            }
            var lo: UInt64 = pTag | (s.pipeline.activeRunID << 5) | (s.pipeline.nextRunID << 7) | (pEp << 9) | (pAux << 12)

            // Tunnel (16 bits at offset 17)
            let tTag: UInt64
            let tEp: UInt64
            let tSSH: UInt64
            let tCF: UInt64
            let tLost: UInt64
            switch s.tunnel.state {
            case .disconnected: tTag = 0; tEp = 0; tSSH = 0; tCF = 0; tLost = 0
            case .active(let ep, let ssh, let cf):
                tTag = 1; tEp = epCode(ep); tLost = 0
                switch ssh {
                case .disabled: tSSH = 0
                case .connecting: tSSH = 1
                case .connected: tSSH = 2
                case .reconnecting(let a): tSSH = UInt64(2 + a)
                case .failed: tSSH = 8
                }
                switch cf {
                case .disabled: tCF = 0
                case .starting: tCF = 1
                case .active: tCF = 2
                case .failed: tCF = 3
                case .expired: tCF = 4
                }
            case .lockedClosed: tTag = 2; tEp = 0; tSSH = 0; tCF = 0; tLost = 0
            case .sessionLost(let ep, let r):
                tTag = 3; tEp = epCode(ep); tSSH = 0; tCF = 0
                tLost = r == .http404NotFound ? 0 : (r == .reconnectAttemptsExhausted ? 1 : 2)
            }
            let tBits: UInt64 = tTag | (tEp << 2) | (tSSH << 5) | (tCF << 9) | (tLost << 12)
                | ((s.tunnel.activeGeneration > 0 ? 1 : 0) << 14)
                | ((s.tunnel.activeCloudflareGeneration > 0 ? 1 : 0) << 15)
            lo |= (tBits << 17)

            // Drive (10 bits at offset 33)
            let dTag: UInt64
            switch s.drive.state {
            case .idle: dTag = 0
            case .waitingForAuthLink: dTag = 1
            case .awaitingUserConsent: dTag = 2
            case .linkExpired: dTag = 3
            case .verifyingMount: dTag = 4
            case .mounted: dTag = 5
            case .skipped: dTag = 6
            case .timedOut: dTag = 7
            case .cancelled: dTag = 8
            }
            let dRem: UInt64 = UInt64(min(2, max(0, s.drive.remainingSeconds)))
            let dBits: UInt64 = dTag | (s.drive.activeGeneration << 4) | (s.drive.nextGeneration << 6) | (dRem << 8)
            lo |= (dBits << 33)

            // Orphan (47 bits in hi)
            let o = s.orphan
            let bp: UInt64 = switch o.bannerPhase {
            case .hidden: 0; case .collapsed: 1; case .expanded: 2; case .settled: 3; case .scanFailed: 4
            }
            let bulkGen: UInt64
            var bulkMask: UInt64 = 0
            if case .confirming(let g, let targets) = o.bulkStop {
                bulkGen = g
                if targets.contains(ep1) { bulkMask |= 1 }
                if targets.contains(ep2) { bulkMask |= 2 }
                if targets.contains(epManaged) { bulkMask |= 4 }
                if targets.contains(epRestart) { bulkMask |= 8 }
            } else {
                bulkGen = 0
            }
            var hi: UInt64 = bp | (bulkGen << 3) | (bulkMask << 5) | (o.nextGeneration << 9) | (o.attachGeneration << 11) | (o.settledGeneration << 13)

            @inline(__always)
            func rowCode(_ ep: String) -> UInt64 {
                guard let ph = o.rowPhases[ep] else { return 0 }
                let pc: UInt64 = switch ph {
                case .idle: 1
                case .confirmingStop(let g): g == 1 ? 2 : 3
                case .verifyingStop: 4
                case .stopped: 5
                case .unverifiedStop: 6
                case .attaching: 7
                }
                let sg = o.stopGenerations[ep] ?? 0
                return pc | (sg << 3)
            }
            hi |= (rowCode(ep1) << 15)
            hi |= (rowCode(ep2) << 20)
            hi |= (rowCode(epManaged) << 25)
            hi |= (rowCode(epRestart) << 30)
            var orderBits: UInt64 = 0
            for (idx, ep) in o.endpoints.prefix(4).enumerated() {
                orderBits |= (epCode(ep) << UInt64(idx * 3))
            }
            hi |= (orderBits << 35)
            return PackedCoupledKey(lo: lo, hi: hi)
        }

        func normalizeCoupledTunnel(_ machine: ColabTunnelMachine) -> ColabTunnelMachine {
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

        func normalizeCoupledPipeline(_ machine: ColabPipelineMachine) -> ColabPipelineMachine {
            // In BFS 5, step() always delivers matching active runIDs (stale-runID immunity is exhaustively proven in BFS 1),
            // so collapse bisimilar {1, 2} runID tags to 1 while preserving exact state/endpoint/attempt semantics.
            let norm: ColabPipelineMachine.State = switch machine.state {
            case .idle: .idle
            case .preflight: .preflight(runID: 1)
            case .allocating(_, let a): .allocating(runID: 1, attempt: a)
            case .mountingDrive(_, let ep, let after): .mountingDrive(runID: 1, endpoint: ep, afterBootstrap: after)
            case .bootstrapping(_, let ep, let pend): .bootstrapping(runID: 1, endpoint: ep, pendingDriveMount: pend)
            case .workloadFailed(_, let ep, let reason, let after): .workloadFailed(runID: 1, endpoint: ep, reason: reason, afterBootstrap: after)
            case .exposing(_, let ep): .exposing(runID: 1, endpoint: ep)
            case .channelUnavailable(_, let ep): .channelUnavailable(runID: 1, endpoint: ep)
            case .ready(_, let ep, let conf): .ready(runID: 1, endpoint: ep, readyConfirmationActive: conf)
            case .recoveringTunnel(_, let ep, let a): .recoveringTunnel(runID: 1, endpoint: ep, attempt: a)
            case .reattaching(_, let ep, let o): .reattaching(runID: 1, endpoint: ep, origin: o)
            case .parkedForShuttle(let ep, let ka, let epoch): .parkedForShuttle(endpoint: ep, keepaliveActive: ka, leaseEpoch: min(max(epoch, 0), 2))
            case .handedOff(let ep, let dev, let epoch): .handedOff(endpoint: ep, toDeviceName: dev, leaseEpoch: min(max(epoch, 0), 2))
            case .windingDown(_, let ep, let s): .windingDown(runID: 1, endpoint: ep, saveToDrive: s)
            case .canceling(_, let k): .canceling(runID: 1, kind: k)
            case .receipt, .sessionLost, .failed: machine.state
            }
            return ColabPipelineMachine(state: norm, nextRunID: norm.activeRunID == 1 ? 2 : 1)
        }

        func normalizeCoupledDrive(_ machine: ColabDriveConsentMachine) -> ColabDriveConsentMachine {
            let norm: ColabDriveConsentMachine.State = switch machine.state {
            case .waitingForAuthLink(_, let s): .waitingForAuthLink(generation: 1, remainingSeconds: min(2, max(1, s)))
            case .awaitingUserConsent(_, let s): .awaitingUserConsent(generation: 1, remainingSeconds: min(2, max(1, s)))
            case .linkExpired(_, let s): .linkExpired(generation: 1, remainingSeconds: min(2, max(1, s)))
            case .verifyingMount(_, let s): .verifyingMount(generation: 1, remainingSeconds: min(2, max(1, s)))
            case .idle, .mounted, .skipped, .timedOut, .cancelled: machine.state
            }
            return ColabDriveConsentMachine(state: norm, nextGeneration: norm.activeGeneration == 1 ? 2 : 1)
        }

        func normalizeCoupledOrphan(_ machine: OrphanInstancesBannerMachine) -> OrphanInstancesBannerMachine {
            // In BFS 5, step() always delivers matching generations (stale-gen immunity is exhaustively proven in BFS 4),
            // so collapse bisimilar {1, 2} generation tags to 1 while preserving all phases, bulk snapshots, and endpoints.
            var rows: [String: OrphanRowPhase] = [:]
            rows.reserveCapacity(machine.rowPhases.count)
            for (ep, ph) in machine.rowPhases {
                if case .confirmingStop = ph { rows[ep] = .confirmingStop(generation: 1) } else { rows[ep] = ph }
            }
            let bulk: OrphanBulkStopState = if case .confirming(_, let t) = machine.bulkStop {
                .confirming(generation: 1, targetEndpoints: t)
            } else { .idle }
            var stopGens: [String: UInt64] = [:]
            for (ep, g) in machine.stopGenerations where g > 0 { stopGens[ep] = 1 }
            return OrphanInstancesBannerMachine(
                bannerPhase: machine.bannerPhase,
                endpoints: machine.endpoints,
                rowPhases: rows,
                bulkStop: bulk,
                nextGeneration: 2,
                stopGenerations: stopGens,
                attachGeneration: machine.attachGeneration > 0 ? 1 : 0,
                settledGeneration: machine.settledGeneration > 0 ? 1 : 0
            )
        }

        var initOrphan = OrphanInstancesBannerMachine()
        _ = initOrphan.transition(.sessionsRefreshed(endpoints: [ep1, ep2]))
        let initial = CoupledColabState(
            pipeline: normalizeCoupledPipeline(ColabPipelineMachine()),
            tunnel: normalizeCoupledTunnel(ColabTunnelMachine()),
            drive: normalizeCoupledDrive(ColabDriveConsentMachine()),
            orphan: normalizeCoupledOrphan(initOrphan)
        )

        var stateToID: [PackedCoupledKey: Int] = [packKey(initial): 0]
        stateToID.reserveCapacity(16_384)
        var queue: [CoupledColabState] = [initial]
        queue.reserveCapacity(16_384)
        var reverseAdj: [[Int]] = [[]]
        reverseAdj.reserveCapacity(16_384)

        var edges = 0
        var violations = 0
        var deadlocks = 0
        var coupledWindDownLockWitnesses = 0
        var coupledCancelTakeoverRestoreWitnesses = 0
        var coupledCancelRestartRecoverySurfacedWitnesses = 0
        var coupledDriveTimeoutPreservedGPUWitnesses = 0
        var coupledWorkloadFailedRecoveryWitnesses = 0
        var coupledNetworkForceReconnectSyncWitnesses = 0
        var coupledSingleChannelRecoveryWitnesses = 0
        var coupledTerminationLocalOnlyWitnesses = 0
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
        var coupledReadyChannelRestartWitnesses = 0
        var coupledReadyForceReconnectWhileBothActiveWitnesses = 0
        var coupledReadyForceReconnectSSHOnlyWitnesses = 0
        var coupledReadySoleChannelToUnavailableWitnesses = 0
        var coupledRetryExposeWithoutResetWitnesses = 0
        var coupledOrphanRefreshPreservesAttachingWitnesses = 0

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
                    if t.isLockedClosed || t.isSessionLost {
                        _ = t.transition(.resetForNewSession)
                    }
                    _ = t.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: true))
                case .reattachTunnel(_, let endpoint, _):
                    _ = t.transition(.resetForNewSession)
                    _ = t.transition(.open(endpoint: endpoint, enableSSH: true, enableCloudflare: false))
                case .lockTunnelClosed:
                    _ = t.transition(.lockForShutdown)
                case .detachLocalTunnelForShuttle:
                    _ = t.transition(.suspendForShuttle)
                case .detachLocalOnlyForTermination:
                    _ = t.transition(.detachLocalOnly)
                    if let attachingEP = o.attachingEndpoint {
                        _ = o.transition(.attachCancelledOrFailed(endpoint: attachingEP))
                    }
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

        func enabledEvents(for state: CoupledColabState) -> [CoupledColabEvent] {
            var list: [CoupledColabEvent] = []
            list.reserveCapacity(16)
            switch state.pipeline.state {
            case .idle:
                list.append(.startNewRun)
                if !state.orphan.isAnyRowAttaching && state.orphan.rowPhase(for: ep1) != nil { list.append(.requestTakeoverRow1) }
                if state.orphan.rowPhase(for: epRestart) == nil { list.append(.startAppRestartRecovery) }
            case .sessionLost, .failed:
                list.append(.startNewRun)
                list.append(.resetFromTerminal)
                if !state.orphan.isAnyRowAttaching && state.orphan.rowPhase(for: ep1) != nil { list.append(.requestTakeoverRow1) }
                if state.orphan.rowPhase(for: epRestart) == nil { list.append(.startAppRestartRecovery) }
            case .preflight:
                list.append(.preflightPass); list.append(.preflightFail); list.append(.cancelActive)
            case .allocating:
                list.append(.allocRetryVRAM); list.append(.allocFail)
                list.append(.allocSuccessWithDrive); list.append(.allocSuccessDeferredDrive); list.append(.allocSuccessNoDrive)
                list.append(.cancelActive)
            case .mountingDrive:
                switch state.drive.state {
                case .waitingForAuthLink: list.append(.driveReceiveLink)
                case .awaitingUserConsent: list.append(.driveConfirm)
                case .verifyingMount: list.append(.driveVerifyPass); list.append(.driveVerifyFail)
                default: break
                }
                if state.drive.isInFlight {
                    list.append(.driveSkip)
                    if case .verifyingMount = state.drive.state {
                        // Countdown is paused during active verification.
                    } else {
                        list.append(.driveTimeout)
                    }
                }
                list.append(.requestWindDown)
                list.append(.prepareForAppTermination)
            case .bootstrapping:
                list.append(.bootstrapPass); list.append(.bootstrapFail)
                list.append(.requestWindDown); list.append(.prepareForAppTermination)
            case .workloadFailed(_, _, let reason, _):
                list.append(.retryBootstrap)
                if reason == .driveMountTimedOut {
                    list.append(.retryDriveMount)
                    list.append(.skipDriveAfterTimeout)
                }
                list.append(.requestWindDown); list.append(.prepareForAppTermination)
            case .exposing:
                if state.tunnel.state.sshPhase.isInFlight { list.append(.exposePassSSH); list.append(.exposeFailSSH) }
                if state.tunnel.state.cloudflarePhase.isInFlight { list.append(.exposePassCF); list.append(.exposeFailCF) }
                if state.tunnel.activeGeneration != 0 { list.append(.exposeProxyGuardBlocked) }
                list.append(.requestWindDown); list.append(.prepareForAppTermination)
            case .channelUnavailable:
                list.append(.channelUnavailableRetryExpose)
                list.append(.channelUnavailableForceReconnect)
                list.append(.channelUnavailableBackgroundTick)
                list.append(.channelUnavailableRecoverSSH)
                list.append(.channelUnavailableRecoverCF)
                list.append(.channelUnavailable404)
                list.append(.requestWindDown); list.append(.prepareForAppTermination)
            case .ready(_, _, let confirm):
                if confirm { list.append(.readyConfirmElapsed) }
                if state.tunnel.isCloudflareActive {
                    list.append(.readyDropSSHWhileCFActive)
                    list.append(.readyRestartSSHWhileCFActive)
                    if state.tunnel.state.sshPhase.isInFlight { list.append(.readyRecoverSSHWhileCFActive) }
                }
                if state.tunnel.isSSHConnected {
                    list.append(.readyDropCFWhileSSHConnected)
                    list.append(.readyEnableCFWhileSSHConnected)
                    if state.tunnel.state.cloudflarePhase == .starting { list.append(.readyRecoverCFWhileSSHConnected) }
                    if !state.tunnel.isCloudflareActive && state.tunnel.state.cloudflarePhase != .starting { list.append(.tunnelDrop) }
                }
                list.append(.readyForceReconnectNow)
                list.append(.readyLoseSoleChannel)
                list.append(.ready404); list.append(.readyProxyGuardBlocked); list.append(.requestWindDown); list.append(.prepareForAppTermination)
            case .recoveringTunnel:
                list.append(.tunnelRecover); list.append(.tunnelReconnectFailTransient)
                list.append(.tunnelReconnectFail404); list.append(.requestWindDown)
            case .reattaching:
                list.append(.takeoverSucceeded); list.append(.reattachFail404)
                list.append(.reattachFailTransient); list.append(.reattachProxyGuardBlocked)
                list.append(.cancelActive)
                // CE #1: simulate intermediate session refreshes while `.reattaching`!
                list.append(.orphanRefreshExcludingActive)
                list.append(.orphanRefreshEmpty)
            case .parkedForShuttle:
                list.append(.prepareForAppTermination)
            case .handedOff:
                list.append(.resetFromTerminal)
                list.append(.prepareForAppTermination)
            case .windingDown:
                list.append(.windDownVerified); list.append(.windDownUnverified)
            case .canceling:
                list.append(.cancelVerified); list.append(.cancelUnverified)
            case .receipt:
                list.append(.receiptDismissed)
            }
            if !state.orphan.isAnyRowAttaching {
                if state.orphan.rowPhase(for: ep2) == .idle { list.append(.orphanArmStopRow2) }
                if !state.orphan.bulkStop.isConfirming && state.orphan.endpoints.count > 1 { list.append(.orphanArmBulkStop) }
            }
            if state.orphan.bannerPhase != .scanFailed { list.append(.orphanScanFailed) }
            return list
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
                let effs = p.transition(.allocationSucceeded(runID: rid, endpoint: epManaged, requiresDriveMount: true, deferDriveMountAfterBootstrap: false))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .allocSuccessDeferredDrive:
                let effs = p.transition(.allocationSucceeded(runID: rid, endpoint: epManaged, requiresDriveMount: true, deferDriveMountAfterBootstrap: true))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .allocSuccessNoDrive:
                _ = p.transition(.allocationSucceeded(runID: rid, endpoint: epManaged, requiresDriveMount: false, deferDriveMountAfterBootstrap: false))

            case .driveReceiveLink:
                _ = d.transition(.authLinkReceived(generation: d.activeGeneration))

            case .driveConfirm:
                _ = d.transition(.userConfirmedConsent)

            case .driveVerifyPass:
                let effs = d.transition(.mountVerificationCompleted(generation: d.activeGeneration, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: true))
                if effs.contains(.notifyDriveMounted) {
                    let pEffs = p.transition(.driveMountVerified(runID: rid))
                    applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                }

            case .driveVerifyFail:
                _ = d.transition(.mountVerificationCompleted(generation: d.activeGeneration, hasFuseDriveInProcMounts: true, hasMyDriveDirectory: false))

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

            case .retryBootstrap:
                let effs = p.transition(.retryBootstrap(runID: rid))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .retryDriveMount:
                let effs = p.transition(.retryDriveMount(runID: rid))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .skipDriveAfterTimeout:
                _ = d.transition(.skipDrive)
                let effs = p.transition(.driveMountSkipped(runID: rid))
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

            case .channelUnavailableForceReconnect:
                if case .channelUnavailable = p.state {
                    let tEffs = t.transition(.forceReconnectNow)
                    if tEffs.contains(where: { if case .notifyAllChannelsRecovering = $0 { return true }; return false }) {
                        let pEffs = p.transition(.forceReconnectNow(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
                }

            case .channelUnavailableBackgroundTick:
                if case .channelUnavailable = p.state, t.state.sshPhase == .failed {
                    let tEffs = t.transition(.backgroundReconnectTick)
                    if tEffs.contains(where: { if case .notifyAllChannelsRecovering = $0 { return true }; return false }) {
                        let pEffs = p.transition(.backgroundReconnectTick(runID: rid))
                        applyCoupledPipelineEffects(pEffs, tunnel: &t, drive: &d, orphan: &o)
                    }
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

            case .readyRestartSSHWhileCFActive:
                if case .ready = p.state, t.isCloudflareActive {
                    _ = t.transition(.requestManualReconnect)
                }

            case .readyForceReconnectNow:
                // Models `ComputeViewModel.forceReconnectNow()` faithfully:
                // - When Cloudflare is `.active`, reconnect SSH in place WITHOUT downgrading `.ready` -> `.recoveringTunnel`
                //   (even when SSH is still `.connected`!).
                // - Otherwise advance pipeline & tunnel in lockstep.
                if case .ready = p.state {
                    if t.isCloudflareActive {
                        _ = t.transition(.forceReconnectNow)
                    } else if t.state.cloudflarePhase != .starting {
                        _ = p.transition(.forceReconnectNow(runID: rid))
                        _ = t.transition(.forceReconnectNow)
                    }
                }

            case .readyEnableCFWhileSSHConnected:
                if case .ready = p.state, t.isSSHConnected {
                    _ = t.transition(.requestCloudflareEnable)
                }

            case .readyRecoverSSHWhileCFActive:
                if case .ready = p.state, t.isCloudflareActive, t.state.sshPhase.isInFlight {
                    _ = t.transition(.connectionEstablished(generation: t.activeGeneration))
                }

            case .readyRecoverCFWhileSSHConnected:
                if case .ready = p.state, t.isSSHConnected, t.state.cloudflarePhase == .starting {
                    _ = t.transition(.cloudflareReady(generation: t.activeCloudflareGeneration))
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
                let ep = p.activeEndpoint ?? epManaged
                let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep)
                let effs = p.transition(.requestExplicitStop(token: token, reason: .manualStop, saveToDrive: false))
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)

            case .prepareForAppTermination:
                let effs = p.transition(.prepareForAppTermination)
                applyCoupledPipelineEffects(effs, tunnel: &t, drive: &d, orphan: &o)
                if d.isInFlight {
                    _ = d.transition(.cancel)
                }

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
                    _ = t.transition(.sshFailed(generation: t.activeGeneration))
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

            case .orphanRefreshExcludingActive:
                // Simulates ComputeViewModel excluding `pipelineMachine.activeEndpoint` during `.reattaching(.externalTakeover)`
                _ = o.transition(.sessionsRefreshed(endpoints: [ep2]))

            case .orphanRefreshEmpty:
                _ = o.transition(.sessionsRefreshed(endpoints: []))
            }

            return CoupledColabState(
                pipeline: p == state.pipeline ? state.pipeline : normalizeCoupledPipeline(p),
                tunnel: t == state.tunnel ? state.tunnel : normalizeCoupledTunnel(t),
                drive: d == state.drive ? state.drive : normalizeCoupledDrive(d),
                orphan: o == state.orphan ? state.orphan : normalizeCoupledOrphan(o)
            )
        }

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let current = queue[cursor]
            cursor += 1
            var hasProgress = false

            for event in enabledEvents(for: current) {
                edges += 1
                let next = step(current, event)
                let nextKey = packKey(next)
                let nextID: Int
                if let existing = stateToID[nextKey] {
                    nextID = existing
                } else {
                    nextID = queue.count
                    stateToID[nextKey] = nextID
                    queue.append(next)
                    reverseAdj.append([])
                }
                if nextID != currentID {
                    hasProgress = true
                    reverseAdj[nextID].append(currentID)
                }

                // Joint Invariant 1: windingDown & billed cancel ALWAYS hold tunnel in `.lockedClosed`
                if case .windingDown = next.pipeline.state {
                    coupledWindDownLockWitnesses += 1
                    if !next.tunnel.isLockedClosed { violations += 1 }
                }
                if case .canceling(_, .newRunBilled) = next.pipeline.state {
                    if !next.tunnel.isLockedClosed { violations += 1 }
                }
                if event == .driveTimeout, case .mountingDrive(_, _, let after) = current.pipeline.state {
                    coupledDriveTimeoutPreservedGPUWitnesses += 1
                    if case .workloadFailed(_, _, .driveMountTimedOut, let preservedAfter) = next.pipeline.state,
                       preservedAfter == after,
                       next.pipeline.isBilling,
                       !next.tunnel.isLockedClosed {
                    } else { violations += 1 }
                }
                if (event == .retryBootstrap || event == .retryDriveMount || event == .skipDriveAfterTimeout), case .workloadFailed = current.pipeline.state {
                    coupledWorkloadFailedRecoveryWitnesses += 1
                    if !next.pipeline.isBilling || next.pipeline.isWorkloadFailed { violations += 1 }
                    if event == .skipDriveAfterTimeout && next.drive.state != .skipped { violations += 1 }
                }
                if event == .channelUnavailableForceReconnect, case .channelUnavailable = current.pipeline.state {
                    coupledNetworkForceReconnectSyncWitnesses += 1
                    if case .recoveringTunnel(_, _, 1) = next.pipeline.state, next.tunnel.state.sshPhase.isInFlight {
                    } else { violations += 1 }
                }
                if (event == .readyRecoverSSHWhileCFActive || event == .readyRecoverCFWhileSSHConnected),
                   case .ready = current.pipeline.state, nextID != currentID {
                    coupledSingleChannelRecoveryWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isSSHConnected && next.tunnel.isCloudflareActive {
                    } else { violations += 1 }
                }
                if event == .prepareForAppTermination, current.pipeline.state != .idle {
                    coupledTerminationLocalOnlyWitnesses += 1
                    if next.pipeline.state != .idle || next.tunnel.isLockedClosed { violations += 1 }
                }
                if event == .allocRetryVRAM,
                   case .allocating(_, ColabPipelineMachine.maxAllocationAttempts) = current.pipeline.state {
                    coupledThirdVRAMStopWitnesses += 1
                    if case .canceling(_, .newRunBilled(_, .allocationExhausted)) = next.pipeline.state,
                       next.tunnel.isLockedClosed {
                    } else { violations += 1 }
                }

                // Joint Invariant 1b (Deadlock A & B Impossibility + CE #1):
                if let attachingEP = next.orphan.attachingEndpoint {
                    let pipelineOwnsTakeover: Bool = switch next.pipeline.state {
                    case .reattaching(_, let ep, .externalTakeover) where ep == attachingEP,
                         .canceling(_, .reattachDetachment(let ep, .externalTakeover)) where ep == attachingEP: true
                    default: false
                    }
                    if !pipelineOwnsTakeover { violations += 1 }
                }
                // CE #1: intermediate `.sessionsRefreshed` during `.reattaching(.externalTakeover)` MUST preserve `.attaching`!
                if (event == .orphanRefreshExcludingActive || event == .orphanRefreshEmpty),
                   case .reattaching(_, let ep, .externalTakeover) = current.pipeline.state,
                   current.orphan.rowPhase(for: ep) == .attaching {
                    coupledOrphanRefreshPreservesAttachingWitnesses += 1
                    if next.orphan.rowPhase(for: ep) != .attaching || !next.orphan.endpoints.contains(ep) {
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
                    if next.orphan.isAnyRowAttaching || next.orphan.rowPhase(for: ep1) != nil { violations += 1 }
                }
                if event == .reattachProxyGuardBlocked, case .reattaching(_, ep1, .externalTakeover) = current.pipeline.state {
                    coupledReattachProxyGuardReleasedWitnesses += 1
                    if next.orphan.isAnyRowAttaching || next.orphan.rowPhase(for: ep1) != .idle { violations += 1 }
                }
                if event == .exposeProxyGuardBlocked, case .exposing(_, let ep) = current.pipeline.state,
                   current.tunnel.activeGeneration != 0 {
                    coupledExposeProxyGuardWitnesses += 1
                    if case .sessionLost(_, .proxyGuardBlockedAssign, _) = next.pipeline.state,
                       next.tunnel.isLockedClosed,
                       next.orphan.rowPhase(for: ep) == .idle {
                    } else { violations += 1 }
                }

                // Joint Invariant 1c (Dual-Channel Independence, Channel Restart while Ready, Dual-FSM Biconditional, & Preserve-GPU-First):
                if case .ready = next.pipeline.state, !next.tunnel.isAnyChannelUsable {
                    violations += 1
                }
                // Converse Dual-FSM invariant: recoveringTunnel / channelUnavailable MUST NEVER coexist with a usable channel!
                if case .recoveringTunnel = next.pipeline.state, next.tunnel.isAnyChannelUsable {
                    violations += 1
                }
                if case .channelUnavailable = next.pipeline.state, next.tunnel.isAnyChannelUsable {
                    violations += 1
                }
                if event == .readyForceReconnectNow, case .ready = current.pipeline.state {
                    if current.tunnel.isCloudflareActive && current.tunnel.isSSHConnected {
                        coupledReadyForceReconnectWhileBothActiveWitnesses += 1
                        if case .ready = next.pipeline.state,
                           next.tunnel.isCloudflareActive,
                           next.tunnel.state.sshPhase.isInFlight {
                        } else { violations += 1 }
                    } else if !current.tunnel.isCloudflareActive && current.tunnel.isSSHConnected && current.tunnel.state.cloudflarePhase != .starting {
                        coupledReadyForceReconnectSSHOnlyWitnesses += 1
                        if case .recoveringTunnel(_, _, 1) = next.pipeline.state,
                           !next.tunnel.isAnyChannelUsable,
                           next.tunnel.state.sshPhase.isInFlight {
                        } else { violations += 1 }
                    }
                }
                if (event == .readyRestartSSHWhileCFActive || event == .readyEnableCFWhileSSHConnected),
                   case .ready = current.pipeline.state, nextID != currentID {
                    coupledReadyChannelRestartWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isAnyChannelUsable { } else { violations += 1 }
                }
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
                    if !next.pipeline.isBilling || !next.pipeline.isRemoteBilled || next.tunnel.isLockedClosed { violations += 1 }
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
                   case .ready = current.pipeline.state, nextID != currentID {
                    coupledReadyDualChannelIsolationWitnesses += 1
                    if case .ready = next.pipeline.state, next.tunnel.isAnyChannelUsable { } else { violations += 1 }
                }
                if event == .readyLoseSoleChannel, case .ready = current.pipeline.state, nextID != currentID {
                    coupledReadySoleChannelToUnavailableWitnesses += 1
                    if case .channelUnavailable = next.pipeline.state,
                       !next.pipeline.isReadyConfirmationActive,
                       next.pipeline.isRemoteBilled,
                       next.tunnel.areAllChannelsUnavailable,
                       !next.tunnel.isLockedClosed {
                    } else { violations += 1 }
                }
                if event == .channelUnavailableRetryExpose, case .channelUnavailable = current.pipeline.state {
                    coupledRetryExposeWithoutResetWitnesses += 1
                    if case .exposing = next.pipeline.state,
                       case .active(_, .connecting, .starting) = next.tunnel.state {
                    } else { violations += 1 }
                }
                if event == .cancelUnverified, case .canceling = current.pipeline.state {
                    coupledCancelUnverifiedWitnesses += 1
                    if next.pipeline.isCanceling { violations += 1 }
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
                    if next.pipeline.state != .idle || next.orphan.rowPhase(for: ep) != .idle || !expectedExpanded {
                        violations += 1
                    }
                }

                // Joint Invariant 3: Ready hitstop preemption in joint product
                if event == .tunnelDrop, case .ready(_, _, true) = current.pipeline.state,
                   current.tunnel.isSSHConnected, !current.tunnel.isCloudflareActive {
                    coupledTunnelDropPreemptWitnesses += 1
                    if next.pipeline.isReadyConfirmationActive || !next.tunnel.isReconnecting { violations += 1 }
                }

                // Joint Invariant 4: Orphan attach/stop mutex holds globally across all coupled steps
                if next.orphan.isAnyRowAttaching {
                    if next.orphan.bulkStop.isConfirming || next.orphan.rowPhases.values.contains(where: \.isConfirmingStop) {
                        violations += 1
                    }
                }

                // Joint Invariant 5: Drive mounted requires pipeline to have exited mountingDrive
                if next.drive.state == .mounted, case .mountingDrive = next.pipeline.state {
                    violations += 1
                }

                // Joint Invariant 6: Deferred Drive path
                if event == .bootstrapPass, case .bootstrapping(_, _, true) = current.pipeline.state {
                    coupledDeferredDriveAfterBootstrapWitnesses += 1
                    if case .mountingDrive(_, _, true) = next.pipeline.state, next.drive.isInFlight {
                    } else { violations += 1 }
                }
                if (event == .driveVerifyPass || event == .driveSkip),
                   case .mountingDrive(_, _, true) = current.pipeline.state,
                   next.pipeline.state != current.pipeline.state {
                    if case .exposing = next.pipeline.state, case .active(_, .connecting, .starting) = next.tunnel.state {
                    } else { violations += 1 }
                }
            }

            if !hasProgress { deadlocks += 1 }
        }

        // Reverse BFS liveness: every coupled state can reach pipeline `.idle`
        var canReachPipelineIdle = [Bool](repeating: false, count: queue.count)
        var revQueue: [Int] = []
        revQueue.reserveCapacity(queue.count)
        for idx in queue.indices where queue[idx].pipeline.state == .idle {
            canReachPipelineIdle[idx] = true
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canReachPipelineIdle[pred] {
                canReachPipelineIdle[pred] = true
                revQueue.append(pred)
            }
        }

        // Reverse-BFS recovery liveness in joint product: EVERY recoveringTunnel / channelUnavailable state reaches {ready, sessionLost, windingDown, receipt}
        var canReachRecoveredOrSettled = [Bool](repeating: false, count: queue.count)
        var recQueue: [Int] = []
        for idx in queue.indices {
            switch queue[idx].pipeline.state {
            case .ready, .sessionLost, .windingDown, .receipt:
                canReachRecoveredOrSettled[idx] = true
                recQueue.append(idx)
            default:
                break
            }
        }
        var recCursor = 0
        while recCursor < recQueue.count {
            let target = recQueue[recCursor]
            recCursor += 1
            for pred in reverseAdj[target] where !canReachRecoveredOrSettled[pred] {
                canReachRecoveredOrSettled[pred] = true
                recQueue.append(pred)
            }
        }
        var recoveringCoupledChecked = 0
        for idx in queue.indices {
            switch queue[idx].pipeline.state {
            case .recoveringTunnel, .channelUnavailable:
                recoveringCoupledChecked += 1
                #expect(canReachRecoveredOrSettled[idx], "Joint state must satisfy recovery liveness")
            default:
                break
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(revQueue.count == queue.count, "Every coupled state must be able to return to pipeline .idle")
        #expect(recoveringCoupledChecked > 0)
        #expect(queue.count >= 120, "Expected rich non-trivial coupled state space (visited \(queue.count))")
        #expect(edges >= 4000)
        #expect(coupledWindDownLockWitnesses > 0)
        #expect(coupledCancelTakeoverRestoreWitnesses > 0)
        #expect(coupledCancelRestartRecoverySurfacedWitnesses > 0)
        #expect(coupledDriveTimeoutPreservedGPUWitnesses > 0)
        #expect(coupledWorkloadFailedRecoveryWitnesses > 0)
        #expect(coupledNetworkForceReconnectSyncWitnesses > 0)
        #expect(coupledSingleChannelRecoveryWitnesses > 0)
        #expect(coupledTerminationLocalOnlyWitnesses > 0)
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
        #expect(coupledReadyChannelRestartWitnesses > 0)
        #expect(coupledReadyForceReconnectWhileBothActiveWitnesses > 0)
        #expect(coupledReadyForceReconnectSSHOnlyWitnesses > 0)
        #expect(coupledReadySoleChannelToUnavailableWitnesses > 0)
        #expect(coupledRetryExposeWithoutResetWitnesses > 0)
        #expect(coupledOrphanRefreshPreservesAttachingWitnesses > 0)
    }

    // MARK: - 6. ComputePreflightCheckMachine & ComputeStageUXMachine BFS

    @Test("BFS 6: ComputePreflightCheckMachine proves parallel fan-out across all 6 checks, fail-closed unchecked start, anti-vacuous allReady, invalidate cancellation liveness, and 10s timeout progression")
    func verifyComputePreflightCheckMachine() {
        var machine = ComputePreflightCheckMachine()
        // Initial fail-closed state: all 6 checks unchecked -> NEVER .allReady
        #expect(ComputeCheckItemID.allCases.count == 6)
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 6))
        #expect(!machine.readinessSummary.isAllReady)

        // Start parallel fan-out check all -> emits all 6 items immediately under one generation!
        let startEffects = machine.transition(.startCheckAll)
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

        // Re-run and pass all 6 items -> NOW .allReady
        let secondStart = machine.transition(.startCheckAll)
        let gen2 = machine.probeGeneration
        #expect(gen2 == 2)
        #expect(secondStart.count == 6)
        for item in expectedItems {
            _ = machine.transition(.itemCompleted(generation: gen2, item: item, status: .passed))
        }
        #expect(machine.readinessSummary == .allReady)

        // Invalidating a single item immediately drops .allReady back to .incompleteUnchecked(1)
        _ = machine.transition(.invalidate(item: .sshKey))
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 1))
        #expect(!machine.readinessSummary.isAllReady)

        // Invalidating the LAST in-flight item MUST emit `.cancelAllCheckTasks` and bump `probeGeneration`
        _ = machine.transition(.startCheckAll)
        let gen3 = machine.probeGeneration
        for item in [ComputeCheckItemID.account, .hfToken, .sshKey, .proxy, .cliToolchain] {
            _ = machine.transition(.itemCompleted(generation: gen3, item: item, status: .passed))
        }
        #expect(machine.inFlightItems == [.keyring])
        let lastInvalidateEffects = machine.transition(.invalidate(item: .keyring))
        #expect(lastInvalidateEffects == [.cancelAllCheckTasks])
        #expect(!machine.isChecking)
        #expect(machine.probeGeneration > gen3)
        #expect(machine.readinessSummary == .incompleteUnchecked(uncheckedCount: 1))

        // TRUE Exhaustive BFS over ComputePreflightCheckMachine:
        // Uses 2 featured items (.account, .keyring) + atomic batch for the other 4 items,
        // proving parallel fan-out, out-of-order completion, timeout, stale-gen isolation, cancelCheckAll,
        // last-item invalidate cancellation liveness, anti-vacuous allReady, deadlock freedom & reverse-BFS liveness!
        let batchItems: [ComputeCheckItemID] = [.hfToken, .sshKey, .proxy, .cliToolchain]

        struct PreflightKey: Hashable {
            let gen: UInt64
            let packedStatuses: UInt32
            let inFlightMask: UInt8
        }

        func statusCode(_ s: ComputeCheckStatus) -> UInt32 {
            switch s {
            case .unchecked: 0
            case .checking: 1
            case .passed: 2
            case .failed: 3
            }
        }

        func packPreflight(_ m: ComputePreflightCheckMachine) -> PreflightKey {
            var packed: UInt32 = 0
            var mask: UInt8 = 0
            for (i, item) in ComputeCheckItemID.allCases.enumerated() {
                packed |= (statusCode(m.status(for: item)) << UInt32(i * 3))
                if m.inFlightItems.contains(item) { mask |= (1 << UInt8(i)) }
            }
            return PreflightKey(gen: Self.normalizeGen(m.probeGeneration), packedStatuses: packed, inFlightMask: mask)
        }

        enum PreflightBFSEvent: CaseIterable {
            case start
            case passAccount, failAccount, timeoutAccount
            case passKeyring, timeoutKeyring
            case passBatch, failBatch
            case stalePassAccount, invalidCheckingResultAccount
            case invalidateAccount, invalidateKeyring
            case cancelCheckAll, reset
        }

        let initPF = ComputePreflightCheckMachine()
        var pfStateToID: [PreflightKey: Int] = [packPreflight(initPF): 0]
        var pfQueue = [initPF]
        var pfReverseAdj: [[Int]] = [[]]
        var pfViolations = 0
        var pfDeadlocks = 0
        var pfAllReadyWitnesses = 0
        var pfLastInvalidateCancelWitnesses = 0
        var pfStaleDropWitnesses = 0
        var pfSanitizedFailClosedWitnesses = 0
        var pfCancelWitnesses = 0
        var pfTimeoutWitnesses = 0
        var pfEdges = 0

        var pfCursor = 0
        while pfCursor < pfQueue.count {
            let curID = pfCursor
            let cur = pfQueue[pfCursor]
            pfCursor += 1
            var hasProgress = false

            // Structural invariant 1: every inFlight item MUST have status == .checking
            for item in cur.inFlightItems where cur.status(for: item) != .checking {
                pfViolations += 1
            }
            // Structural invariant 2 (Anti-vacuous green): .allReady iff !isChecking && all 6 items passed
            if cur.readinessSummary == .allReady {
                let allPassed = ComputeCheckItemID.allCases.allSatisfy { cur.status(for: $0) == .passed }
                if cur.isChecking || !allPassed { pfViolations += 1 }
                pfAllReadyWitnesses += 1
            }

            for ev in PreflightBFSEvent.allCases {
                pfEdges += 1
                var next = cur
                let curGen = cur.probeGeneration
                let staleGen: UInt64 = curGen == 1 ? 2 : 1
                var effs: [ComputePreflightCheckMachine.Effect] = []

                switch ev {
                case .start: effs = next.transition(.startCheckAll)
                case .passAccount: effs = next.transition(.itemCompleted(generation: curGen, item: .account, status: .passed))
                case .failAccount: effs = next.transition(.itemCompleted(generation: curGen, item: .account, status: .failed(.expired)))
                case .timeoutAccount:
                    effs = next.transition(.itemTimedOut(generation: curGen, item: .account))
                    if cur.inFlightItems.contains(.account) { pfTimeoutWitnesses += 1 }
                case .passKeyring: effs = next.transition(.itemCompleted(generation: curGen, item: .keyring, status: .passed))
                case .timeoutKeyring:
                    effs = next.transition(.itemTimedOut(generation: curGen, item: .keyring))
                    if cur.inFlightItems.contains(.keyring) { pfTimeoutWitnesses += 1 }
                case .passBatch:
                    for item in batchItems where next.inFlightItems.contains(item) {
                        _ = next.transition(.itemCompleted(generation: curGen, item: item, status: .passed))
                    }
                case .failBatch:
                    for item in batchItems where next.inFlightItems.contains(item) {
                        _ = next.transition(.itemCompleted(generation: curGen, item: item, status: .failed(.unavailable)))
                    }
                case .stalePassAccount:
                    effs = next.transition(.itemCompleted(generation: staleGen, item: .account, status: .passed))
                    if cur.inFlightItems.contains(.account) {
                        pfStaleDropWitnesses += 1
                        if next != cur || !effs.isEmpty { pfViolations += 1 }
                    }
                case .invalidCheckingResultAccount:
                    effs = next.transition(.itemCompleted(generation: curGen, item: .account, status: .checking))
                    if cur.inFlightItems.contains(.account) {
                        pfSanitizedFailClosedWitnesses += 1
                        if next.status(for: .account) != .failed(.unavailable) { pfViolations += 1 }
                    }
                case .invalidateAccount:
                    effs = next.transition(.invalidate(item: .account))
                    if cur.inFlightItems == [.account] {
                        pfLastInvalidateCancelWitnesses += 1
                        if effs != [.cancelAllCheckTasks] || next.isChecking || next.probeGeneration == curGen { pfViolations += 1 }
                    }
                case .invalidateKeyring:
                    effs = next.transition(.invalidate(item: .keyring))
                    if cur.inFlightItems == [.keyring] {
                        pfLastInvalidateCancelWitnesses += 1
                        if effs != [.cancelAllCheckTasks] || next.isChecking || next.probeGeneration == curGen { pfViolations += 1 }
                    }
                case .cancelCheckAll:
                    effs = next.transition(.cancelCheckAll)
                    if cur.isChecking {
                        pfCancelWitnesses += 1
                        if effs != [.cancelAllCheckTasks] || next.isChecking || next.probeGeneration == curGen { pfViolations += 1 }
                    }
                case .reset: effs = next.transition(.reset)
                }

                let nextKey = packPreflight(next)
                let nextID: Int
                if let existing = pfStateToID[nextKey] {
                    nextID = existing
                } else {
                    nextID = pfQueue.count
                    pfStateToID[nextKey] = nextID
                    pfQueue.append(next)
                    pfReverseAdj.append([])
                }
                if nextID != curID {
                    hasProgress = true
                    pfReverseAdj[nextID].append(curID)
                }
            }
            if !hasProgress { pfDeadlocks += 1 }
        }

        // Reverse-BFS liveness: every reachable preflight state can return to clean settled !isChecking idle state
        var pfCanReachSettled = [Bool](repeating: false, count: pfQueue.count)
        var pfRevQ: [Int] = []
        for idx in pfQueue.indices where !pfQueue[idx].isChecking && pfQueue[idx].statuses == ComputePreflightCheckMachine.initialStatuses() {
            pfCanReachSettled[idx] = true
            pfRevQ.append(idx)
        }
        var pfRevCur = 0
        while pfRevCur < pfRevQ.count {
            let target = pfRevQ[pfRevCur]
            pfRevCur += 1
            for pred in pfReverseAdj[target] where !pfCanReachSettled[pred] {
                pfCanReachSettled[pred] = true
                pfRevQ.append(pred)
            }
        }

        #expect(pfViolations == 0)
        #expect(pfDeadlocks == 0)
        #expect(pfRevQ.count == pfQueue.count, "Every reachable ComputePreflightCheckMachine state must reach clean settled idle")
        #expect(pfQueue.count >= 50, "Expected rich exhaustive Preflight BFS state space (got \(pfQueue.count))")
        #expect(pfEdges >= 1_000)
        #expect(pfAllReadyWitnesses > 0)
        #expect(pfLastInvalidateCancelWitnesses > 0)
        #expect(pfStaleDropWitnesses > 0)
        #expect(pfSanitizedFailClosedWitnesses > 0)
        #expect(pfCancelWitnesses > 0)
        #expect(pfTimeoutWitnesses > 0)
    }

    @Test("BFS 7: ComputeStageUXMachine proves 180ms popover coyote, 350ms balance delay, symmetric popover/balance mutex (incl. .account & .sniperSchedule), 600pt±7pt hysteresis, hitstop timings & exhaustive BFS liveness")
    func verifyComputeStageUXMachine() throws {
        // Verify specs/HimalayaMachines.tla stays 1:1 synced with ComputeStageUXSpec & PopoverTokens (including "account").
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tlaSource = try String(
            contentsOf: repoRoot.appendingPathComponent("specs/HimalayaMachines.tla"),
            encoding: .utf8
        )
        for requiredSymbol in [
            "PopoverTokens ==",
            "ComputeStageUXInit ==",
            "ComputeStageUXNext ==",
            "ComputeStageUXSpec ==",
            "PopoverTokenCoupling ==",
            "PopoverBalanceHoverMutex ==",
            "WidthHysteresisInvariant ==",
            "ComputeStageUXSafetyInvariant =="
        ] {
            #expect(tlaSource.contains(requiredSymbol), "Missing `\(requiredSymbol)` in specs/HimalayaMachines.tla")
        }
        for token in ComputePopoverToken.allCases {
            #expect(tlaSource.contains("\"\(token.rawValue)\""), "Missing token `\(token.rawValue)` in specs/HimalayaMachines.tla PopoverTokens")
        }
        #expect(ComputePopoverToken.allCases.contains(.account))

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

        // Unified `.account` popover token shares single-popover mutex & suppresses balance hovercard
        _ = ux.transition(.openPopover(.account))
        #expect(ux.popoverPhase == .open(token: .account))
        #expect(ux.transition(.balancePointerEntered).isEmpty)
        #expect(ux.balanceHoverPhase == .hidden)
        _ = ux.transition(.openPopover(.model))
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
            .openPopover(.sniperSchedule),
            .openPopover(.account),
            .pointerEnteredPopoverOrAnchor(.gpu),
            .pointerEnteredPopoverOrAnchor(.sniperSchedule),
            .pointerEnteredPopoverOrAnchor(.account),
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
        var sniperPopoverWitnesses = 0
        var accountPopoverWitnesses = 0
        var accountBalanceMutexWitnesses = 0
        var accountSwitchMutexWitnesses = 0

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
            if current.popoverPhase.activeToken == .sniperSchedule {
                sniperPopoverWitnesses += 1
            }
            if current.popoverPhase.activeToken == .account {
                accountPopoverWitnesses += 1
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
                    if current.popoverPhase.activeToken == .account {
                        accountBalanceMutexWitnesses += 1
                    }
                    if next.balanceHoverPhase != .hidden {
                        violations += 1
                    }
                }
                if current.balanceHoverPhase != .hidden, event == .openPopover(.account) {
                    accountBalanceMutexWitnesses += 1
                    if next.balanceHoverPhase != .hidden || next.popoverPhase != .open(token: .account) {
                        violations += 1
                    }
                }
                if let prevTok = current.popoverPhase.activeToken, prevTok != .account, event == .openPopover(.account) {
                    accountSwitchMutexWitnesses += 1
                    if next.popoverPhase != .open(token: .account) || next.balanceHoverPhase != .hidden {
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
        #expect(queue.count >= 400)
        #expect(mutexWitnesses > 0)
        #expect(hysteresisWitnesses > 0)
        #expect(sniperPopoverWitnesses > 0)
        #expect(accountPopoverWitnesses > 0)
        #expect(accountBalanceMutexWitnesses > 0)
        #expect(accountSwitchMutexWitnesses > 0)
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
            return ComputeSniperMachine(
                state: normState,
                nextGeneration: nextGen,
                consecutiveThrottleOrPrecondition: min(m.consecutiveThrottleOrPrecondition, ComputeSniperMachine.maxConsecutiveThrottleOrPrecondition),
                consecutiveCapacity503: min(m.consecutiveCapacity503, 3)
            )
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
        var circuit412Witnesses = 0
        var alternating429_412CircuitWitnesses = 0
        var hard403Witnesses = 0
        var updateCadenceExpiredWitnesses = 0
        var manualInterferenceWitnesses = 0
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

            // Trigger probe when waiting and pipeline is not busy; also test updateCadence (including past windowEndAt!)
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

                // CE #13: updateCadence past windowEndAt MUST expire/rollover cleanly instead of re-arming timer past windowEndAt
                if case .waiting(_, .windowed, _, _, _, _, _, _, _, _, _, _, _, _, _) = cur.sniper.state {
                    var sCadExp = cur.sniper
                    let cadEffs = sCadExp.transition(.updateCadence(.steady, now: postWindowNow, jitterUnit: 0.5, calendar: utc))
                    updateCadenceExpiredWitnesses += 1
                    if case .waiting = sCadExp.state {
                        violations += 1
                    }
                    if case .stopped(.windowExpired) = sCadExp.state,
                       cadEffs.contains(where: { if case .startTickTimer = $0 { return true }; return false }) {
                        violations += 1
                    }
                    enqueue(JointState(sniper: sCadExp, pipeline: cur.pipeline, clockPhase: 3))
                }
            }

            // Manual pipeline launch / config interference while sniper is armed or waiting
            if (cur.sniper.state.isArmed || cur.sniper.state.isWaiting) && !cur.pipeline.isBusy {
                var sInterf = cur.sniper
                _ = sInterf.transition(.cancel)
                var pInterf = cur.pipeline
                _ = pInterf.transition(.startNewRun)
                manualInterferenceWitnesses += 1
                enqueue(JointState(sniper: sInterf, pipeline: pInterf, clockPhase: cur.clockPhase))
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
                        .allocationPrecondition412(activeAssignments: 1),
                        .allocationAcceleratorRejected400,
                        .allocationAuthRequired,
                        .allocationQuotaOrDenylisted403(isDenylisted: false),
                        .allocationQuotaOrDenylisted403(isDenylisted: true),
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
                    if case .stopped(reason: .hardBlocked(.precondition412Exhausted)) = sOut.state {
                        circuit412Witnesses += 1
                    }
                    if case .stopped(reason: .hardBlocked(.quotaExceeded403)) = sOut.state {
                        hard403Witnesses += 1
                    }
                    if case .stopped(reason: .hardBlocked(.denylisted403)) = sOut.state {
                        hard403Witnesses += 1
                    }
                    if case .probing(_, _, _, _, _, _, _, let c429, let c412, _, _, _, _) = cur.sniper.state,
                       cur.sniper.consecutiveThrottleOrPrecondition == ComputeSniperMachine.maxConsecutiveThrottleOrPrecondition - 1,
                       c429 < ComputeSniperMachine.maxConsecutive429 - 1,
                       c412 < ComputeSniperMachine.maxConsecutive412 - 1,
                       case .stopped(reason: .hardBlocked) = sOut.state
                    {
                        alternating429_412CircuitWitnesses += 1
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
                case .preflight, .allocating, .reattaching:
                    _ = pClean.transition(.requestCancel)
                case .mountingDrive, .bootstrapping, .workloadFailed, .exposing, .ready, .recoveringTunnel, .channelUnavailable:
                    let stopToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: pClean.activeEndpoint)
                    _ = pClean.transition(.requestExplicitStop(token: stopToken, reason: .manualStop, saveToDrive: false))
                case .windingDown(let rid, _, _):
                    _ = pClean.transition(.windDownVerified(runID: rid, durationSeconds: 5, costCU: 0.1))
                case .canceling(let rid, _):
                    _ = pClean.transition(.cancelVerified(runID: rid, failureAfterCleanup: nil))
                case .receipt:
                    _ = pClean.transition(.receiptDismissed)
                case .parkedForShuttle:
                    _ = pClean.transition(.prepareForAppTermination)
                case .handedOff:
                    _ = pClean.transition(.resetToIdle)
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

        // Direct deterministic witness for alternating [429, 412, 429, 412] combined circuit breaker (maxAttempts = 10 > 4)
        do {
            var alt = ComputeSniperMachine()
            _ = alt.transition(.startImmediate(cadence: .balanced, candidates: candidates, maxAttempts: 10, now: inWindowEarly))
            let sequence: [SniperProbeOutcome] = [.rateLimited429(retryAfterSeconds: nil), .precondition412(activeAssignments: 1), .rateLimited429(retryAfterSeconds: nil), .precondition412(activeAssignments: 1)]
            for outcome in sequence {
                _ = alt.transition(.triggerNow(now: inWindowEarly, pipelineBusy: false, calendar: utc))
                guard let g = alt.state.activeGeneration else { break }
                _ = alt.transition(.probeOutcome(generation: g, outcome: outcome, now: inWindowEarly, calendar: utc))
            }
            if case .stopped(reason: .hardBlocked(.precondition412Exhausted)) = alt.state {
                alternating429_412CircuitWitnesses += 1
            } else {
                violations += 1
            }
        }

        // Direct deterministic witness for 30x consecutive 503 circuit breaker & 503-preserving-throttle-counter
        var circuit503Witnesses = 0
        do {
            var s503 = ComputeSniperMachine()
            _ = s503.transition(.startImmediate(cadence: .balanced, candidates: candidates, maxAttempts: 120, now: inWindowEarly))
            for _ in 0..<ComputeSniperMachine.maxConsecutiveCapacity503 {
                _ = s503.transition(.triggerNow(now: inWindowEarly, pipelineBusy: false, calendar: utc))
                guard let g = s503.state.activeGeneration else { break }
                _ = s503.transition(.probeOutcome(generation: g, outcome: .capacityMiss503, now: inWindowEarly, calendar: utc))
            }
            if case .stopped(reason: .hardBlocked(.capacity503CircuitBroken)) = s503.state {
                circuit503Witnesses += 1
            } else {
                violations += 1
            }

            // Interleaved 503 between 429 & 412 MUST NOT reset combined throttle/precondition counter
            var interleaved = ComputeSniperMachine()
            _ = interleaved.transition(.startImmediate(cadence: .balanced, candidates: candidates, maxAttempts: 20, now: inWindowEarly))
            let seq: [SniperProbeOutcome] = [
                .rateLimited429(retryAfterSeconds: nil),
                .capacityMiss503,
                .precondition412(activeAssignments: 1),
                .capacityMiss503,
                .rateLimited429(retryAfterSeconds: nil),
                .capacityMiss503,
                .precondition412(activeAssignments: 1)
            ]
            for outcome in seq {
                _ = interleaved.transition(.triggerNow(now: inWindowEarly, pipelineBusy: false, calendar: utc))
                guard let g = interleaved.state.activeGeneration else { break }
                _ = interleaved.transition(.probeOutcome(generation: g, outcome: outcome, now: inWindowEarly, calendar: utc))
            }
            if case .stopped(reason: .hardBlocked(.precondition412Exhausted)) = interleaved.state {
                alternating429_412CircuitWitnesses += 1
            } else {
                violations += 1
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canReachClean.count == queue.count, "Every reachable coupled Sniper x Pipeline state must reach clean idle")
        #expect(queue.count >= 50)
        #expect(mutexWitnesses > 0)
        #expect(windowExpiryWitnesses > 0)
        #expect(circuit429Witnesses > 0)
        #expect(circuit412Witnesses > 0)
        #expect(circuit503Witnesses > 0)
        #expect(alternating429_412CircuitWitnesses > 0)
        #expect(hard403Witnesses > 0)
        #expect(updateCadenceExpiredWitnesses > 0)
        #expect(manualInterferenceWitnesses > 0)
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
        case .reconciling(let rid, let sid, let target, let prev, let trigger):
            normalizedState = .reconciling(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target,
                previousConfig: prev,
                trigger: trigger
            )
        case .succeeded(let rid, let sid, let target):
            normalizedState = .succeeded(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target
            )
        case .failed(let rid, let sid, let target, let reason, let still, let rolledBack, let prev):
            normalizedState = .failed(
                runID: normalizeGen(rid),
                swapID: normalizeGen(sid),
                target: target,
                reason: reason,
                oldModelStillServing: still,
                rolledBack: rolledBack,
                previousConfig: prev
            )
        }
        let next: UInt64 = normalizedState.activeSwapID == 1 ? 2 : 1
        return ColabModelSwapMachine(state: normalizedState, nextSwapID: next)
    }

    @Test("BFS 11: ColabModelSwapMachine reaches all 6 states (incl. .reconciling), 3 stages & 8 failure reasons, proves SwapNeverStopsGPU, rollback semantics, non-swallowing 404 in .canceling, OldModelServingMonotonic, NoStuckCanceling, stale-(runID,swapID) isolation, deadlock freedom & reverse-BFS liveness")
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
            events.append(.startReconcileAfterRestart(runID: rid, target: targetNew, previousConfig: prevConfig, pipelineIsRunning: true))
            events.append(.sessionLost404(runID: rid))
            events.append(.restorePreviousModel(runID: rid, pipelineIsRunning: true))
            events.append(.restorePreviousModel(runID: rid, pipelineIsRunning: false))
            for sid in ids {
                for stage in ColabModelSwapMachine.Stage.allCases {
                    events.append(.progressUpdated(runID: rid, swapID: sid, stage: stage, oldServerStopped: false))
                    events.append(.progressUpdated(runID: rid, swapID: sid, stage: stage, oldServerStopped: true))
                }
                events.append(.swapSucceeded(runID: rid, swapID: sid))
                for reason in ColabModelSwapMachine.FailureReason.allCases {
                    events.append(.swapFailed(runID: rid, swapID: sid, reason: reason, oldServerStopped: false, rolledBack: false))
                    events.append(.swapFailed(runID: rid, swapID: sid, reason: reason, oldServerStopped: true, rolledBack: false))
                }
                events.append(.swapFailed(runID: rid, swapID: sid, reason: .serverStartOrOOMFailed, oldServerStopped: true, rolledBack: true))
                events.append(.cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: true))
                events.append(.cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: false))
                events.append(.cancelTimedOut(runID: rid, swapID: sid))
                events.append(.connectionLostOrTimedOut(runID: rid, swapID: sid))
                events.append(.reconcileCompleted(runID: rid, swapID: sid, outcome: .targetLive(targetNew)))
                events.append(.reconcileCompleted(runID: rid, swapID: sid, outcome: .previousModelLive(rolledBack: false)))
                events.append(.reconcileCompleted(runID: rid, swapID: sid, outcome: .previousModelLive(rolledBack: true)))
                events.append(.reconcileCompleted(runID: rid, swapID: sid, outcome: .noServerRunning(reason: .canceledAfterOldStopped)))
                events.append(.reconcileCompleted(runID: rid, swapID: sid, outcome: .sessionLost404))
                events.append(.reconcileFailed(runID: rid, swapID: sid, reason: .backendError))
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
        var reachedReconcileTriggers = Set<ColabModelSwapMachine.ReconcileTrigger>()
        var edges = 0
        var violations = 0
        var deadlocks = 0

        // Anti-vacuous witness counters
        var staleCallbacksDropped = 0
        var concurrentStartRejected = 0
        var invalidStartRejected = 0
        var monotonicOldStoppedWitnesses = 0
        var rolledBackFailedWitnesses = 0
        var cancelToReconcileWitnesses = 0
        var cancelTimeoutToReconcileWitnesses = 0
        var canceling404NotSwallowedWitnesses = 0
        var reconcileToIdleWitnesses = 0
        var reconcileToRolledBackWitnesses = 0
        var reconcileToTargetLiveWitnesses = 0
        var restoreStartedWitnesses = 0
        var swapSucceededWitnesses = 0
        var cancelLateCommitWitnesses = 0
        var pipelineExitAbortBusyWitnesses = 0
        var cancelingEscapeWitnesses = 0
        var reconcilingEscapeWitnesses = 0
        var unexpectedCancelWhileSwappingWitnesses = 0

        func stateTag(_ s: ColabModelSwapMachine.State) -> String {
            switch s {
            case .idle: return "idle"
            case .swapping: return "swapping"
            case .canceling: return "canceling"
            case .reconciling: return "reconciling"
            case .succeeded: return "succeeded"
            case .failed: return "failed"
            }
        }

        func verifyEffectNeverReleasesGPUOrTunnel(_ effect: ColabModelSwapMachine.Effect) -> Bool {
            // Exhaustive switch guarantees at compile time that NO GPU stop / unassign / tunnel close effect exists.
            switch effect {
            case .executeModelSwap,
                 .cancelSwapTask,
                 .scheduleCancelTimeout,
                 .reconcileRemoteWorkload,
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
            if case .reconciling(_, _, _, _, let trigger) = current.state {
                reachedReconcileTriggers.insert(trigger)
            }
            if case .failed(_, _, _, let reason, let still, let rolledBack, _) = current.state {
                reachedReasons.insert(reason)
                if rolledBack {
                    rolledBackFailedWitnesses += 1
                    if !still || reason == .sessionLost404 || current.canRestorePreviousModel {
                        violations += 1
                    }
                }
                if reason == .sessionLost404 && current.canRestorePreviousModel {
                    violations += 1
                }
                if still && current.canRestorePreviousModel {
                    violations += 1
                }
            }

            var hasProgress = false
            var cancelingHasEscape = false
            var reconcilingHasEscape = false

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
                // unless remote rollback succeeded (`wasRolledBack == true`)!
                if current.activeSwapID > 0,
                   nextMachine.activeSwapID == current.activeSwapID,
                   (current.isSwapping || current.isCanceling || current.failureReason != nil),
                   (nextMachine.isSwapping || nextMachine.isCanceling || nextMachine.failureReason != nil),
                   !nextMachine.wasRolledBack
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
                         .swapFailed(let r, let s, _, _, _),
                         .cancelCompleted(let r, let s, _),
                         .cancelTimedOut(let r, let s),
                         .connectionLostOrTimedOut(let r, let s),
                         .reconcileCompleted(let r, let s, _),
                         .reconcileFailed(let r, let s, _),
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

                // Invariant 6: NoStuckCanceling — canceling enters `.reconciling` on cancelCompleted / cancelTimedOut and NEVER swallows 404!
                if case .canceling(let curRID, let curSID, _, _, _) = current.state {
                    switch event {
                    case .cancelCompleted(let r, let s, _) where r == curRID && s == curSID:
                        cancelingHasEscape = true
                        cancelToReconcileWitnesses += 1
                        if case .reconciling(curRID, curSID, _, _, .cancelCompleted) = nextMachine.state,
                           effects == [.reconcileRemoteWorkload(runID: curRID, swapID: curSID)] {
                        } else { violations += 1 }
                    case .cancelTimedOut(let r, let s) where r == curRID && s == curSID:
                        cancelingHasEscape = true
                        cancelTimeoutToReconcileWitnesses += 1
                        if case .reconciling(curRID, curSID, _, _, .cancelTimedOut) = nextMachine.state,
                           effects == [.reconcileRemoteWorkload(runID: curRID, swapID: curSID)] {
                        } else { violations += 1 }
                    case .sessionLost404(let r) where r == curRID:
                        cancelingHasEscape = true
                        canceling404NotSwallowedWitnesses += 1
                        if case .failed(curRID, curSID, _, .sessionLost404, false, false, _) = nextMachine.state, effects.isEmpty {
                        } else { violations += 1 }
                    case .swapFailed(let r, let s, .sessionLost404, _, _) where r == curRID && s == curSID:
                        cancelingHasEscape = true
                        canceling404NotSwallowedWitnesses += 1
                        if case .failed(curRID, curSID, _, .sessionLost404, false, false, _) = nextMachine.state, effects.isEmpty {
                        } else { violations += 1 }
                    case .abortForPipelineExit:
                        cancelingHasEscape = true
                    default:
                        break
                    }
                }

                // Invariant 6b (CE #2 + Phase 2): Unexpected `.cancelCompleted` arriving while `.swapping` enters `.reconciling`
                if case .swapping(let curRID, let curSID, _, _, _, _) = current.state,
                   case .cancelCompleted(let r, let s, _) = event,
                   r == curRID && s == curSID
                {
                    unexpectedCancelWhileSwappingWitnesses += 1
                    if case .reconciling(curRID, curSID, _, _, .cancelCompleted) = nextMachine.state,
                       effects == [.reconcileRemoteWorkload(runID: curRID, swapID: curSID)] {
                    } else { violations += 1 }
                }

                // Invariant 6c: `.reconciling` settles deterministically on reconcileCompleted / reconcileFailed / sessionLost404
                if case .reconciling(let curRID, let curSID, _, _, _) = current.state {
                    switch event {
                    case .reconcileCompleted(let r, let s, let outcome) where r == curRID && s == curSID:
                        reconcilingHasEscape = true
                        switch outcome {
                        case .targetLive(let liveTarget):
                            reconcileToTargetLiveWitnesses += 1
                            if nextMachine.state != .succeeded(runID: curRID, swapID: curSID, target: liveTarget) {
                                violations += 1
                            }
                        case .previousModelLive(false):
                            reconcileToIdleWitnesses += 1
                            if nextMachine.state != .idle || !effects.isEmpty { violations += 1 }
                        case .previousModelLive(true):
                            reconcileToRolledBackWitnesses += 1
                            if case .failed(curRID, curSID, _, _, true, true, _) = nextMachine.state, effects.isEmpty {
                            } else { violations += 1 }
                        case .noServerRunning, .sessionLost404:
                            if case .failed(curRID, curSID, _, _, false, false, _) = nextMachine.state, effects.isEmpty {
                            } else { violations += 1 }
                        }
                    case .reconcileFailed(let r, let s, _) where r == curRID && s == curSID:
                        reconcilingHasEscape = true
                    case .sessionLost404(let r) where r == curRID:
                        reconcilingHasEscape = true
                    case .abortForPipelineExit:
                        reconcilingHasEscape = true
                    default:
                        break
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

                // Invariant 8: abortForPipelineExit always returns to .idle and cancels iff swapping/canceling
                if case .abortForPipelineExit = event {
                    if nextMachine.state != .idle {
                        violations += 1
                    }
                    if current.isSwapping || current.isCanceling {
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
            if current.isReconciling {
                if reconcilingHasEscape {
                    reconcilingEscapeWitnesses += 1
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
        #expect(reachedStateTags.count == 6, "All 6 explicit swap states must be reachable (found \(reachedStateTags.count))")
        #expect(reachedStages.count == ColabModelSwapMachine.Stage.allCases.count, "All 3 swap stages must be reachable")
        #expect(reachedReasons.count == ColabModelSwapMachine.FailureReason.allCases.count, "All 8 swap failure reasons must be reachable")
        #expect(reachedReconcileTriggers.count == ColabModelSwapMachine.ReconcileTrigger.allCases.count, "All 4 reconcile triggers must be reachable")
        #expect(queue.count >= 40, "Anti-vacuous guard: expected >= 40 reachable swap states (got \(queue.count))")
        #expect(edges >= 2_000, "Anti-vacuous guard: expected >= 2000 explored edges (got \(edges))")
        #expect(staleCallbacksDropped > 0)
        #expect(concurrentStartRejected > 0)
        #expect(invalidStartRejected > 0)
        #expect(monotonicOldStoppedWitnesses > 0)
        #expect(rolledBackFailedWitnesses > 0)
        #expect(cancelToReconcileWitnesses > 0)
        #expect(cancelTimeoutToReconcileWitnesses > 0)
        #expect(canceling404NotSwallowedWitnesses > 0)
        #expect(reconcileToIdleWitnesses > 0)
        #expect(reconcileToRolledBackWitnesses > 0)
        #expect(reconcileToTargetLiveWitnesses > 0)
        #expect(restoreStartedWitnesses > 0)
        #expect(swapSucceededWitnesses > 0)
        #expect(cancelLateCommitWitnesses > 0)
        #expect(pipelineExitAbortBusyWitnesses > 0)
        #expect(cancelingEscapeWitnesses > 0)
        #expect(reconcilingEscapeWitnesses > 0)
        #expect(unexpectedCancelWhileSwappingWitnesses > 0)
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
        var unexpectedCancelWhileSwappingCoupledWitnesses = 0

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
                    if (cur.swap.isSwapping || cur.swap.isCanceling) && abortEffs.isEmpty {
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
                .swapFailed(runID: rid, swapID: sid, reason: .serverStartOrOOMFailed, oldServerStopped: true, rolledBack: true),
                .requestCancel,
                .cancelCompleted(runID: rid, swapID: sid, oldModelStillServing: true),
                .cancelTimedOut(runID: rid, swapID: sid),
                .reconcileCompleted(runID: rid, swapID: sid, outcome: .previousModelLive(rolledBack: false)),
                .reconcileCompleted(runID: rid, swapID: sid, outcome: .previousModelLive(rolledBack: true)),
                .reconcileCompleted(runID: rid, swapID: sid, outcome: .noServerRunning(reason: .canceledAfterOldStopped)),
                .restorePreviousModel(runID: rid, pipelineIsRunning: cur.pipeline.isRunning),
                .successHitstopElapsed(runID: rid, swapID: sid),
                .dismissFailure
            ]
            for ev in swapEvents {
                var s = cur.swap
                let effs = s.transition(ev)
                if cur.swap.isSwapping, case .cancelCompleted(let r, let sidEv, _) = ev,
                   r == cur.swap.activeRunID, sidEv == cur.swap.activeSwapID {
                    unexpectedCancelWhileSwappingCoupledWitnesses += 1
                    if !s.isReconciling { violations += 1 }
                }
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
        #expect(unexpectedCancelWhileSwappingCoupledWitnesses > 0)
    }

    // MARK: - 13. Dual-Node Mode A Cross-Machine Shuttle Coupled BFS (Node A x Node B x Remote VM)

    @Test("BFS 13: Dual-node Mode A shuttle coupled BFS (Node A x Node B x Remote VM) proves 100% vmAlive (zero accidental unassign), non-owner/parked zero SSH hijack across DarkWake/network/429/1Hz-stale-guard, epoch fencing, and deterministic convergence")
    func testDualNodeShuttleCoupledBFS() {
        let ep = "m-s-shuttle-gpu"
        let guardToken = UserReleaseToken(source: .explicitGuardShutdown, endpoint: ep)
        let manualToken = UserReleaseToken(source: .stopConfirmationSheet, endpoint: ep)

        enum NodeID: Int, Hashable {
            case a = 0
            case b = 1
            var other: NodeID { self == .a ? .b : .a }
            var displayName: String { self == .a ? "Mac-A" : "Mac-B" }
        }

        enum WatchdogDeadlinePhase: Int, Hashable {
            case healthy = 0
            case handoffGrace = 1
            case staleLocalExpired = 2
        }

        struct NodeState: Hashable {
            var pipeline: ColabPipelineMachine
            var tunnel: ColabTunnelMachine
            var knownEpoch: Int
            var online: Bool
        }

        struct RemoteVMState: Hashable {
            var owner: NodeID
            var ownerState: RemoteOwnerLeaseState
            var ownerEpoch: Int
            var sshHolder: NodeID?
            var vmAlive: Bool
            var watchdogDeadline: WatchdogDeadlinePhase
            var rateLimited429: Bool
        }

        struct DualNodeShuttleState: Hashable {
            var nodeA: NodeState
            var nodeB: NodeState
            var remote: RemoteVMState

            subscript(_ id: NodeID) -> NodeState {
                get { id == .a ? nodeA : nodeB }
                set { if id == .a { nodeA = newValue } else { nodeB = newValue } }
            }
        }

        func compressEpoch(_ value: Int, map: [Int: Int]) -> Int {
            value > 0 ? (map[value] ?? 1) : 0
        }

        func normalizePipelineForShuttle(_ m: ColabPipelineMachine, epochMap: [Int: Int]) -> ColabPipelineMachine {
            let normState: ColabPipelineMachine.State = switch m.state {
            case .idle: .idle
            case .reattaching(_, let endpoint, let origin):
                .reattaching(runID: 1, endpoint: endpoint, origin: origin)
            case .ready(_, let endpoint, _):
                .ready(runID: 1, endpoint: endpoint, readyConfirmationActive: false)
            case .recoveringTunnel(_, let endpoint, _):
                .recoveringTunnel(runID: 1, endpoint: endpoint, attempt: 1)
            case .channelUnavailable(_, let endpoint):
                .channelUnavailable(runID: 1, endpoint: endpoint)
            case .parkedForShuttle(let endpoint, let keepalive, let epoch):
                .parkedForShuttle(endpoint: endpoint, keepaliveActive: keepalive, leaseEpoch: compressEpoch(epoch, map: epochMap))
            case .handedOff(let endpoint, let dev, let epoch):
                .handedOff(endpoint: endpoint, toDeviceName: dev, leaseEpoch: compressEpoch(epoch, map: epochMap))
            case .windingDown(_, let endpoint, let save):
                .windingDown(runID: 1, endpoint: endpoint, saveToDrive: save)
            default:
                m.state
            }
            return ColabPipelineMachine(state: normState, nextRunID: normState.activeRunID == 1 ? 2 : 1)
        }

        func normalizeTunnelForShuttle(_ t: ColabTunnelMachine) -> ColabTunnelMachine {
            let normState: ColabTunnelMachine.State = switch t.state {
            case .disconnected: .disconnected
            case .lockedClosed: .lockedClosed
            case .sessionLost(let endpoint, let reason): .sessionLost(endpoint: endpoint, reason: reason)
            case .active(let endpoint, let ssh, let cf):
                .active(endpoint: endpoint, ssh: ssh.isReconnecting ? .reconnecting(attempt: 1) : ssh, cloudflare: cf)
            }
            let sshGen: UInt64 = (normState.sshPhase == .connected || normState.sshPhase.isInFlight) ? 1 : 0
            let cfGen: UInt64 = (normState.cloudflarePhase == .starting || normState.cloudflarePhase == .active) ? 1 : 0
            return ColabTunnelMachine(
                state: normState,
                activeGeneration: sshGen,
                nextGeneration: sshGen == 1 ? 2 : 1,
                activeCloudflareGeneration: cfGen,
                nextCloudflareGeneration: cfGen == 1 ? 2 : 1,
                backgroundReconnectAttempt: min(1, t.backgroundReconnectAttempt)
            )
        }

        func normalizeJoint(_ raw: DualNodeShuttleState) -> DualNodeShuttleState {
            // Order-preserving rank compression over all positive epochs preserves every <, ==, > relation
            // while bounding epochs to {0, 1, 2, 3} for exact bisimulation with unlimited A <-> B shuttles.
            var positiveEpochs = Set<Int>()
            for e in [
                raw.remote.ownerEpoch,
                raw.nodeA.knownEpoch,
                raw.nodeB.knownEpoch,
                raw.nodeA.pipeline.shuttleLeaseEpoch ?? 0,
                raw.nodeB.pipeline.shuttleLeaseEpoch ?? 0
            ] where e > 0 {
                positiveEpochs.insert(e)
            }
            let sorted = positiveEpochs.sorted()
            var epochMap: [Int: Int] = [:]
            for (idx, val) in sorted.enumerated() {
                epochMap[val] = idx + 1
            }

            var out = raw
            out.remote.ownerEpoch = compressEpoch(raw.remote.ownerEpoch, map: epochMap)
            out.nodeA.knownEpoch = compressEpoch(raw.nodeA.knownEpoch, map: epochMap)
            out.nodeB.knownEpoch = compressEpoch(raw.nodeB.knownEpoch, map: epochMap)
            out.nodeA.pipeline = normalizePipelineForShuttle(raw.nodeA.pipeline, epochMap: epochMap)
            out.nodeB.pipeline = normalizePipelineForShuttle(raw.nodeB.pipeline, epochMap: epochMap)
            out.nodeA.tunnel = normalizeTunnelForShuttle(raw.nodeA.tunnel)
            out.nodeB.tunnel = normalizeTunnelForShuttle(raw.nodeB.tunnel)
            return out
        }

        func hasStopEffect(_ effects: [ColabPipelineMachine.Effect]) -> Bool {
            effects.contains {
                if case .stopAndVerifySession = $0 { return true }
                return false
            }
        }

        func hasSpawnSSHEffect(_ effects: [ColabTunnelMachine.Effect]) -> Bool {
            effects.contains {
                if case .spawnLocalSSHForward = $0 { return true }
                return false
            }
        }

        func applyShuttlePipelineEffects(
            _ effects: [ColabPipelineMachine.Effect],
            node: inout NodeState,
            remote: inout RemoteVMState,
            nodeID: NodeID
        ) {
            for eff in effects {
                switch eff {
                case .detachLocalTunnelForShuttle:
                    let tEffs = node.tunnel.transition(.suspendForShuttle)
                    if tEffs.contains(.closeCloudflareTunnel) {
                        // Remote Cloudflare MUST survive shuttle detach.
                        remote.vmAlive = false
                    }
                    if remote.sshHolder == nodeID {
                        remote.sshHolder = nil
                    }
                case .stopAndVerifySession:
                    remote.vmAlive = false
                default:
                    break
                }
            }
        }

        // Initial state: Node A actively owns the live GPU (epoch 1, SSH connected, CF active); Node B is idle.
        let initA = NodeState(
            pipeline: ColabPipelineMachine(state: .ready(runID: 1, endpoint: ep, readyConfirmationActive: false), nextRunID: 2),
            tunnel: ColabTunnelMachine(
                state: .active(endpoint: ep, ssh: .connected, cloudflare: .active),
                activeGeneration: 1,
                nextGeneration: 2,
                activeCloudflareGeneration: 1,
                nextCloudflareGeneration: 2
            ),
            knownEpoch: 1,
            online: true
        )
        let initB = NodeState(
            pipeline: ColabPipelineMachine(state: .idle, nextRunID: 1),
            tunnel: ColabTunnelMachine(state: .disconnected),
            knownEpoch: 0,
            online: true
        )
        let initRemote = RemoteVMState(
            owner: .a,
            ownerState: .active,
            ownerEpoch: 1,
            sshHolder: .a,
            vmAlive: true,
            watchdogDeadline: .healthy,
            rateLimited429: false
        )
        let initial = normalizeJoint(DualNodeShuttleState(nodeA: initA, nodeB: initB, remote: initRemote))

        var stateToID: [DualNodeShuttleState: Int] = [initial: 0]
        var queue: [DualNodeShuttleState] = [initial]
        var reverseAdj: [[Int]] = [[]]

        var edges = 0
        var violations = 0
        var deadlocks = 0

        // Anti-vacuous-truth witnesses
        var parkKeepaliveWitnesses = 0
        var parkOfflineWitnesses = 0
        var takeoverAtoBWitnesses = 0
        var takeoverBtoAWitnesses = 0
        var resumeFromParkedWitnesses = 0
        var yieldToRemoteOwnerWitnesses = 0
        var staleEpochRejectedWitnesses = 0
        var darkWakeBlockedWitnesses = 0
        var networkRecoverBlockedWitnesses = 0
        var stale1HzGuardBlockedWitnesses = 0
        var handedOffManualStopBlockedWitnesses = 0
        var rateLimit429Witnesses = 0
        var handoffGraceWitnesses = 0
        var dismissHandedOffWitnesses = 0
        var passiveReattachRestoredParkedWitnesses = 0
        var passiveReattachBlockedStealingOtherParkedWitnesses = 0

        var cursor = 0
        while cursor < queue.count {
            let currentID = cursor
            let cur = queue[cursor]
            cursor += 1
            var hasProgress = false

            // Global safety invariants on every reachable state
            if !cur.remote.vmAlive {
                violations += 1
            }
            for nid in [NodeID.a, NodeID.b] {
                let n = cur[nid]
                if n.pipeline.isParkedForShuttle || n.pipeline.isHandedOff {
                    if n.pipeline.isBilling
                        || n.pipeline.allowsAutoTunnelReconnect
                        || n.pipeline.allowsGuardShutdown
                        || n.tunnel.isSSHConnected
                        || n.tunnel.isAnyChannelInFlight
                        || n.tunnel.allowsAutoReconnect
                        || cur.remote.sshHolder == nid
                    {
                        violations += 1
                    }

                    // Side-probes: DarkWake / network recovery / background tick NEVER spawn SSH;
                    // 1Hz stale guard ticks NEVER stop VM; handedOff blocks EVEN manual UserReleaseToken stop;
                    // stale epochs are rejected.
                    var tProbe = n.tunnel
                    if hasSpawnSSHEffect(tProbe.transition(.forceReconnectNow)) { violations += 1 } else { darkWakeBlockedWitnesses += 1 }
                    if hasSpawnSSHEffect(tProbe.transition(.networkBecameAvailable)) { violations += 1 } else { networkRecoverBlockedWitnesses += 1 }
                    if hasSpawnSSHEffect(tProbe.transition(.backgroundReconnectTick)) { violations += 1 }

                    var pProbe = n.pipeline
                    if hasStopEffect(pProbe.transition(.requestWindDown(reason: .maxRunLimitReached, saveToDrive: false)))
                        || hasStopEffect(pProbe.transition(.requestWindDown(reason: .balanceFloorReached, saveToDrive: false)))
                        || hasStopEffect(pProbe.transition(.requestWindDown(reason: .idleTimeout, saveToDrive: false)))
                        || hasStopEffect(pProbe.transition(.requestExplicitStop(token: guardToken, reason: .maxRunLimitReached, saveToDrive: false)))
                    {
                        violations += 1
                    } else {
                        stale1HzGuardBlockedWitnesses += 1
                    }

                    if n.pipeline.isHandedOff {
                        var mProbe = n.pipeline
                        let mEffs = mProbe.transition(.requestExplicitStop(token: manualToken, reason: .manualStop, saveToDrive: false))
                        if !mEffs.isEmpty || mProbe.state != n.pipeline.state {
                            violations += 1
                        } else {
                            handedOffManualStopBlockedWitnesses += 1
                        }
                    }

                    if let curEpoch = n.pipeline.shuttleLeaseEpoch, curEpoch > 0 {
                        var sProbe = n.pipeline
                        let sEffs = sProbe.transition(.yieldToRemoteOwner(toDeviceName: "Stale-Mac", leaseEpoch: curEpoch - 1))
                        if !sEffs.isEmpty || sProbe.state != n.pipeline.state {
                            violations += 1
                        } else {
                            staleEpochRejectedWitnesses += 1
                        }
                    }
                }
            }

            func emitNext(_ rawNext: DualNodeShuttleState) {
                edges += 1
                let norm = normalizeJoint(rawNext)
                if !norm.remote.vmAlive {
                    violations += 1
                }
                if norm != cur { hasProgress = true }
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

            // Symmetric per-node shuttle transitions
            for nid in [NodeID.a, NodeID.b] {
                let n = cur[nid]

                // 1. Park Keepalive (active owner only, CAS on knownEpoch == remote.ownerEpoch)
                if n.online,
                   cur.remote.owner == nid,
                   n.knownEpoch == cur.remote.ownerEpoch,
                   (n.pipeline.state.isRunning)
                {
                    var next = cur
                    var node = next[nid]
                    let effs = node.pipeline.transition(.parkForShuttle(keepaliveActive: true, leaseEpoch: next.remote.ownerEpoch))
                    if hasStopEffect(effs) { violations += 1 }
                    applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                    next[nid] = node
                    next.remote.ownerState = .parkedKeepalive
                    parkKeepaliveWitnesses += 1
                    emitNext(next)
                }

                // 2. Park Offline (active owner or keepalive-parked owner -> extends watchdog handoffGrace & goes offline)
                if n.online,
                   cur.remote.owner == nid,
                   n.knownEpoch == cur.remote.ownerEpoch,
                   (n.pipeline.state.isRunning || {
                       if case .parkedForShuttle(_, true, _) = n.pipeline.state { return true }
                       return false
                   }())
                {
                    var next = cur
                    var node = next[nid]
                    let effs = node.pipeline.transition(.parkForShuttle(keepaliveActive: false, leaseEpoch: next.remote.ownerEpoch))
                    if hasStopEffect(effs) { violations += 1 }
                    applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                    node.online = false
                    next[nid] = node
                    next.remote.ownerState = .detachedOffline
                    next.remote.watchdogDeadline = .handoffGrace
                    parkOfflineWitnesses += 1
                    handoffGraceWitnesses += 1
                    emitNext(next)
                }

                // 3. Start Resume / Takeover (skips assign & bootstrap, enters .reattaching)
                if n.online {
                    switch n.pipeline.state {
                    case .idle:
                        var next = cur
                        var node = next[nid]
                        let effs = node.pipeline.transition(.startReattach(endpoint: ep, origin: .appRestartRecovery))
                        if hasStopEffect(effs) { violations += 1 }
                        next[nid] = node
                        emitNext(next)
                    case .parkedForShuttle:
                        var next = cur
                        var node = next[nid]
                        let effs = node.pipeline.transition(.resumeFromShuttle(endpoint: ep))
                        if hasStopEffect(effs) { violations += 1 }
                        next[nid] = node
                        resumeFromParkedWitnesses += 1
                        emitNext(next)
                    case .handedOff:
                        var next = cur
                        var node = next[nid]
                        let effs = node.pipeline.transition(.takeoverFromShuttle(endpoint: ep))
                        if hasStopEffect(effs) { violations += 1 }
                        next[nid] = node
                        emitNext(next)
                    default:
                        break
                    }
                }

                // 4a. Passive Cold-Start Reattach observing own remote parked lease restores `.parkedForShuttle` without `claimActive` or SSH (P0-1)
                if n.online,
                   case .reattaching = n.pipeline.state,
                   cur.remote.owner == nid,
                   cur.remote.ownerState != .active
                {
                    var next = cur
                    var node = next[nid]
                    let keepalive = next.remote.ownerState == .parkedKeepalive
                    let effs = node.pipeline.transition(.parkForShuttle(keepaliveActive: keepalive, leaseEpoch: next.remote.ownerEpoch))
                    if hasStopEffect(effs) || !node.pipeline.isParkedForShuttle { violations += 1 }
                    applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                    node.knownEpoch = next.remote.ownerEpoch
                    next[nid] = node
                    passiveReattachRestoredParkedWitnesses += 1
                    emitNext(next)
                }

                // 4b. Complete Atomic Claim & Reattach SSH (handles both normal claim and Colab 429 throttle)
                if n.online, case .reattaching(let rid, _, _) = n.pipeline.state {
                    var next = cur
                    var node = next[nid]
                    if next.remote.rateLimited429 {
                        rateLimit429Witnesses += 1
                        let effs = node.pipeline.transition(.reattachFailed(runID: rid, isNotFound404: false))
                        if hasStopEffect(effs) { violations += 1 }
                        next[nid] = node
                        emitNext(next)
                    } else {
                        let prevOwner = next.remote.owner
                        if prevOwner == .a && nid == .b { takeoverAtoBWitnesses += 1 }
                        if prevOwner == .b && nid == .a { takeoverBtoAWitnesses += 1 }

                        next.remote.owner = nid
                        next.remote.ownerState = .active
                        next.remote.ownerEpoch += 1
                        next.remote.watchdogDeadline = .healthy
                        node.knownEpoch = next.remote.ownerEpoch

                        let effs = node.pipeline.transition(.reattachSucceeded(runID: rid))
                        if hasStopEffect(effs) { violations += 1 }
                        _ = node.pipeline.transition(.readyConfirmationElapsed(runID: rid))
                        _ = node.tunnel.transition(.resetForNewSession)
                        _ = node.tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
                        _ = node.tunnel.transition(.connectionEstablished(generation: node.tunnel.activeGeneration))
                        _ = node.tunnel.transition(.cloudflareReady(generation: node.tunnel.activeCloudflareGeneration))
                        next.remote.sshHolder = nid
                        next[nid] = node

                        // If the previous owner still held a live SSH forward, remote VM takeover drops its SSH forward.
                        var other = next[nid.other]
                        if other.tunnel.isSSHConnected {
                            _ = other.tunnel.transition(.suspendForShuttle)
                            next[nid.other] = other
                        }
                        emitNext(next)
                    }
                }

                // 5. Heartbeat / Owner Check Fencing -> immediate convergence to .handedOff
                if n.online,
                   cur.remote.owner != nid,
                   (n.pipeline.state.isRunning || n.pipeline.isParkedForShuttle || {
                       if case .reattaching = n.pipeline.state { return true }
                       return false
                   }())
                {
                    var next = cur
                    var node = next[nid]
                    let effs = node.pipeline.transition(
                        .yieldToRemoteOwner(toDeviceName: next.remote.owner.displayName, leaseEpoch: next.remote.ownerEpoch)
                    )
                    if hasStopEffect(effs) { violations += 1 }
                    applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                    node.knownEpoch = next.remote.ownerEpoch
                    next[nid] = node
                    yieldToRemoteOwnerWitnesses += 1
                    if case .reattaching = n.pipeline.state, cur.remote.ownerState != .active {
                        passiveReattachBlockedStealingOtherParkedWitnesses += 1
                    }
                    emitNext(next)
                }

                // 6. Network drop (offline flap)
                if n.online {
                    var next = cur
                    var node = next[nid]
                    node.online = false
                    if case .ready(let rid, _, _) = node.pipeline.state {
                        let effs = node.pipeline.transition(.tunnelDropped(runID: rid, manual: false))
                        if hasStopEffect(effs) { violations += 1 }
                        if node.tunnel.isSSHConnected {
                            _ = node.tunnel.transition(.connectionDropped(generation: node.tunnel.activeGeneration))
                        }
                        if next.remote.sshHolder == nid {
                            next.remote.sshHolder = nil
                        }
                    }
                    next[nid] = node
                    emitNext(next)
                }

                // 7. DarkWake / Network recovery (non-owner/parked NEVER spawn SSH; split-brain wakes yield!)
                if !n.online {
                    var next = cur
                    var node = next[nid]
                    node.online = true
                    if node.pipeline.isParkedForShuttle || node.pipeline.isHandedOff || node.pipeline.state == .idle {
                        // Pipeline & tunnel fencing strictly block auto-reconnect on DarkWake / network recovery.
                        let tEffs = node.tunnel.transition(.networkBecameAvailable)
                        if hasSpawnSSHEffect(tEffs) || node.pipeline.allowsAutoTunnelReconnect {
                            violations += 1
                        }
                    } else if next.remote.owner != nid {
                        let effs = node.pipeline.transition(
                            .yieldToRemoteOwner(toDeviceName: next.remote.owner.displayName, leaseEpoch: next.remote.ownerEpoch)
                        )
                        if hasStopEffect(effs) { violations += 1 }
                        applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                        node.knownEpoch = next.remote.ownerEpoch
                    } else if case .recoveringTunnel(let rid, _, _) = node.pipeline.state {
                        if next.remote.rateLimited429 {
                            rateLimit429Witnesses += 1
                            let effs = node.pipeline.transition(.exposeFailed(runID: rid))
                            if hasStopEffect(effs) { violations += 1 }
                        } else {
                            let effs = node.pipeline.transition(.tunnelRecovered(runID: rid))
                            if hasStopEffect(effs) { violations += 1 }
                            if node.tunnel.isLockedClosed || node.tunnel.state == .disconnected {
                                _ = node.tunnel.transition(.resetForNewSession)
                                _ = node.tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
                            }
                            _ = node.tunnel.transition(.connectionEstablished(generation: node.tunnel.activeGeneration))
                            _ = node.tunnel.transition(.cloudflareReady(generation: node.tunnel.activeCloudflareGeneration))
                            next.remote.sshHolder = nid
                        }
                    } else if case .channelUnavailable(let rid, _) = node.pipeline.state {
                        if !next.remote.rateLimited429 {
                            let effs = node.pipeline.transition(.tunnelRecovered(runID: rid))
                            if hasStopEffect(effs) { violations += 1 }
                            if node.tunnel.isLockedClosed || node.tunnel.state == .disconnected {
                                _ = node.tunnel.transition(.resetForNewSession)
                                _ = node.tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
                            }
                            _ = node.tunnel.transition(.connectionEstablished(generation: node.tunnel.activeGeneration))
                            _ = node.tunnel.transition(.cloudflareReady(generation: node.tunnel.activeCloudflareGeneration))
                            next.remote.sshHolder = nid
                        }
                    }
                    next[nid] = node
                    emitNext(next)
                }

                // 8. Online owner recovery from channelUnavailable / recoveringTunnel (when 429 clears)
                if n.online, cur.remote.owner == nid, !cur.remote.rateLimited429 {
                    if case .channelUnavailable(let rid, _) = n.pipeline.state {
                        var next = cur
                        var node = next[nid]
                        let effs = node.pipeline.transition(.tunnelRecovered(runID: rid))
                        if hasStopEffect(effs) { violations += 1 }
                        _ = node.tunnel.transition(.resetForNewSession)
                        _ = node.tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
                        _ = node.tunnel.transition(.connectionEstablished(generation: node.tunnel.activeGeneration))
                        _ = node.tunnel.transition(.cloudflareReady(generation: node.tunnel.activeCloudflareGeneration))
                        next.remote.sshHolder = nid
                        next[nid] = node
                        emitNext(next)
                    } else if case .recoveringTunnel(let rid, _, _) = n.pipeline.state {
                        var next = cur
                        var node = next[nid]
                        let effs = node.pipeline.transition(.tunnelRecovered(runID: rid))
                        if hasStopEffect(effs) { violations += 1 }
                        _ = node.tunnel.transition(.resetForNewSession)
                        _ = node.tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
                        _ = node.tunnel.transition(.connectionEstablished(generation: node.tunnel.activeGeneration))
                        _ = node.tunnel.transition(.cloudflareReady(generation: node.tunnel.activeCloudflareGeneration))
                        next.remote.sshHolder = nid
                        next[nid] = node
                        emitNext(next)
                    }
                }

                // 9. 1Hz Stale Local Guard Tick (on staleLocalExpired or non-owner/parked/handedOff)
                if cur.remote.watchdogDeadline == .staleLocalExpired || cur.remote.owner != nid || !n.pipeline.allowsGuardShutdown {
                    var next = cur
                    var node = next[nid]
                    if !node.pipeline.allowsGuardShutdown {
                        let eff1 = node.pipeline.transition(.requestWindDown(reason: .maxRunLimitReached, saveToDrive: false))
                        let eff2 = node.pipeline.transition(.requestExplicitStop(token: guardToken, reason: .balanceFloorReached, saveToDrive: false))
                        if hasStopEffect(eff1) || hasStopEffect(eff2) { violations += 1 }
                    } else if next.remote.owner != nid {
                        // Fenced guard check sees epoch mismatch -> yields immediately instead of destroying the other Mac's GPU!
                        let effs = node.pipeline.transition(
                            .yieldToRemoteOwner(toDeviceName: next.remote.owner.displayName, leaseEpoch: next.remote.ownerEpoch)
                        )
                        if hasStopEffect(effs) { violations += 1 }
                        applyShuttlePipelineEffects(effs, node: &node, remote: &next.remote, nodeID: nid)
                        node.knownEpoch = next.remote.ownerEpoch
                    }
                    next[nid] = node
                    stale1HzGuardBlockedWitnesses += 1
                    emitNext(next)
                }

                // 10. Dismiss .handedOff back to .idle (pure local reset, zero unassign)
                if n.pipeline.isHandedOff {
                    var next = cur
                    var node = next[nid]
                    let effs = node.pipeline.transition(.resetToIdle)
                    if !effs.isEmpty || node.pipeline.state != .idle { violations += 1 }
                    node.knownEpoch = 0
                    next[nid] = node
                    dismissHandedOffWitnesses += 1
                    emitNext(next)
                }
            }

            // Environment perturbations: Colab 429 toggle & stale local watchdog deadline trigger
            do {
                var next429 = cur
                next429.remote.rateLimited429.toggle()
                emitNext(next429)
            }
            if cur.remote.watchdogDeadline != .staleLocalExpired {
                var nextStale = cur
                nextStale.remote.watchdogDeadline = .staleLocalExpired
                emitNext(nextStale)
            }

            if !hasProgress { deadlocks += 1 }
        }

        // Reverse-BFS convergence liveness: EVERY reachable state has a bounded path to a clean converged single-owner `.ready` state
        // where the active owner holds SSH, the peer is `.idle` or `.handedOff` with zero SSH, and `vmAlive == true`.
        func isCleanConverged(_ s: DualNodeShuttleState) -> Bool {
            guard s.remote.vmAlive, !s.remote.rateLimited429 else { return false }
            let owner = s[s.remote.owner]
            let peer = s[s.remote.owner.other]
            let ownerReady: Bool
            if case .ready = owner.pipeline.state { ownerReady = true } else { ownerReady = false }
            let peerClean = (peer.pipeline.state == .idle || peer.pipeline.isHandedOff) && !peer.tunnel.isSSHConnected
            return ownerReady && owner.tunnel.isSSHConnected && s.remote.sshHolder == s.remote.owner && peerClean
        }

        var canConverge = Set<Int>()
        var revQueue: [Int] = []
        for (idx, st) in queue.enumerated() where isCleanConverged(st) {
            canConverge.insert(idx)
            revQueue.append(idx)
        }
        var revCursor = 0
        while revCursor < revQueue.count {
            let target = revQueue[revCursor]
            revCursor += 1
            for pred in reverseAdj[target] where !canConverge.contains(pred) {
                canConverge.insert(pred)
                revQueue.append(pred)
            }
        }

        #expect(violations == 0)
        #expect(deadlocks == 0)
        #expect(canConverge.count == queue.count, "Every reachable dual-node shuttle state must deterministically converge to a clean single-owner state")
        #expect(queue.count >= 200, "Dual-node shuttle state space must be non-trivial (found \(queue.count))")
        #expect(edges >= 2000)
        #expect(parkKeepaliveWitnesses > 0)
        #expect(parkOfflineWitnesses > 0)
        #expect(takeoverAtoBWitnesses > 0)
        #expect(takeoverBtoAWitnesses > 0)
        #expect(resumeFromParkedWitnesses > 0)
        #expect(yieldToRemoteOwnerWitnesses > 0)
        #expect(staleEpochRejectedWitnesses > 0)
        #expect(darkWakeBlockedWitnesses > 0)
        #expect(networkRecoverBlockedWitnesses > 0)
        #expect(stale1HzGuardBlockedWitnesses > 0)
        #expect(handedOffManualStopBlockedWitnesses > 0)
        #expect(rateLimit429Witnesses > 0)
        #expect(handoffGraceWitnesses > 0)
        #expect(dismissHandedOffWitnesses > 0)
        #expect(passiveReattachRestoredParkedWitnesses > 0)
        #expect(passiveReattachBlockedStealingOtherParkedWitnesses > 0)
    }

    // MARK: - 14. P0 Control-Plane Models, Sanitizer, Region Parser & Shuttle Schema Compatibility

    @Test("ColabRuntimeRegion parses all 43 GCP regions from runtime_proxy_url, handles unknown regions, and rejects zones/invalid hosts")
    func testColabRuntimeRegionParsingAndMapping() throws {
        // Full URL, bare host, uppercase, port, path
        let usWest = try #require(ColabRuntimeRegion.parse(runtimeProxyURL: "https://8080-m-s-usw1b11-1xg80oa3u7s0b-b.us-west1.prod.r.colab.dev/"))
        #expect(usWest.code == "us-west1")
        #expect(usWest.country == .unitedStates)
        #expect(usWest.countryEnglishName == "United States")
        #expect(usWest.countryChineseName == "美国")
        #expect(usWest.isoCountryCode == "US")
        #expect(usWest.displayLabel == "United States (us-west1)")
        #expect(usWest.displayLabel(preferChinese: true) == "美国 (us-west1)")

        let bareUpper = try #require(ColabRuntimeRegion.parse(runtimeProxyURL: "  8080-m-s-x-b.EUROPE-WEST10.prod.r.colab.dev:443  "))
        #expect(bareUpper.code == "europe-west10")
        #expect(bareUpper.country == .germany)
        #expect(bareUpper.displayLabel(preferChinese: true) == "德国 (europe-west10)")

        // Exhaustive check of all 43 known GCP Compute Engine regions
        let all43: [(String, ColabRegionCountry)] = [
            ("africa-south1", .southAfrica),
            ("asia-east1", .taiwan),
            ("asia-east2", .hongKong),
            ("asia-northeast1", .japan),
            ("asia-northeast2", .japan),
            ("asia-northeast3", .southKorea),
            ("asia-south1", .india),
            ("asia-south2", .india),
            ("asia-southeast1", .singapore),
            ("asia-southeast2", .indonesia),
            ("asia-southeast3", .thailand),
            ("australia-southeast1", .australia),
            ("australia-southeast2", .australia),
            ("europe-central2", .poland),
            ("europe-north1", .finland),
            ("europe-north2", .sweden),
            ("europe-southwest1", .spain),
            ("europe-west1", .belgium),
            ("europe-west2", .unitedKingdom),
            ("europe-west3", .germany),
            ("europe-west4", .netherlands),
            ("europe-west6", .switzerland),
            ("europe-west8", .italy),
            ("europe-west9", .france),
            ("europe-west10", .germany),
            ("europe-west12", .italy),
            ("me-central1", .qatar),
            ("me-central2", .saudiArabia),
            ("me-west1", .israel),
            ("northamerica-northeast1", .canada),
            ("northamerica-northeast2", .canada),
            ("northamerica-south1", .mexico),
            ("southamerica-east1", .brazil),
            ("southamerica-west1", .chile),
            ("us-central1", .unitedStates),
            ("us-east1", .unitedStates),
            ("us-east4", .unitedStates),
            ("us-east5", .unitedStates),
            ("us-south1", .unitedStates),
            ("us-west1", .unitedStates),
            ("us-west2", .unitedStates),
            ("us-west3", .unitedStates),
            ("us-west4", .unitedStates)
        ]
        #expect(all43.count == 43)
        for (regionCode, expectedCountry) in all43 {
            let parsed = try #require(ColabRuntimeRegion.parse(runtimeProxyURL: "https://8080-m-s-x-b.\(regionCode).prod.r.colab.dev"))
            #expect(parsed.code == regionCode)
            #expect(parsed.country == expectedCountry)
            #expect(!parsed.displayLabel.isEmpty)
            #expect(!parsed.displayLabel(preferChinese: true).isEmpty)
        }

        // Future unknown region shaped like a GCP region returns code with nil country
        let futureRegion = try #require(ColabRuntimeRegion.parse(runtimeProxyURL: "https://8080-m-s-x-b.europe-west99.prod.r.colab.dev"))
        #expect(futureRegion.code == "europe-west99")
        #expect(futureRegion.country == nil)
        #expect(futureRegion.displayLabel == "europe-west99")
        #expect(futureRegion.displayLabel(preferChinese: true) == "europe-west99")

        // Zones and non-region hosts MUST return nil
        for invalid in [
            nil,
            "",
            "   ",
            "https://abc-foo.colab.googleusercontent.com",
            "https://8080-m-s-x-b.us-west1-b.prod.r.colab.dev",
            "https://8080-m-s-x-b.us-1.prod.r.colab.dev",
            "proxy.invalid",
            "localhost"
        ] as [String?] {
            #expect(ColabRuntimeRegion.parse(runtimeProxyURL: invalid) == nil)
        }

        // Codable round-trip
        let encoded = try JSONEncoder().encode(usWest)
        let decoded = try JSONDecoder().decode(ColabRuntimeRegion.self, from: encoded)
        #expect(decoded == usWest)
    }

    @Test("ColabLlamaArgsSanitizer rejects shell injection metacharacters and reserved flags, supports quoted flags, and ComputeDraftConfig decodes legacy JSON cleanly")
    func testColabLlamaArgsSanitizerAndConfigBackwardCompat() throws {
        // Valid cases (non-reserved flags with quotes and escapes)
        #expect(try ColabLlamaArgsSanitizer.tokenize("") == [])
        #expect(try ColabLlamaArgsSanitizer.tokenize("   \t  ") == [])
        #expect(try ColabLlamaArgsSanitizer.tokenize("--flash-attn on --temp 0.6 --top-p 0.95") == ["--flash-attn", "on", "--temp", "0.6", "--top-p", "0.95"])
        #expect(
            try ColabLlamaArgsSanitizer.tokenize(#"--reasoning-format deepseek --chat-template-kwargs '{"enable_thinking":false}' --stop "</think>""#)
                == ["--reasoning-format", "deepseek", "--chat-template-kwargs", #"{"enable_thinking":false}"#, "--stop", "</think>"]
        )
        #expect(try ColabLlamaArgsSanitizer.tokenize(#"--stop "a \"quoted\" val" --empty """#) == ["--stop", #"a "quoted" val"#, "--empty", ""])

        // Forbidden shell-injection metacharacters (both unquoted and inside quotes — fail-closed)
        let forbiddenCases: [(String, ColabLlamaArgsValidationError)] = [
            ("--temp 0.6; rm -rf /", .forbiddenMetacharacter(";")),
            ("--temp 0.6 | cat /etc/passwd", .forbiddenMetacharacter("|")),
            ("--temp 0.6 && id", .forbiddenMetacharacter("&")),
            ("--stop `whoami`", .forbiddenMetacharacter("`")),
            ("--stop $(whoami)", .forbiddenMetacharacter("$()")),
            (#"--stop "$(id)""#, .forbiddenMetacharacter("$()")),
            ("--stop ${IFS}id", .forbiddenMetacharacter("${}")),
            ("--temp 0.6\nid", .forbiddenControlCharacter),
            ("--temp 0.6\rid", .forbiddenControlCharacter),
            ("--temp 0.6\u{0000}id", .forbiddenControlCharacter),
            (#"--stop "unclosed"#, .unclosedQuote),
            ("--stop 'unclosed", .unclosedQuote),
            ("--stop trailing\\", .danglingEscape)
        ]
        for (input, expectedError) in forbiddenCases {
            #expect(ColabLlamaArgsSanitizer.validate(input) == expectedError, "Input \(input) must fail with \(expectedError)")
            if case .success = ColabLlamaArgsSanitizer.sanitize(input) {
                Issue.record("Sanitizer unexpectedly accepted dangerous input: \(input)")
            }
        }

        // P1-1: Managed / one-shot exit CLI flags MUST be rejected (including `--flag=value` and uppercase variants)
        let reservedInputs: [(String, String)] = [
            ("--host 0.0.0.0", "--host"),
            ("--host=0.0.0.0", "--host"),
            ("--HOST=0.0.0.0", "--host"),
            ("--port 8080", "--port"),
            ("--port=9090", "--port"),
            ("-m /tmp/other.gguf", "-m"),
            ("--model /tmp/other.gguf", "--model"),
            ("--model-url https://example.com/m.gguf", "--model-url"),
            ("-mu https://example.com/m.gguf", "-mu"),
            ("-hf org/repo", "-hf"),
            ("--hf-repo=org/repo", "--hf-repo"),
            ("-hff file.gguf", "-hff"),
            ("--hf-file file.gguf", "--hf-file"),
            ("--mmproj /tmp/mm.gguf", "--mmproj"),
            ("-mmu https://example.com/mm.gguf", "-mmu"),
            ("--mmproj-url=https://example.com/mm.gguf", "--mmproj-url"),
            ("--no-mmproj", "--no-mmproj"),
            ("-a custom", "-a"),
            ("--alias=custom", "--alias"),
            ("--api-key secret", "--api-key"),
            ("--api-key-file /tmp/k", "--api-key-file"),
            ("--ssl-key-file /tmp/k.pem", "--ssl-key-file"),
            ("--ssl-cert-file /tmp/c.pem", "--ssl-cert-file"),
            ("-h", "-h"),
            ("--help", "--help"),
            ("--usage", "--usage"),
            ("--version", "--version"),
            ("--temp 0.6 --list-devices", "--list-devices")
        ]
        #expect(ColabLlamaArgsSanitizer.reservedFlags.count == 25)
        for (input, expectedFlag) in reservedInputs {
            #expect(ColabLlamaArgsSanitizer.validate(input) == .reservedFlag(expectedFlag), "Input \(input) must fail with .reservedFlag(\(expectedFlag))")
            if case .success = ColabLlamaArgsSanitizer.sanitize(input) {
                Issue.record("Sanitizer unexpectedly accepted reserved flag input: \(input)")
            }
        }

        // ComputeDraftConfig backward compatibility when `extraLlamaArgs` is missing from persisted JSON
        let legacyDraftJSON = #"""
        {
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
        """#
        let decodedLegacy = try JSONDecoder().decode(ComputeDraftConfig.self, from: Data(legacyDraftJSON.utf8))
        #expect(decodedLegacy.extraLlamaArgs == "")
        #expect(decodedLegacy.isExtraLlamaArgsValid)

        var updatedDraft = decodedLegacy
        updatedDraft.extraLlamaArgs = "--flash-attn on --reasoning-budget 0"
        let reencoded = try JSONEncoder().encode(updatedDraft)
        let redecoded = try JSONDecoder().decode(ComputeDraftConfig.self, from: reencoded)
        #expect(redecoded.extraLlamaArgs == "--flash-attn on --reasoning-budget 0")
        #expect(redecoded.isExtraLlamaArgsValid)
    }

    @Test("RemoteShuttleTruthSnapshot and RemoteWorkloadSnapshot Codable round-trip, snake_case parsing, and backward compatibility")
    func testRemoteShuttleTruthAndWorkloadBackwardCompat() throws {
        // ColabDeviceIdentity validation & generation
        let generated = ColabDeviceIdentity.generateDeviceID()
        #expect(ColabDeviceIdentity.isValidDeviceID(generated))
        #expect(ColabDeviceIdentity.isValidDeviceID("dev-0123456789ab"))
        #expect(!ColabDeviceIdentity.isValidDeviceID("dev-12345"))
        #expect(!ColabDeviceIdentity.isValidDeviceID("mac-0123456789ab"))
        #expect(!ColabDeviceIdentity.isValidDeviceID("dev-0123456789zz"))

        // Full snake_case remote shuttle payload parsing (as produced by remote Python bridge)
        let rawShuttleJSON = #"""
        {
          "owner": {
            "owner_device_id": "dev-a1b2c3d4e5f6",
            "owner_device_name": "MacBook Pro",
            "lease_epoch": 4,
            "state": "parked_keepalive",
            "updated_at_epoch": 1765432100.5,
            "server_now_epoch": 1765432130.5
          },
          "workload": {
            "epoch": 3,
            "phase": "ready",
            "progress": 1.0,
            "measured_vram_gb": 79.3,
            "is_process_alive": true,
            "is_healthy": true,
            "model_id": "qwen3-32b",
            "display_name": "Qwen3 32B",
            "quant_pref": "Q6_K",
            "measured_tok_per_sec": 42.75,
            "actual_context_window": 65536,
            "mmproj_file": "mmproj-F16.gguf",
            "vm_boot_at_epoch": 1765430000.0,
            "billing_started_at_epoch": 1765430012.0,
            "serving": {
              "recipe": "llm",
              "repo": "unsloth/Qwen3-32B-GGUF",
              "quant": "Q6_K",
              "alias": "qwen3-32b",
              "pid": 12345,
              "port": 8000,
              "context_window": 65536
            }
          },
          "watchdog": {
            "alive": true,
            "deadline_epoch": 1765440000.0,
            "unlimited": false,
            "idle_timeout_seconds": 1800,
            "handoff_grace_until_epoch": 1765435700.0
          },
          "drive": {
            "mounted": true,
            "mount_point": "/content/drive",
            "my_drive_present": true
          },
          "cloudflare": {
            "active": true,
            "pid": 23456,
            "public_url": "https://example.trycloudflare.com",
            "is_named": false,
            "expires_at_epoch": 1765445000.0
          },
          "swapd": {
            "pid": 34567,
            "is_alive": true
          },
          "auth": {
            "requires_api_key": true,
            "bearer_token": "tok-secret-123"
          },
          "vm_boot_at_epoch": 1765430000.0,
          "billing_started_at_epoch": 1765430012.0,
          "claimed": true,
          "fenced_out": false
        }
        """#

        let parsed = try #require(RemoteShuttleTruthSnapshot.parse(fromJSONData: Data(rawShuttleJSON.utf8)))
        #expect(parsed.claimed == true)
        #expect(parsed.fencedOut == false)
        #expect(parsed.owner?.ownerDeviceID == "dev-a1b2c3d4e5f6")
        #expect(parsed.owner?.ownerDeviceName == "MacBook Pro")
        #expect(parsed.owner?.leaseEpoch == 4)
        #expect(parsed.owner?.state == .parkedKeepalive)
        #expect(parsed.owner?.leaseAgeSeconds == 30.0)
        #expect(parsed.workload?.modelID == "qwen3-32b")
        #expect(parsed.workload?.displayName == "Qwen3 32B")
        #expect(parsed.workload?.quantPref == "Q6_K")
        #expect(parsed.workload?.measuredTokPerSec == 42.75)
        #expect(parsed.workload?.actualContextWindow == 65536)
        #expect(parsed.workload?.mmprojFile == "mmproj-F16.gguf")
        #expect(parsed.workload?.vmBootAtEpoch == 1765430000.0)
        #expect(parsed.workload?.billingStartedAtEpoch == 1765430012.0)
        #expect(parsed.watchdog?.alive == true)
        #expect(parsed.watchdog?.idleTimeoutSeconds == 1800)
        #expect(parsed.watchdog?.handoffGraceUntilEpoch == 1765435700.0)
        #expect(parsed.drive?.isVerifiedMounted == true)
        #expect(parsed.cloudflare?.active == true)
        #expect(parsed.cloudflare?.publicURL == "https://example.trycloudflare.com")
        #expect(parsed.swapd?.isAlive == true)
        #expect(parsed.swapd?.pid == 34567)
        #expect(parsed.auth?.requiresAPIKey == true)
        #expect(parsed.auth?.bearerToken == "tok-secret-123")
        #expect(parsed.vmBootAtEpoch == 1765430000.0)
        #expect(parsed.billingStartedAtEpoch == 1765430012.0)

        // Codable round-trip of full RemoteShuttleTruthSnapshot (also verify legacy cloudflare JSON with `is_named` / `isNamed` decodes losslessly)
        let encodedShuttle = try JSONEncoder().encode(parsed)
        let decodedShuttle = try JSONDecoder().decode(RemoteShuttleTruthSnapshot.self, from: encodedShuttle)
        #expect(decodedShuttle == parsed)

        let legacyNamedCFJSON = Data(#"{"active":true,"pid":23456,"public_url":"https://legacy-named.trycloudflare.com","is_named":true,"expires_at_epoch":1765445000.0}"#.utf8)
        let decodedLegacyNamedCF = try JSONDecoder().decode(RemoteCloudflareSnapshot.self, from: legacyNamedCFJSON)
        #expect(decodedLegacyNamedCF.active == true)
        #expect(decodedLegacyNamedCF.pid == 23456)
        #expect(decodedLegacyNamedCF.publicURL == "https://legacy-named.trycloudflare.com")
        #expect(decodedLegacyNamedCF.expiresAtEpoch == 1765445000.0)
        let legacyCamelCFJSON = Data(#"{"active":true,"pid":23456,"publicURL":"https://legacy-camel.trycloudflare.com","isNamed":true,"expiresAtEpoch":null}"#.utf8)
        let decodedLegacyCamelCF = try JSONDecoder().decode(RemoteCloudflareSnapshot.self, from: legacyCamelCFJSON)
        #expect(decodedLegacyCamelCF.active == true)
        #expect(decodedLegacyCamelCF.publicURL == "https://legacy-camel.trycloudflare.com")
        #expect(decodedLegacyCamelCF.expiresAtEpoch == nil)

        // Empty / minimal JSON backward compatibility for RemoteShuttleTruthSnapshot
        let minimalShuttle = try JSONDecoder().decode(RemoteShuttleTruthSnapshot.self, from: Data("{}".utf8))
        #expect(minimalShuttle.owner == nil)
        #expect(minimalShuttle.workload == nil)
        #expect(minimalShuttle.claimed == false)
        #expect(minimalShuttle.fencedOut == false)

        // Backward compatibility for RemoteWorkloadSnapshot missing all 8 new optional fields
        let legacyWorkloadJSON = #"""
        {
          "epoch": 2,
          "phase": "ready",
          "progress": 1.0,
          "oldServerStopped": false,
          "rolledBack": false
        }
        """#
        let legacyWorkload = try JSONDecoder().decode(RemoteWorkloadSnapshot.self, from: Data(legacyWorkloadJSON.utf8))
        #expect(legacyWorkload.epoch == 2)
        #expect(legacyWorkload.phase == "ready")
        #expect(legacyWorkload.modelID == nil)
        #expect(legacyWorkload.displayName == nil)
        #expect(legacyWorkload.quantPref == nil)
        #expect(legacyWorkload.measuredTokPerSec == nil)
        #expect(legacyWorkload.actualContextWindow == nil)
        #expect(legacyWorkload.mmprojFile == nil)
        #expect(legacyWorkload.vmBootAtEpoch == nil)
        #expect(legacyWorkload.billingStartedAtEpoch == nil)

        // Legacy ColabServerSession & ComputeAllocationResult without runtimeRegion still decode cleanly
        let session = ColabServerSession(
            endpoint: "m-s-1",
            sessionName: "s1",
            accelerator: .a100,
            hardwareLabel: "A100",
            isHighMem: true,
            origin: .managedByHimalaya,
            estimatedCUPerHour: ColabAccelerator.a100.estimatedCUPerHour,
            ageMinutes: 5,
            accountID: "acct-1"
        )
        #expect(session.runtimeRegion == nil)
        let alloc = ComputeAllocationResult(endpoint: "m-s-1", sessionName: "s1", accelerator: .g4, measuredVRAMGB: 95.0, isHighMem: false)
        #expect(alloc.runtimeRegion == nil)

        // P0-1: ActiveRunLease legacy JSON backward compatibility (missing shuttleState/lastKnownLeaseEpoch/handedOffToDeviceName)
        let legacyLeaseJSON = #"""
        {
          "accountID": "acct-1",
          "endpoint": "m-s-legacy",
          "sessionName": "himalaya-llm",
          "accelerator": "a100",
          "localPort": 8000,
          "recipe": "llm",
          "enableCloudflare": true,
          "acquiredAt": 1765432100
        }
        """#
        let legacyLease = try JSONDecoder().decode(ActiveRunLease.self, from: Data(legacyLeaseJSON.utf8))
        #expect(legacyLease.endpoint == "m-s-legacy")
        #expect(legacyLease.shuttleState == nil)
        #expect(legacyLease.lastKnownLeaseEpoch == nil)
        #expect(legacyLease.handedOffToDeviceName == nil)

        // ActiveRunLease with Mode A shuttle persistence fields round-trips cleanly
        let shuttleLease = ActiveRunLease(
            accountID: "acct-1",
            endpoint: "m-s-shuttle",
            sessionName: "himalaya-llm",
            accelerator: .a100,
            localPort: 8000,
            recipe: .llm,
            enableCloudflare: true,
            acquiredAt: Date(timeIntervalSince1970: 1_765_432_100),
            shuttleState: .parkedKeepalive,
            lastKnownLeaseEpoch: 5,
            handedOffToDeviceName: "MacBook Pro"
        )
        let encodedLease = try JSONEncoder().encode(shuttleLease)
        let decodedLease = try JSONDecoder().decode(ActiveRunLease.self, from: encodedLease)
        #expect(decodedLease == shuttleLease)
        #expect(decodedLease.shuttleState == .parkedKeepalive)
        #expect(decodedLease.lastKnownLeaseEpoch == 5)
        #expect(decodedLease.handedOffToDeviceName == "MacBook Pro")
    }

    @Test("P0-1 & P1-2 regressions: .reattaching -> .parkForShuttle transition and toModelSwapReconcileOutcome passive ready recovery")
    func testAuditP01AndP12Regressions() {
        // P0-1: `.reattaching(.appRestartRecovery)` and `.reattaching(.externalTakeover)` cleanly accept `.parkForShuttle`
        var mRestart = ColabPipelineMachine()
        _ = mRestart.transition(.startReattach(endpoint: "m-s-ep1", origin: .appRestartRecovery))
        let restartEffs = mRestart.transition(.parkForShuttle(keepaliveActive: true, leaseEpoch: 3))
        #expect(mRestart.state == .parkedForShuttle(endpoint: "m-s-ep1", keepaliveActive: true, leaseEpoch: 3))
        #expect(restartEffs == [.detachLocalTunnelForShuttle(endpoint: "m-s-ep1")])
        #expect(!mRestart.isBilling && !mRestart.allowsAutoTunnelReconnect && !mRestart.allowsGuardShutdown)

        var mTakeover = ColabPipelineMachine()
        _ = mTakeover.transition(.startReattach(endpoint: "m-s-ep2", origin: .externalTakeover))
        let takeoverEffs = mTakeover.transition(.parkForShuttle(keepaliveActive: false, leaseEpoch: 4))
        #expect(mTakeover.state == .parkedForShuttle(endpoint: "m-s-ep2", keepaliveActive: false, leaseEpoch: 4))
        #expect(takeoverEffs == [.detachLocalTunnelForShuttle(endpoint: "m-s-ep2"), .markExternalSessionTakenOver(endpoint: "m-s-ep2")])

        // P1-2: Passive recovery where targetAlias == prevAlias (both M1) and swapd finishes M2 with `oldServerStopped == true`
        // MUST resolve `.targetLive` (and derive the live M2 target), NEVER `.noServerRunning(.backendError)`!
        let m1Config = ComputeDraftConfig(
            recipe: .llm,
            accelerator: .a100,
            require80GB: true,
            modelID: "qwen3-32b",
            quantization: .auto,
            localPort: 8000
        )
        let sameAliasTarget = ComputeModelSwapTarget.fromConfig(m1Config)
        let readyM2Snapshot = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            progress: 1.0,
            oldServerStopped: true,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "meta-llama/Llama-3.1-8B-Instruct",
                quant: "Q6_K",
                alias: "himalaya-llama31-8b",
                pid: 4321,
                port: 8000,
                contextWindow: 65536
            ),
            isProcessAlive: true,
            isHealthy: true,
            modelID: "llama31-8b",
            displayName: "Llama 3.1 8B",
            quantPref: "Q6_K"
        )
        let outcome = readyM2Snapshot.toModelSwapReconcileOutcome(target: sameAliasTarget, previousConfig: m1Config)
        if case .targetLive(let resolved) = outcome {
            #expect(resolved.modelID == "llama31-8b")
            #expect(resolved.customModelRepoID == nil)
            #expect(resolved.quantization == .q6_K)
            #expect(CodingAgentEndpointDescriptor.makeModelAlias(for: resolved.applying(to: m1Config)) == "himalaya-llama31-8b")
        } else {
            Issue.record("Expected .targetLive for healthy ready passive recovery with oldServerStopped=true, got \(outcome)")
        }

        // Verify explicit swap mismatch (`targetAlias != prevAlias`) where serving alias matches neither M1 nor M2
        // still fails closed when `oldServerStopped == true`.
        let explicitM2Target = ComputeModelSwapTarget(recipe: .llm, modelID: "llama31-8b", quantization: .q6_K)
        let unrelatedServingSnapshot = RemoteWorkloadSnapshot(
            epoch: 2,
            phase: "ready",
            progress: 1.0,
            oldServerStopped: true,
            serving: RemoteWorkloadServingInfo(
                recipe: "llm",
                repo: "unknown/unexpected-model",
                quant: "Q4_K_M",
                alias: "unexpected-model",
                pid: 9999,
                port: 8000
            ),
            isProcessAlive: true,
            isHealthy: true
        )
        #expect(unrelatedServingSnapshot.toModelSwapReconcileOutcome(target: explicitM2Target, previousConfig: m1Config) == .noServerRunning(reason: .backendError))
    }

    @Test("Static CU burn rates, MeasuredBurnRateSnapshot single-card calibration, and ColabToolchainPolicy 0.8.1 + 0.8.0 compatibility")
    func testBurnRateCalibrationAndToolchainPolicy081() throws {
        // Updated static rates
        #expect(ColabAccelerator.a100.estimatedCUPerHour == 13.10)
        #expect(ColabAccelerator.g4.estimatedCUPerHour == 11.20)
        #expect(ColabAccelerator.t4.estimatedCUPerHour == 1.9)
        #expect(ColabAccelerator.l4.estimatedCUPerHour == 4.8)
        #expect(ColabAccelerator.h100.estimatedCUPerHour == 18.5)

        // MeasuredBurnRateSnapshot single-card valid calibration (30 min = 0.5h, burned 6.50 CU -> 13.0 CU/h)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let baseSingle = ComputeUsageSnapshot(balanceCU: 100.0, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0)
        let curSingle = ComputeUsageSnapshot(balanceCU: 93.5, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0.addingTimeInterval(1800))
        let calibrated = try #require(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: curSingle))
        #expect(abs(calibrated.measuredCUPerHour - 13.0) < 0.001)
        #expect(MeasuredBurnRateSnapshot.effectiveRateCUPerHour(for: .a100, measured: calibrated) == calibrated.measuredCUPerHour)
        // Mismatched accelerator falls back to static rate
        #expect(MeasuredBurnRateSnapshot.effectiveRateCUPerHour(for: .g4, measured: calibrated) == ColabAccelerator.g4.estimatedCUPerHour)
        #expect(MeasuredBurnRateSnapshot.effectiveRateCUPerHour(for: .a100, measured: nil) == 13.10)

        // Multi-card (activeAssignments != 1), too-short window (<180s), balance top-up, and extreme outlier MUST be rejected
        let multiCard = ComputeUsageSnapshot(balanceCU: 90.0, usageRateCUPerHour: 26.0, activeAssignments: 2, fetchedAt: t0.addingTimeInterval(1800))
        #expect(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: multiCard) == nil)
        let tooShort = ComputeUsageSnapshot(balanceCU: 99.6, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0.addingTimeInterval(120))
        #expect(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: tooShort) == nil)
        let topUp = ComputeUsageSnapshot(balanceCU: 150.0, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0.addingTimeInterval(1800))
        #expect(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: topUp) == nil)
        let tinyDelta = ComputeUsageSnapshot(balanceCU: 99.99, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0.addingTimeInterval(1800))
        #expect(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: tinyDelta) == nil)
        let extremeOutlier = ComputeUsageSnapshot(balanceCU: 10.0, usageRateCUPerHour: 13.1, activeAssignments: 1, fetchedAt: t0.addingTimeInterval(600))
        #expect(MeasuredBurnRateSnapshot.calibrate(accelerator: .a100, baseline: baseSingle, current: extremeOutlier) == nil)

        // ColabToolchainPolicy: 0.8.1 tested, 0.8.0 remains compatible, 0.7.0 updateAvailable, 0.8.2 compatibleUnverified, 0.9.0 incompatible
        #expect(ColabToolchainPolicy.testedCLIVersion == "0.8.1")
        #expect(ColabToolchainPolicy.compatibleCLIVersions.contains("0.8.0"))
        #expect(ColabToolchainPolicy.compatibleCLIVersions.contains("0.8.1"))

        let c081 = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: true, version: "0.8.1", missingSymbols: [], hasPySocks: true, requiresPySocks: false)
        #expect(c081 == .compatible(version: "0.8.1"))
        #expect(c081.allowsLaunch && c081.isHealthy && c081.recommendedOperation == nil)

        let c080 = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: true, version: "0.8.0", missingSymbols: [], hasPySocks: true, requiresPySocks: false)
        #expect(c080 == .compatible(version: "0.8.0"))
        #expect(c080.allowsLaunch && c080.isHealthy && c080.recommendedOperation == nil)

        let c070 = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: true, version: "0.7.0", missingSymbols: [], hasPySocks: true, requiresPySocks: false)
        #expect(c070 == .updateAvailable(installed: "0.7.0", recommended: "0.8.1"))
        #expect(c070.allowsLaunch && !c070.isHealthy)

        let c082 = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: true, version: "0.8.2", missingSymbols: [], hasPySocks: true, requiresPySocks: false)
        #expect(c082 == .compatibleUnverified(version: "0.8.2"))
        #expect(c082.allowsLaunch && c082.isHealthy)

        let c090 = ColabToolchainCompatibility.evaluate(hasExecutable: true, hasPython: true, version: "0.9.0", missingSymbols: [], hasPySocks: true, requiresPySocks: false)
        #expect(c090 == .incompatible(version: "0.9.0", missingSymbols: []))
        #expect(!c090.allowsLaunch && !c090.isHealthy)

        // Mutation gate fail-closed on Mode A shuttle states
        let parkedGate = ComputeToolchainMutationGate.blockReason(
            pipelineState: .parkedForShuttle(endpoint: "m-s-1", keepaliveActive: true, leaseEpoch: 1),
            isSniperActive: false, isModelSwapBusy: false, isOAuthActive: false, isDriveConsentActive: false,
            operation: .upgrade(targetVersion: "0.8.1")
        )
        #expect(parkedGate == .pipelineActive)
        let handedOffGate = ComputeToolchainMutationGate.blockReason(
            pipelineState: .handedOff(endpoint: "m-s-1", toDeviceName: "Mac-B", leaseEpoch: 2),
            isSniperActive: false, isModelSwapBusy: false, isOAuthActive: false, isDriveConsentActive: false,
            operation: .uninstall(purgeAccounts: false)
        )
        #expect(handedOffGate == .pipelineActive)
    }

    @Test("v0.16.0 Dual-FSM convergence invariant: when Cloudflare is already .active, .connectionEstablished omits .notifyTunnelReady and reconciliation converges all 4 pre-ready/recovering pipeline states to .ready")
    func testDualFSMDesyncConvergenceInvariantWhenCloudflareAlreadyActive() {
        let ep = "m-s-dual-fsm"
        var tunnel = ColabTunnelMachine()
        _ = tunnel.transition(.open(endpoint: ep, enableSSH: true, enableCloudflare: true))
        let cfReadyEffs = tunnel.transition(.cloudflareReady(generation: tunnel.activeCloudflareGeneration))
        #expect(cfReadyEffs.contains(.notifyTunnelReady(endpoint: ep)))
        #expect(tunnel.isCloudflareActive)
        #expect(tunnel.state.sshPhase == .connecting)

        // When SSH establishes while Cloudflare is ALREADY `.active`, `ColabTunnelMachine` intentionally does not emit
        // a second `.notifyTunnelReady` edge (prev.isAnyChannelUsable == true).
        let sshEstablishedEffs = tunnel.transition(.connectionEstablished(generation: tunnel.activeGeneration))
        #expect(!sshEstablishedEffs.contains(.notifyTunnelReady(endpoint: ep)), "Anti-vacuous check: raw tunnel edge omits .notifyTunnelReady when CF is already active")
        #expect(tunnel.isSSHConnected && tunnel.isCloudflareActive && tunnel.isAnyChannelUsable)

        // Therefore ViewModel's `reconcilePipelineWhenChannelUsable` MUST converge all 4 non-ready channel states to `.ready` in 1 step!
        let desyncedPipelines: [(ColabPipelineMachine.State, ColabPipelineMachine.Event)] = [
            (.recoveringTunnel(runID: 1, endpoint: ep, attempt: 1), .tunnelRecovered(runID: 1)),
            (.channelUnavailable(runID: 1, endpoint: ep), .exposeSucceeded(runID: 1)),
            (.exposing(runID: 1, endpoint: ep), .exposeSucceeded(runID: 1)),
            (.reattaching(runID: 1, endpoint: ep, origin: .appRestartRecovery), .reattachSucceeded(runID: 1))
        ]
        for (startState, reconcileEvent) in desyncedPipelines {
            var p = ColabPipelineMachine(state: startState, nextRunID: 2)
            _ = p.transition(reconcileEvent)
            let isReady: Bool = if case .ready(1, ep, _) = p.state { true } else { false }
            #expect(isReady, "Expected \(startState) + \(reconcileEvent) to converge to .ready(1, \(ep))")
        }
    }

    // MARK: - 14. MultiSlotCoordinatorSpec Exhaustive BFS (ComputeMultiSlotCoordinator)

    @Test("BFS 14: MultiSlotCoordinatorSpec proves EndpointDisjoint, LocalPortDisjoint (skipping 8080), CodingAgentSingleOwner, ClosedSlotMustBeIdle, StopIsolation, PendingAllocationPreventsSiblingHijack, non-vacuous coverage, and reverse-BFS liveness back to all-idle")
    func verifyMultiSlotCoordinatorExhaustiveBFS() throws {
        // Verify specs/HimalayaMachines.tla stays 1:1 synced with MultiSlotCoordinatorSpec & all invariants (incl. PendingAllocationReservation).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let tlaSource = try String(
            contentsOf: repoRoot.appendingPathComponent("specs/HimalayaMachines.tla"),
            encoding: .utf8
        )
        for requiredSymbol in [
            "MultiSlotCoordinatorInit ==",
            "MultiSlotCoordinatorNext ==",
            "MultiSlotCoordinatorSpec ==",
            "CanAutoRecoverSession(sess, ep, acct) ==",
            "ReservePendingAllocation(s, sess) ==",
            "ClearPendingAllocation(s) ==",
            "AutoRecoverBlockedByPendingAllocation(s, ep, sess) ==",
            "MultiSlotAutoRecoverSession(s, ep, sess) ==",
            "EndpointDisjoint ==",
            "LocalPortDisjoint ==",
            "CodingAgentSingleOwner ==",
            "ClosedSlotMustBeIdle ==",
            "StopIsolation ==",
            "PendingAllocationDisjoint ==",
            "PendingAllocationPreventsSiblingHijack ==",
            "MultiSlotCoordinatorSafetyInvariant =="
        ] {
            #expect(tlaSource.contains(requiredSymbol), "Missing `\(requiredSymbol)` in specs/HimalayaMachines.tla")
        }
        #expect(!tlaSource.contains("=> TRUE"), "Anti-vacuous guard: specs/HimalayaMachines.tla must never contain `=> TRUE`")

        let s1 = try #require(ComputeSlotID("s1"))
        let s2 = try #require(ComputeSlotID("s2"))
        let s3 = try #require(ComputeSlotID("s3"))
        let slotIDs: [ComputeSlotID] = [s1, s2, s3]
        let recipeBySlot: [ComputeSlotID: ComputeRecipe] = [s1: .llm, s2: .llm, s3: .notebook]
        let accountBySlot: [ComputeSlotID: String] = [s1: "acct-a", s2: "acct-a", s3: "acct-b"]
        let endpoints = ["ep1", "ep2"]
        let pendingSessions = ["alloc1", "alloc2"]
        let recoverSessions: [String?] = ["alloc1", "alloc2", "other", nil]
        let candidatePorts = [8079, 8080, 8081, 8082]
        let validPorts: Set<Int> = [8079, 8081, 8082]
        let allowedRange = 8079...8082

        struct SlotSnapshot: Hashable {
            let exists: Bool
            let phase: ComputeSlotLifecyclePhase?
            let endpoint: String?
            let port: Int
            let activityMode: SystemActivityAssertionMode
            let pendingSessionName: String?
            let pendingAccountID: String?
        }

        struct CanonicalMultiSlotState: Hashable {
            let slot1: SlotSnapshot
            let slot2: SlotSnapshot
            let slot3: SlotSnapshot
            let codingAgentOwner: ComputeSlotID?

            var isAllIdleOrClosed: Bool {
                let all = [slot1, slot2, slot3]
                return codingAgentOwner == nil && all.allSatisfy { s in
                    !s.exists || (
                        s.phase == .idle
                        && s.endpoint == nil
                        && s.activityMode == .none
                        && s.pendingSessionName == nil
                        && s.pendingAccountID == nil
                    )
                }
            }
        }

        func snapshot(_ coord: ComputeMultiSlotCoordinator, _ id: ComputeSlotID) -> SlotSnapshot {
            let pending = coord.pendingAllocation(for: id)
            if let rec = coord.slot(for: id) {
                return SlotSnapshot(
                    exists: true,
                    phase: rec.phase,
                    endpoint: rec.endpoint,
                    port: rec.localPort,
                    activityMode: rec.activityMode,
                    pendingSessionName: pending?.sessionName,
                    pendingAccountID: pending?.accountID
                )
            }
            return SlotSnapshot(
                exists: false,
                phase: nil,
                endpoint: nil,
                port: 0,
                activityMode: .none,
                pendingSessionName: pending?.sessionName,
                pendingAccountID: pending?.accountID
            )
        }

        func canonicalize(_ coord: ComputeMultiSlotCoordinator) -> CanonicalMultiSlotState {
            CanonicalMultiSlotState(
                slot1: snapshot(coord, s1),
                slot2: snapshot(coord, s2),
                slot3: snapshot(coord, s3),
                codingAgentOwner: coord.codingAgentOwnerSlotID
            )
        }

        func checkInvariants(_ coord: ComputeMultiSlotCoordinator) -> Bool {
            guard coord.invariantsHold() else { return false }

            // 1. EndpointDisjoint + phase-endpoint coupling + external orphan exclusion
            var seenEndpoints = Set<String>()
            var seenPorts = Set<Int>()
            for rec in coord.slots {
                if let ep = rec.endpoint {
                    guard seenEndpoints.insert(ep).inserted else { return false }
                }
                if rec.phase.forbidsEndpoint && rec.endpoint != nil { return false }
                if rec.phase.requiresEndpoint && rec.endpoint == nil { return false }
                // 2. LocalPortDisjoint + reserved 8080 exclusion + allowed range
                guard validPorts.contains(rec.localPort),
                      rec.localPort != ComputeDraftConfig.forbiddenColabRuntimePort,
                      seenPorts.insert(rec.localPort).inserted
                else { return false }
                // Idle slots never leak non-none sleep assertions
                if rec.isIdle && rec.activityMode != .none { return false }
            }
            let unmanaged = coord.filterUnmanagedExternalEndpoints(["ep1", "ep2", "ep-ext"])
            guard unmanaged.contains("ep-ext") else { return false }
            for ep in seenEndpoints where unmanaged.contains(ep) { return false }

            // 3. CodingAgentSingleOwner (nil or running LLM slot with live endpoint, NEVER non-LLM s3)
            if let ownerID = coord.codingAgentOwnerSlotID {
                guard ownerID != s3,
                      let owner = coord.slot(for: ownerID),
                      owner.recipe == .llm,
                      owner.phase == .running,
                      owner.endpoint != nil
                else { return false }
            }

            // 4. selectedSlotID consistency
            if let sel = coord.selectedSlotID {
                guard coord.slot(for: sel) != nil else { return false }
            } else if !coord.slots.isEmpty {
                return false
            }

            // 5. Burn-rate calibration gate (fail-closed when >1 billing slot shares acct-a)
            let acctABilling = coord.activeBillingSlotCount(forAccount: "acct-a")
            if acctABilling != 1 {
                guard !coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a") else { return false }
            } else {
                let onlySlot = coord.activeBillingSlots(forAccount: "acct-a")[0]
                let expectedAllow = onlySlot.phase == .running
                guard coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a") == expectedAllow else { return false }
                guard !coord.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a", observedActiveAssignments: 2) else { return false }
            }

            // 6. Max-level SystemActivityAssertionMode aggregation
            let expectedMaxMode = coord.slots.map(\.activityMode).reduce(SystemActivityAssertionMode.none) {
                $1.severityRank > $0.severityRank ? $1 : $0
            }
            guard coord.aggregatedSystemActivityMode == expectedMaxMode else { return false }

            // 7. PendingAllocationDisjoint + query consistency
            var seenPendingSessions = Set<String>()
            for (slotID, res) in coord.pendingAllocationsBySlot {
                guard res.slotID == slotID,
                      let rec = coord.slot(for: slotID),
                      rec.endpoint == nil,
                      (rec.phase == .starting || rec.phase == .stopping),
                      res.accountID == accountBySlot[slotID],
                      seenPendingSessions.insert(res.sessionName).inserted,
                      coord.isSessionNamePendingAllocation(res.sessionName),
                      coord.pendingAllocationOwnerSlotID(forSessionName: res.sessionName) == slotID,
                      coord.hasPendingAllocation(forAccount: res.accountID)
                else { return false }
            }

            return true
        }

        let initialCoord = ComputeMultiSlotCoordinator(allowedPortRange: allowedRange)
        let initialKey = canonicalize(initialCoord)
        #expect(checkInvariants(initialCoord))

        var stateToID: [CanonicalMultiSlotState: Int] = [initialKey: 0]
        var coords: [ComputeMultiSlotCoordinator] = [initialCoord]
        var keys: [CanonicalMultiSlotState] = [initialKey]
        var reverseAdj: [[Int]] = [[]]

        var violations = 0
        var deadlocks = 0
        var totalTransitions = 0

        // Non-vacuous action & adversarial rejection witnesses
        var createSlotFired = 0
        var createSlotSkipped8080 = 0
        var updateIdlePortFired = 0
        var updateIdlePortRejected8080 = 0
        var updateIdlePortRejectedCollision = 0
        var armSniperFired = 0
        var beginStartingFired = 0
        var attachEndpointFired = 0
        var attachEndpointRejectedCollision = 0
        var attachEndpointRejectedStopping = 0
        var parkForShuttleFired = 0
        var parkClearedOwner = 0
        var detachEndpointFired = 0
        var claimCodingAgentFired = 0
        var claimCodingAgentTransferFired = 0
        var claimCodingAgentRejectedNonLLM = 0
        var claimCodingAgentRejectedNonRunning = 0
        var releaseCodingAgentFired = 0
        var beginStopFired = 0
        var completeStopFired = 0
        var stopOwnerSignaledClear = 0
        var stopNonOwnerPreservedOwner = 0
        var closeIdleSlotFired = 0
        var closeNonIdleSlotRejected = 0
        var twoSameAccountBillingCalibDisabled = 0
        var maxActivityPreventIdleSleepWitness = 0
        var reservePendingAllocationFired = 0
        var reservePendingRejectedCollision = 0
        var reservePendingRejectedHasEndpoint = 0
        var reservePendingRejectedWrongPhase = 0
        var clearPendingAllocationFired = 0
        var autoRecoverBlockedByPendingAllocationWitness = 0
        var siblingHijackBlockedWitness = 0
        var cancelingSiblingHijackBlockedWitness = 0
        var autoRecoverAllowedFired = 0
        var crossAccountAutoRecoverAllowedWitness = 0
        var attachAutoClearedPendingWitness = 0
        var beginStopPreservedPendingWitness = 0
        var completeStopAutoClearedPendingWitness = 0

        func enqueueIfNew(from sourceID: Int, nextCoord: ComputeMultiSlotCoordinator) {
            totalTransitions += 1
            if !checkInvariants(nextCoord) {
                violations += 1
                return
            }
            let nextKey = canonicalize(nextCoord)
            if let existingID = stateToID[nextKey] {
                if existingID != sourceID {
                    reverseAdj[existingID].append(sourceID)
                }
            } else {
                let newID = coords.count
                stateToID[nextKey] = newID
                coords.append(nextCoord)
                keys.append(nextKey)
                reverseAdj.append([sourceID])
            }
        }

        var cursor = 0
        while cursor < coords.count {
            let current = coords[cursor]
            let sourceID = cursor
            cursor += 1

            if current.activeBillingSlotCount(forAccount: "acct-a") == 2 &&
                !current.shouldAllowSingleCardBurnRateCalibration(forAccount: "acct-a") {
                twoSameAccountBillingCalibDisabled += 1
            }
            if current.aggregatedSystemActivityMode == .preventAppNapAndIdleSleep {
                maxActivityPreventIdleSleepWitness += 1
            }

            var outgoingCount = 0

            // 1. CreateSlot(s, preferredPort)
            for s in slotIDs {
                for pref in candidatePorts {
                    var next = current
                    let res = next.createSlot(
                        id: s,
                        recipe: recipeBySlot[s]!,
                        accountID: accountBySlot[s],
                        preferredPort: pref
                    )
                    if case .success(let rec) = res {
                        createSlotFired += 1
                        if pref == ComputeDraftConfig.forbiddenColabRuntimePort && rec.localPort != 8080 {
                            createSlotSkipped8080 += 1
                        }
                        outgoingCount += 1
                        enqueueIfNew(from: sourceID, nextCoord: next)
                    } else if next != current {
                        violations += 1
                    }
                }
            }

            // 2. UpdateIdlePort(s, targetPort) — exercises 8080 & sibling collision rejections
            for s in slotIDs {
                for targetPort in candidatePorts {
                    var next = current
                    let res = next.updateSlotLocalPort(targetPort, for: s)
                    switch res {
                    case .success:
                        if targetPort == 8080 { violations += 1 }
                        updateIdlePortFired += 1
                        outgoingCount += 1
                        enqueueIfNew(from: sourceID, nextCoord: next)
                    case .failure(let err):
                        if next != current { violations += 1 }
                        if case .portValidationFailed(.invalidPort(.reservedByColab8080)) = err {
                            updateIdlePortRejected8080 += 1
                        } else if case .portValidationFailed(.conflictWithSlot) = err {
                            updateIdlePortRejectedCollision += 1
                        }
                    }
                }
            }

            // 3. ArmSniper(s)
            for s in slotIDs {
                var next = current
                if case .success = next.armSniper(slotID: s, keepMacAwake: true) {
                    armSniperFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                } else if next != current {
                    violations += 1
                }
            }

            // 4. BeginStarting(s)
            for s in slotIDs {
                var next = current
                if case .success = next.beginStarting(slotID: s) {
                    beginStartingFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                } else if next != current {
                    violations += 1
                }
            }

            // 4b. ReservePendingAllocation(s, sess) — exact 1:1 mirror of TLA+ ReservePendingAllocation
            for s in slotIDs {
                let acct = accountBySlot[s]!
                for sess in pendingSessions {
                    var next = current
                    let res = next.reservePendingAllocation(slotID: s, accountID: acct, sessionName: sess)
                    switch res {
                    case .success:
                        reservePendingAllocationFired += 1
                        outgoingCount += 1
                        enqueueIfNew(from: sourceID, nextCoord: next)
                    case .failure(let err):
                        if next != current { violations += 1 }
                        switch err {
                        case .pendingAllocationSessionAlreadyReserved:
                            reservePendingRejectedCollision += 1
                        case .slotAlreadyOwnsEndpoint:
                            reservePendingRejectedHasEndpoint += 1
                        case .slotCannotReservePendingAllocation:
                            reservePendingRejectedWrongPhase += 1
                        default:
                            break
                        }
                    }
                }
            }

            // 4c. ClearPendingAllocation(s) — exact 1:1 mirror of TLA+ ClearPendingAllocation
            for s in slotIDs {
                var next = current
                if next.clearPendingAllocation(slotID: s) != nil {
                    clearPendingAllocationFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                } else if next != current {
                    violations += 1
                }
            }

            // 4d. AutoRecoverBlockedByPendingAllocation & MultiSlotAutoRecoverSession (PendingAllocationPreventsSiblingHijack)
            for s in slotIDs {
                guard let rec = current.slot(for: s), rec.phase == .idle, rec.endpoint == nil else { continue }
                let acct = accountBySlot[s]!
                for ep in endpoints {
                    for sess in recoverSessions {
                        let allowed = current.canAutoRecoverSession(sessionName: sess, endpoint: ep, accountID: acct)
                        let epOwned = current.ownerSlotID(forEndpoint: ep) != nil
                        let sessPending = sess.map { current.isSessionNamePendingAllocation($0) } ?? false
                        let acctPending = current.hasPendingAllocation(forAccount: acct)
                        if allowed != (!epOwned && !sessPending && !acctPending) {
                            violations += 1
                        }
                        if !allowed {
                            if sessPending || acctPending {
                                autoRecoverBlockedByPendingAllocationWitness += 1
                                if !epOwned && acctPending {
                                    siblingHijackBlockedWitness += 1
                                    let hasStoppingSibling = current.pendingAllocationsBySlot.values.contains {
                                        $0.accountID == acct && current.slot(for: $0.slotID)?.phase == .stopping
                                    }
                                    if hasStoppingSibling {
                                        cancelingSiblingHijackBlockedWitness += 1
                                    }
                                }
                            }
                        } else {
                            // PendingAllocationPreventsSiblingHijack: no sibling holds a pending allocation on `acct`!
                            if current.hasPendingAllocation(forAccount: acct) {
                                violations += 1
                            }
                            var next = current
                            if case .success = next.attachEndpoint(ep, to: s, phase: .starting, accountID: acct) {
                                autoRecoverAllowedFired += 1
                                if current.pendingAllocationsBySlot.values.contains(where: { $0.accountID != acct }) {
                                    crossAccountAutoRecoverAllowedWitness += 1
                                }
                                outgoingCount += 1
                                enqueueIfNew(from: sourceID, nextCoord: next)
                            } else {
                                violations += 1
                            }
                        }
                    }
                }
            }

            // 5. AttachEndpoint(s, ep, targetPhase) — exact 1:1 mirror of MultiSlotAttachEndpoint(s, ep, ph)
            for s in slotIDs {
                for ep in endpoints {
                    for targetPhase in [ComputeSlotLifecyclePhase.starting, .running, .parkedForShuttle] {
                        var next = current
                        let hadPending = current.pendingAllocation(for: s) != nil
                        let res = next.attachEndpoint(ep, to: s, phase: targetPhase)
                        switch res {
                        case .success:
                            if hadPending {
                                if next.pendingAllocation(for: s) != nil { violations += 1 }
                                attachAutoClearedPendingWitness += 1
                            }
                            attachEndpointFired += 1
                            outgoingCount += 1
                            enqueueIfNew(from: sourceID, nextCoord: next)
                        case .failure(let err):
                            if next != current { violations += 1 }
                            if case .endpointAlreadyOwned = err { attachEndpointRejectedCollision += 1 }
                            if case .slotStoppingCannotAttach = err { attachEndpointRejectedStopping += 1 }
                        }
                    }
                }
            }

            // 6. ParkForShuttle(s)
            for s in slotIDs {
                var next = current
                if case .success(let change) = next.parkSlotForShuttle(slotID: s, keepaliveActive: false) {
                    parkForShuttleFired += 1
                    if change.shouldClearGlobalCodingAgentConfig { parkClearedOwner += 1 }
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                } else if next != current {
                    violations += 1
                }
            }

            // 7. DetachEndpoint(s)
            for s in slotIDs {
                var next = current
                if let outcome = next.detachEndpoint(from: s), outcome.detachedEndpoint != nil {
                    detachEndpointFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                }
            }

            // 8. ClaimCodingAgent(s) & ReleaseCodingAgent(s)
            for s in slotIDs {
                var nextClaim = current
                switch nextClaim.claimCodingAgentOwnership(for: s) {
                case .success(let change):
                    claimCodingAgentFired += 1
                    if let prev = change.previousOwnerSlotID, prev != s {
                        claimCodingAgentTransferFired += 1
                        if !change.shouldRewriteGlobalCodingAgentConfig || change.shouldClearGlobalCodingAgentConfig {
                            violations += 1
                        }
                    }
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: nextClaim)
                case .failure(let err):
                    if nextClaim != current { violations += 1 }
                    if case .codingAgentRequiresLLMSlot = err { claimCodingAgentRejectedNonLLM += 1 }
                    if case .codingAgentRequiresRunningSlot = err { claimCodingAgentRejectedNonRunning += 1 }
                }

                var nextRelease = current
                let releaseChange = nextRelease.releaseCodingAgentOwnership(for: s)
                if releaseChange.didChange {
                    if !releaseChange.shouldClearGlobalCodingAgentConfig || nextRelease.codingAgentOwnerSlotID != nil {
                        violations += 1
                    }
                    releaseCodingAgentFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: nextRelease)
                } else if nextRelease != current {
                    violations += 1
                }
            }

            // 9. BeginStop(s) & CompleteStop(s) with explicit StopIsolation proof
            for s in slotIDs {
                for isComplete in [false, true] {
                    var next = current
                    let res = isComplete ? next.completeStop(slotID: s) : next.beginStop(slotID: s)
                    if case .success(let outcome) = res {
                        // StopIsolation: sibling slots & sibling pending reservations MUST be 100% untouched!
                        for y in slotIDs where y != s {
                            if current.slot(for: y) != next.slot(for: y) ||
                                current.pendingAllocation(for: y) != next.pendingAllocation(for: y) {
                                violations += 1
                            }
                        }
                        if isComplete {
                            if current.pendingAllocation(for: s) != nil {
                                if next.pendingAllocation(for: s) != nil { violations += 1 }
                                completeStopAutoClearedPendingWitness += 1
                            }
                        } else if current.slot(for: s)?.phase == .starting, let prevPending = current.pendingAllocation(for: s) {
                            // beginStop preserves pending allocation & App Nap assertion during `.stopping` teardown!
                            if next.pendingAllocation(for: s) != prevPending ||
                                next.slot(for: s)?.activityMode != .preventAppNap {
                                violations += 1
                            }
                            beginStopPreservedPendingWitness += 1
                        }
                        let prevOwner = current.codingAgentOwnerSlotID
                        if prevOwner == s {
                            if next.codingAgentOwnerSlotID != nil || !outcome.shouldClearGlobalCodingAgentConfig {
                                violations += 1
                            }
                            stopOwnerSignaledClear += 1
                        } else if prevOwner != nil {
                            if next.codingAgentOwnerSlotID != prevOwner || outcome.shouldClearGlobalCodingAgentConfig {
                                violations += 1
                            }
                            stopNonOwnerPreservedOwner += 1
                        } else {
                            if next.codingAgentOwnerSlotID != nil || outcome.shouldClearGlobalCodingAgentConfig {
                                violations += 1
                            }
                        }
                        if isComplete { completeStopFired += 1 } else { beginStopFired += 1 }
                        outgoingCount += 1
                        enqueueIfNew(from: sourceID, nextCoord: next)
                    } else if next != current {
                        violations += 1
                    }
                }
            }

            // 10. CloseIdleSlot(s) with explicit ClosedSlotMustBeIdle proof
            for s in slotIDs {
                var next = current
                let wasSlot = current.slot(for: s)
                let res = next.closeIdleSlot(s)
                switch res {
                case .success:
                    // ClosedSlotMustBeIdle: MUST have been `.idle` with nil endpoint & nil pending allocation!
                    guard let rec = wasSlot, rec.phase == .idle, rec.endpoint == nil,
                          current.pendingAllocation(for: s) == nil, next.pendingAllocation(for: s) == nil else {
                        violations += 1
                        continue
                    }
                    // Sibling slots, sibling pending allocations, and Coding Agent ownership MUST be untouched!
                    for y in slotIDs where y != s {
                        if current.slot(for: y) != next.slot(for: y) ||
                            current.pendingAllocation(for: y) != next.pendingAllocation(for: y) {
                            violations += 1
                        }
                    }
                    if current.codingAgentOwnerSlotID != next.codingAgentOwnerSlotID {
                        violations += 1
                    }
                    closeIdleSlotFired += 1
                    outgoingCount += 1
                    enqueueIfNew(from: sourceID, nextCoord: next)
                case .failure(let err):
                    if next != current { violations += 1 }
                    if case .cannotCloseNonIdleSlot = err {
                        closeNonIdleSlotRejected += 1
                    }
                }
            }

            if outgoingCount == 0 {
                deadlocks += 1
            }
        }

        // Reverse-BFS Liveness: every reachable state MUST be able to return cleanly to initial all-idle/empty state (ID 0).
        var canReachInitial = Set<Int>([0])
        var revQueue: [Int] = [0]
        var revIdx = 0
        while revIdx < revQueue.count {
            let target = revQueue[revIdx]
            revIdx += 1
            for pred in reverseAdj[target] where canReachInitial.insert(pred).inserted {
                revQueue.append(pred)
            }
        }

        // Reverse-BFS to ANY all-idle state (0 busy slots, nil Coding Agent owner, .none activity mode).
        var canReachAllIdle = Set<Int>()
        var idleQueue: [Int] = []
        for (idx, k) in keys.enumerated() where k.isAllIdleOrClosed {
            canReachAllIdle.insert(idx)
            idleQueue.append(idx)
        }
        var idleIdx = 0
        while idleIdx < idleQueue.count {
            let target = idleQueue[idleIdx]
            idleIdx += 1
            for pred in reverseAdj[target] where canReachAllIdle.insert(pred).inserted {
                idleQueue.append(pred)
            }
        }

        #expect(violations == 0, "Expected 0 MultiSlotCoordinator invariant violations across \(coords.count) states")
        #expect(deadlocks == 0, "Expected 0 deadlock states")
        #expect(canReachInitial.count == coords.count, "Every reachable MultiSlotCoordinator state must reach initial empty state")
        #expect(canReachAllIdle.count == coords.count, "Every reachable MultiSlotCoordinator state must reach all-idle")

        // Non-vacuous coverage assertions
        #expect(coords.count >= 30_000, "Expected >= 30,000 explored states (got \(coords.count))")
        #expect(totalTransitions >= 500_000, "Expected >= 500,000 explored transitions (got \(totalTransitions))")
        #expect(createSlotFired > 0)
        #expect(createSlotSkipped8080 > 0)
        #expect(updateIdlePortFired > 0)
        #expect(updateIdlePortRejected8080 > 0)
        #expect(updateIdlePortRejectedCollision > 0)
        #expect(armSniperFired > 0)
        #expect(beginStartingFired > 0)
        #expect(attachEndpointFired > 0)
        #expect(attachEndpointRejectedCollision > 0)
        #expect(attachEndpointRejectedStopping > 0)
        #expect(parkForShuttleFired > 0)
        #expect(parkClearedOwner > 0)
        #expect(detachEndpointFired > 0)
        #expect(claimCodingAgentFired > 0)
        #expect(claimCodingAgentTransferFired > 0)
        #expect(claimCodingAgentRejectedNonLLM > 0)
        #expect(claimCodingAgentRejectedNonRunning > 0)
        #expect(releaseCodingAgentFired > 0)
        #expect(beginStopFired > 0)
        #expect(completeStopFired > 0)
        #expect(stopOwnerSignaledClear > 0)
        #expect(stopNonOwnerPreservedOwner > 0)
        #expect(closeIdleSlotFired > 0)
        #expect(closeNonIdleSlotRejected > 0)
        #expect(twoSameAccountBillingCalibDisabled > 0)
        #expect(maxActivityPreventIdleSleepWitness > 0)
        #expect(reservePendingAllocationFired > 0)
        #expect(reservePendingRejectedCollision > 0)
        #expect(reservePendingRejectedHasEndpoint > 0)
        #expect(reservePendingRejectedWrongPhase > 0)
        #expect(clearPendingAllocationFired > 0)
        #expect(autoRecoverBlockedByPendingAllocationWitness > 0)
        #expect(siblingHijackBlockedWitness > 0)
        #expect(cancelingSiblingHijackBlockedWitness > 0)
        #expect(autoRecoverAllowedFired > 0)
        #expect(crossAccountAutoRecoverAllowedWitness > 0)
        #expect(attachAutoClearedPendingWitness > 0)
        #expect(beginStopPreservedPendingWitness > 0)
        #expect(completeStopAutoClearedPendingWitness > 0)
    }
}
