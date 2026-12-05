import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Progressive-disclosure proxy configuration sheet backed by `HimalayaSheetChrome`.
/// Auto-scans local proxies, TUN adapters, and transparent gateways on open.
internal struct ProxyConfigSheet: View {
    @Bindable var proxyHub: ProxyHubViewModel
    let preferencesController: AppPreferencesController
    let l10n: L10n
    let onClose: @MainActor (Bool) -> Void

    @State private var validationPulse = 0

    var body: some View {
        HimalayaSheetChrome(
            title: l10n.sentinelConfigSheetTitle,
            systemImage: "slider.horizontal.3",
            iconTone: .accent,
            size: .editor,
            cancelTitle: l10n.close,
            closeHelpText: l10n.close,
            onClose: { onClose(false) },
            primaryFooter: {
                HimalayaPrimaryButton(
                    l10n.sentinelSaveAndProbe,
                    systemImage: "bolt.horizontal.fill"
                ) {
                    if proxyHub.routingMode == .externalProxy {
                        guard proxyHub.commitSmartEndpoint(proxyHub.smartEndpointText) else {
                            validationPulse &+= 1
                            HimalayaHaptics.tap()
                            return
                        }
                    } else {
                        proxyHub.confirmCurrentConfig()
                    }
                    onClose(true)
                }
            }
        ) {
            ProxyHubExternalCard(
                viewModel: proxyHub,
                l10n: l10n,
                validationPulse: validationPulse
            )
        }
        .task {
            proxyHub.refreshDiscoveredChannels()
        }
    }
}
