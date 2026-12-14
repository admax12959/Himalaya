import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Narrowly scoped `@Observable` shell navigation state shared between the main window and `Commands`.
/// Maintains module visit history (`⌘[` / `⌘]`) and search focus signals (`⌘F`) without causing
/// Scene-level rebuilds on tab or sidebar transitions.
@MainActor
@Observable
final class WorkspaceNavigationState {
    var selectedModule: WorkspaceModuleID = .proxy {
        didSet {
            guard selectedModule != oldValue, !isReplayingHistory else { return }
            backStack.append(oldValue)
            if backStack.count > Self.maxHistoryDepth {
                backStack.removeFirst(backStack.count - Self.maxHistoryDepth)
            }
            forwardStack.removeAll(keepingCapacity: true)
        }
    }
    var sidebarMachine: SidebarMachine = SidebarMachine()
    private(set) var backStack: [WorkspaceModuleID] = []
    private(set) var forwardStack: [WorkspaceModuleID] = []
    private(set) var searchFocusToken: UInt64 = 0

    @ObservationIgnored private var isReplayingHistory = false
    /// Invoked whenever a module is explicitly selected (including re-selection) to return it to its home route.
    @ObservationIgnored var onModuleHomeRequested: (@MainActor @Sendable (WorkspaceModuleID) -> Void)?
    private static let maxHistoryDepth = 32

    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func select(_ module: WorkspaceModuleID) {
        selectModule(module)
    }

    func selectModule(_ module: WorkspaceModuleID) {
        onModuleHomeRequested?(module)
        guard selectedModule != module else { return }
        selectedModule = module
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        isReplayingHistory = true
        forwardStack.append(selectedModule)
        selectedModule = previous
        isReplayingHistory = false
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        isReplayingHistory = true
        backStack.append(selectedModule)
        selectedModule = next
        isReplayingHistory = false
    }

    func requestFocusSearch() {
        searchFocusToken &+= 1
    }

    func toggleSidebar() {
        _ = sidebarMachine.transition(event: .toggleCommand)
    }
}

/// Bridges app-level preferences and feature ViewModels into the 100% module-agnostic `AppShellView`.
struct MainWorkspaceRootView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var proxySentinelViewModel: ProxySentinelViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    @Bindable var usageViewModel: UsageViewModel
    @Bindable var logsViewModel: LogsViewModel
    @Bindable var computeViewModel: ComputeViewModel
    @Bindable var appUpdateViewModel: AppUpdateViewModel
    var mcpServerController: MCPServerController? = nil
    @Bindable var navigationState: WorkspaceNavigationState

    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isFullScreen = false

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let theme = HimalayaTheme(
            palette: preferencesController.palette,
            colorScheme: effectiveScheme,
            increasedContrast: colorSchemeContrast == .increased
        )
        let l10n = preferencesController.l10n
        let moduleBadges: [WorkspaceModuleID: StatusDotTone] = {
            var badges: [WorkspaceModuleID: StatusDotTone] = [:]
            if let proxyBadge = proxySentinelViewModel.sidebarBadgeTone {
                badges[.proxy] = proxyBadge
            }
            if let agBadge = antigravityViewModel.sidebarBadgeTone {
                badges[.antigravity] = agBadge
            }
            if let usageBadge = usageViewModel.sidebarBadgeTone {
                badges[.usage] = usageBadge
            }
            if let computeBadge = computeViewModel.sidebarBadgeTone {
                badges[.compute] = computeBadge
            }
            if let updateBadge = appUpdateViewModel.sidebarBadgeTone {
                badges[.settings] = updateBadge
            }
            return badges
        }()
        let moduleBadgeCounts: [WorkspaceModuleID: Int] = {
            var counts: [WorkspaceModuleID: Int] = [:]
            let activeComputeCount = computeViewModel.sidebarActiveSlotCount
            if activeComputeCount >= 2 {
                counts[.compute] = activeComputeCount
            }
            return counts
        }()

        AppShellView(
            selectedModule: $navigationState.selectedModule,
            sidebarMachine: $navigationState.sidebarMachine,
            autoCollapseSidebar: preferencesController.autoCollapseSidebar,
            isFullScreen: isFullScreen,
            l10n: l10n,
            moduleBadges: moduleBadges,
            moduleBadgeCounts: moduleBadgeCounts,
            onModuleTapped: { [computeViewModel, antigravityViewModel] moduleID in
                Self.returnToModuleHomeIfNeeded(moduleID, computeViewModel: computeViewModel, antigravityViewModel: antigravityViewModel)
            }
        ) { moduleID in
            switch moduleID {
            case .proxy:
                ProxyHubModuleView(
                    viewModel: proxyHubViewModel,
                    sentinel: proxySentinelViewModel,
                    l10n: l10n
                )
            case .antigravity:
                AntigravityModuleView(
                    viewModel: antigravityViewModel,
                    proxyHub: proxyHubViewModel,
                    l10n: l10n
                ) {
                    navigationState.select(.proxy)
                }
            case .usage:
                UsageModuleView(
                    viewModel: usageViewModel,
                    l10n: l10n
                )
            case .logs:
                LogsModuleView(
                    viewModel: logsViewModel,
                    l10n: l10n,
                    searchFocusToken: navigationState.searchFocusToken
                )
            case .compute:
                ComputeModuleView(
                    viewModel: computeViewModel,
                    l10n: l10n,
                    onOpenLogs: {
                        logsViewModel.selectedCategory = .compute
                        logsViewModel.searchQuery = ""
                        navigationState.select(.logs)
                    },
                    onOpenProxySettings: {
                        navigationState.select(.proxy)
                    }
                )
            case .settings:
                SettingsModuleView(
                    preferencesController: preferencesController,
                    appUpdateViewModel: appUpdateViewModel,
                    mcpServerController: mcpServerController,
                    l10n: l10n
                )
            }
        }
        .onAppear {
            navigationState.onModuleHomeRequested = { [computeViewModel, antigravityViewModel] moduleID in
                Self.returnToModuleHomeIfNeeded(moduleID, computeViewModel: computeViewModel, antigravityViewModel: antigravityViewModel)
            }
            HimalayaToastCenter.shared.updateTheme(theme)
            HimalayaToastCenter.shared.updateDismissHelpText(l10n.dismiss)
        }
        .onChange(of: theme) { _, updatedTheme in
            HimalayaToastCenter.shared.updateTheme(updatedTheme)
        }
        .onChange(of: l10n.dismiss) { _, updatedDismissText in
            HimalayaToastCenter.shared.updateDismissHelpText(updatedDismissText)
        }
        .onChange(of: navigationState.selectedModule) { _, newModule in
            switch newModule {
            case .usage:
                usageViewModel.activateIfNeeded()
            case .proxy, .antigravity, .logs, .compute, .settings:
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
        .sheet(isPresented: $appUpdateViewModel.isLaunchPromptPresented) {
            AppUpdateLaunchPromptSheet(
                viewModel: appUpdateViewModel,
                l10n: l10n
            )
            .preferredColorScheme(preferencesController.preferredColorScheme)
            .environment(\.himalayaTheme, theme)
        }
    }

    /// Returns Compute / Antigravity to their home page when the module is tapped or selected via shortcut.
    private static func returnToModuleHomeIfNeeded(
        _ moduleID: WorkspaceModuleID,
        computeViewModel: ComputeViewModel,
        antigravityViewModel: AntigravityViewModel
    ) {
        switch moduleID {
        case .compute where computeViewModel.activeRoute != .stage:
            computeViewModel.returnToStageFromConfigCenter()
        case .antigravity where antigravityViewModel.activeRoute != .cockpit:
            antigravityViewModel.activeRoute = .cockpit
        default:
            break
        }
    }
}
