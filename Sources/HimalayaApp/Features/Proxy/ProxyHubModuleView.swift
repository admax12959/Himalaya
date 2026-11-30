import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubModuleView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerBar

                if viewModel.config.sourceMode == .managedSingBox {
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
        .sheet(isPresented: $viewModel.showTemplateEditor) {
            TemplateEditorSheet(viewModel: viewModel, l10n: l10n)
        }
        .sheet(isPresented: $viewModel.showConfigPreview) {
            ConfigPreviewSheet(viewModel: viewModel, l10n: l10n)
        }
    }

    private var headerBar: some View {
        let isDark = colorScheme == .dark
        let modeBinding = Binding<ProxySourceMode>(
            get: { viewModel.config.sourceMode },
            set: { viewModel.switchSourceMode(to: $0) }
        )

        let titleAndPill = HStack(spacing: 12) {
            Text(l10n.moduleProxy)
                .font(.system(size: 22, weight: .bold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: true, vertical: false)

            StatusPill(
                tone: viewModel.statusPillTone,
                text: viewModel.statusPillText(l10n: l10n),
                isLoading: viewModel.isManualProbing,
                isConfirmed: viewModel.activeConfirmation == .statusProbe
            ) {
                viewModel.testProxy()
            }
        }

        let controls = HStack(spacing: 8) {
            HimalayaSegmentedControl(
                options: [
                    HimalayaSegmentedOption(.managedSingBox, title: l10n.modeManagedSingBox),
                    HimalayaSegmentedOption(.external, title: l10n.modeExternalProxy)
                ],
                selection: modeBinding
            )

            if viewModel.config.sourceMode == .managedSingBox && viewModel.singBoxStatus.isInstalled {
                if viewModel.singBoxStatus.isRunning {
                    HimalayaSecondaryButton(
                        l10n.stop,
                        systemImage: "stop.fill",
                        isLoading: viewModel.operationPhase == .togglingSingBox
                    ) {
                        viewModel.toggleSingBoxRunning()
                    }
                } else {
                    HimalayaPrimaryButton(
                        l10n.start,
                        systemImage: "play.fill",
                        size: .standard,
                        isLoading: viewModel.operationPhase == .togglingSingBox,
                        isDisabled: !viewModel.singBoxStatus.hasValidConfig && viewModel.singBoxProfile.parsedNodes.isEmpty
                    ) {
                        viewModel.toggleSingBoxRunning()
                    }
                }
            }
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                titleAndPill
                Spacer(minLength: 8)
                controls
            }
            VStack(alignment: .leading, spacing: 10) {
                titleAndPill
                controls
            }
        }
    }
}
