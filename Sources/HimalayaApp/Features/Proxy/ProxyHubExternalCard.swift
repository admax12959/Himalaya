import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubExternalCard: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let portModeBinding = Binding<ProxyPortMode>(
            get: { viewModel.config.portMode },
            set: { viewModel.setPortMode($0) }
        )

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionProxyNode)
            ConcentricCard {
                // Equal-width quick fill pills
                HStack(spacing: 10) {
                    QuickFillPillButton(
                        l10n.systemProxy,
                        confirmedLabel: viewModel.confirmedPortBadge,
                        systemImage: "network",
                        isLoading: viewModel.operationPhase == .readingSystemProxy,
                        isConfirmed: viewModel.activeConfirmation == .systemProxy
                    ) {
                        viewModel.importFromSystemProxy(l10n: l10n)
                    }

                    QuickFillPillButton(
                        l10n.autoScan,
                        confirmedLabel: viewModel.confirmedPortBadge,
                        systemImage: "dot.radiowaves.left.and.right",
                        isLoading: viewModel.operationPhase == .scanningExternal,
                        isConfirmed: viewModel.activeConfirmation == .autoScan
                    ) {
                        viewModel.runAutoScan(l10n: l10n)
                    }
                    .popover(isPresented: $viewModel.showDetectedCandidatesPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(l10n.chooseDetectedProxy)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .padding(.horizontal, 6)
                                .padding(.top, 4)

                            ForEach(viewModel.detectedCandidates) { candidate in
                                Button {
                                    viewModel.applyDetectedCandidate(candidate)
                                } label: {
                                    HStack(spacing: 10) {
                                        Text(verbatim: candidate.preset.displayName)
                                            .font(.system(size: 13, weight: .medium))
                                        Spacer()
                                        Text(verbatim: ":\(candidate.socksPort) · \(candidate.latencyMs) ms")
                                            .font(.system(size: 12, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(height: 32)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                        .frame(minWidth: 220)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 4)

                HimalayaRowDivider()

                // Preset menu
                LabeledRow(l10n.presetLabel) {
                    HimalayaMenuButton(presetTitle(viewModel.config.preset)) {
                        ForEach(ProxyPreset.allCases) { preset in
                            Button(presetTitle(preset)) {
                                viewModel.selectExternalPreset(preset)
                            }
                        }
                    }
                    .frame(width: 196)
                }

                HimalayaRowDivider()

                // Explicit protocol port mode
                LabeledRow(l10n.portModeLabel) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.mixed, title: l10n.portModeMixed),
                            HimalayaSegmentedOption(.split, title: l10n.portModeSplit)
                        ],
                        selection: portModeBinding
                    )
                }

                HimalayaRowDivider()

                // Host address (with invisible multi-char smart paste)
                LabeledRow(l10n.hostLabel) {
                    TextField("127.0.0.1", text: $viewModel.hostText)
                        .autocorrectionDisabled(true)
                        .himalayaInputChrome()
                        .frame(width: 220)
                        .onChange(of: viewModel.hostText) { oldVal, newVal in
                            viewModel.handleHostFieldChange(oldValue: oldVal, newValue: newVal, l10n: l10n)
                        }
                }

                HimalayaRowDivider()

                if viewModel.config.portMode == .mixed {
                    LabeledRow(l10n.portLabel) {
                        TextField("2081", text: $viewModel.mixedPortText)
                            .monospacedDigit()
                            .himalayaInputChrome(isError: viewModel.lastHealthReport?.httpOnlyDetected == true)
                            .frame(width: 112)
                            .onChange(of: viewModel.mixedPortText) { _, newVal in
                                viewModel.commitMixedPort(newVal)
                            }
                    }

                    HStack(spacing: 8) {
                        Spacer()
                        ProtocolBadge("SOCKS5", reachable: viewModel.lastHealthReport?.socksReachable)
                        ProtocolBadge("HTTP", reachable: viewModel.lastHealthReport?.httpReachable)
                        ProtocolBadge("HTTPS", reachable: viewModel.lastHealthReport?.httpsReachable)
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 6)
                } else {
                    splitPortRow(
                        label: "SOCKS5",
                        text: $viewModel.socksPortText,
                        reachable: viewModel.lastHealthReport?.socksReachable,
                        onCommit: { viewModel.commitSplitPort(socks: $0) }
                    )
                    HimalayaRowDivider()
                    splitPortRow(
                        label: "HTTP",
                        text: $viewModel.httpPortText,
                        reachable: viewModel.lastHealthReport?.httpReachable,
                        onCommit: { viewModel.commitSplitPort(http: $0) }
                    )
                    HimalayaRowDivider()
                    splitPortRow(
                        label: "HTTPS",
                        text: $viewModel.httpsPortText,
                        reachable: viewModel.lastHealthReport?.httpsReachable,
                        onCommit: { viewModel.commitSplitPort(https: $0) }
                    )
                }
            }

            ReservedErrorSlot(message: viewModel.externalErrorMessage)
                .padding(.top, 8)
        }
    }

    private func splitPortRow(
        label: String,
        text: Binding<String>,
        reachable: Bool?,
        onCommit: @escaping (String) -> Void
    ) -> some View {
        let isDark = colorScheme == .dark
        let dotColor: Color = switch reachable {
        case .some(true): HimalayaColor.statusGreen(isDark)
        case .some(false): HimalayaColor.statusRed(isDark)
        case .none: HimalayaColor.textTertiary(isDark)
        }

        return LabeledRow(label) {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                TextField("2081", text: text)
                    .monospacedDigit()
                    .himalayaInputChrome()
                    .frame(width: 112)
                    .onChange(of: text.wrappedValue) { _, newVal in
                        onCommit(newVal)
                    }
            }
        }
    }

    private func presetTitle(_ preset: ProxyPreset) -> String {
        preset == .custom ? l10n.presetCustom : preset.displayName
    }
}
