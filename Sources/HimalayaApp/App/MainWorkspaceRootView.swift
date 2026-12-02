import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Narrowly scoped `@Observable` shell navigation state shared between the main window and `Commands`.
/// Keeping navigation out of `HimalayaDesktopApp.body` avoids Scene-level rebuilds on tab/sidebar switches.
@MainActor
@Observable
final class WorkspaceNavigationState {
    var selectedModule: WorkspaceModuleID = .proxy
    var sidebarMachine: SidebarMachine = SidebarMachine()

    func selectModule(_ module: WorkspaceModuleID) {
        guard selectedModule != module else { return }
        selectedModule = module
    }

    func toggleSidebar() {
        _ = sidebarMachine.transition(event: .toggleCommand)
    }
}

/// Bridges app-level preferences and feature ViewModels into the 100% module-agnostic `AppShellView`.
struct MainWorkspaceRootView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    @Bindable var usageViewModel: UsageViewModel
    @Bindable var logsViewModel: LogsViewModel
    @Bindable var appUpdateViewModel: AppUpdateViewModel
    @Bindable var navigationState: WorkspaceNavigationState

    @Environment(\.colorScheme) private var systemScheme
    @State private var isFullScreen = false

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let theme = HimalayaTheme(
            palette: preferencesController.palette,
            colorScheme: effectiveScheme
        )
        let l10n = preferencesController.l10n
        let moduleBadges: [WorkspaceModuleID: StatusDotTone] = {
            var badges: [WorkspaceModuleID: StatusDotTone] = [:]
            if let proxyBadge = proxyHubViewModel.sidebarBadgeTone {
                badges[.proxy] = proxyBadge
            }
            if let usageBadge = usageViewModel.sidebarBadgeTone {
                badges[.usage] = usageBadge
            }
            if let updateBadge = appUpdateViewModel.sidebarBadgeTone {
                badges[.settings] = updateBadge
            }
            return badges
        }()

        AppShellView(
            selectedModule: $navigationState.selectedModule,
            sidebarMachine: $navigationState.sidebarMachine,
            autoCollapseSidebar: preferencesController.autoCollapseSidebar,
            isFullScreen: isFullScreen,
            l10n: l10n,
            moduleBadges: moduleBadges
        ) { moduleID in
            switch moduleID {
            case .proxy:
                ProxyHubModuleView(viewModel: proxyHubViewModel, l10n: l10n)
            case .antigravity:
                AntigravityModuleView(
                    viewModel: antigravityViewModel,
                    l10n: l10n
                ) {
                    navigationState.selectModule(.logs)
                }
            case .usage:
                UsageModuleView(viewModel: usageViewModel, l10n: l10n)
            case .logs:
                LogsModuleView(viewModel: logsViewModel, l10n: l10n)
            case .settings:
                SettingsModuleView(
                    preferencesController: preferencesController,
                    appUpdateViewModel: appUpdateViewModel,
                    l10n: l10n
                )
            }
        }
        .onChange(of: navigationState.selectedModule) { _, newModule in
            switch newModule {
            case .proxy:
                Task { @MainActor in
                    await proxyHubViewModel.refreshSingBoxStatus()
                }
            case .antigravity:
                antigravityViewModel.refreshDiskState()
            case .usage:
                usageViewModel.activateIfNeeded()
            case .logs, .settings:
                break
            }
        }
        .background(
            WindowChromeConfigurator(
                isFullScreen: $isFullScreen,
                appearance: preferencesController.appearance,
                isDark: effectiveScheme == .dark
            )
        )
        .preferredColorScheme(preferencesController.preferredColorScheme)
        .environment(\.himalayaTheme, theme)
    }
}
