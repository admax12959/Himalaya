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
        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.proxy.rawValue,
            title: l10n.moduleProxy
        ) {
            WorkspaceModuleIconView(moduleID: .proxy, size: 20)
        } content: {
            ProxyTelemetryCardView(viewModel: viewModel, l10n: l10n)
            ProxyHubExternalCard(viewModel: viewModel, l10n: l10n)
        }
    }
}
