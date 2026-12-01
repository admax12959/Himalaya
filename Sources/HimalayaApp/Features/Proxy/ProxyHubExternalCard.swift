import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

public struct ProxyHubExternalCard: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionProxyNode)
            ConcentricCard {
                ExternalQuickFillRowView(viewModel: viewModel, l10n: l10n)

                HimalayaRowDivider()

                ExternalPresetRowView(viewModel: viewModel, l10n: l10n)

                HimalayaRowDivider()

                LabeledRow(l10n.portModeLabel) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.mixed, title: l10n.portModeMixed),
                            HimalayaSegmentedOption(.split, title: l10n.portModeSplit)
                        ],
                        selection: $viewModel.portMode
                    )
                }

                HimalayaRowDivider()

                ExternalHostRowView(viewModel: viewModel, l10n: l10n)

                HimalayaRowDivider()

                ExternalPortSectionView(viewModel: viewModel, l10n: l10n)

                HimalayaRowDivider()

                ExternalProbeFooterView(viewModel: viewModel, l10n: l10n)
            }

            ReservedErrorSlot(message: viewModel.externalErrorMessage)
                .padding(.top, 8)
        }
    }
}

private struct ExternalQuickFillRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        HStack(spacing: 10) {
            QuickFillPillButton(
                l10n.systemProxy,
                confirmedLabel: viewModel.confirmedSystemProxyBadgeText,
                systemImage: "network",
                isLoading: viewModel.activeJob == .readingSystemProxy,
                isConfirmed: viewModel.isSystemProxyConfirmed
            ) {
                viewModel.importFromSystemProxy(l10n: l10n)
            }

            QuickFillPillButton(
                l10n.autoScan,
                confirmedLabel: viewModel.confirmedAutoScanBadgeText,
                systemImage: "dot.radiowaves.left.and.right",
                isLoading: viewModel.activeJob == .scanningExternal,
                isConfirmed: viewModel.isAutoScanConfirmed
            ) {
                viewModel.runAutoScan(l10n: l10n)
            }
            .popover(isPresented: $viewModel.candidatePickerState.isPresented, arrowEdge: .bottom) {
                DetectedCandidatesPopoverView(
                    title: l10n.chooseDetectedProxy,
                    candidates: viewModel.candidatePickerState.candidates
                ) { candidate in
                    viewModel.applyDetectedCandidate(candidate)
                }
            }
        }
        .padding(.horizontal, 4)
        .padding(.bottom, 4)
    }
}

private struct DetectedCandidatesPopoverView: View {
    let title: String
    let candidates: [DetectedProxyCandidate]
    let onSelect: @MainActor @Sendable (DetectedProxyCandidate) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let selectHandler = onSelect

        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

            ForEach(candidates) { @Sendable candidate in
                DetectedCandidateRowButton(
                    candidate: candidate,
                    isDark: isDark,
                    onSelect: selectHandler
                )
            }
        }
        .padding(8)
        .frame(minWidth: 232)
    }
}

private struct DetectedCandidateRowButton: View {
    let candidate: DetectedProxyCandidate
    let isDark: Bool
    let onSelect: @MainActor @Sendable (DetectedProxyCandidate) -> Void

    @State private var isHovered = false

    nonisolated init(
        candidate: DetectedProxyCandidate,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (DetectedProxyCandidate) -> Void
    ) {
        self.candidate = candidate
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button(action: triggerSelection) {
            HStack(spacing: 10) {
                Text(verbatim: candidate.preset.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                Spacer(minLength: 8)
                Text(verbatim: ":\(candidate.socksPort) · \(candidate.latencyMs) ms")
                    .font(.system(size: 12, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isHovered ? HimalayaColor.borderControl(isDark) : Color.clear,
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .onHover { isHovered = $0 }
    }

    private func triggerSelection() {
        HimalayaHaptics.tap()
        onSelect(candidate)
    }
}

private struct PresetMenuOption: Identifiable, Sendable, Equatable {
    let id: ProxyPreset
    let title: String

    nonisolated static func title(for preset: ProxyPreset, l10n: L10n) -> String {
        preset == .custom ? l10n.presetCustom : preset.displayName
    }

    nonisolated static func allOptions(l10n: L10n) -> [PresetMenuOption] {
        var result: [PresetMenuOption] = []
        result.reserveCapacity(ProxyPreset.allCases.count)
        for preset in ProxyPreset.allCases {
            result.append(PresetMenuOption(id: preset, title: title(for: preset, l10n: l10n)))
        }
        return result
    }
}

private struct ExternalPresetRowView: View {
    let viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let currentTitle = PresetMenuOption.title(for: viewModel.config.preset, l10n: l10n)
        let options = PresetMenuOption.allOptions(l10n: l10n)
        let onSelect: @MainActor @Sendable (ProxyPreset) -> Void = { preset in
            viewModel.selectExternalPreset(preset)
        }

        LabeledRow(l10n.presetLabel) {
            HimalayaMenuButton(currentTitle) {
                ForEach(options) { @Sendable option in
                    PresetMenuItemButton(option: option, onSelect: onSelect)
                }
            }
            .frame(width: 196)
        }
    }
}

private struct PresetMenuItemButton: View {
    let option: PresetMenuOption
    let onSelect: @MainActor @Sendable (ProxyPreset) -> Void

    nonisolated init(
        option: PresetMenuOption,
        onSelect: @escaping @MainActor @Sendable (ProxyPreset) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.id)
        }
    }
}

private enum ProbeProtocolIndicatorState: Equatable, Sendable {
    case untested
    case probing
    case reachable
    case unreachable

    static func resolve(
        visualState: ExternalProbeVisualState,
        extract: (ProxyHealthReport) -> Bool
    ) -> ProbeProtocolIndicatorState {
        switch visualState {
        case .unprobed, .stale:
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

private struct ExternalHostRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        LabeledRow(l10n.hostLabel) {
            TextField("127.0.0.1", text: $viewModel.hostText)
                .autocorrectionDisabled(true)
                .himalayaInputChrome(isError: !viewModel.isHostValid)
                .frame(width: 220)
                .onChange(of: viewModel.hostText) { oldVal, newVal in
                    viewModel.handleHostFieldChange(oldValue: oldVal, newValue: newVal, l10n: l10n)
                }
                .onSubmit {
                    viewModel.testProxy(l10n: l10n)
                }
        }
    }
}

private struct ExternalPortSectionView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let report = viewModel.probeState.displayReport
        let probeState = viewModel.probeState

        if viewModel.portMode == .mixed {
            LabeledRow(l10n.portLabel) {
                TextField("2081", text: $viewModel.mixedPortText)
                    .monospacedDigit()
                    .himalayaInputChrome(
                        isError: !viewModel.isMixedPortValid || report?.httpOnlyDetected == true
                    )
                    .frame(width: 112)
                    .onChange(of: viewModel.mixedPortText) { _, newVal in
                        viewModel.commitMixedPort(newVal)
                    }
                    .onSubmit {
                        viewModel.testProxy(l10n: l10n)
                    }
            }
        } else {
            SplitPortRowView(
                label: "SOCKS5",
                text: $viewModel.socksPortText,
                indicatorState: ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.socksReachable),
                isError: !viewModel.isSocksPortValid || report?.httpOnlyDetected == true,
                onCommit: { newVal in
                    viewModel.commitSplitPort(socks: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            SplitPortRowView(
                label: "HTTP",
                text: $viewModel.httpPortText,
                indicatorState: ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.httpReachable),
                isError: !viewModel.isHttpPortValid,
                onCommit: { newVal in
                    viewModel.commitSplitPort(http: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )

            HimalayaRowDivider()

            SplitPortRowView(
                label: "HTTPS",
                text: $viewModel.httpsPortText,
                indicatorState: ProbeProtocolIndicatorState.resolveStable(probeState: probeState, extract: \.httpsReachable),
                isError: !viewModel.isHttpsPortValid,
                onCommit: { newVal in
                    viewModel.commitSplitPort(https: newVal)
                },
                onSubmit: {
                    viewModel.testProxy(l10n: l10n)
                }
            )
        }
    }
}

private struct SplitPortRowView: View {
    let label: String
    @Binding var text: String
    let indicatorState: ProbeProtocolIndicatorState
    let isError: Bool
    let onCommit: (String) -> Void
    let onSubmit: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let dotColor: Color = switch indicatorState {
        case .reachable: HimalayaColor.statusGreen(isDark)
        case .unreachable: HimalayaColor.statusRed(isDark)
        case .probing: HimalayaColor.statusAmber(isDark).opacity(0.85)
        case .untested: HimalayaColor.textTertiary(isDark)
        }

        LabeledRow(label) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                TextField("2081", text: $text)
                    .monospacedDigit()
                    .himalayaInputChrome(isError: isError)
                    .frame(width: 112)
                    .onChange(of: text) { _, newVal in
                        onCommit(newVal)
                    }
                    .onSubmit(onSubmit)
            }
        }
    }
}

private enum ProbingRevealPhase: Equatable, Sendable {
    case hidden
    case waiting(taskID: UInt64)
    case revealed(taskID: UInt64)

    func isRevealed(for taskID: UInt64) -> Bool {
        taskID != 0 && self == .revealed(taskID: taskID)
    }
}

private enum ExternalProbeVisualState: Equatable, Sendable {
    case unprobed
    case stale
    case probing(endpoint: String)
    case completed(ProxyHealthReport, checkedAt: Date)

    static func resolve(
        probeState: ProbeMachineState,
        revealPhase: ProbingRevealPhase,
        activeProbeTaskID: UInt64
    ) -> ExternalProbeVisualState {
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

private struct ExternalProbeFooterView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @State private var revealPhase: ProbingRevealPhase = .hidden

    var body: some View {
        let activeTaskID = viewModel.activeProbeTaskID
        let visualState = ExternalProbeVisualState.resolve(
            probeState: viewModel.probeState,
            revealPhase: revealPhase,
            activeProbeTaskID: activeTaskID
        )

        VStack(alignment: .leading, spacing: 0) {
            ExternalProbeStatusStripView(
                visualState: visualState,
                showProtocolBadges: viewModel.portMode == .mixed,
                l10n: l10n
            )

            ExternalProbeControlStripView(
                viewModel: viewModel,
                visualState: visualState,
                revealPhase: revealPhase,
                l10n: l10n
            )
        }
        .task(id: activeTaskID) {
            await updateRevealPhase(for: activeTaskID)
        }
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

private struct ExternalProbeStatusStripView: View {
    let visualState: ExternalProbeVisualState
    let showProtocolBadges: Bool
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        HStack(spacing: 10) {
            ExternalProbeStatusHeadlineView(visualState: visualState, l10n: l10n, isDark: isDark)

            Spacer(minLength: 8)

            if showProtocolBadges {
                HStack(spacing: 6) {
                    ExternalProtocolBadge(
                        "SOCKS5",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.socksReachable)
                    )
                    ExternalProtocolBadge(
                        "HTTP",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.httpReachable)
                    )
                    ExternalProtocolBadge(
                        "HTTPS",
                        state: ProbeProtocolIndicatorState.resolve(visualState: visualState, extract: \.httpsReachable)
                    )
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 4)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(minHeight: 34)
    }
}

private struct ExternalProbeStatusHeadlineView: View {
    let visualState: ExternalProbeVisualState
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        switch visualState {
        case .unprobed:
            HStack(spacing: 7) {
                Circle()
                    .fill(HimalayaColor.textTertiary(isDark))
                    .frame(width: 7, height: 7)
                Text(l10n.probePendingHint)
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .stale:
            HStack(spacing: 7) {
                Circle()
                    .fill(HimalayaColor.statusAmber(isDark))
                    .frame(width: 7, height: 7)
                Text(l10n.probePendingHint)
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

        case .probing(let endpoint):
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.85)
                    .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
                Text(verbatim: l10n.probingEndpoint(endpoint))
                    .font(.system(size: 12.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

        case .completed(let report, let checkedAt):
            if report.isHealthy {
                HStack(spacing: 7) {
                    HimalayaIcon("checkmark.circle.fill", size: 13)
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    Text(verbatim: l10n.probeConnected(latencyMs: report.latencyMs))
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: ProxyHubViewModel.formatProbeTimestamp(checkedAt))
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            } else {
                HStack(spacing: 7) {
                    HimalayaIcon("xmark.circle.fill", size: 13)
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                    Text(failureReasonText(for: report))
                        .font(.system(size: 12.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: ProxyHubViewModel.formatProbeTimestamp(checkedAt))
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
        }
    }

    private func failureReasonText(for report: ProxyHealthReport) -> String {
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

private struct ExternalProtocolBadge: View {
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

private struct ExternalProbeControlStripView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let visualState: ExternalProbeVisualState
    let revealPhase: ProbingRevealPhase
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let showCancelButton = revealPhase.isRevealed(for: viewModel.activeProbeTaskID)
        let showRetestButton: Bool = if case .completed(let report, _) = visualState {
            report.isHealthy
        } else {
            false
        }

        HStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(l10n.probeModeLabel)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                HimalayaSegmentedControl(
                    options: [
                        HimalayaSegmentedOption(.manual, title: l10n.probeModeManual),
                        HimalayaSegmentedOption(.auto, title: l10n.probeModeAuto)
                    ],
                    selection: $viewModel.probeMode
                )
            }

            Spacer(minLength: 8)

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
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
    }
}
