import AppKit
import CoreFoundation
import Foundation
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import os
import SwiftUI

// MARK: - AppDelegate (Explicit AppPresentationPolicyMachine + Native StatusBarController)

@MainActor
final class HimalayaAppDelegate: NSObject, NSApplicationDelegate {
    private enum AppTerminationPowerState {
        case normal
        case poweringOff
    }

    private enum TerminationShutdownPhase {
        case idle
        case inProgress
        case completed
    }

    /// Concurrency-safe once-reply gate coordinating the normal async teardown task and the
    /// off-main-queue `DispatchSourceTimer` watchdog so `reply(toApplicationShouldTerminate: true)`
    /// is invoked strictly once.
    private final class TerminationReplyGate: @unchecked Sendable {
        private struct State {
            var didReply: Bool = false
            var timer: (any DispatchSourceTimer)?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attachTimer(_ timer: any DispatchSourceTimer) {
            let shouldCancelImmediately: Bool = state.withLock { st in
                if st.didReply {
                    return true
                }
                st.timer = timer
                return false
            }
            if shouldCancelImmediately {
                timer.cancel()
            }
        }

        func claimReply() -> Bool {
            let outcome: (claimed: Bool, timer: (any DispatchSourceTimer)?) = state.withLock { st in
                guard !st.didReply else { return (false, nil) }
                st.didReply = true
                let existing = st.timer
                st.timer = nil
                return (true, existing)
            }
            outcome.timer?.cancel()
            return outcome.claimed
        }
    }

    /// Transports a weak `@MainActor` `HimalayaAppDelegate` reference across `CFRunLoopPerformBlock`
    /// so it is dereferenced exclusively inside `MainActor.assumeIsolated` on `CFRunLoopGetMain()`.
    private final class WeakAppDelegateBox: @unchecked Sendable {
        weak var delegate: HimalayaAppDelegate?
        init(_ delegate: HimalayaAppDelegate) {
            self.delegate = delegate
        }
    }

    private nonisolated static func makeOffMainWatchdogTimer(
        budgetMs: Int,
        onTimeout: @escaping @Sendable () -> Void
    ) -> any DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue.global(qos: .userInitiated)
        )
        timer.schedule(deadline: .now() + .milliseconds(budgetMs), leeway: .milliseconds(50))
        timer.setEventHandler {
            onTimeout()
        }
        return timer
    }

    internal var terminationShutdownBudgetMs: Int = 2_500
    internal var terminationReplyHandler: (@MainActor (NSApplication?, Bool) -> Void)?

    internal func setComputeViewModelForTesting(_ computeVM: ComputeViewModel?) {
        self.computeViewModel = computeVM
    }

    private var policyMachine = AppPresentationPolicyMachine(initialState: .dockAndMenuBar)
    private var statusBarController: StatusBarController?
    private weak var proxySentinelViewModel: ProxySentinelViewModel?
    private weak var antigravityViewModel: AntigravityViewModel?
    private weak var computeViewModel: ComputeViewModel?
    private weak var appUpdateViewModel: AppUpdateViewModel?
    private weak var mcpServerController: MCPServerController?
    private var onReopenMainWindow: (() -> Void)?
    private var isConfigured = false
    private var terminationPowerState: AppTerminationPowerState = .normal
    private var terminationShutdownPhase: TerminationShutdownPhase = .idle
    private var activeTerminationReplyGate: TerminationReplyGate?
    private weak var pendingTerminationApplication: NSApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        AppLogCenter.shared.info(
            category: .app,
            source: "HimalayaApp",
            "Application launched (version=\(shortVersion), build=\(buildNumber), logLevel=\(AppLogCenter.shared.minimumLevel.displayName))"
        )

        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleWindowDidBecomeMain(_:)),
            name: NSWindow.didBecomeMainNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleApplicationDidBecomeActive(_:)),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSystemWillPowerOff(_:)),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let computeVM = computeViewModel else {
            AppLogCenter.shared.info(
                category: .app,
                source: "HimalayaApp",
                "applicationShouldTerminate: returning .terminateNow (computeViewModel not configured)"
            )
            return .terminateNow
        }
        // Phase 0 Red Line: flip termination guard synchronously on the very first line before any await or branch,
        // so in-flight bootstrap/allocation cancellation can NEVER emit destructive unassign or close remote tunnels.
        computeVM.markAppTerminating()
        switch terminationShutdownPhase {
        case .completed:
            return .terminateNow
        case .inProgress:
            return .terminateLater
        case .idle:
            if !computeVM.requiresAsyncShutdownOnAppTerminate {
                computeVM.cancelLocalTasksForImmediateTermination()
                terminationShutdownPhase = .completed
                AppLogCenter.shared.info(
                    category: .app,
                    source: "HimalayaApp",
                    "applicationShouldTerminate: returning .terminateNow fast path (no active compute tunnels, exposure, OAuth, agent cleanup, or pending persistence)"
                )
                return .terminateNow
            }

            terminationShutdownPhase = .inProgress
            pendingTerminationApplication = sender
            let budgetMs = terminationShutdownBudgetMs
            let startTime = ContinuousClock.now
            let replyGate = TerminationReplyGate()
            activeTerminationReplyGate = replyGate
            let delegateBox = WeakAppDelegateBox(self)

            AppLogCenter.shared.info(
                category: .app,
                source: "HimalayaApp",
                "applicationShouldTerminate: returning .terminateLater for async compute teardown (budget=\(budgetMs)ms)"
            )

            let deliverReplyOnce: @Sendable (Bool) -> Void = { timedOut in
                guard replyGate.claimReply() else { return }
                let elapsed = startTime.duration(to: ContinuousClock.now)
                let elapsedMs = Int(
                    elapsed.components.seconds * 1_000
                        + elapsed.components.attoseconds / 1_000_000_000_000_000
                )
                let mainRunLoop = CFRunLoopGetMain()
                CFRunLoopPerformBlock(mainRunLoop, CFRunLoopMode.commonModes.rawValue) {
                    MainActor.assumeIsolated {
                        let targetApp: NSApplication?
                        if let delegate = delegateBox.delegate {
                            delegate.terminationShutdownPhase = .completed
                            delegate.activeTerminationReplyGate = nil
                            targetApp = delegate.pendingTerminationApplication ?? NSApp
                            delegate.pendingTerminationApplication = nil
                        } else {
                            targetApp = NSApp
                        }
                        if timedOut {
                            AppLogCenter.shared.warning(
                                category: .app,
                                source: "HimalayaApp",
                                "Compute local shutdown exceeded \(budgetMs)ms termination budget (elapsed=\(elapsedMs)ms); delivering reply(toApplicationShouldTerminate: true) via off-main watchdog"
                            )
                        } else {
                            AppLogCenter.shared.info(
                                category: .app,
                                source: "HimalayaApp",
                                "Compute local shutdown finished in \(elapsedMs)ms; delivering reply(toApplicationShouldTerminate: true)"
                            )
                        }
                        if let customReply = delegateBox.delegate?.terminationReplyHandler {
                            customReply(targetApp, true)
                        } else {
                            targetApp?.reply(toApplicationShouldTerminate: true)
                        }
                    }
                }
                CFRunLoopWakeUp(mainRunLoop)
            }

            let watchdogTimer = Self.makeOffMainWatchdogTimer(budgetMs: budgetMs) {
                deliverReplyOnce(true)
            }
            replyGate.attachTimer(watchdogTimer)
            watchdogTimer.resume()

            Task { @MainActor in
                await computeVM.shutdownLocalSubprocessesOnAppTerminate()
                deliverReplyOnce(false)
            }

            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        let isPoweringOff = (terminationPowerState == .poweringOff)
        // Only cancels pending Himalaya diagnostics/installer/sentinel tasks and local compute tunnels;
        // NEVER terminates user's original Antigravity.app or remote billing Colab VMs.
        proxySentinelViewModel?.shutdown()
        antigravityViewModel?.handleApplicationWillTerminate()
        if terminationShutdownPhase == .idle {
            terminationShutdownPhase = .completed
            computeViewModel?.markAppTerminating()
            computeViewModel?.handleApplicationWillTerminate()
        }
        appUpdateViewModel?.handleApplicationWillTerminate(isSystemPoweringOff: isPoweringOff)
        mcpServerController?.shutdown()
        AppLogCenter.shared.info(
            category: .app,
            source: "HimalayaApp",
            "Application terminating (powerOff=\(isPoweringOff))"
        )
        AppLogCenter.shared.flushPersistenceSynchronously(timeoutMs: 250)
    }

    @objc private func handleSystemWillPowerOff(_ notification: Notification) {
        terminationPowerState = .poweringOff
    }

    @objc private func handleApplicationDidBecomeActive(_ notification: Notification) {
        if terminationPowerState == .poweringOff {
            terminationPowerState = .normal
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            requestReopenMainWindow()
        }
        return true
    }

    func configure(
        preferencesController: AppPreferencesController,
        proxyHubViewModel: ProxyHubViewModel,
        proxySentinelViewModel: ProxySentinelViewModel,
        antigravityViewModel: AntigravityViewModel,
        usageViewModel: UsageViewModel,
        logsViewModel: LogsViewModel,
        computeViewModel: ComputeViewModel,
        appUpdateViewModel: AppUpdateViewModel,
        mcpServerController: MCPServerController,
        onReopenMainWindow: @escaping () -> Void,
        onSelectModule: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        self.onReopenMainWindow = onReopenMainWindow
        self.proxySentinelViewModel = proxySentinelViewModel
        self.antigravityViewModel = antigravityViewModel
        self.computeViewModel = computeViewModel
        self.appUpdateViewModel = appUpdateViewModel
        self.mcpServerController = mcpServerController
        guard !isConfigured else { return }
        isConfigured = true

        policyMachine = AppPresentationPolicyMachine(
            menuBarEnabled: preferencesController.menuBarEnabled,
            mainWindowVisible: hasVisibleMainWindow()
        )
        let controller = StatusBarController(
            preferencesController: preferencesController,
            proxyHubViewModel: proxyHubViewModel,
            proxySentinelViewModel: proxySentinelViewModel,
            antigravityViewModel: antigravityViewModel,
            usageViewModel: usageViewModel,
            logsViewModel: logsViewModel,
            computeViewModel: computeViewModel,
            onOpenMainWindow: { [weak self] in
                self?.requestReopenMainWindow()
            },
            onSelectModule: { [weak self] moduleID in
                self?.requestReopenMainWindow()
                onSelectModule(moduleID)
            }
        )
        statusBarController = controller
        proxySentinelViewModel.onAlertSnapshotChanged = { [weak controller] snapshot in
            controller?.updateAlertAppearance(snapshot)
        }
        preferencesController.onMenuBarEnabledChanged = { [weak self] enabled in
            self?.handleMenuBarPreferenceChanged(enabled)
        }
        preferencesController.onStatusBarPresentationChanged = { [weak controller] in
            controller?.handlePreferencesPresentationChanged()
        }

        syncPresentationImmediately()
    }

    func handleMainWindowShown() {
        guard isConfigured else { return }
        let effects = policyMachine.transition(event: .mainWindowVisibilityChanged(isVisible: true))
        applyPresentation(effects: effects)
    }

    func handleMenuBarPreferenceChanged(_ enabled: Bool) {
        guard isConfigured else { return }
        AppLogCenter.shared.info(
            category: .app,
            source: "HimalayaApp",
            "Menu bar icon toggled: enabled=\(enabled)"
        )
        let effects = policyMachine.transition(event: .menuBarPreferenceChanged(enabled: enabled))
        applyPresentation(effects: effects)
    }

    func requestReopenMainWindow() {
        let effects = policyMachine.transition(event: .reopenRequested)
        applyPresentation(effects: effects)
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        guard isConfigured,
              let closingWindow = notification.object as? NSWindow,
              isMainWorkspaceWindow(closingWindow)
        else {
            return
        }
        guard !hasVisibleMainWindow(excluding: closingWindow) else { return }
        let wasFullScreen = closingWindow.styleMask.contains(.fullScreen)
        let effects = policyMachine.transition(event: .mainWindowVisibilityChanged(isVisible: false))
        applyPresentation(effects: effects, deferAccessoryPolicy: wasFullScreen)
    }

    @objc private func handleWindowDidBecomeMain(_ notification: Notification) {
        guard isConfigured,
              let window = notification.object as? NSWindow,
              isMainWorkspaceWindow(window)
        else {
            return
        }
        handleMainWindowShown()
        appUpdateViewModel?.handleWindowBecameMain()
    }

    private func syncPresentationImmediately() {
        statusBarController?.setVisible(policyMachine.isMenuBarVisible)
        NSApp.setActivationPolicy(policyMachine.isDockVisible ? .regular : .accessory)
    }

    private func applyPresentation(
        effects: [AppPresentationPolicyMachine.Effect],
        deferAccessoryPolicy: Bool = false
    ) {
        statusBarController?.setVisible(policyMachine.isMenuBarVisible)
        for effect in effects {
            switch effect {
            case .setActivationPolicyRegular:
                NSApp.setActivationPolicy(.regular)
            case .setActivationPolicyAccessory:
                if deferAccessoryPolicy {
                    DispatchQueue.main.async { [weak self] in
                        guard let self,
                              !self.policyMachine.isDockVisible,
                              !self.hasVisibleMainWindow()
                        else {
                            return
                        }
                        NSApp.setActivationPolicy(.accessory)
                    }
                } else {
                    NSApp.setActivationPolicy(.accessory)
                }
            case .activateAndOpenMainWindow:
                for window in NSApp.windows where isMainWorkspaceWindow(window) && window.isMiniaturized {
                    window.deminiaturize(nil)
                }
                onReopenMainWindow?()
                NSApp.activate()
                DispatchQueue.main.async {
                    NSApp.activate()
                }
            }
        }
    }

    private func hasVisibleMainWindow(excluding excluded: NSWindow? = nil) -> Bool {
        NSApp.windows.contains { window in
            window !== excluded && window.isVisible && isMainWorkspaceWindow(window)
        }
    }

    private func isMainWorkspaceWindow(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && window.canBecomeMain && !(window is NSPanel)
    }
}

// MARK: - SwiftUI Desktop App (Single Window Scene, Zero MenuBarExtra)

public struct HimalayaDesktopApp: App {
    @NSApplicationDelegateAdaptor(HimalayaAppDelegate.self) private var appDelegate

    @State private var preferencesController: AppPreferencesController
    @State private var proxyHubViewModel: ProxyHubViewModel
    @State private var proxySentinelViewModel: ProxySentinelViewModel
    @State private var antigravityViewModel: AntigravityViewModel
    @State private var usageViewModel: UsageViewModel
    @State private var logsViewModel: LogsViewModel
    @State private var computeViewModel: ComputeViewModel
    @State private var appUpdateViewModel: AppUpdateViewModel
    @State private var mcpServerController: MCPServerController
    @State private var navigationState = WorkspaceNavigationState()
    @State private var hasBootstrapped = false
    private let computeProxyConfigMirror: OSAllocatedUnfairLock<ProxyConfig>

    @Environment(\.openWindow) private var openWindow

    public init() {
        let paths = AppSupportPaths()
        let prefs = AppPreferencesController(paths: paths)
        let l10nProvider: @MainActor () -> L10n = { prefs.l10n }
        let proxyVM = ProxyHubViewModel(paths: paths, l10nProvider: l10nProvider)
        let sentinelVM = ProxySentinelViewModel(
            proxyHub: proxyVM,
            preferencesController: prefs,
            paths: paths,
            probeService: ProxySentinelProbeService.live(),
            enableIO: true,
            autoStartTasks: true
        )
        let diagnosticsService = NetworkDiagnosticsService(
            conflictDetector: .live(),
            proxyProbe: { config, timeoutMs in
                await proxyVM.probeForGate(config: config, timeoutMs: timeoutMs)
            },
            directBaselineProvider: nil
        )
        let agVM = AntigravityViewModel(
            proxyHub: proxyVM,
            paths: paths,
            conflictDetector: .live(),
            diagnosticsService: diagnosticsService,
            l10nProvider: l10nProvider
        )
        let usageVM = UsageViewModel(
            proxyHub: proxyVM,
            preferencesController: prefs,
            paths: paths,
            enableIO: true
        )
        let logsVM = LogsViewModel(preferencesController: prefs, logCenter: .shared, enableIO: true)
        let proxyConfigMirror = OSAllocatedUnfairLock(initialState: proxyVM.config)
        let computeBackend = ComputeBackendFactory.makeDefaultService(paths: paths, customColabPath: ComputeViewModel.persistedCustomColabPath(paths: paths)) {
            proxyConfigMirror.withLock { $0 }
        }
        let computeVM = ComputeViewModel(
            proxyHub: proxyVM,
            backend: computeBackend,
            codingAgentManager: CodingAgentConfigManager(appSupportPaths: paths, logCenter: .shared),
            paths: paths,
            logCenter: .shared,
            enableIO: true,
            l10nProvider: l10nProvider
        )
        let updateVM = AppUpdateViewModel(
            proxyHub: proxyVM,
            preferencesController: prefs,
            paths: paths,
            enableIO: true,
            l10nProvider: l10nProvider
        )
        let mcpController = MCPServerController(
            paths: paths,
            providers: [ComputeMCPToolProvider(viewModel: computeVM)],
            logCenter: .shared,
            enableIO: true
        )
        proxyVM.onProbeCompleted = { [weak updateVM] report in
            updateVM?.handleProxyHealthUpdated(report)
        }
        proxyVM.onConfigChanged = { [weak proxyVM, weak agVM, weak sentinelVM, weak computeVM] in
            if let latestConfig = proxyVM?.config {
                proxyConfigMirror.withLock { $0 = latestConfig }
            }
            agVM?.handleProxyConfigChanged()
            sentinelVM?.handleProxyConfigChanged()
            computeVM?.handleProxyConfigChanged()
        }
        self.computeProxyConfigMirror = proxyConfigMirror
        prefs.onUpdatePreferencesChanged = { [weak updateVM] in
            updateVM?.handleUpdatePreferencesChanged()
        }
        prefs.onUsageRefreshIntervalChanged = { [weak usageVM] interval in
            usageVM?.handleExternalRefreshIntervalChanged(interval)
        }
        prefs.onProxyMonitorIntervalChanged = { [weak sentinelVM] interval in
            sentinelVM?.handleMonitorIntervalChanged(interval)
        }
        prefs.onMuteTimezoneMismatchAlertChanged = { [weak sentinelVM] muted in
            sentinelVM?.handleTimezoneMuteChanged(muted)
        }
        prefs.onLogLevelChanged = { [weak logsVM] level in
            logsVM?.handleExternalLogLevelChanged(level)
        }
        prefs.onMCPServerEnabledChanged = { [weak mcpController] enabled in
            mcpController?.setEnabled(enabled)
        }
        if prefs.mcpServerEnabled {
            mcpController.startIfNeeded()
        }
        _preferencesController = State(initialValue: prefs)
        _proxyHubViewModel = State(initialValue: proxyVM)
        _proxySentinelViewModel = State(initialValue: sentinelVM)
        _antigravityViewModel = State(initialValue: agVM)
        _usageViewModel = State(initialValue: usageVM)
        _logsViewModel = State(initialValue: logsVM)
        _computeViewModel = State(initialValue: computeVM)
        _appUpdateViewModel = State(initialValue: updateVM)
        _mcpServerController = State(initialValue: mcpController)
    }

    public var body: some Scene {
        Window("Himalaya", id: "main") {
            MainWorkspaceRootView(
                preferencesController: preferencesController,
                proxyHubViewModel: proxyHubViewModel,
                proxySentinelViewModel: proxySentinelViewModel,
                antigravityViewModel: antigravityViewModel,
                usageViewModel: usageViewModel,
                logsViewModel: logsViewModel,
                computeViewModel: computeViewModel,
                appUpdateViewModel: appUpdateViewModel,
                mcpServerController: mcpServerController,
                navigationState: navigationState
            )
            .onAppear {
                appDelegate.configure(
                    preferencesController: preferencesController,
                    proxyHubViewModel: proxyHubViewModel,
                    proxySentinelViewModel: proxySentinelViewModel,
                    antigravityViewModel: antigravityViewModel,
                    usageViewModel: usageViewModel,
                    logsViewModel: logsViewModel,
                    computeViewModel: computeViewModel,
                    appUpdateViewModel: appUpdateViewModel,
                    mcpServerController: mcpServerController,
                    onReopenMainWindow: {
                        openWindow(id: "main")
                    },
                    onSelectModule: { moduleID in
                        navigationState.select(moduleID)
                    }
                )
                appDelegate.handleMainWindowShown()
                preferencesController.applyAppearanceIfNeeded()
                guard !hasBootstrapped else { return }
                hasBootstrapped = true
                Task {
                    await proxyHubViewModel.bootstrap()
                    let bootstrappedConfig = proxyHubViewModel.config
                    computeProxyConfigMirror.withLock { $0 = bootstrappedConfig }
                    Task {
                        await computeViewModel.syncAfterProxyBootstrap()
                    }
                    await proxySentinelViewModel.bootstrap()
                    await antigravityViewModel.bootstrap()
                    appUpdateViewModel.handleAppBootstrapFinished()
                }
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1080, height: 680)
        .windowResizability(.contentMinSize)
        .commands {
            WorkspaceCommands(
                l10n: preferencesController.l10n,
                navigationState: navigationState
            )
        }
    }
}

// MARK: - DisplayLink-Safe App Commands

private struct WorkspaceCommands: Commands {
    let l10n: L10n
    let navigationState: WorkspaceNavigationState

    var body: some Commands {
        let currentL10n = l10n
        let nav = navigationState
        let selectAction: @MainActor @Sendable (WorkspaceModuleID) -> Void = { moduleID in
            nav.selectModule(moduleID)
        }

        CommandGroup(after: .sidebar) {
            Button(currentL10n.toggleSidebar) {
                nav.toggleSidebar()
            }
            .keyboardShortcut("s", modifiers: [.option, .command])
        }

        CommandGroup(after: .textEditing) {
            Button(currentL10n.focusSearch) {
                nav.requestFocusSearch()
            }
            .keyboardShortcut("f", modifiers: .command)
        }

        CommandMenu(currentL10n.menuWorkspace) {
            ForEach(WorkspaceModuleRegistry.primaryModules) { @Sendable module in
                WorkspaceModuleCommandButton(
                    moduleID: module.id,
                    title: module.title(l10n: currentL10n),
                    shortcutKey: module.shortcutKey.first,
                    onSelect: selectAction
                )
            }

            Divider()

            Button(currentL10n.navigateBack) {
                nav.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!nav.canGoBack)

            Button(currentL10n.navigateForward) {
                nav.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!nav.canGoForward)
        }

        CommandGroup(replacing: .appSettings) {
            Button(currentL10n.moduleSettings) {
                nav.selectModule(.settings)
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

private struct WorkspaceModuleCommandButton: View {
    let moduleID: WorkspaceModuleID
    let title: String
    let shortcutKey: Character?
    let onSelect: @MainActor @Sendable (WorkspaceModuleID) -> Void

    nonisolated init(
        moduleID: WorkspaceModuleID,
        title: String,
        shortcutKey: Character?,
        onSelect: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void
    ) {
        self.moduleID = moduleID
        self.title = title
        self.shortcutKey = shortcutKey
        self.onSelect = onSelect
    }

    var body: some View {
        if let shortcutKey {
            Button(title, action: trigger)
                .keyboardShortcut(KeyEquivalent(shortcutKey), modifiers: .command)
        } else {
            Button(title, action: trigger)
        }
    }

    private func trigger() {
        onSelect(moduleID)
    }
}
