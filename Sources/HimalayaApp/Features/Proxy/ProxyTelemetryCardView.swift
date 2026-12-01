import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

// MARK: - Explicit State Machines for Telemetry Strip (Zero Loose Booleans)

enum ProbeProtocolIndicatorState: Equatable, Sendable {
    case untested
    case probing
    case reachable
    case unreachable

    static func resolve(
        visualState: ProxyTelemetryVisualState,
        extract: (ProxyHealthReport) -> Bool
    ) -> ProbeProtocolIndicatorState {
        switch visualState {
        case .stopped, .unprobed, .stale:
            return .untested
        case .probing:
            return .probing
        case .completed(let report, _):
            return extract(report) ? .reachable : .unreachable
        }
    }

    static func resolveStable(
        probeState: ProbeMachineState,
        extract: (ProxyHealthReport) -> Bool
    ) -> ProbeProtocolIndicatorState {
        if let report = probeState.displayReport {
            return extract(report) ? .reachable : .unreachable
        }
        switch probeState {
        case .probing:
            return .probing
        case .unprobed, .stale, .completed:
            return .untested
        }
    }
}

enum ProbingRevealPhase: Equatable, Sendable {
    case hidden
    case waiting(taskID: UInt64)
    case revealed(taskID: UInt64)

    func isRevealed(for taskID: UInt64) -> Bool {
        taskID != 0 && self == .revealed(taskID: taskID)
    }
}

enum ProxyTelemetryVisualState: Equatable, Sendable {
    case stopped
    case unprobed
    case stale
    case probing(endpoint: String)
    case completed(ProxyHealthReport, checkedAt: Date)

    static func resolve(
        sourceMode: ProxySourceMode,
        isSingBoxRunning: Bool,
        probeState: ProbeMachineState,
        revealPhase: ProbingRevealPhase,
        activeProbeTaskID: UInt64
    ) -> ProxyTelemetryVisualState {
        if sourceMode == .managedSingBox && !isSingBoxRunning {
            return .stopped
        }
        switch probeState {
        case .unprobed:
            return .unprobed
        case .stale:
            return .stale
        case .completed(let report, let checkedAt):
            return .completed(report, checkedAt: checkedAt)
        case .probing(_, let endpoint, let baseline):
            if revealPhase.isRevealed(for: activeProbeTaskID) {
                return .probing(endpoint: endpoint)
            }
            switch baseline {
            case .unprobed:
                return .unprobed
            case .stale:
                return .stale
            case .completed(let previous, let previousCheckedAt):
                return .completed(previous, checkedAt: previousCheckedAt)
            }
        }
    }
}

// MARK: - Single Unified Live Telemetry Card (Authoritative Status Truth)

struct ProxyTelemetryCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var revealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let isDark = colorScheme == .dark
        let activeTaskID = viewModel.activeProbeTaskID
        let visualState = ProxyTelemetryVisualState.resolve(
            sourceMode: viewModel.sourceMode,
            isSingBoxRunning: viewModel.singBoxStatus.isRunning,
            probeState: viewModel.probeState,
            revealPhase: revealPhase,
            activeProbeTaskID: activeTaskID
        )
        let endpointDisplay = ProxyHubViewModel.endpointDisplayString(for: viewModel.config)
        let showProtocolBadges = viewModel.sourceMode == .managedSingBox || viewModel.portMode == .mixed

        ConcentricCard {
            telemetryTopRow(
                visualState: visualState,
                endpointDisplay: endpointDisplay,
                isDark: isDark
            )

            HimalayaRowDivider()

            telemetryBottomRow(
                visualState: visualState,
                showProtocolBadges: showProtocolBadges,
                isDark: isDark
            )
        }
        .task(id: activeTaskID) {
            await updateRevealPhase(for: activeTaskID)
        }
    }

    @ViewBuilder
    private func telemetryTopRow(
        visualState: ProxyTelemetryVisualState,
        endpointDisplay: String,
        isDark: Bool
    ) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                leadingStatusIndicator(visualState: visualState, isDark: isDark)

                Text(verbatim: endpointDisplay)
                    .font(.system(size: 14, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(verbatim: metricText(for: visualState))
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(metricColor(for: visualState, isDark: isDark))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .frame(minWidth: 0, alignment: .leading)

            Spacer(minLength: 8)

            primaryActionControl(visualState: visualState)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 6)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }

    @ViewBuilder
    private func telemetryBottomRow(
        visualState: ProxyTelemetryVisualState,
        showProtocolBadges: Bool,
        isDark: Bool
    ) -> some View {
        let trailingMeta = trailingMetadataText(for: visualState)

        HStack(spacing: 10) {
            if showProtocolBadges {
                HStack(spacing: 6) {
                    ProxyProtocolBadge(
                        "SOCKS5",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.socksReachable)
                    )
                    ProxyProtocolBadge(
                        "HTTP",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.httpReachable)
                    )
                    ProxyProtocolBadge(
                        "HTTPS",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.httpsReachable)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(splitModeStatusText(for: visualState))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(splitModeStatusColor(for: visualState, isDark: isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 8)

            if !trailingMeta.isEmpty {
                Text(verbatim: trailingMeta)
                    .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .padding(.bottom, 2)
        .frame(minHeight: 34)
    }

    @ViewBuilder
    private func leadingStatusIndicator(visualState: ProxyTelemetryVisualState, isDark: Bool) -> some View {
        if case .probing = visualState {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.85)
                .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
        } else {
            Circle()
                .fill(statusDotColor(for: visualState, isDark: isDark))
                .frame(width: 7, height: 7)
        }
    }

    @ViewBuilder
    private func primaryActionControl(visualState: ProxyTelemetryVisualState) -> some View {
        if viewModel.sourceMode == .managedSingBox {
            let isToggling = viewModel.activeJob == .togglingSingBox
            let isBusyElsewhere = viewModel.activeJob != nil && !isToggling

            if viewModel.singBoxStatus.isRunning {
                HStack(spacing: 8) {
                    HimalayaIconButton(
                        systemImage: "arrow.clockwise",
                        helpText: l10n.retestConnection,
                        isConfirmed: viewModel.isStatusProbeConfirmed
                    ) {
                        viewModel.testProxy(l10n: l10n)
                    }

                    HimalayaSecondaryButton(
                        l10n.stop,
                        systemImage: "stop.fill",
                        isLoading: isToggling,
                        isDisabled: isBusyElsewhere
                    ) {
                        viewModel.toggleSingBoxRunning()
                    }
                }
            } else {
                HimalayaPrimaryButton(
                    l10n.start,
                    systemImage: "play.fill",
                    size: .standard,
                    isLoading: isToggling,
                    isDisabled: isBusyElsewhere || (!viewModel.singBoxStatus.hasValidConfig && viewModel.singBoxProfile.parsedNodes.isEmpty)
                ) {
                    viewModel.toggleSingBoxRunning()
                }
            }
        } else {
            let showCancelButton = revealPhase.isRevealed(for: viewModel.activeProbeTaskID)
            let showRetestButton: Bool = if case .completed(let report, _) = visualState {
                report.isHealthy
            } else {
                false
            }

            if showCancelButton {
                HimalayaSecondaryButton(
                    l10n.cancel,
                    systemImage: "xmark"
                ) {
                    viewModel.cancelProbe()
                }
            } else if showRetestButton {
                HimalayaSecondaryButton(
                    l10n.retestConnection,
                    systemImage: "arrow.clockwise",
                    isConfirmed: viewModel.isStatusProbeConfirmed,
                    isDisabled: !viewModel.isExternalEndpointValid
                ) {
                    viewModel.testProxy(l10n: l10n)
                }
            } else {
                HimalayaPrimaryButton(
                    l10n.testConnection,
                    systemImage: "bolt.horizontal.fill",
                    size: .standard,
                    isDisabled: !viewModel.isExternalEndpointValid
                ) {
                    viewModel.testProxy(l10n: l10n)
                }
            }
        }
    }

    // MARK: - Presentation Helpers

    private func statusDotColor(for visualState: ProxyTelemetryVisualState, isDark: Bool) -> Color {
        switch visualState {
        case .stopped, .unprobed:
            return HimalayaColor.textTertiary(isDark)
        case .stale, .probing:
            return HimalayaColor.statusAmber(isDark)
        case .completed(let report, _):
            if report.isHealthy { return HimalayaColor.statusGreen(isDark) }
            if report.httpOnlyDetected { return HimalayaColor.statusAmber(isDark) }
            return HimalayaColor.statusRed(isDark)
        }
    }

    private func metricText(for visualState: ProxyTelemetryVisualState) -> String {
        switch visualState {
        case .stopped:
            return l10n.statusStopped
        case .unprobed, .stale:
            return l10n.statusPendingProbe
        case .probing:
            return l10n.statusProbing
        case .completed(let report, _):
            if report.isHealthy {
                if let ms = report.latencyMs {
                    return "\(ms) ms"
                }
                return l10n.probeConnected(latencyMs: nil)
            }
            if report.httpOnlyDetected {
                return l10n.statusHTTPOnly
            }
            if report.authRequired {
                return l10n.probeFailedAuth
            }
            return l10n.statusOffline
        }
    }

    private func metricColor(for visualState: ProxyTelemetryVisualState, isDark: Bool) -> Color {
        switch visualState {
        case .stopped, .unprobed, .stale:
            return HimalayaColor.textSecondary(isDark)
        case .probing:
            return HimalayaColor.statusAmber(isDark)
        case .completed(let report, _):
            if report.isHealthy { return HimalayaColor.statusGreen(isDark) }
            if report.httpOnlyDetected { return HimalayaColor.statusAmber(isDark) }
            return HimalayaColor.statusRed(isDark)
        }
    }

    private func splitModeStatusText(for visualState: ProxyTelemetryVisualState) -> String {
        switch visualState {
        case .stopped:
            return l10n.statusStopped
        case .unprobed, .stale:
            return l10n.probeSplitPending
        case .probing(let endpoint):
            return l10n.probingEndpoint(endpoint)
        case .completed(let report, _):
            if report.isHealthy {
                return l10n.probeSplitConnected
            }
            if report.httpOnlyDetected {
                return l10n.probeFailedHttpOnly
            }
            if report.authRequired {
                return l10n.probeFailedAuth
            }
            if report.socksReachable && (!report.httpReachable || !report.httpsReachable) {
                return l10n.probeFailedSplitHttp
            }
            return l10n.probeFailedUnreachable
        }
    }

    private func splitModeStatusColor(for visualState: ProxyTelemetryVisualState, isDark: Bool) -> Color {
        switch visualState {
        case .completed(let report, _) where !report.isHealthy:
            return HimalayaColor.statusRed(isDark)
        default:
            return HimalayaColor.textSecondary(isDark)
        }
    }

    private func trailingMetadataText(for visualState: ProxyTelemetryVisualState) -> String {
        let checkedAtText: String? = if case .completed(_, let checkedAt) = visualState {
            ProxyHubViewModel.formatProbeTimestamp(checkedAt)
        } else {
            nil
        }

        if viewModel.sourceMode == .managedSingBox {
            var parts: [String] = []
            if let version = viewModel.singBoxStatus.version {
                parts.append("sing-box v\(version.major).\(version.minor).\(version.patch)")
            } else {
                parts.append("sing-box")
            }
            if let checkedAtText {
                parts.append(checkedAtText)
            }
            return parts.joined(separator: " · ")
        }
        return checkedAtText ?? ""
    }

    private func updateRevealPhase(for taskID: UInt64) async {
        guard taskID != 0 else {
            revealPhase = .hidden
            return
        }
        revealPhase = .waiting(taskID: taskID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && viewModel.activeProbeTaskID == taskID {
            revealPhase = .revealed(taskID: taskID)
        }
    }
}

// MARK: - Protocol Health Badge (24pt)

struct ProxyProtocolBadge: View {
    @Environment(\.colorScheme) private var colorScheme

    let label: String
    let state: ProbeProtocolIndicatorState

    init(_ label: String, state: ProbeProtocolIndicatorState) {
        self.label = label
        self.state = state
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = Capsule(style: .circular)

        let dotColor: Color = switch state {
        case .reachable: HimalayaColor.statusGreen(isDark)
        case .unreachable: HimalayaColor.statusRed(isDark)
        case .probing: HimalayaColor.statusAmber(isDark).opacity(0.85)
        case .untested: HimalayaColor.textTertiary(isDark)
        }

        let fillColor: Color = switch state {
        case .reachable: HimalayaColor.statusGreen(isDark).opacity(isDark ? 0.11 : 0.08)
        case .unreachable: HimalayaColor.statusRed(isDark).opacity(isDark ? 0.10 : 0.07)
        case .probing: HimalayaColor.statusAmber(isDark).opacity(isDark ? 0.11 : 0.08)
        case .untested: HimalayaColor.segmentedTrack(isDark)
        }

        let borderColor: Color = switch state {
        case .reachable: HimalayaColor.statusGreen(isDark).opacity(0.30)
        case .unreachable: HimalayaColor.statusRed(isDark).opacity(0.28)
        case .probing: HimalayaColor.statusAmber(isDark).opacity(0.32)
        case .untested: HimalayaColor.borderSubtle(isDark)
        }

        let textColor: Color = switch state {
        case .reachable: HimalayaColor.textPrimary(isDark)
        case .unreachable, .probing, .untested: HimalayaColor.textSecondary(isDark)
        }

        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(verbatim: label)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(textColor)
        }
        .padding(.horizontal, 9)
        .frame(height: HimalayaControlHeight.badge)
        .background(fillColor, in: shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: 1))
    }
}
