/// Canonical ordered identifiers for the 5 pure-network and local read-only diagnostic probes.
public enum DiagnosticProbeID: Int, CaseIterable, Sendable, Equatable, Hashable, Identifiable {
    /// 1. Local proxy SOCKS5 / HTTP handshake and latency.
    case localProxyHandshake = 0
    /// 2. Public egress IP and regional availability through the configured proxy.
    case egressGeo = 1
    /// 3. Public HTTPS/TLS reachability (non-private public endpoints only).
    case upstreamTLS = 2
    /// 4. Local deterministic DNS & protocol leak policy verification.
    case dnsAndProtocolPolicy = 3
    /// 5. Read-only single-instance conflict inspection for original Antigravity.app.
    case singleInstance = 4

    public var id: Int { rawValue }
}

/// Outcome severity for a single diagnostic probe row.
public enum DiagnosticProbeSeverity: String, CaseIterable, Sendable, Equatable, Hashable {
    case pass
    case warn
    case fail
    case skipped
}

/// Trigger source for a network diagnostics session.
public enum DiagnosticRunTrigger: String, CaseIterable, Sendable, Equatable, Hashable {
    case manual
    case preLaunchGate
}

/// Reason an existing diagnostic session was invalidated.
public enum DiagnosticInvalidationReason: String, CaseIterable, Sendable, Equatable, Hashable {
    case proxyConfigChanged
    case targetAppChanged
    case launchPolicyChanged
}

/// Aggregated launch-readiness verdict reduced deterministically from all 5 probes.
public enum DiagnosticVerdict: Sendable, Equatable, Hashable {
    case ready
    case restricted
    case blocked(LaunchBlockReason)

    public var isLaunchPermitted: Bool {
        switch self {
        case .ready, .restricted:
            return true
        case .blocked:
            return false
        }
    }

    public var blockReason: LaunchBlockReason? {
        if case .blocked(let reason) = self {
            return reason
        }
        return nil
    }
}

/// Per-target fail-closed readiness outcome for Probe 5 (`.singleInstance`).
/// Only `.pass` permits launch; `.fail(reason)` and `.skipped` both fail closed.
public enum DiagnosticTargetProbeStatus: Sendable, Equatable, Hashable {
    case pass
    case fail(LaunchBlockReason)
    case skipped
}

/// Independent dual-target Probe 5 readiness breakdown so an external `App` single-instance
/// conflict never blocks `CLI`, and missing `agy`/terminal never blocks `App`.
public struct DiagnosticTargetReadiness: Sendable, Equatable, Hashable {
    public let app: DiagnosticTargetProbeStatus
    public let cli: DiagnosticTargetProbeStatus

    public init(
        app: DiagnosticTargetProbeStatus,
        cli: DiagnosticTargetProbeStatus
    ) {
        self.app = app
        self.cli = cli
    }

    public subscript(target: AntigravityLaunchTarget) -> DiagnosticTargetProbeStatus {
        switch target {
        case .app:
            return app
        case .cli:
            return cli
        }
    }
}

/// Immutable result payload for one completed (or explicitly skipped) diagnostic probe.
public struct DiagnosticProbeResult: Sendable, Equatable, Hashable {
    public let probe: DiagnosticProbeID
    public let severity: DiagnosticProbeSeverity
    public let summary: String
    public let detailLines: [String]
    public let latencyMs: Int?
    public let egressIP: String?
    public let egressCountryCode: String?
    public let blockReason: LaunchBlockReason?
    /// Optional target-scoped readiness breakdown (primarily populated on Probe 5 `.singleInstance`).
    public let targetReadiness: DiagnosticTargetReadiness?

    public init(
        probe: DiagnosticProbeID,
        severity: DiagnosticProbeSeverity,
        summary: String,
        detailLines: [String] = [],
        latencyMs: Int? = nil,
        egressIP: String? = nil,
        egressCountryCode: String? = nil,
        blockReason: LaunchBlockReason? = nil,
        targetReadiness: DiagnosticTargetReadiness? = nil
    ) {
        self.probe = probe
        self.severity = severity
        self.summary = summary
        self.detailLines = detailLines
        self.latencyMs = latencyMs
        self.egressIP = egressIP
        self.egressCountryCode = egressCountryCode
        self.blockReason = blockReason
        self.targetReadiness = targetReadiness
    }

    /// Convenience factory for explicitly skipped probes (e.g. probes 2/3/4 when probe 1 is unreachable).
    public static func skipped(
        probe: DiagnosticProbeID,
        summary: String,
        detailLines: [String] = []
    ) -> DiagnosticProbeResult {
        DiagnosticProbeResult(
            probe: probe,
            severity: .skipped,
            summary: summary,
            detailLines: detailLines
        )
    }
}

/// Per-row phase inside an active or displayed 5-row diagnostic checklist.
public enum DiagnosticRowPhase: Sendable, Equatable, Hashable {
    case idle
    case queued
    case running
    case finished(DiagnosticProbeResult)

    public var isFinished: Bool {
        if case .finished = self {
            return true
        }
        return false
    }

    public var result: DiagnosticProbeResult? {
        if case .finished(let result) = self {
            return result
        }
        return nil
    }
}

/// Completed diagnostic session snapshot carrying a fixed 5-row ordered probe breakdown.
public struct DiagnosticSessionResult: Sendable, Equatable, Hashable {
    public let runID: UInt64
    public let trigger: DiagnosticRunTrigger
    public let verdict: DiagnosticVerdict
    /// Target-scoped fail-closed verdict for `Antigravity.app`.
    public let appVerdict: DiagnosticVerdict
    /// Target-scoped fail-closed verdict for `agy` CLI (unaffected by external `App` single-instance conflict).
    public let cliVerdict: DiagnosticVerdict
    /// Always 5 elements ordered strictly by `DiagnosticProbeID.rawValue` (0...4).
    public let rows: [DiagnosticProbeResult]
    public let endpointSummary: String
    public let elapsedMs: Int

    public init(
        runID: UInt64,
        trigger: DiagnosticRunTrigger,
        verdict: DiagnosticVerdict,
        rows: [DiagnosticProbeResult],
        endpointSummary: String,
        elapsedMs: Int,
        appVerdict: DiagnosticVerdict? = nil,
        cliVerdict: DiagnosticVerdict? = nil
    ) {
        self.runID = runID
        self.trigger = trigger
        self.verdict = verdict
        self.appVerdict = appVerdict ?? NetworkDiagnosticsMachine.reduceVerdict(from: rows, for: .app)
        self.cliVerdict = cliVerdict ?? NetworkDiagnosticsMachine.reduceVerdict(from: rows, for: .cli)
        self.rows = rows
        self.endpointSummary = endpointSummary
        self.elapsedMs = max(0, elapsedMs)
    }

    public func verdict(for target: AntigravityLaunchTarget) -> DiagnosticVerdict {
        switch target {
        case .app:
            return appVerdict
        case .cli:
            return cliVerdict
        }
    }
}

/// Pure, deterministic explicit finite state machine governing Antigravity network environment diagnostics.
///
/// Protocol & formal invariants (enforced across all event sequences without traps or silent row backfill):
/// 1. `DiagAtMostOneActiveRun`: Only `.running` and `.canceling` hold `activeRunID != 0`; concurrent
///    `.start` requests while busy return `[.none]`.
/// 2. `DiagStaleCallbackRejected`: Any callback whose `runID != activeRunID` leaves `state` unchanged
///    and returns `[.none]`.
/// 3. `DiagCancelAlwaysSettles`: `.canceling` settles on `.cancelSettled(activeRunID)` to `.completed(prev)`
///    (when `!invalidatedDuringCancel` and `previous != nil`) or `.untested`, emitting `[.notifyCancelled]`.
/// 4. `DiagNoVerdictWhileCanceling`: While `.canceling`, `.notifyVerdict` is never emitted.
/// 5. `DiagInvalidationClearsFreshness`: After `.invalidate`, the machine is never in a fresh `.completed`
///    state (`.completed` -> `.stale`; `.running` -> `.canceling(invalidatedDuringCancel: true, previous: nil)`;
///    `.canceling` clears `previous` and marks `invalidatedDuringCancel = true`).
/// 6. `DiagFixedFiveRows`: Every `.running` and `.completed` state carries exactly 5 rows indexed by
///    `DiagnosticProbeID`. Premature `.finishRun` with fewer than all 5 `.finished` probes is rejected
///    as a protocol violation (state remains `.running`, returns `[.none]`) without fabricating missing
///    rows or trapping in Debug builds; the session remains cancellable/invalidatable/resettable with zero deadlock.
public struct NetworkDiagnosticsMachine: Sendable, Equatable, Hashable {
    public static let probeCount: Int = DiagnosticProbeID.allCases.count

    public static let idleRows: [DiagnosticRowPhase] = Array(repeating: .idle, count: probeCount)

    public static let initialRunningRows: [DiagnosticRowPhase] = [
        .running, .queued, .queued, .queued, .queued
    ]

    public enum State: Sendable, Equatable, Hashable {
        case untested
        case running(
            runID: UInt64,
            trigger: DiagnosticRunTrigger,
            activeProbe: DiagnosticProbeID,
            rows: [DiagnosticRowPhase],
            previous: DiagnosticSessionResult?
        )
        case canceling(
            runID: UInt64,
            invalidatedDuringCancel: Bool,
            previous: DiagnosticSessionResult?
        )
        case completed(DiagnosticSessionResult)
        case stale(previous: DiagnosticSessionResult, reason: DiagnosticInvalidationReason)

        /// Active run identifier (`0` when idle/completed/stale; strictly `!= 0` in `.running`/`.canceling`).
        public var activeRunID: UInt64 {
            switch self {
            case .running(let runID, _, _, _, _), .canceling(let runID, _, _):
                return runID
            case .untested, .completed, .stale:
                return 0
            }
        }

        public var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        public var isCanceling: Bool {
            if case .canceling = self { return true }
            return false
        }

        public var isBusy: Bool {
            isRunning || isCanceling
        }

        /// Fresh completed session result; `nil` when untested, running, canceling, or stale.
        public var freshResult: DiagnosticSessionResult? {
            if case .completed(let result) = self {
                return result
            }
            return nil
        }

        /// Most recent completed result if available (including stale or previous snapshot while running/canceling).
        public var latestResult: DiagnosticSessionResult? {
            switch self {
            case .untested:
                return nil
            case .running(_, _, _, _, let previous), .canceling(_, _, let previous):
                return previous
            case .completed(let result):
                return result
            case .stale(let previous, _):
                return previous
            }
        }

        /// Fresh verdict (`nil` unless in `.completed`).
        public var verdict: DiagnosticVerdict? {
            freshResult?.verdict
        }

        /// Fresh target-scoped verdict (`nil` unless in `.completed`).
        public func verdict(for target: AntigravityLaunchTarget) -> DiagnosticVerdict? {
            freshResult?.verdict(for: target)
        }

        /// Always returns 5 row phases ordered by `DiagnosticProbeID` for zero-displacement rendering.
        public var displayRows: [DiagnosticRowPhase] {
            switch self {
            case .untested:
                return NetworkDiagnosticsMachine.idleRows
            case .running(_, _, _, let rows, _):
                return rows
            case .canceling(_, _, let previous):
                if let previous, previous.rows.count == NetworkDiagnosticsMachine.probeCount {
                    return previous.rows.map(DiagnosticRowPhase.finished)
                }
                return NetworkDiagnosticsMachine.idleRows
            case .completed(let result):
                return result.rows.map(DiagnosticRowPhase.finished)
            case .stale(let previous, _):
                return previous.rows.map(DiagnosticRowPhase.finished)
            }
        }

        public var completedProbeCount: Int {
            switch self {
            case .untested:
                return 0
            case .running(_, _, _, let rows, _):
                return rows.reduce(into: 0) { count, phase in
                    if phase.isFinished { count += 1 }
                }
            case .canceling:
                return 0
            case .completed(let result):
                return result.rows.count
            case .stale(let previous, _):
                return previous.rows.count
            }
        }

        public var allProbesFinished: Bool {
            switch self {
            case .running(_, _, _, let rows, _):
                return rows.count == NetworkDiagnosticsMachine.probeCount && rows.allSatisfy(\.isFinished)
            case .completed(let result):
                return result.rows.count == NetworkDiagnosticsMachine.probeCount
            case .untested, .canceling, .stale:
                return false
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start(trigger: DiagnosticRunTrigger)
        case probeStarted(runID: UInt64, probe: DiagnosticProbeID)
        case probeCompleted(runID: UInt64, result: DiagnosticProbeResult)
        case finishRun(runID: UInt64, endpointSummary: String, elapsedMs: Int)
        case requestCancel
        case cancelSettled(runID: UInt64)
        case invalidate(DiagnosticInvalidationReason)
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case beginExecution(runID: UInt64, trigger: DiagnosticRunTrigger)
        case cancelExecution(runID: UInt64)
        case notifyVerdict(runID: UInt64, result: DiagnosticSessionResult)
        case notifyCancelled(runID: UInt64)
    }

    public private(set) var state: State
    public private(set) var nextRunID: UInt64

    public init(initialState: State = .untested, nextRunID: UInt64 = 1) {
        self.state = initialState
        self.nextRunID = nextRunID == 0 ? 1 : nextRunID
    }

    public var activeRunID: UInt64 { state.activeRunID }
    public var isRunning: Bool { state.isRunning }
    public var isCanceling: Bool { state.isCanceling }
    public var isBusy: Bool { state.isBusy }
    public var freshResult: DiagnosticSessionResult? { state.freshResult }
    public var latestResult: DiagnosticSessionResult? { state.latestResult }
    public var verdict: DiagnosticVerdict? { state.verdict }
    public func verdict(for target: AntigravityLaunchTarget) -> DiagnosticVerdict? { state.verdict(for: target) }
    public var displayRows: [DiagnosticRowPhase] { state.displayRows }
    public var completedProbeCount: Int { state.completedProbeCount }
    public var allProbesFinished: Bool { state.allProbesFinished }

    /// Deterministic fail-closed verdict reduction over an ordered list of probe results:
    /// - Any `.fail` -> `.blocked(first non-nil blockReason among failed rows, else .internetFailed)`
    /// - Requires all 5 probes, `.singleInstance` severity == `.pass`, and at least one `.pass`
    ///   (empty, partial, all-`.skipped`, or non-passing `.singleInstance` fails closed to `.blocked(.internetFailed)`)
    /// - Else any `.warn` -> `.restricted`
    /// - Else -> `.ready`
    public static func reduceVerdict(from rows: [DiagnosticProbeResult]) -> DiagnosticVerdict {
        let failedRows = rows.filter { $0.severity == .fail }
        if !failedRows.isEmpty {
            let reason = failedRows.compactMap(\.blockReason).first ?? .internetFailed
            return .blocked(reason)
        }
        guard rows.count == Self.probeCount,
              let singleInstanceRow = rows.first(where: { $0.probe == .singleInstance }),
              singleInstanceRow.severity == .pass,
              rows.contains(where: { $0.severity == .pass })
        else {
            return .blocked(.internetFailed)
        }
        if rows.contains(where: { $0.severity == .warn }) {
            return .restricted
        }
        return .ready
    }

    /// Deterministic fail-closed target-scoped verdict reduction for dual-target (`App` vs `CLI`) launches:
    /// - Shared network/policy probes (Probes 1–4) must be present and non-vacuous; any `.fail` blocks both targets.
    /// - Probe 5 (`.singleInstance`) evaluates `targetReadiness[target]` when provided, so an `App` single-instance
    ///   conflict (`.originalAppRunning`) never blocks `CLI`, and missing `agy`/terminal (`.targetUnavailable`)
    ///   never blocks `App`.
    /// - Missing rows, duplicate probes, all-skipped network rows, or `.skipped` target readiness always fail closed.
    public static func reduceVerdict(
        from rows: [DiagnosticProbeResult],
        for target: AntigravityLaunchTarget
    ) -> DiagnosticVerdict {
        guard rows.count == Self.probeCount,
              Set(rows.map(\.probe)).count == Self.probeCount,
              let probe5 = rows.first(where: { $0.probe == .singleInstance })
        else {
            return .blocked(.internetFailed)
        }

        let networkRows = rows.filter { $0.probe != .singleInstance }
        let failedNetworkRows = networkRows.filter { $0.severity == .fail }
        if !failedNetworkRows.isEmpty {
            let reason = failedNetworkRows.compactMap(\.blockReason).first ?? .internetFailed
            return .blocked(reason)
        }

        // Anti-vacuously-true guard: at least one network/policy probe must have produced a real pass/warn verdict.
        guard networkRows.contains(where: { $0.severity == .pass || $0.severity == .warn }) else {
            return .blocked(.internetFailed)
        }

        if let readiness = probe5.targetReadiness {
            switch readiness[target] {
            case .pass:
                break
            case .fail(let reason):
                return .blocked(reason)
            case .skipped:
                return .blocked(.internetFailed)
            }
        } else {
            if probe5.severity == .fail {
                return .blocked(probe5.blockReason ?? .internetFailed)
            }
            guard probe5.severity == .pass else {
                return .blocked(.internetFailed)
            }
        }

        if networkRows.contains(where: { $0.severity == .warn }) {
            return .restricted
        }
        return .ready
    }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            state = .untested
            return [.none]

        case .start(let trigger):
            let previous: DiagnosticSessionResult?
            switch state {
            case .untested, .stale:
                previous = nil
            case .completed(let result):
                previous = result
            case .running, .canceling:
                // Single-flight exclusion: ignore duplicate start while active.
                return [.none]
            }

            let runID = allocateRunID()
            state = .running(
                runID: runID,
                trigger: trigger,
                activeProbe: .localProxyHandshake,
                rows: Self.initialRunningRows,
                previous: previous
            )
            return [.beginExecution(runID: runID, trigger: trigger)]

        case .probeStarted(let eventRunID, let probe):
            guard case .running(let currentID, let trigger, _, var rows, let previous) = state,
                  eventRunID == currentID,
                  rows.count == Self.probeCount
            else {
                return [.none]
            }

            let index = probe.rawValue
            if rows[index].isFinished {
                return [.none]
            }

            rows[index] = .running
            state = .running(
                runID: currentID,
                trigger: trigger,
                activeProbe: probe,
                rows: rows,
                previous: previous
            )
            return [.none]

        case .probeCompleted(let eventRunID, let result):
            guard case .running(let currentID, let trigger, _, var rows, let previous) = state,
                  eventRunID == currentID,
                  rows.count == Self.probeCount
            else {
                return [.none]
            }

            let index = result.probe.rawValue
            if rows[index].isFinished {
                return [.none]
            }

            rows[index] = .finished(result)
            let nextActive = Self.resolveActiveProbe(rows: rows, fallback: result.probe)
            state = .running(
                runID: currentID,
                trigger: trigger,
                activeProbe: nextActive,
                rows: rows,
                previous: previous
            )
            return [.none]

        case .finishRun(let eventRunID, let endpointSummary, let elapsedMs):
            guard case .running(let currentID, let trigger, _, let rows, _) = state,
                  eventRunID == currentID,
                  rows.count == Self.probeCount
            else {
                return [.none]
            }

            var finishedResults: [DiagnosticProbeResult] = []
            finishedResults.reserveCapacity(Self.probeCount)
            for (index, phase) in rows.enumerated() {
                guard case .finished(let probeResult) = phase,
                      probeResult.probe.rawValue == index
                else {
                    // Protocol violation: refuse premature completion without fabricating rows or trapping.
                    return [.none]
                }
                finishedResults.append(probeResult)
            }

            let verdict = Self.reduceVerdict(from: finishedResults)
            let sessionResult = DiagnosticSessionResult(
                runID: currentID,
                trigger: trigger,
                verdict: verdict,
                rows: finishedResults,
                endpointSummary: endpointSummary,
                elapsedMs: elapsedMs
            )
            state = .completed(sessionResult)
            return [.notifyVerdict(runID: currentID, result: sessionResult)]

        case .requestCancel:
            guard case .running(let currentID, _, _, _, let previous) = state else {
                return [.none]
            }
            state = .canceling(
                runID: currentID,
                invalidatedDuringCancel: false,
                previous: previous
            )
            return [.cancelExecution(runID: currentID)]

        case .cancelSettled(let eventRunID):
            guard case .canceling(let currentID, let invalidatedDuringCancel, let previous) = state,
                  eventRunID == currentID
            else {
                return [.none]
            }
            if !invalidatedDuringCancel, let previous {
                state = .completed(previous)
            } else {
                state = .untested
            }
            return [.notifyCancelled(runID: currentID)]

        case .invalidate(let reason):
            switch state {
            case .untested:
                return [.none]
            case .completed(let result):
                state = .stale(previous: result, reason: reason)
                return [.none]
            case .stale(let previous, _):
                state = .stale(previous: previous, reason: reason)
                return [.none]
            case .running(let currentID, _, _, _, _):
                state = .canceling(
                    runID: currentID,
                    invalidatedDuringCancel: true,
                    previous: nil
                )
                return [.cancelExecution(runID: currentID)]
            case .canceling(let currentID, _, _):
                state = .canceling(
                    runID: currentID,
                    invalidatedDuringCancel: true,
                    previous: nil
                )
                return [.none]
            }
        }
    }

    private mutating func allocateRunID() -> UInt64 {
        let allocated = nextRunID == 0 ? 1 : nextRunID
        nextRunID = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }

    private static func resolveActiveProbe(
        rows: [DiagnosticRowPhase],
        fallback: DiagnosticProbeID
    ) -> DiagnosticProbeID {
        if let currentlyRunning = DiagnosticProbeID.allCases.first(where: {
            if case .running = rows[$0.rawValue] { return true }
            return false
        }) {
            return currentlyRunning
        }
        if let nextUnfinished = DiagnosticProbeID.allCases.first(where: {
            !rows[$0.rawValue].isFinished
        }) {
            return nextUnfinished
        }
        return fallback
    }
}
