public enum RouteTraceBlockReason: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case invalidTarget
    case privateOrReservedIP
    case fakeIPTarget
    case proxyUnreachable
}

public enum RouteTraceFailureKind: String, CaseIterable, Codable, Sendable, Equatable, Hashable {
    case dnsResolutionFailed
    case processLaunchFailed
    case timedOut
    case unexpectedExit
}

/// Pure, deterministic explicit finite state machine governing real hop-by-hop route tracing.
///
/// Formal invariants:
/// 1. `SingleFlightAndReaperNonReentrancy`: `.start` is ignored in `.resolvingTarget`, `.tracing`, and `.canceling`.
///    A new trace CANNOT begin until `.reaperSettled(activeGeneration)` confirms child process teardown.
/// 2. `MonotonicGenerationIsolation`: Any callback whose `generation != activeGeneration` is a strict no-op.
/// 3. `FailClosedTargetGate`: `.tracing` NEVER holds an invalid, private, RFC1918, CGNAT, loopback,
///    link-local, or Fake-IP `resolvedIP`.
/// 4. `EarlyStopDeterministic`: Receiving a Fake-IP hop (`198.18.0.0/15`) or 4 consecutive silent `*` hops
///    immediately triggers `.terminateTraceroute` into `.canceling` and settles cleanly to `.completed`.
/// 5. `InvalidationImmunity`: `.invalidate` prevents `.canceling` from publishing stale `.completed` reports.
public struct RouteTraceMachine: Codable, Sendable, Equatable, Hashable {
    public static let consecutiveSilentThreshold: Int = 4
    public static let maxStoredHops: Int = 64

    public enum CancelDisposition: Codable, Sendable, Equatable, Hashable {
        case userCancelled
        case invalidated
        case earlyStopped(
            reason: RouteTraceEarlyStopReason,
            resolvedIP: String,
            hops: [TracerouteHop],
            isRestrictedRegion: Bool
        )
    }

    public enum State: Codable, Sendable, Equatable, Hashable {
        case idle
        case resolvingTarget(
            generation: UInt64,
            targetKind: RouteTraceTargetKind,
            targetDisplay: String
        )
        case blocked(
            reason: RouteTraceBlockReason,
            targetKind: RouteTraceTargetKind,
            targetDisplay: String
        )
        case tracing(
            generation: UInt64,
            targetKind: RouteTraceTargetKind,
            targetDisplay: String,
            resolvedIP: String,
            hops: [TracerouteHop],
            consecutiveSilentCount: Int,
            isRestrictedRegion: Bool
        )
        case canceling(
            generation: UInt64,
            targetKind: RouteTraceTargetKind,
            targetDisplay: String,
            disposition: CancelDisposition
        )
        case completed(RouteTraceReport)
        case failed(
            kind: RouteTraceFailureKind,
            targetKind: RouteTraceTargetKind,
            targetDisplay: String
        )

        public var activeGeneration: UInt64 {
            switch self {
            case .resolvingTarget(let gen, _, _),
                 .tracing(let gen, _, _, _, _, _, _),
                 .canceling(let gen, _, _, _):
                return gen
            case .idle, .blocked, .completed, .failed:
                return 0
            }
        }

        public var isBusy: Bool {
            switch self {
            case .resolvingTarget, .tracing, .canceling:
                return true
            case .idle, .blocked, .completed, .failed:
                return false
            }
        }

        public var isCanceling: Bool {
            if case .canceling = self { return true }
            return false
        }

        public var isTracing: Bool {
            if case .tracing = self { return true }
            return false
        }

        public var completedReport: RouteTraceReport? {
            if case .completed(let report) = self { return report }
            return nil
        }

        public var currentHops: [TracerouteHop] {
            switch self {
            case .tracing(_, _, _, _, let hops, _, _):
                return hops
            case .canceling(_, _, _, .earlyStopped(_, _, let hops, _)):
                return hops
            case .completed(let report):
                return report.hops
            case .idle, .resolvingTarget, .blocked, .canceling, .failed:
                return []
            }
        }
    }

    public enum Event: Sendable, Equatable, Hashable {
        case start(targetKind: RouteTraceTargetKind, targetDisplay: String)
        case targetResolved(generation: UInt64, resolvedIP: String, isRestrictedRegion: Bool)
        case targetBlocked(generation: UInt64, reason: RouteTraceBlockReason)
        case targetResolutionFailed(generation: UInt64, kind: RouteTraceFailureKind)
        case hopReceived(generation: UInt64, hop: TracerouteHop)
        case traceFinished(generation: UInt64, earlyStopReason: RouteTraceEarlyStopReason?)
        case traceFailed(generation: UInt64, kind: RouteTraceFailureKind)
        case requestCancel
        case reaperSettled(generation: UInt64)
        case invalidate
        case reset
    }

    public enum Effect: Sendable, Equatable, Hashable {
        case none
        case resolveTarget(generation: UInt64, targetKind: RouteTraceTargetKind, targetDisplay: String)
        case launchTraceroute(generation: UInt64, canonicalIP: String, isIPv6: Bool, targetKind: RouteTraceTargetKind)
        case terminateTraceroute(generation: UInt64)
        case reportBlocked(RouteTraceBlockReason)
        case reportCompleted(RouteTraceReport)
        case reportFailed(RouteTraceFailureKind)
        case reportCancelled(generation: UInt64)
    }

    public private(set) var state: State
    public private(set) var nextGeneration: UInt64

    public init(initialState: State = .idle, nextGeneration: UInt64 = 1) {
        self.state = initialState
        self.nextGeneration = nextGeneration == 0 ? 1 : nextGeneration
    }

    public var activeGeneration: UInt64 { state.activeGeneration }
    public var isBusy: Bool { state.isBusy }
    public var isCanceling: Bool { state.isCanceling }
    public var isTracing: Bool { state.isTracing }

    @discardableResult
    public mutating func transition(_ event: Event) -> [Effect] {
        switch event {
        case .reset:
            state = .idle
            return [.none]

        case .start(let targetKind, let targetDisplay):
            guard !state.isBusy else {
                // Single-flight & reaper non-reentrancy guard
                return [.none]
            }

            if case .proxyHost(let rawHost) = targetKind {
                guard let validated = OfflineCarrierClassifier.validateTracerouteTargetHost(rawHost) else {
                    state = .blocked(reason: .invalidTarget, targetKind: targetKind, targetDisplay: targetDisplay)
                    return [.reportBlocked(.invalidTarget)]
                }
                if OfflineCarrierClassifier.canonicalizeIPLiteral(validated) != nil {
                    switch OfflineCarrierClassifier.evaluateTraceTargetGate(validated) {
                    case .allowed:
                        break
                    case .blocked(let scope):
                        let reason = Self.blockReason(for: scope)
                        state = .blocked(reason: reason, targetKind: targetKind, targetDisplay: targetDisplay)
                        return [.reportBlocked(reason)]
                    }
                }
            }

            let gen = allocateGeneration()
            state = .resolvingTarget(generation: gen, targetKind: targetKind, targetDisplay: targetDisplay)
            return [.resolveTarget(generation: gen, targetKind: targetKind, targetDisplay: targetDisplay)]

        case .targetResolved(let gen, let resolvedIP, let isRestrictedRegion):
            guard case .resolvingTarget(let activeGen, let kind, let display) = state,
                  gen == activeGen
            else {
                return [.none]
            }

            switch OfflineCarrierClassifier.evaluateTraceTargetGate(resolvedIP) {
            case .allowed(let canonicalIP, let isIPv6):
                state = .tracing(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    resolvedIP: canonicalIP,
                    hops: [],
                    consecutiveSilentCount: 0,
                    isRestrictedRegion: isRestrictedRegion
                )
                return [.launchTraceroute(generation: activeGen, canonicalIP: canonicalIP, isIPv6: isIPv6, targetKind: kind)]

            case .blocked(let scope):
                let reason = Self.blockReason(for: scope)
                state = .blocked(reason: reason, targetKind: kind, targetDisplay: display)
                return [.reportBlocked(reason)]
            }

        case .targetBlocked(let gen, let reason):
            guard case .resolvingTarget(let activeGen, let kind, let display) = state,
                  gen == activeGen
            else {
                return [.none]
            }
            state = .blocked(reason: reason, targetKind: kind, targetDisplay: display)
            return [.reportBlocked(reason)]

        case .targetResolutionFailed(let gen, let failureKind):
            guard case .resolvingTarget(let activeGen, let kind, let display) = state,
                  gen == activeGen
            else {
                return [.none]
            }
            state = .failed(kind: failureKind, targetKind: kind, targetDisplay: display)
            return [.reportFailed(failureKind)]

        case .hopReceived(let gen, let incomingHop):
            guard case .tracing(let activeGen, let kind, let display, let resolvedIP, var hops, _, let isRestrictedRegion) = state,
                  gen == activeGen
            else {
                return [.none]
            }

            let isFakeIP = incomingHop.ip.map(OfflineCarrierClassifier.isFakeIP) ?? false
            let isPrivOrFake = incomingHop.isPrivateOrFakeIP
                || (incomingHop.ip.map(OfflineCarrierClassifier.isPrivateOrReserved) ?? false)
            let normalizedHop = TracerouteHop(
                hop: incomingHop.hop,
                ip: incomingHop.ip,
                rttMs: incomingHop.rttMs,
                deltaRttMs: incomingHop.deltaRttMs,
                lossPercent: incomingHop.lossPercent,
                asn: incomingHop.asn,
                org: incomingHop.org,
                location: incomingHop.location,
                countryCode: incomingHop.countryCode,
                latitude: incomingHop.latitude,
                longitude: incomingHop.longitude,
                carrierTag: incomingHop.carrierTag,
                rdns: incomingHop.rdns,
                isDetour: incomingHop.isDetour,
                isSilent: incomingHop.isSilent,
                isPrivateOrFakeIP: isPrivOrFake,
                isBottleneck: incomingHop.isBottleneck
            )

            if let existingIdx = hops.firstIndex(where: { $0.hop == normalizedHop.hop }) {
                hops[existingIdx] = normalizedHop
            } else if hops.count < Self.maxStoredHops {
                hops.append(normalizedHop)
            }

            var trailingSilent = 0
            for item in hops.reversed() {
                if item.isSilent {
                    trailingSilent += 1
                } else {
                    break
                }
            }

            if isFakeIP {
                state = .canceling(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    disposition: .earlyStopped(
                        reason: .fakeIPHop,
                        resolvedIP: resolvedIP,
                        hops: hops,
                        isRestrictedRegion: isRestrictedRegion
                    )
                )
                return [.terminateTraceroute(generation: activeGen)]
            }

            if trailingSilent >= Self.consecutiveSilentThreshold {
                state = .canceling(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    disposition: .earlyStopped(
                        reason: .consecutiveSilentHops,
                        resolvedIP: resolvedIP,
                        hops: hops,
                        isRestrictedRegion: isRestrictedRegion
                    )
                )
                return [.terminateTraceroute(generation: activeGen)]
            }

            state = .tracing(
                generation: activeGen,
                targetKind: kind,
                targetDisplay: display,
                resolvedIP: resolvedIP,
                hops: hops,
                consecutiveSilentCount: trailingSilent,
                isRestrictedRegion: isRestrictedRegion
            )
            return [.none]

        case .traceFinished(let gen, let earlyStopReason):
            guard case .tracing(let activeGen, let kind, let display, let resolvedIP, let hops, _, let isRestrictedRegion) = state,
                  gen == activeGen
            else {
                return [.none]
            }
            let report = Self.finalizeReport(
                targetKind: kind,
                targetDisplay: display,
                resolvedIP: resolvedIP,
                hops: hops,
                earlyStopReason: earlyStopReason,
                isRestrictedRegion: isRestrictedRegion
            )
            state = .completed(report)
            return [.reportCompleted(report)]

        case .traceFailed(let gen, let failureKind):
            guard case .tracing(let activeGen, let kind, let display, _, _, _, _) = state,
                  gen == activeGen
            else {
                return [.none]
            }
            state = .failed(kind: failureKind, targetKind: kind, targetDisplay: display)
            return [.reportFailed(failureKind)]

        case .requestCancel:
            switch state {
            case .resolvingTarget(let activeGen, let kind, let display),
                 .tracing(let activeGen, let kind, let display, _, _, _, _):
                state = .canceling(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    disposition: .userCancelled
                )
                return [.terminateTraceroute(generation: activeGen)]
            case .idle, .blocked, .canceling, .completed, .failed:
                return [.none]
            }

        case .reaperSettled(let gen):
            guard case .canceling(let activeGen, let kind, let display, let disposition) = state,
                  gen == activeGen
            else {
                return [.none]
            }
            switch disposition {
            case .userCancelled, .invalidated:
                state = .idle
                return [.reportCancelled(generation: activeGen)]
            case .earlyStopped(let reason, let resolvedIP, let hops, let isRestrictedRegion):
                let report = Self.finalizeReport(
                    targetKind: kind,
                    targetDisplay: display,
                    resolvedIP: resolvedIP,
                    hops: hops,
                    earlyStopReason: reason,
                    isRestrictedRegion: isRestrictedRegion
                )
                state = .completed(report)
                return [.reportCompleted(report)]
            }

        case .invalidate:
            switch state {
            case .idle, .blocked, .completed, .failed:
                state = .idle
                return [.none]
            case .resolvingTarget(let activeGen, let kind, let display),
                 .tracing(let activeGen, let kind, let display, _, _, _, _):
                state = .canceling(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    disposition: .invalidated
                )
                return [.terminateTraceroute(generation: activeGen)]
            case .canceling(let activeGen, let kind, let display, _):
                state = .canceling(
                    generation: activeGen,
                    targetKind: kind,
                    targetDisplay: display,
                    disposition: .invalidated
                )
                return [.none]
            }
        }
    }

    private mutating func allocateGeneration() -> UInt64 {
        let allocated = nextGeneration == 0 ? 1 : nextGeneration
        nextGeneration = allocated == UInt64.max ? 1 : (allocated + 1)
        return allocated
    }

    private static func blockReason(for scope: IPAddressScope) -> RouteTraceBlockReason {
        switch scope {
        case .fakeIP:
            return .fakeIPTarget
        case .invalid:
            return .invalidTarget
        case .loopback, .rfc1918, .cgnat, .linkLocal, .uniqueLocalIPv6, .unspecified, .multicastOrReserved, .publicRoutable:
            return .privateOrReservedIP
        }
    }

    private static func finalizeReport(
        targetKind: RouteTraceTargetKind,
        targetDisplay: String,
        resolvedIP: String,
        hops: [TracerouteHop],
        earlyStopReason: RouteTraceEarlyStopReason?,
        isRestrictedRegion: Bool
    ) -> RouteTraceReport {
        let evaluated = OfflineCarrierClassifier.evaluateDetourVerdict(
            hops: hops,
            earlyStoppedReason: earlyStopReason,
            isRestrictedRegion: isRestrictedRegion
        )
        let isPartial: Bool = switch earlyStopReason {
        case .consecutiveSilentHops, .timeBudgetExceeded:
            true
        case .fakeIPHop, .targetReached, .cancelled, .none:
            false
        }
        return RouteTraceReport(
            targetKind: targetKind,
            targetDisplay: targetDisplay,
            resolvedIP: resolvedIP,
            hops: evaluated.hops,
            verdict: evaluated.verdict,
            earlyStoppedReason: earlyStopReason,
            isPartial: isPartial
        )
    }
}
