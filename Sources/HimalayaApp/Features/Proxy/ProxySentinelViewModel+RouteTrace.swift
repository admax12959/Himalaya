import Foundation
import HimalayaCore
import HimalayaInfra
import os

extension ProxySentinelViewModel {
    // MARK: - Two-Phase Streaming Route Trace (Driven by RouteTraceMachine)

    public func startRouteTrace(target: RouteTraceTargetKind? = nil) {
        let chosenTarget = target ?? routeTargetKind
        routeTargetKind = chosenTarget
        guard !routeTraceMachine.isBusy else { return }

        let targetDisplay: String = switch chosenTarget {
        case .vpnEgress:
            lastEgress.map { "\($0.countryCode ?? "—") · \($0.maskedIP)" } ?? proxyHub.endpointDisplayString()
        case .proxyHost(let host):
            host.trimmingCharacters(in: .whitespacesAndNewlines)
        case .probeTarget(let spec):
            URL(string: spec)?.host ?? spec
        }

        let effects = routeTraceMachine.transition(.start(targetKind: chosenTarget, targetDisplay: targetDisplay))
        routeTraceState = routeTraceMachine.state
        lastErrorMessage = nil

        for effect in effects {
            switch effect {
            case .reportBlocked(let reason):
                routeReport = RouteTraceReport(
                    targetKind: chosenTarget,
                    targetDisplay: targetDisplay,
                    resolvedIP: nil,
                    hops: [],
                    verdict: RouteDetourVerdict(status: .blocked, summary: reason.rawValue),
                    earlyStoppedReason: reason == .fakeIPTarget ? .fakeIPHop : nil,
                    isPartial: false
                )
            case .resolveTarget(let gen, let kind, _):
                launchStreamingRouteTraceTask(generation: gen, targetKind: kind)
            case .none, .launchTraceroute, .terminateTraceroute, .reportCompleted, .reportFailed, .reportCancelled:
                break
            }
        }
    }

    public func cancelRouteTrace() {
        guard routeTraceMachine.isBusy else { return }
        let activeGen = routeTraceMachine.activeGeneration
        _ = routeTraceMachine.transition(.requestCancel)
        routeTraceState = routeTraceMachine.state
        if let task = activeRouteTask {
            task.cancel()
        } else {
            _ = routeTraceMachine.transition(.reaperSettled(generation: activeGen))
            routeTraceState = routeTraceMachine.state
        }
    }

    public func inspectRoutePath() {
        if routeTraceMachine.isBusy { cancelRouteTrace() } else { startRouteTrace(target: routeTargetKind) }
    }

    public func cancelRouteInspection() { cancelRouteTrace() }

    private func launchStreamingRouteTraceTask(generation: UInt64, targetKind: RouteTraceTargetKind) {
        activeRouteTask?.cancel()
        let configSnapshot = proxyHub.config
        let knownEgress = currentKnownEgressOutput
        let service = probeService

        activeRouteTask = Task { [weak self] in
            guard let self else { return }
            do {
                let finalReport = try await service.streamRouteTrace(
                    targetKind: targetKind,
                    config: configSnapshot,
                    knownEgress: knownEgress
                ) { [weak self] update in
                    await MainActor.run {
                        guard let self, self.routeTraceMachine.activeGeneration == generation else { return }
                        self.handleRouteTraceStreamUpdate(update, generation: generation)
                    }
                }
                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil
                self.finalizeRouteTraceReport(finalReport, generation: generation, targetKind: targetKind)
            } catch is CancellationError {
                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil
                if !self.routeTraceMachine.isCanceling { _ = self.routeTraceMachine.transition(.requestCancel) }
                _ = self.routeTraceMachine.transition(.reaperSettled(generation: generation))
                self.routeTraceState = self.routeTraceMachine.state
            } catch {
                guard self.routeTraceMachine.activeGeneration == generation else { return }
                self.activeRouteTask = nil
                self.transitionRouteTraceFailure(generation: generation)
                self.routeTraceState = self.routeTraceMachine.state
                self.lastErrorMessage = Self.conciseErrorDescription(error)
                self.appendEvent(ProxySentinelEvent(kind: .routeTraceFailed(reason: Self.fullErrorDescription(error))))
                self.scheduleCoalescedPersist(immediate: false)
                Self.logger.error("Route trace failed: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    private func finalizeRouteTraceReport(
        _ finalReport: RouteTraceReport,
        generation: UInt64,
        targetKind: RouteTraceTargetKind
    ) {
        if routeTraceMachine.isCanceling {
            _ = routeTraceMachine.transition(.reaperSettled(generation: generation))
            routeTraceState = routeTraceMachine.state
            if case .completed = routeTraceMachine.state {
                routeReport = finalReport
                scheduleCoalescedPersist(immediate: false)
                flashConfirm(.routeTrace)
            }
            return
        }

        if finalReport.verdict.status == .blocked {
            if case .resolvingTarget = routeTraceMachine.state {
                let blockReason = Self.classifyBlockedRouteReason(report: finalReport, targetKind: targetKind)
                _ = routeTraceMachine.transition(.targetBlocked(generation: generation, reason: blockReason))
            }
            routeReport = finalReport
            routeTraceState = routeTraceMachine.state
            return
        }

        if finalReport.verdict.status == .failed {
            transitionRouteTraceFailure(generation: generation)
            routeReport = finalReport
            routeTraceState = routeTraceMachine.state
            lastErrorMessage = finalReport.verdict.summary
            appendEvent(ProxySentinelEvent(kind: .routeTraceFailed(reason: finalReport.verdict.summary)))
            scheduleCoalescedPersist(immediate: false)
            return
        }

        if let resolvedIP = finalReport.resolvedIP {
            resolveRouteTargetIfNeeded(generation: generation, resolvedIP: resolvedIP, countryCode: nil)
        }
        _ = routeTraceMachine.transition(
            .traceFinished(generation: generation, earlyStopReason: finalReport.earlyStoppedReason)
        )
        routeReport = finalReport
        routeTraceState = routeTraceMachine.state

        if finalReport.verdict.status == .detourDetected, let ratio = finalReport.verdict.detourRatio {
            let corridor = finalReport.verdict.viaCountries.joined(separator: " -> ")
            appendEvent(ProxySentinelEvent(kind: .routeDetourDetected(corridor: corridor, ratio: ratio)))
        }
        scheduleCoalescedPersist(immediate: false)
        flashConfirm(.routeTrace)
    }

    private func handleRouteTraceStreamUpdate(_ update: RouteTraceStreamUpdate, generation: UInt64) {
        switch update {
        case .egressAnchor(let routeSnapshot, let egress, let resolvedTargetIP):
            persistedState.lastRoutePath = routeSnapshot
            lastRoutePath = routeSnapshot
            if let egress { applyEgressUpdate(egress) }
            if let resolvedTargetIP {
                resolveRouteTargetIfNeeded(generation: generation, resolvedIP: resolvedTargetIP, countryCode: egress?.identity.countryCode)
                routeTraceState = routeTraceMachine.state
            }
        case .hopUpdated(let partialReport):
            if let resolvedIP = partialReport.resolvedIP {
                resolveRouteTargetIfNeeded(generation: generation, resolvedIP: resolvedIP, countryCode: lastEgress?.countryCode)
            }
            if let lastHop = partialReport.hops.last {
                _ = routeTraceMachine.transition(.hopReceived(generation: generation, hop: lastHop))
            }
            routeReport = partialReport
            routeTraceState = routeTraceMachine.state
        }
    }

    private func resolveRouteTargetIfNeeded(generation: UInt64, resolvedIP: String, countryCode: String?) {
        guard case .resolvingTarget = routeTraceMachine.state else { return }
        let isRestricted = countryCode.map { NetworkDiagnosticsService.restrictedRegionCodes.contains($0) } ?? false
        _ = routeTraceMachine.transition(
            .targetResolved(generation: generation, resolvedIP: resolvedIP, isRestrictedRegion: isRestricted)
        )
    }

    private func transitionRouteTraceFailure(generation: UInt64) {
        if case .resolvingTarget = routeTraceMachine.state {
            _ = routeTraceMachine.transition(.targetResolutionFailed(generation: generation, kind: .dnsResolutionFailed))
        } else {
            _ = routeTraceMachine.transition(.traceFailed(generation: generation, kind: .unexpectedExit))
        }
    }

    private static func classifyBlockedRouteReason(report: RouteTraceReport, targetKind: RouteTraceTargetKind) -> RouteTraceBlockReason {
        if report.earlyStoppedReason == .fakeIPHop { return .fakeIPTarget }
        if report.resolvedIP == nil {
            if case .vpnEgress = targetKind { return .proxyUnreachable }
            return .invalidTarget
        }
        return .privateOrReservedIP
    }

    func invalidateRouteTraceForConfigChange() {
        let activeGen = routeTraceMachine.activeGeneration
        _ = routeTraceMachine.transition(.invalidate)
        routeTraceState = routeTraceMachine.state
        if let task = activeRouteTask {
            task.cancel()
        } else if routeTraceMachine.isCanceling {
            _ = routeTraceMachine.transition(.reaperSettled(generation: activeGen))
            routeTraceState = routeTraceMachine.state
        }
    }
}
