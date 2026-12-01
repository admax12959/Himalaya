import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubModuleView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ProxyHubHeaderView(viewModel: viewModel, l10n: l10n)

                if viewModel.sourceMode == .managedSingBox {
                    ProxyHubSingBoxCards(viewModel: viewModel, l10n: l10n)
                } else {
                    ProxyHubExternalCard(viewModel: viewModel, l10n: l10n)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $viewModel.activeSheet) { sheet in
            switch sheet {
            case .templateEditor:
                TemplateEditorSheet(viewModel: viewModel, l10n: l10n)
            case .configPreview:
                ConfigPreviewSheet(viewModel: viewModel, l10n: l10n)
            }
        }
    }
}

private struct ProxyHubHeaderView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        HStack(spacing: 12) {
            HStack(spacing: 12) {
                Text(l10n.moduleProxy)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)

                StatusPill(
                    tone: viewModel.statusPillTone,
                    text: viewModel.statusPillText(l10n: l10n),
                    isLoading: viewModel.isManualProbing,
                    isConfirmed: viewModel.isStatusProbeConfirmed
                ) {
                    viewModel.testProxy(l10n: l10n)
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                HimalayaSegmentedControl(
                    options: [
                        HimalayaSegmentedOption(.managedSingBox, title: l10n.modeManagedSingBox),
                        HimalayaSegmentedOption(.external, title: l10n.modeExternalProxy)
                    ],
                    selection: $viewModel.sourceMode
                )

                if viewModel.sourceMode == .managedSingBox && viewModel.singBoxStatus.isInstalled {
                    SingBoxPowerButton(viewModel: viewModel, l10n: l10n)
                }
            }
        }
    }
}

private struct SingBoxPowerButton: View {
    let viewModel: ProxyHubViewModel
    let l10n: L10n

    var body: some View {
        let isToggling = viewModel.activeJob == .togglingSingBox
        let isBusyElsewhere = viewModel.activeJob != nil && !isToggling

        if viewModel.singBoxStatus.isRunning {
            HimalayaSecondaryButton(
                l10n.stop,
                systemImage: "stop.fill",
                isLoading: isToggling,
                isDisabled: isBusyElsewhere
            ) {
                viewModel.toggleSingBoxRunning()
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
    }
}
