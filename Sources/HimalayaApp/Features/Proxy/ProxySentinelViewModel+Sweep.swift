import Foundation
import HimalayaCore
import HimalayaInfra
import os

extension ProxySentinelViewModel {
    // MARK: - Concurrent Streaming Full Sweep (40ms Coalesced UI Commits + SentinelSweepSleepMachine + C4/C5/C8)

    private static func machineTrigger(for trigger: ProxyAlertTriggerKind) -> SentinelSweepSleepMachine.Trigger {
        switch trigger {
        case .manual: .manual
        case .scheduled: .scheduled
        case .networkChange: .networkChange
        }
    }

    private static func alertTrigger(for trigger: SentinelSweepSleepMachine.Trigger) -> ProxyAlertTriggerKind {
        switch trigger {
        case .manual: .manual
        case .scheduled: .scheduled
        case .networkChange: .networkChange
        }
    }

    public func runConcurrentSweep(trigger: ProxyAlertTriggerKind) {
        applySweepSleepEffects(sweepSleepMachine.transition(.requestSweep(trigger: Self.machineTrigger(for: trigger))))
    }

    func applySweepSleepEffects(_ effects: [SentinelSweepSleepMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .cancelActiveSweepAndProbes:
                teardownActiveSweepAndProbes()
            case .cancelPendingNetworkDebounce:
                cancelDelayedTask(.networkDebounce)
            case .cancelWakeGraceTimer:
                cancelDelayedTask(.wakeGrace)
            case .notifyAlertSleep:
                emitAlertTransition(.systemWillSleep)
            case .notifyAlertWake:
                emitAlertTransition(.systemDidWake)
            case .notifyAlertWakeGraceExpired:
                emitAlertTransition(.wakeGraceExpired)
            case .scheduleWakeGraceTimer(let graceGeneration):
                scheduleDelayedTask(.wakeGrace, after: .seconds(Self.wakeGraceSeconds)) { vm in
                    vm.handleWakeGraceExpired(generation: graceGeneration)
                }
            case .startSweep(let machineGeneration, let trigger):
                startSweepExecution(generation: machineGeneration, trigger: Self.alertTrigger(for: trigger))
            }
        }
    }

    private func emitAlertTransition(_ event: ProxySentinelAlertMachine.Event) {
        let snap = alertMachine.transition(event)
        alertSnapshot = snap
        onAlertSnapshotChanged?(snap)
    }

    private func startSweepExecution(generation: UInt64, trigger: ProxyAlertTriggerKind) {
        activeSweepTask?.cancel()
        sweepGeneration = generation
        let configSnapshot = proxyHub.config
        let targetsSnapshot = persistedState.enabledTargets
        sweepPhase = .sweeping(runID: generation)
        lastErrorMessage = nil

        var sweepTargetGens: [String: UInt64] = [:]
        for t in targetsSnapshot {
            targetTasks.removeValue(forKey: t.id)?.cancel()
            sweepTargetGens[t.id] = nextTargetGeneration(for: t.id)
            probingTargetIDs.insert(t.id)
        }
        pendingSampleCommits.removeAll { sweepTargetGens[$0.sample.targetID] != nil }
        syncConnectivitySnapshot()

        let service = probeService
        activeSweepTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await service.runConcurrentSweep(
                    config: configSnapshot,
                    targets: targetsSnapshot,
                    onLocalHealthCompleted: { [weak self] report in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.proxyHub.ingestSentinelHealthReport(report, forConfig: configSnapshot)
                            self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                            self.syncLeakSecuritySnapshot()
                        }
                    },
                    onTargetCompleted: { [weak self] sample in
                        await MainActor.run {
                            guard let self,
                                  self.sweepGeneration == generation,
                                  let expectedTargetGen = sweepTargetGens[sample.targetID],
                                  self.targetGenerations[sample.targetID] == expectedTargetGen
                            else { return }
                            self.enqueueSampleCommit(sample: sample, sweepGeneration: generation, targetGeneration: expectedTargetGen)
                        }
                    },
                    onEgressCompleted: { [weak self] egressOutput in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.applyEgressUpdate(egressOutput)
                        }
                    },
                    onRouteCompleted: { [weak self] routeSnapshot in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            self.persistedState.lastRoutePath = routeSnapshot
                            self.lastRoutePath = routeSnapshot
                        }
                    },
                    onPolicyCompleted: { [weak self] policy, passiveIPv6 in
                        await MainActor.run {
                            guard let self, self.sweepGeneration == generation else { return }
                            let localHealthy = configSnapshot.routingMode == .direct
                                || (self.proxyHub.probeState.displayReport?.isHealthy ?? false)
                            self.applyPassiveLeakObservation(
                                routingMode: configSnapshot.routingMode,
                                localHealthy: localHealthy,
                                passiveIPv6: passiveIPv6,
                                egressCountryCode: self.lastEgress?.countryCode,
                                policy: policy
                            )
                        }
                    }
                )

                await self.flushPendingSamplesNow()
                guard !Task.isCancelled, self.sweepGeneration == generation else { return }

                self.completeSweepTask(generation: generation, targets: targetsSnapshot, targetGenerations: sweepTargetGens, succeeded: true)

                let settledAt = Date()
                self.persistedState.lastSweepDurationMs = output.elapsedMs
                self.persistedState.lastSweepAt = settledAt
                self.lastSweepDurationMs = output.elapsedMs
                self.lastSweepSettledAt = settledAt

                // Re-sync passive leak posture with final sweep output
                self.applyPassiveLeakObservation(
                    routingMode: configSnapshot.routingMode,
                    localHealthy: configSnapshot.routingMode == .direct || output.localHealth.isHealthy,
                    passiveIPv6: output.passiveIPv6Status,
                    egressCountryCode: output.egress?.identity.countryCode,
                    policy: output.policy
                )

                self.recordStateTransitionEventsIfNeeded(output: output, trigger: trigger)
                self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
                if trigger == .manual { self.flashConfirm(.sweep) }
            } catch {
                guard self.sweepGeneration == generation else { return }
                self.completeSweepTask(generation: generation, targets: targetsSnapshot, targetGenerations: sweepTargetGens, succeeded: false)
                if !(error is CancellationError) {
                    // C8: Explicit structured error logging & alert recompute (never drop silently to .idle)
                    self.lastErrorMessage = Self.conciseErrorDescription(error)
                    self.appendEvent(ProxySentinelEvent(kind: .sweepFailed(reason: Self.fullErrorDescription(error))))
                    self.recomputeAlertFromCurrentState(trigger: trigger, notifyCallback: true)
                    self.scheduleCoalescedPersist(immediate: false)
                    Self.logger.error("Concurrent sentinel sweep failed: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
    }

    private func completeSweepTask(
        generation: UInt64,
        targets: [ProbeTarget],
        targetGenerations sweepTargetGens: [String: UInt64],
        succeeded: Bool
    ) {
        activeSweepTask = nil
        sweepPhase = .idle
        _ = sweepSleepMachine.transition(succeeded ? .sweepCompleted(generation: generation) : .sweepFailed(generation: generation))
        for t in targets where targetGenerations[t.id] == sweepTargetGens[t.id] {
            probingTargetIDs.remove(t.id)
        }
        syncConnectivitySnapshot()
    }

    private func applyPassiveLeakObservation(
        routingMode: ProxyRoutingMode,
        localHealthy: Bool,
        passiveIPv6: IPv6LeakStatus,
        egressCountryCode: String?,
        policy: ProxyPolicyCheckSnapshot
    ) {
        _ = leakTruthMachine.transition(
            .passiveObserved(
                routingMode: routingMode,
                localProxyReachable: localHealthy,
                hasGlobalIPv6: passiveIPv6 == .localInterfaceExposed,
                egressCountryCode: egressCountryCode,
                policy: policy
            )
        )
        syncLeakTruthFromMachine()
    }

    /// C4: Advances BOTH `sweepGeneration` AND every `targetGenerations` entry, purges buffered
    /// samples, and clears `probingTargetIDs` so late callbacks from the cancelled run never mutate state.
    public func cancelSweep() {
        _ = sweepSleepMachine.transition(.cancelSweep)
        teardownActiveSweepAndProbes()
    }

    private func teardownActiveSweepAndProbes() {
        if sweepPhase.isBusy { sweepPhase = .canceling(runID: sweepPhase.activeRunID) }
        _ = Self.advanceGeneration(&sweepGeneration)
        for id in Set(targetGenerations.keys).union(probingTargetIDs).union(targets.map(\.id)) {
            _ = nextTargetGeneration(for: id)
        }
        activeSweepTask?.cancel()
        activeSweepTask = nil
        for task in targetTasks.values { task.cancel() }
        targetTasks.removeAll()
        cancelDelayedTask(.sampleCoalesce)
        pendingSampleCommits.removeAll()
        probingTargetIDs.removeAll()
        sweepPhase = .idle
        syncConnectivitySnapshot()
    }

    // MARK: - Independent Single Target Re-Probe (Invariant I2: Zero Cross-Target Interference)

    public func reprobeSingleTarget(id targetID: String) {
        guard sweepSleepMachine.canStartSingleTargetProbe else { return }
        guard let target = persistedState.targets.first(where: { $0.id == targetID }) else { return }
        targetTasks[targetID]?.cancel()
        let generation = nextTargetGeneration(for: targetID)
        probingTargetIDs.insert(targetID)
        syncConnectivitySnapshot()

        let configSnapshot = proxyHub.config
        let service = probeService

        targetTasks[targetID] = Task { [weak self] in
            guard let self else { return }
            do {
                let sample = try await service.probeSingleTarget(target, config: configSnapshot)
                guard !Task.isCancelled,
                      self.sweepSleepMachine.canStartSingleTargetProbe,
                      self.targetGenerations[targetID] == generation
                else { return }
                self.targetTasks.removeValue(forKey: targetID)
                self.enqueueSampleCommit(sample: sample, sweepGeneration: nil, targetGeneration: generation)
                await self.flushPendingSamplesNow()
                guard self.sweepSleepMachine.canStartSingleTargetProbe,
                      self.targetGenerations[targetID] == generation
                else { return }
                self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                self.scheduleCoalescedPersist(immediate: false)
            } catch {
                guard self.targetGenerations[targetID] == generation else { return }
                self.targetTasks.removeValue(forKey: targetID)
                self.probingTargetIDs.remove(targetID)
                self.syncConnectivitySnapshot()
                if !(error is CancellationError) {
                    self.lastErrorMessage = Self.conciseErrorDescription(error)
                    self.appendEvent(ProxySentinelEvent(kind: .sweepFailed(reason: Self.fullErrorDescription(error))))
                    self.scheduleCoalescedPersist(immediate: false)
                }
            }
        }
    }

    public func reprobeSingleTarget(_ targetID: String) { reprobeSingleTarget(id: targetID) }

    // MARK: - 40ms Coalesced Sample Ingestion & Off-Main Metrics Hydration

    func enqueueSampleCommit(sample: ProbeTargetSample, sweepGeneration: UInt64?, targetGeneration: UInt64) {
        pendingSampleCommits.append(
            PendingSampleCommit(sample: sample, sweepGeneration: sweepGeneration, targetGeneration: targetGeneration)
        )
        scheduleDelayedTask(.sampleCoalesce, after: .milliseconds(Self.sampleBatchCoalesceMs), coalesce: true) { vm in
            await vm.flushPendingSamplesNow()
        }
    }

    func flushPendingSamplesNow() async {
        cancelDelayedTask(.sampleCoalesce)
        guard !pendingSampleCommits.isEmpty else { return }

        let batch = pendingSampleCommits
        pendingSampleCommits.removeAll(keepingCapacity: true)

        func filterValidCommits(_ commits: [PendingSampleCommit]) -> [PendingSampleCommit] {
            commits.filter { commit in
                if let expectedSweepGen = commit.sweepGeneration, expectedSweepGen != sweepGeneration {
                    return false
                }
                return targetGenerations[commit.sample.targetID] == commit.targetGeneration
            }
        }

        let preAwaitCommits = filterValidCommits(batch)
        guard !preAwaitCommits.isEmpty else { return }

        await ensureMetricsEngineHydrated()
        let activeCommits = filterValidCommits(preAwaitCommits)
        guard !activeCommits.isEmpty else { return }

        let now = Date()
        let targetsByID = Dictionary(uniqueKeysWithValues: persistedState.targets.map { ($0.id, $0) })
        let snapshots = await metricsEngine.recordSamples(
            activeCommits.map(\.sample),
            targetsByID: targetsByID,
            range: selectedTimeRange,
            now: now
        )

        let postAwaitCommits = filterValidCommits(activeCommits)
        if postAwaitCommits.count != activeCommits.count {
            // Re-hydrate on next cycle if a sweep/target cancellation occurred while awaiting metricsEngine.
            isMetricsEngineHydrated = false
        }
        for commit in postAwaitCommits {
            let sample = commit.sample
            persistedState.appendSample(sample, now: now)
            latestSampleByTargetID[sample.targetID] = sample
            if let snapshot = snapshots[sample.targetID] {
                metricsByTargetID[sample.targetID] = snapshot
            }
            probingTargetIDs.remove(sample.targetID)
        }
        syncConnectivitySnapshot()
    }

    func ensureMetricsEngineHydrated() async {
        guard !isMetricsEngineHydrated else { return }
        isMetricsEngineHydrated = true
        let initialSnapshots = await metricsEngine.hydrate(
            targets: persistedState.targets,
            samplesByTargetID: persistedState.samplesByTargetID,
            range: selectedTimeRange,
            now: Date()
        )
        for (id, snapshot) in initialSnapshots {
            metricsByTargetID[id] = snapshot
        }
        syncConnectivitySnapshot()
    }

    func recomputeAllMetricsForSelectedRange() {
        let range = selectedTimeRange
        let currentTargets = targets
        rangeRecomputeTask?.cancel()
        let gen = Self.advanceGeneration(&rangeRecomputeGeneration)

        // Immediate synchronous baseline so UI switches time range without 1-frame lag,
        // while keeping SentinelMetricsEngine synchronized off-main-thread.
        recomputeMetricsSynchronouslyFromPersisted()

        rangeRecomputeTask = Task { [weak self] in
            guard let self else { return }
            await self.ensureMetricsEngineHydrated()
            let updated = await self.metricsEngine.snapshots(for: currentTargets, range: range, now: Date())
            guard !Task.isCancelled, self.rangeRecomputeGeneration == gen else { return }
            self.metricsByTargetID = updated
            self.syncConnectivitySnapshot()
        }
    }

    func recomputeMetricsSynchronouslyFromPersisted() {
        metricsByTargetID = Self.computeMetrics(for: persistedState, range: selectedTimeRange)
        syncConnectivitySnapshot()
    }

    // MARK: - Internal State, Structured Events & Alert Reduction (C3 & C7)

    func applyEgressUpdate(_ output: ProxyEgressProbeOutput?) {
        guard let output else {
            inMemoryRawEgressIP = nil
            egressMaskPhase = .masked
            syncLeakSecuritySnapshot()
            return
        }
        if let prevCountry = persistedState.lastEgress?.countryCode,
           let nextCountry = output.identity.countryCode,
           prevCountry != nextCountry
        {
            let driftMsg = "\(prevCountry) -> \(nextCountry) (\(output.identity.maskedIP))"
            persistedState.lastDriftSummary = driftMsg
            lastDriftSummary = driftMsg
            appendEvent(
                ProxySentinelEvent(
                    kind: .egressNodeDrifted(
                        fromCountry: prevCountry,
                        toCountry: nextCountry,
                        maskedIP: output.identity.maskedIP
                    )
                )
            )
        }
        inMemoryRawEgressIP = output.rawIPForMemoryOnly
        persistedState.lastEgress = output.identity
        lastEgress = output.identity
        timezoneReport = TimezoneAlignmentReport.evaluate(
            localTimeZone: .current,
            egressTimezoneID: output.identity.timezoneID,
            hasVerifiedEgress: true
        )
        syncLeakSecuritySnapshot()
    }

    private func recordStateTransitionEventsIfNeeded(output: ProxySentinelSweepOutput, trigger: ProxyAlertTriggerKind) {
        let previousSeverity = alertMachine.snapshot.severity
        let allUnreachable = !output.samples.isEmpty && output.samples.allSatisfy { $0.status == .unreachable }
        let restrictedIDs = Set(output.samples.filter { $0.status == .restricted }.map(\.targetID))
        let restrictedNames = persistedState.targets.filter { restrictedIDs.contains($0.id) }.map(\.name)

        if !output.localHealth.isHealthy && proxyHub.config.routingMode == .externalProxy {
            appendEvent(ProxySentinelEvent(kind: .localProxyUnreachable(endpoint: proxyHub.endpointDisplayString())))
        } else if allUnreachable {
            appendEvent(ProxySentinelEvent(kind: .allTargetsUnreachable))
        } else if !restrictedNames.isEmpty {
            appendEvent(ProxySentinelEvent(kind: .targetsRestricted(targetNames: restrictedNames)))
        } else if previousSeverity == .critical && !allUnreachable {
            appendEvent(ProxySentinelEvent(kind: .connectivityRecovered(elapsedMs: output.elapsedMs)))
        } else if trigger == .manual {
            let reachableSamples = output.samples.filter { $0.status.isHealthyOrDegradedReachable }
            let sortedLatencies = reachableSamples.compactMap(\.latencyMs).sorted()
            let medianMs = ProxySentinelAggregator.computePercentile(sortedValues: sortedLatencies, fraction: 0.50)
            appendEvent(
                ProxySentinelEvent(
                    kind: .sweepCompleted(
                        reachableCount: reachableSamples.count,
                        totalCount: output.samples.count,
                        elapsedMs: output.elapsedMs,
                        medianMs: medianMs
                    )
                )
            )
        }
    }

    func appendEvent(_ event: ProxySentinelEvent) {
        persistedState.appendEvent(event)
        events = persistedState.events
        applyClearHistoryEffects(clearHistoryGate.transition(.eventsCountChanged(count: events.count)))
        syncLeakSecuritySnapshot()
    }

    func recomputeAlertFromCurrentState(trigger: ProxyAlertTriggerKind, notifyCallback: Bool) {
        let cfg = proxyHub.config
        let localReport = proxyHub.probeState.displayReport
        // C3: On cold start when localReport == nil in externalProxy mode, proxyHealthKnown MUST be false!
        let proxyHealthKnown = (cfg.routingMode == .direct) || (localReport != nil)
        let proxyReachable = (cfg.routingMode == .direct) ? true : (localReport?.isHealthy ?? false)
        let proxyHTTPOnly = (cfg.routingMode == .externalProxy) && (localReport?.httpOnlyDetected == true)

        let enabled = persistedState.enabledTargets
        let latestSamples = enabled.compactMap { persistedState.latestSample(for: $0.id) }
        let egressCountry = persistedState.lastEgress?.countryCode
        let egressBlocked = egressCountry.map { NetworkDiagnosticsService.hardBlockedRegionCodes.contains($0) } ?? false
        let egressRestricted = !egressBlocked && (egressCountry.map { NetworkDiagnosticsService.restrictedRegionCodes.contains($0) } ?? false)

        let observation = ProxySentinelObservation(
            trigger: trigger,
            proxyHealthKnown: proxyHealthKnown,
            proxyReachable: proxyReachable,
            proxyHTTPOnly: proxyHTTPOnly,
            ipv6Leaked: leakTruthState.ipv6.isLeaked,
            dualPathLeaked: leakTruthState.dualPath.isLeaked,
            egressBlockedRegion: egressBlocked,
            egressRestrictedRegion: egressRestricted,
            unreachableServiceCount: latestSamples.filter { $0.status == .unreachable }.count,
            evaluatedServiceCount: latestSamples.count,
            totalServiceCount: enabled.count,
            restrictedServiceCount: latestSamples.filter { $0.status == .restricted }.count,
            highLatencyServiceCount: latestSamples.filter { $0.status == .highLatency }.count,
            timezoneMismatch: timezoneReport.status.isMismatched,
            alertOnTimezoneMismatch: alertOnTimezoneMismatch
        )
        let updated = alertMachine.transition(.observed(observation))
        alertSnapshot = updated
        if notifyCallback { onAlertSnapshotChanged?(updated) }
    }
}
