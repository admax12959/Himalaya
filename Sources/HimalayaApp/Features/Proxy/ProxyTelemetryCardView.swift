import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

// MARK: - Explicit State Machines for External Proxy Status Card (Zero Loose Booleans)

enum ProbeProtocolIndicatorState: Equatable, Sendable {
    case untested
    case probing
    case reachable
    case unreachable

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

    var badgeReachable: Bool? {
        switch self {
        case .reachable: return true
        case .unreachable: return false
        case .untested, .probing: return nil
        }
    }
}

// MARK: - Card 01 · Proxy Status (2 Homogeneous 48pt Single-Line Rows)

struct ProxyTelemetryCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var revealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let isDark = colorScheme == .dark
        let activeTaskID = viewModel.activeProbeTaskID
        let showCancelLabel = revealPhase.isRevealed(for: activeTaskID)
        let capsule = viewModel.latencyCapsulePresentation(l10n: l10n)

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionProxyStatus)

            ConcentricCard {
                LabeledRow(l10n.proxyLatencyLabel) {
                    HStack(spacing: 10) {
                        HimalayaLatencyCapsule(
                            tone: capsule.tone,
                            text: capsule.text,
                            isDimmed: showCancelLabel
                        )

                        TelemetryProbeActionButton(
                            testLabel: l10n.proxyTestShort,
                            cancelLabel: l10n.cancel,
                            isProbing: viewModel.isProbing,
                            isCancelingMode: showCancelLabel,
                            isConfirmed: viewModel.isStatusProbeConfirmed,
                            isDisabled: (viewModel.routingMode == .direct) || (!viewModel.isExternalEndpointValid && !viewModel.isProbing)
                        ) {
                            viewModel.probeToggle(l10n: l10n)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }

                HimalayaRowDivider()

                telemetryProtocolsRow(isDark: isDark)
            }
        }
        .task(id: activeTaskID) {
            await updateRevealPhase(for: activeTaskID)
        }
    }

    @ViewBuilder
    private func telemetryProtocolsRow(isDark: Bool) -> some View {
        let probeState = viewModel.probeState
        let socksState = ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.socksReachable)
        let httpState = ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.httpReachable)
        let httpsState = ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.httpsReachable)
        let timestamp = probeState.displayCheckedAt.map(ProxyHubViewModel.formatProbeTimestamp) ?? ""

        HStack(spacing: 6) {
            Text(l10n.proxyProtocolsLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                .minimumScaleFactor(0.92)

            Spacer(minLength: 4)

            HStack(spacing: 8) {
                if viewModel.routingMode == .direct {
                    HimalayaBadge(l10n.routingModeDirectShort, tone: .green, leading: .symbol("checkmark.shield"))
                } else {
                    HStack(spacing: 5) {
                        ProtocolBadge("SOCKS5", reachable: socksState.badgeReachable)
                        if viewModel.portMode != .socks5Only {
                            ProtocolBadge("HTTP", reachable: httpState.badgeReachable)
                            ProtocolBadge("HTTPS", reachable: httpsState.badgeReachable)
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)

                    if !timestamp.isEmpty {
                        Text(verbatim: timestamp)
                            .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .help(l10n.proxyLastCheckedHelp)
                    }
                }
            }
        }
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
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

// MARK: - Width-Locked 34pt Test / Cancel Button (Single 150ms Spinner, Strict 5-Step Modifier Order)

private struct TelemetryProbeActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let testLabel: String
    let cancelLabel: String
    let isProbing: Bool
    let isCancelingMode: Bool
    let isConfirmed: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let effectiveHovered = isHovered && !isDisabled
        let iconName = isCancelingMode ? "xmark" : "bolt.horizontal.fill"

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                // Single 150ms anti-flicker gate directly bound to `isProbing` (zero 300ms double delay).
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: iconName,
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isProbing,
                    isConfirmed: isConfirmed && !isProbing && !isCancelingMode,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(testLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(isCancelingMode ? cancelLabel : testLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isConfirmed && !isProbing && !isCancelingMode
                            ? green.opacity(0.65)
                            : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}
