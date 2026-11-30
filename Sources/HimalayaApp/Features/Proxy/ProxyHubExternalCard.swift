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

private struct ExternalHostRowView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        LabeledRow(l10n.hostLabel) {
            TextField("127.0.0.1", text: $viewModel.hostText)
                .autocorrectionDisabled(true)
                .himalayaInputChrome()
                .frame(width: 220)
                .onChange(of: viewModel.hostText) { oldVal, newVal in
                    viewModel.handleHostFieldChange(oldValue: oldVal, newValue: newVal, l10n: l10n)
                }
        }
    }
}

private struct ExternalPortSectionView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let report = viewModel.lastHealthReport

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
            }

            HStack(spacing: 8) {
                Spacer()
                ProtocolBadge("SOCKS5", reachable: report?.socksReachable)
                ProtocolBadge("HTTP", reachable: report?.httpReachable)
                ProtocolBadge("HTTPS", reachable: report?.httpsReachable)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
        } else {
            SplitPortRowView(
                label: "SOCKS5",
                text: $viewModel.socksPortText,
                reachable: report?.socksReachable,
                isError: !viewModel.isSocksPortValid || report?.httpOnlyDetected == true
            ) { newVal in
                viewModel.commitSplitPort(socks: newVal)
            }

            HimalayaRowDivider()

            SplitPortRowView(
                label: "HTTP",
                text: $viewModel.httpPortText,
                reachable: report?.httpReachable,
                isError: !viewModel.isHttpPortValid
            ) { newVal in
                viewModel.commitSplitPort(http: newVal)
            }

            HimalayaRowDivider()

            SplitPortRowView(
                label: "HTTPS",
                text: $viewModel.httpsPortText,
                reachable: report?.httpsReachable,
                isError: !viewModel.isHttpsPortValid
            ) { newVal in
                viewModel.commitSplitPort(https: newVal)
            }
        }
    }
}

private struct SplitPortRowView: View {
    let label: String
    @Binding var text: String
    let reachable: Bool?
    let isError: Bool
    let onCommit: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let dotColor: Color = switch reachable {
        case .some(true): HimalayaColor.statusGreen(isDark)
        case .some(false): HimalayaColor.statusRed(isDark)
        case .none: HimalayaColor.textTertiary(isDark)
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
            }
        }
    }
}
