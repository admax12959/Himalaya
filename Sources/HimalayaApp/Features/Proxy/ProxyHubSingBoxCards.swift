import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubSingBoxCards: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if !viewModel.singBoxStatus.isInstalled {
                SingBoxNotInstalledCardView(viewModel: viewModel, l10n: l10n)
            } else {
                SingBoxTemplateCardView(viewModel: viewModel, l10n: l10n)
                SingBoxNodesCardView(viewModel: viewModel, l10n: l10n)
                SingBoxRuntimeConfigCardView(viewModel: viewModel, l10n: l10n)
            }

            ReservedErrorSlot(message: viewModel.singBoxErrorMessage)
        }
    }
}

// MARK: - Card 01 · Template

private struct SingBoxTemplateCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionTemplate)
            ConcentricCard {
                LabeledRow(l10n.routingPolicy) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.failClosed2081, title: l10n.routingFailClosed),
                            HimalayaSegmentedOption(.smartRouting2081, title: l10n.routingSmart)
                        ],
                        selection: $viewModel.routingMode
                    )
                }

                HimalayaRowDivider()

                LabeledRow("JSON") {
                    HimalayaSecondaryButton(l10n.editTemplateEllipsis, systemImage: "curlybraces") {
                        viewModel.activeSheet = .templateEditor
                    }
                }
            }
        }
    }
}

// MARK: - Card 02 · Nodes / Subscription

private struct SingBoxNodeRowItem: Identifiable, Sendable, Equatable {
    let id: String
    let tag: String
    let detailText: String
    let showTopDivider: Bool

    nonisolated static func makeItems(from nodes: [SingBoxParsedNode]) -> [SingBoxNodeRowItem] {
        var result: [SingBoxNodeRowItem] = []
        result.reserveCapacity(nodes.count)
        for (idx, node) in nodes.enumerated() {
            result.append(
                SingBoxNodeRowItem(
                    id: "\(idx)-\(node.tag)-\(node.server):\(node.serverPort)",
                    tag: node.tag,
                    detailText: "\(node.protocolType.uppercased()) · \(node.transport.rawValue.uppercased()) · :\(node.serverPort)",
                    showTopDivider: idx > 0
                )
            )
        }
        return result
    }
}

private struct SingBoxNodesCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let rowItems = SingBoxNodeRowItem.makeItems(from: viewModel.singBoxProfile.parsedNodes)

        VStack(alignment: .leading, spacing: 0) {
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
                        isLoading: viewModel.activeJob == .importingNodes,
                        isConfirmed: viewModel.isImportNodesConfirmed,
                        isDisabled: viewModel.nodeInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        viewModel.importNodesOrSubscription()
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)

                HimalayaRowDivider()
                    .padding(.vertical, 4)

                if rowItems.isEmpty {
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
                        ForEach(rowItems) { @Sendable item in
                            SingBoxNodeRowView(item: item, isDark: isDark)
                        }
                    }
                }
            }
        }
    }
}

private struct SingBoxNodeRowView: View {
    let item: SingBoxNodeRowItem
    let isDark: Bool

    nonisolated init(item: SingBoxNodeRowItem, isDark: Bool) {
        self.item = item
        self.isDark = isDark
    }

    var body: some View {
        VStack(spacing: 0) {
            if item.showTopDivider {
                HimalayaRowDivider()
            }

            HStack(spacing: 10) {
                Text(verbatim: item.tag)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                Spacer(minLength: 8)
                Text(verbatim: item.detailText)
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

// MARK: - Card 03 · Startup Config

private struct SingBoxRuntimeConfigCardView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        VStack(alignment: .leading, spacing: 0) {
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
                            viewModel.activeSheet = .configPreview
                        }

                        HimalayaSecondaryButton(
                            l10n.compileAndVerify,
                            systemImage: "checkmark.seal",
                            isLoading: viewModel.activeJob == .compilingConfig,
                            isConfirmed: viewModel.isCompileConfigConfirmed,
                            isDisabled: viewModel.singBoxProfile.parsedNodes.isEmpty
                        ) {
                            viewModel.compileAndVerifyConfig(autoRestartIfRunning: true)
                        }
                    }
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.autoStartOnLogin, isOn: $viewModel.autoStartOnLogin)
            }
        }
    }
}

// MARK: - Empty / Not Installed Card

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
        let activeJob = viewModel.activeJob

        ConcentricCard {
            VStack(alignment: .center, spacing: 16) {
                ProxyModuleMark(size: 32, isSelected: true)

                Text(verbatim: "sing-box")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                HStack(spacing: 10) {
                    HimalayaPrimaryButton(
                        l10n.installSingBox,
                        systemImage: "arrow.down.circle",
                        size: .standard,
                        isLoading: activeJob == .installingSingBox,
                        isDisabled: activeJob != nil && activeJob != .installingSingBox
                    ) {
                        viewModel.installSingBoxFromGitHub()
                    }

                    if viewModel.singBoxStatus.localImportCandidatePath != nil {
                        HimalayaSecondaryButton(
                            l10n.importLocalSingBox,
                            systemImage: "square.and.arrow.down",
                            isLoading: activeJob == .importingLocalSingBox,
                            isDisabled: activeJob != nil && activeJob != .importingLocalSingBox
                        ) {
                            viewModel.importLocalSingBoxBinary()
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }
}
