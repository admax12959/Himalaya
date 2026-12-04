import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubModuleView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    public init(viewModel: ProxyHubViewModel, l10n: L10n = L10n(.system)) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let capsule = viewModel.latencyCapsulePresentation(l10n: l10n)
        let isTestDisabled = (viewModel.routingMode == .direct)
            || (!viewModel.isExternalEndpointValid && !viewModel.isProbing)

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.proxy.rawValue,
            title: l10n.moduleProxy
        ) {
            WorkspaceModuleIconView(moduleID: .proxy, size: 20)
        } content: {
            ProxyTelemetryCardView(viewModel: viewModel, l10n: l10n)
            ProxyHubExternalCard(viewModel: viewModel, l10n: l10n)
        }
        .headerBadge {
            HimalayaBadge(
                capsule.text,
                tone: Self.badgeTone(for: capsule.tone),
                leading: .dot(capsule.tone),
                isLoading: viewModel.isProbing,
                monospaced: true
            )
        }
        .headerSecondary {
            HimalayaSecondaryButton(
                l10n.proxyTestShort,
                systemImage: "bolt.horizontal.fill",
                isLoading: viewModel.isProbing,
                isConfirmed: viewModel.isStatusProbeConfirmed && !viewModel.isProbing,
                isDisabled: isTestDisabled
            ) {
                viewModel.probeToggle(l10n: l10n)
            }
            .help(l10n.testConnection)
        }
    }

    private static func badgeTone(for dotTone: StatusDotTone) -> HimalayaBadgeTone {
        switch dotTone {
        case .green: return .green
        case .amber: return .amber
        case .red: return .red
        case .neutral: return .neutral
        }
    }
}
