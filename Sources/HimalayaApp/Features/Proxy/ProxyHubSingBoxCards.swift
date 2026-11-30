import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubSingBoxCards: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !viewModel.singBoxStatus.isInstalled {
                SingBoxNotInstalledCardView(viewModel: viewModel, l10n: l10n)
            } else {
                templateCard
                nodesCard
                runtimeConfigCard
            }

            ReservedErrorSlot(message: viewModel.singBoxErrorMessage)
        }
    }

    // MARK: - Card 01 · Template

    private var templateCard: some View {
        let routingBinding = Binding<SingBoxRoutingMode>(
            get: { viewModel.singBoxProfile.routingMode },
            set: { viewModel.setRoutingMode($0) }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionTemplate)
            ConcentricCard {
                LabeledRow(l10n.routingPolicy) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.failClosed2081, title: l10n.routingFailClosed),
                            HimalayaSegmentedOption(.smartRouting2081, title: l10n.routingSmart)
                        ],
                        selection: routingBinding
                    )
                }

                HimalayaRowDivider()

                LabeledRow("JSON") {
                    HimalayaSecondaryButton(l10n.editTemplateEllipsis, systemImage: "curlybraces") {
                        viewModel.showTemplateEditor = true
                    }
                }
            }
        }
    }

    // MARK: - Card 02 · Nodes / Subscription

    private var nodesCard: some View {
        let isDark = colorScheme == .dark

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.sectionNodes)
            ConcentricCard {
                HStack(spacing: 8) {
                    TextField(l10n.nodeInputPlaceholder, text: $viewModel.nodeInputText)
                        .autocorrectionDisabled(true)
                        .himalayaInputChrome()
                        .onSubmit {
                            viewModel.importNodesOrSubscription()
                        }

                    HimalayaPrimaryButton(
                        l10n.importAction,
                        systemImage: "arrow.down.doc",
                        size: .standard,
                        isLoading: viewModel.operationPhase == .importingNodes,
                        isConfirmed: viewModel.activeConfirmation == .importNodes,
                        isDisabled: viewModel.nodeInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        viewModel.importNodesOrSubscription()
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)

                HimalayaRowDivider()
                    .padding(.vertical, 4)

                if viewModel.singBoxProfile.parsedNodes.isEmpty {
                    HStack {
                        Text(l10n.noNodesYet)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer()
                    }
                    .padding(.horizontal, 6)
                    .frame(minHeight: 38)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(viewModel.singBoxProfile.parsedNodes.enumerated()), id: \.element.id) { idx, node in
                            if idx > 0 {
                                HimalayaRowDivider()
                            }
                            HStack(spacing: 10) {
                                Text(verbatim: node.tag)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                                Spacer(minLength: 8)
                                Text(verbatim: "\(node.protocolType.uppercased()) · \(node.transport.rawValue.uppercased()) · :\(node.serverPort)")
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .frame(minHeight: 36)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Card 03 · Startup Config

    private var runtimeConfigCard: some View {
        let isDark = colorScheme == .dark
        let autoStartBinding = Binding<Bool>(
            get: { viewModel.singBoxProfile.autoStartOnLogin },
            set: { viewModel.setSingBoxAutoStart($0) }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "03", title: l10n.sectionRuntimeConfig)
            ConcentricCard {
                LabeledRow("config.json") {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(
                                viewModel.singBoxStatus.hasValidConfig
                                    ? HimalayaColor.statusGreen(isDark)
                                    : HimalayaColor.textTertiary(isDark)
                            )
                            .frame(width: 7, height: 7)

                        HimalayaSecondaryButton(l10n.viewEllipsis, systemImage: "doc.text") {
                            viewModel.showConfigPreview = true
                        }

                        HimalayaSecondaryButton(
                            l10n.compileAndVerify,
                            systemImage: "checkmark.seal",
                            isLoading: viewModel.operationPhase == .compilingConfig,
                            isConfirmed: viewModel.activeConfirmation == .compileConfig,
                            isDisabled: viewModel.singBoxProfile.parsedNodes.isEmpty
                        ) {
                            viewModel.compileAndVerifyConfig(autoRestartIfRunning: true)
                        }
                    }
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.autoStartOnLogin, isOn: autoStartBinding)
            }
        }
    }
}

public struct SingBoxNotInstalledCardView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        ConcentricCard {
            VStack(alignment: .center, spacing: 16) {
                ProxyModuleMark(size: 32, isSelected: true)

                Text(verbatim: "sing-box")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                let installBtn = HimalayaPrimaryButton(
                    l10n.installSingBox,
                    systemImage: "arrow.down.circle",
                    size: .standard,
                    isLoading: viewModel.operationPhase == .installingSingBox,
                    isDisabled: viewModel.operationPhase != .idle && viewModel.operationPhase != .installingSingBox
                ) {
                    viewModel.installSingBoxFromGitHub()
                }

                let localBtn: HimalayaSecondaryButton? = viewModel.singBoxStatus.localImportCandidatePath == nil ? nil : HimalayaSecondaryButton(
                    l10n.importLocalSingBox,
                    systemImage: "square.and.arrow.down",
                    isLoading: viewModel.operationPhase == .importingLocalSingBox,
                    isDisabled: viewModel.operationPhase != .idle && viewModel.operationPhase != .importingLocalSingBox
                ) {
                    viewModel.importLocalSingBoxBinary()
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        installBtn
                        if let localBtn { localBtn }
                    }
                    VStack(spacing: 8) {
                        installBtn
                        if let localBtn { localBtn }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }
}
