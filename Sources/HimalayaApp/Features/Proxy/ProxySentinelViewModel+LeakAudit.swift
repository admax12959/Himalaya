import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os

extension ProxySentinelViewModel {
    // MARK: - Explicit User-Triggered Active Dual-Path & IPv6 Leak Audit (LeakAuditTruthMachine)

    public func runActiveLeakAudit() {
        if leakTruthMachine.isAuditing {
            cancelActiveLeakAudit()
            return
        }
        guard !leakTruthMachine.isCanceling else { return }
        let configSnapshot = proxyHub.config
        let fsmEffects = leakTruthMachine.transition(.startAudit(routingMode: configSnapshot.routingMode))
        let generation: UInt64 = fsmEffects.compactMap { effect in
            if case .beginAudit(let g, _) = effect { return g }
            return nil
        }.first ?? leakTruthMachine.activeGeneration
        guard generation > 0 else { return }

        withBatchedLeakSnapshot {
            clearLeakHitstop()
            leakAuditPhase = .running(runID: generation)
            lastErrorMessage = nil
            startLeakAuditRevealGate(generation: generation)
            syncLeakSecuritySnapshot()
        }

        let knownEgress = currentKnownEgressOutput
        let service = probeService

        activeLeakTask = Task { [weak self] in
            guard let self else { return }
            do {
                let audit = try await service.runActiveLeakAudit(config: configSnapshot, knownProxyEgress: knownEgress)
                guard self.leakTruthMachine.activeGeneration == generation else { return }
                if self.leakTruthMachine.isCanceling {
                    self.settleLeakAuditCancelIfNeeded(generation: generation)
                    return
                }
                guard !Task.isCancelled, self.leakTruthMachine.isAuditing else { return }

                self.withBatchedLeakSnapshot {
                    self.finishActiveLeakAuditTask()
                    if let refreshed = audit.refreshedEgress { self.applyEgressUpdate(refreshed) }

                    let resolvedTruthInput = audit.truthInput ?? Self.synthesizeTruthInput(from: audit, config: configSnapshot)
                    // P0-3: If local proxy previously reported unhealthy, an active audit that proved
                    // local proxy reachability + proxy egress resolution must heal displayReport (C5-guarded).
                    if configSnapshot.routingMode == .externalProxy,
                       resolvedTruthInput.localProxyReachable,
                       resolvedTruthInput.proxyEgressResolved,
                       self.proxyHub.probeState.displayReport?.isHealthy == false
                    {
                        let recoveredReport = ProxyHealthReport(
                            isHealthy: true,
                            latencyMs: audit.refreshedEgress?.identity.latencyMs ?? max(1, audit.elapsedMs),
                            socksReachable: true,
                            httpReachable: true,
                            httpsReachable: true
                        )
                        self.proxyHub.ingestSentinelHealthReport(recoveredReport, forConfig: configSnapshot)
                    }

                    _ = self.leakTruthMachine.transition(.auditCompleted(generation: generation, input: resolvedTruthInput))
                    self.syncLeakTruthFromMachine()
                    self.recordActiveLeakAuditOutcomeEvents()
                    self.auditSettledSequence &+= 1
                    self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                    self.scheduleCoalescedPersist(immediate: false)
                    self.triggerLeakHitstop(.auditCompleted)
                    self.syncLeakSecuritySnapshot()
                }
            } catch is CancellationError {
                guard self.leakTruthMachine.activeGeneration == generation else { return }
                if self.leakTruthMachine.isAuditing { _ = self.leakTruthMachine.transition(.requestCancel) }
                self.settleLeakAuditCancelIfNeeded(generation: generation)
            } catch {
                guard self.leakTruthMachine.activeGeneration == generation else { return }
                if self.leakTruthMachine.isCanceling {
                    self.settleLeakAuditCancelIfNeeded(generation: generation)
                    return
                }
                self.withBatchedLeakSnapshot {
                    self.finishActiveLeakAuditTask()
                    let fullDetail = Self.fullErrorDescription(error)
                    let hasGlobalV6 = (self.leakTruthState.ipv6 == .localInterfaceExposed)
                    _ = self.leakTruthMachine.transition(
                        .auditFailed(generation: generation, reason: fullDetail, hasLocalGlobalIPv6: hasGlobalV6)
                    )
                    self.syncLeakTruthFromMachine()
                    self.lastErrorMessage = Self.conciseErrorDescription(error)
                    self.appendEvent(ProxySentinelEvent(kind: .leakAuditFailed(reason: fullDetail)))
                    self.auditSettledSequence &+= 1
                    self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                    self.scheduleCoalescedPersist(immediate: false)
                    self.syncLeakSecuritySnapshot()
                }
                Self.logger.error("Active leak audit failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func finishActiveLeakAuditTask() {
        cancelLeakAuditRevealGate()
        activeLeakTask = nil
        leakAuditPhase = .idle
        lastLeakAuditAt = Date()
    }

    private func recordActiveLeakAuditOutcomeEvents() {
        let effectiveDualPath = leakTruthState.dualPath
        let effectiveIPv6 = leakTruthState.ipv6

        if case .leaked(let maskedV6) = effectiveIPv6 {
            appendEvent(ProxySentinelEvent(kind: .ipv6LeakDetected(maskedIPv6: maskedV6)))
        }
        if case .leaked(let shared) = effectiveDualPath {
            appendEvent(ProxySentinelEvent(kind: .dualPathLeakDetected(sharedMaskedIP: shared)))
        }
        if case .gatewayManaged = effectiveDualPath {
            appendEvent(ProxySentinelEvent(kind: .transparentModeDetected))
        } else if case .inconclusive(let reason) = effectiveDualPath {
            appendEvent(ProxySentinelEvent(kind: .activeLeakAuditInconclusive(reason: reason)))
        } else if case .inconclusive(let reason) = effectiveIPv6 {
            appendEvent(ProxySentinelEvent(kind: .activeLeakAuditInconclusive(reason: reason)))
        } else if effectiveDualPath.isVerifiedIsolated && effectiveIPv6.isVerifiedClean {
            appendEvent(ProxySentinelEvent(kind: .activeLeakAuditPassed))
        }
    }

    public func cancelActiveLeakAudit() {
        if leakTruthMachine.isCanceling {
            if activeLeakTask == nil { settleLeakAuditCancelIfNeeded(generation: leakTruthMachine.activeGeneration) }
            return
        }
        guard leakTruthMachine.isAuditing else {
            leakAuditPhase = .idle
            cancelLeakAuditRevealGate()
            syncLeakSecuritySnapshot()
            return
        }
        let activeFSMGen = leakTruthMachine.activeGeneration
        cancelLeakAuditRevealGate()
        _ = leakTruthMachine.transition(.requestCancel)
        leakAuditPhase = .canceling(runID: activeFSMGen)
        syncLeakSecuritySnapshot()

        if let task = activeLeakTask {
            task.cancel()
            scheduleLeakAuditCancelWatchdog(generation: activeFSMGen)
        } else {
            settleLeakAuditCancelIfNeeded(generation: activeFSMGen)
        }
    }

    func invalidateLeakAuditForConfigChange() { resetActiveLeakAudit(forConfigChange: true) }
    func forceSettleLeakAuditShutdown() { resetActiveLeakAudit(forConfigChange: false) }

    private func resetActiveLeakAudit(forConfigChange: Bool) {
        let activeFSMGen = leakTruthMachine.activeGeneration
        cancelLeakAuditRevealGate()
        cancelDelayedTask(.leakAuditCancelWatchdog)
        activeLeakTask?.cancel()
        activeLeakTask = nil
        if forConfigChange {
            _ = leakTruthMachine.transition(.proxyConfigChanged)
        } else if leakTruthMachine.isAuditing {
            _ = leakTruthMachine.transition(.requestCancel)
        }
        if leakTruthMachine.isCanceling {
            _ = leakTruthMachine.transition(.cancelSettled(generation: activeFSMGen))
        }
        leakAuditPhase = .idle
        syncLeakTruthFromMachine()
    }

    private func scheduleLeakAuditCancelWatchdog(generation: UInt64) {
        scheduleDelayedTask(.leakAuditCancelWatchdog, after: .milliseconds(leakAuditCancelWatchdogMs)) { vm in
            vm.settleLeakAuditCancelIfNeeded(generation: generation)
        }
    }

    private func settleLeakAuditCancelIfNeeded(generation: UInt64) {
        guard leakTruthMachine.isCanceling, leakTruthMachine.activeGeneration == generation else { return }
        cancelDelayedTask(.leakAuditCancelWatchdog)
        cancelLeakAuditRevealGate()
        activeLeakTask = nil
        _ = leakTruthMachine.transition(.cancelSettled(generation: generation))
        leakAuditPhase = .idle
        syncLeakTruthFromMachine()
        syncLeakSecuritySnapshot()
    }

    private func startLeakAuditRevealGate(generation: UInt64) {
        cancelDelayedTask(.leakAuditReveal)
        if leakAuditRevealDelayMs == 0 {
            leakAuditRevealPhase = .revealed(taskID: generation)
            return
        }
        leakAuditRevealPhase = .waiting(taskID: generation)
        scheduleDelayedTask(.leakAuditReveal, after: .milliseconds(leakAuditRevealDelayMs)) { vm in
            guard vm.leakTruthMachine.isAuditing, vm.leakTruthMachine.activeGeneration == generation else { return }
            vm.leakAuditRevealPhase = .revealed(taskID: generation)
            vm.syncLeakSecuritySnapshot()
        }
    }

    private func cancelLeakAuditRevealGate() {
        cancelDelayedTask(.leakAuditReveal)
        leakAuditRevealPhase = .hidden
    }

    // MARK: - Hitstop Slot & Pessimistic 2-Step Clear History (LeakClearHistoryGate)

    func triggerLeakHitstop(_ kind: LeakHitstopSlotMachine.SlotKind) {
        for effect in leakHitstopMachine.transition(.trigger(kind)) {
            switch effect {
            case .none:
                break
            case .cancelExpiry:
                cancelDelayedTask(.leakHitstop)
            case .scheduleExpiry(let token):
                scheduleDelayedTask(.leakHitstop, after: .milliseconds(hitstopDurationMs)) { vm in
                    _ = vm.leakHitstopMachine.transition(.expire(token: token))
                    vm.syncLeakSecuritySnapshot()
                }
            }
        }
        syncLeakSecuritySnapshot()
    }

    func clearLeakHitstop() {
        if leakHitstopMachine.transition(.clear).contains(.cancelExpiry) {
            cancelDelayedTask(.leakHitstop)
        }
    }

    public func armClearHistory() {
        applyClearHistoryEffects(clearHistoryGate.transition(.arm(hasEvents: !events.isEmpty)))
        syncLeakSecuritySnapshot()
    }

    public func cancelClearHistory() {
        applyClearHistoryEffects(clearHistoryGate.transition(.cancelArm))
        syncLeakSecuritySnapshot()
    }

    public func confirmClearHistory() {
        applyClearHistoryEffects(clearHistoryGate.transition(.confirm(hasEvents: !events.isEmpty)))
        syncLeakSecuritySnapshot()
    }

    public func clearHistory() {
        withBatchedLeakSnapshot {
            cancelDelayedTask(.clearHistoryDisarm)
            clearHistoryCommitTask?.cancel()
            clearHistoryCommitTask = nil
            cancelDelayedTask(.persistDebounce)
            _ = clearHistoryGate.transition(.reset)
            Task { [metricsEngine] in await metricsEngine.clearHistory() }
            wipeHistoryFieldsInMemory()
            scheduleCoalescedPersist(immediate: true)
            recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
            syncLeakSecuritySnapshot()
        }
    }

    func applyClearHistoryEffects(_ effects: [LeakClearHistoryGate.Effect]) {
        for effect in effects {
            switch effect {
            case .none:
                break
            case .cancelDisarmTimer:
                cancelDelayedTask(.clearHistoryDisarm)
            case .scheduleDisarmTimer(let generation):
                scheduleDelayedTask(.clearHistoryDisarm, after: .milliseconds(clearHistoryArmTimeoutMs)) { vm in
                    _ = vm.clearHistoryGate.transition(.disarmTimerFired(generation: generation))
                    vm.syncLeakSecuritySnapshot()
                }
            case .commitClear(let generation):
                performCommittedHistoryClear(generation: generation)
            }
        }
    }

    private func performCommittedHistoryClear(generation: UInt64) {
        clearHistoryCommitTask?.cancel()
        // P0-1: Cancel pending debounced persist before writing so pre-clear events can never be resurrected on disk.
        cancelDelayedTask(.persistDebounce)
        let hadDirtyBeforeClear = hasDirtyPersistence
        hasDirtyPersistence = false

        let diskClearSnapshot = ProxySentinelPersistedState(
            targets: persistedState.targets,
            lastEgress: persistedState.lastEgress,
            lastRoutePath: persistedState.lastRoutePath,
            lastPolicy: persistedState.lastPolicy,
            lastIPv6Status: persistedState.lastIPv6Status,
            lastDualPathStatus: persistedState.lastDualPathStatus,
            lastDirectMaskedIP: persistedState.lastDirectMaskedIP,
            alertOnTimezoneMismatch: persistedState.alertOnTimezoneMismatch
        )
        let customPersister = clearHistoryPersister
        let shouldWriteDisk = enableIO
        let url = paths.proxySentinelHistoryURL
        let queue = persistenceQueue
        let engine = metricsEngine

        clearHistoryCommitTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let customPersister {
                    try await customPersister()
                } else if shouldWriteDisk {
                    try await Self.writePersistedSnapshot(diskClearSnapshot, to: url, on: queue)
                }
                await engine.clearHistory()
                guard !Task.isCancelled,
                      self.clearHistoryGate.isClearing,
                      self.clearHistoryGate.activeGeneration == generation
                else { return }
                self.withBatchedLeakSnapshot {
                    self.clearHistoryCommitTask = nil
                    // P0-1: Mutate history fields in-place so concurrent target/egress/leak/timezone updates survive.
                    self.wipeHistoryFieldsInMemory()
                    self.recomputeAlertFromCurrentState(trigger: .manual, notifyCallback: true)
                    _ = self.clearHistoryGate.transition(.clearCompleted(generation: generation))
                    self.syncLeakSecuritySnapshot()
                }

                let mergedNeedsPersist = self.hasDirtyPersistence
                    || self.persistedState.targets != diskClearSnapshot.targets
                    || self.persistedState.alertOnTimezoneMismatch != diskClearSnapshot.alertOnTimezoneMismatch
                    || self.persistedState.lastEgress != diskClearSnapshot.lastEgress
                    || self.persistedState.lastDualPathStatus != diskClearSnapshot.lastDualPathStatus
                    || self.persistedState.lastIPv6Status != diskClearSnapshot.lastIPv6Status
                    || self.persistedState.lastPolicy != diskClearSnapshot.lastPolicy
                if mergedNeedsPersist { self.scheduleCoalescedPersist(immediate: true) }
            } catch {
                guard self.clearHistoryGate.isClearing, self.clearHistoryGate.activeGeneration == generation else { return }
                self.clearHistoryCommitTask = nil
                if hadDirtyBeforeClear { self.hasDirtyPersistence = true }
                if error is CancellationError {
                    _ = self.clearHistoryGate.transition(.reset)
                } else {
                    _ = self.clearHistoryGate.transition(
                        .clearFailed(generation: generation, reason: Self.conciseErrorDescription(error))
                    )
                    Self.logger.error("Pessimistic history clear failed: \(error.localizedDescription, privacy: .private)")
                }
                self.syncLeakSecuritySnapshot()
            }
        }
    }

    // MARK: - Optimistic Timezone Alert Toggle (LeakTimezoneAlertOptimisticMachine)

    /// Bounded optimistic toggle for timezone mismatch alert severity (informational / muted by default).
    /// Immediately updates UI via `LeakTimezoneAlertOptimisticMachine` and persists asynchronously
    /// through `FIFOPersistenceQueue` + `AtomicFileStore`, rolling back ONLY if the failing revision
    /// is still the current revision (never clobbering a newer rapid toggle).
    public func toggleTimezoneAlert(_ enabled: Bool? = nil) {
        let next = enabled ?? !timezoneAlertMachine.displayedEnabled
        let effects = timezoneAlertMachine.transition(.setEnabled(next))
        applyTimezoneAlertStateFromMachine()
        for effect in effects {
            if case .persist(let revision, let targetEnabled) = effect {
                dispatchTimezoneAlertPersistence(revision: revision, enabled: targetEnabled)
            }
        }
    }

    public func toggleTimezoneAlertMute() {
        preferencesController.muteTimezoneMismatchAlert.toggle()
        handleTimezoneMuteChanged(preferencesController.muteTimezoneMismatchAlert)
    }

    public func handleTimezoneMuteChanged(_ muted: Bool) {
        guard !isSyncingTimezonePreference else { return }
        _ = timezoneAlertMachine.transition(.externalSync(enabled: !muted))
        applyTimezoneAlertStateFromMachine()
        scheduleCoalescedPersist(immediate: false)
    }

    private func applyTimezoneAlertStateFromMachine(syncCommittedToPreferences: Bool = false) {
        let displayed = timezoneAlertMachine.displayedEnabled
        let committed = timezoneAlertMachine.lastCommittedEnabled

        if alertOnTimezoneMismatch != displayed { alertOnTimezoneMismatch = displayed }
        // P0-2: Only committed disk truth is written to persistedState & preferencesController;
        // speculative optimistic toggles never leak to disk before persistence succeeds.
        if persistedState.alertOnTimezoneMismatch != committed {
            persistedState.alertOnTimezoneMismatch = committed
        }
        if syncCommittedToPreferences, preferencesController.muteTimezoneMismatchAlert != !committed {
            isSyncingTimezonePreference = true
            defer { isSyncingTimezonePreference = false }
            preferencesController.muteTimezoneMismatchAlert = !committed
        }
        _ = alertMachine.transition(.timezoneAlertSettingChanged(enabled: displayed))
        alertSnapshot = alertMachine.snapshot
        onAlertSnapshotChanged?(alertSnapshot)
        syncLeakSecuritySnapshot()
    }

    private func dispatchTimezoneAlertPersistence(revision: UInt64, enabled: Bool) {
        let operation: @Sendable () async throws -> Void
        if let customPersister = timezoneAlertPersister {
            operation = { try await customPersister(enabled) }
        } else if enableIO {
            var mutableSnapshot = persistedState
            mutableSnapshot.alertOnTimezoneMismatch = enabled
            let snapshotToWrite = mutableSnapshot
            let url = paths.proxySentinelHistoryURL
            let queue = persistenceQueue
            operation = { try await Self.writePersistedSnapshot(snapshotToWrite, to: url, on: queue) }
        } else {
            handleTimezonePersistResult(revision: revision, enabled: enabled, error: nil)
            return
        }

        timezonePersistTasks[revision] = Task { [weak self] in
            guard let self else { return }
            do {
                try await operation()
                guard !Task.isCancelled else { return }
                self.timezonePersistTasks.removeValue(forKey: revision)
                self.handleTimezonePersistResult(revision: revision, enabled: enabled, error: nil)
            } catch {
                self.timezonePersistTasks.removeValue(forKey: revision)
                if !(error is CancellationError) {
                    self.handleTimezonePersistResult(revision: revision, enabled: enabled, error: error)
                }
            }
        }
    }

    private func handleTimezonePersistResult(revision: UInt64, enabled: Bool, error: (any Error)?) {
        if let error {
            let reason = Self.conciseErrorDescription(error)
            _ = timezoneAlertMachine.transition(.persistFailed(revision: revision, reason: reason))
            Self.logger.error("Timezone alert toggle persist failed (rev \(revision)): \(error.localizedDescription, privacy: .private)")
            applyTimezoneAlertStateFromMachine(syncCommittedToPreferences: false)
        } else {
            _ = timezoneAlertMachine.transition(.persistSucceeded(revision: revision, persistedEnabled: enabled))
            applyTimezoneAlertStateFromMachine(syncCommittedToPreferences: true)
        }
    }

    // MARK: - Truth Synthesis & Single Leak Security Snapshot Builder

    private static func synthesizeTruthInput(from audit: ActiveLeakAuditOutput, config: ProxyConfig) -> ActiveLeakAuditTruthInput {
        let proxyCountry: String?
        let directBaseline: DirectBaselineProbeOutcome
        let proxyResolved: Bool

        switch audit.dualPathStatus {
        case .isolated(let pCC, let dCC):
            proxyCountry = pCC ?? audit.refreshedEgress?.identity.countryCode
            proxyResolved = true
            directBaseline = .resolved(maskedIP: audit.directMaskedIP ?? "—", countryCode: dCC, matchesProxyIP: false)
        case .leaked(let shared):
            proxyCountry = audit.refreshedEgress?.identity.countryCode
            proxyResolved = true
            directBaseline = .resolved(maskedIP: shared, countryCode: nil, matchesProxyIP: true)
        case .inconclusive(let reason):
            proxyCountry = audit.refreshedEgress?.identity.countryCode
            proxyResolved = true
            directBaseline = .unavailable(reason: reason)
        case .untested, .gatewayManaged:
            proxyCountry = audit.refreshedEgress?.identity.countryCode
            proxyResolved = false
            directBaseline = .unavailable(reason: "Untested")
        }

        let directV6: DirectIPv6ProbeOutcome = switch audit.ipv6Status {
        case .verifiedClean: .confirmedBlocked
        case .leaked(let maskedV6): .escaped(maskedIPv6: maskedV6)
        case .inconclusive(let reason): .failedOrTimedOut(reason: reason)
        case .localInterfaceExposed: .failedOrTimedOut(reason: "Local global IPv6 interface active")
        case .untested, .passiveNoLocalIPv6, .unavailable: .failedOrTimedOut(reason: "Active IPv6 verification unavailable")
        }

        return ActiveLeakAuditTruthInput(
            routingMode: config.routingMode,
            localProxyReachable: audit.ipv6Status != .unavailable,
            proxyEgressCountryCode: proxyCountry,
            proxyEgressResolved: proxyResolved,
            hasLocalGlobalIPv6: audit.ipv6Status == .localInterfaceExposed,
            directBaseline: directBaseline,
            directIPv6: directV6
        )
    }

    func syncLeakTruthFromMachine() {
        let snap = leakTruthMachine.snapshot
        leakTruthState = snap
        persistedState.lastDualPathStatus = snap.dualPath
        persistedState.lastIPv6Status = snap.ipv6
        persistedState.lastPolicy = snap.policy
        persistedState.lastDirectMaskedIP = snap.directMaskedIP
        syncLeakSecuritySnapshot()
    }

    func withBatchedLeakSnapshot<T>(_ body: () -> T) -> T {
        leakSnapshotBatchDepth += 1
        defer {
            leakSnapshotBatchDepth -= 1
            if leakSnapshotBatchDepth == 0 && leakSnapshotNeedsSync {
                leakSnapshotNeedsSync = false
                syncLeakSecuritySnapshot()
            }
        }
        return body()
    }

    static func buildLeakSecuritySnapshot(
        proxyHub: ProxyHubViewModel,
        persisted: ProxySentinelPersistedState,
        truthMachine: LeakAuditTruthMachine,
        timezoneReport: TimezoneAlignmentReport,
        timezoneMachine: LeakTimezoneAlertOptimisticMachine,
        clearHistoryGate: LeakClearHistoryGate = LeakClearHistoryGate(),
        hitstopMachine: LeakHitstopSlotMachine = LeakHitstopSlotMachine(),
        inMemoryRawEgressIP: String? = nil,
        egressMaskPhase: ProxyEgressMaskPhase = .masked,
        lastLeakAuditAt: Date? = nil,
        auditSettledSequence: UInt64 = 0,
        isAuditRevealed: Bool = false
    ) -> LeakSecurityViewSnapshot {
        let proxyOffline = proxyHub.hasExplicitConfig
            && proxyHub.config.routingMode == .externalProxy
            && (proxyHub.probeState.displayReport?.isHealthy == false)
        let canReveal = !(inMemoryRawEgressIP ?? "").isEmpty
        let isRevealed = egressMaskPhase.isRevealed && canReveal
        let displayIP = isRevealed ? (inMemoryRawEgressIP ?? "—") : (persisted.lastEgress?.maskedIP ?? "—")
        let snap = truthMachine.snapshot
        return LeakSecurityViewSnapshot(
            auditPhase: truthMachine.phase,
            displayGeneration: truthMachine.displayGeneration,
            auditSettledSequence: auditSettledSequence,
            isAuditRevealed: isAuditRevealed,
            showAuditSpinner: truthMachine.isCanceling || isAuditRevealed,
            leakSnapshot: snap,
            verdict: LeakPostureVerdict.evaluate(snapshot: snap, proxyOffline: proxyOffline),
            policyGates: LeakPolicyGateItem.build(from: snap.policy),
            lastEgress: persisted.lastEgress,
            displayEgressIPText: displayIP,
            isEgressIPRevealed: isRevealed,
            canRevealEgressIP: canReveal,
            lastDriftSummary: persisted.lastDriftSummary,
            lastCheckedAt: lastLeakAuditAt ?? persisted.lastEgress?.checkedAt,
            timezoneReport: timezoneReport,
            alertOnTimezoneMismatch: timezoneMachine.displayedEnabled,
            timezoneSyncStatus: timezoneMachine.syncStatus,
            events: persisted.events,
            clearHistoryPhase: clearHistoryGate.phase,
            clearHistoryFailure: clearHistoryGate.lastFailureMessage,
            activeHitstop: hitstopMachine.activeKind
        )
    }

    public func syncLeakSecuritySnapshot() {
        if leakSnapshotBatchDepth > 0 {
            leakSnapshotNeedsSync = true
            return
        }
        let next = Self.buildLeakSecuritySnapshot(
            proxyHub: proxyHub,
            persisted: persistedState,
            truthMachine: leakTruthMachine,
            timezoneReport: timezoneReport,
            timezoneMachine: timezoneAlertMachine,
            clearHistoryGate: clearHistoryGate,
            hitstopMachine: leakHitstopMachine,
            inMemoryRawEgressIP: inMemoryRawEgressIP,
            egressMaskPhase: egressMaskPhase,
            lastLeakAuditAt: lastLeakAuditAt,
            auditSettledSequence: auditSettledSequence,
            isAuditRevealed: isLeakAuditRevealed
        )
        if leakSecuritySnapshot != next { leakSecuritySnapshot = next }
    }
}
