import AppKit
import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

// MARK: - Extensible Modular Workbench Pulse Snapshot (Zero-Waste Observation Isolation)

internal enum StatusBarPulseTone: Equatable, Sendable {
    case neutral
    case green
    case amber
    case red
    case accent
}

internal enum StatusBarInlineActionKind: Equatable, Sendable {
    case probeProxy
    case cancelProbeProxy
    case probeProxyConfirmed
    case copyProxyEnv
    case copyProxyEnvConfirmed
    case launchAntigravity
    case cancelLaunchAntigravity
    case launchAgyCLI
    case cancelLaunchAgyCLI
}

internal struct StatusBarInlineAction: Equatable, Sendable {
    let kind: StatusBarInlineActionKind
    let helpText: String
    let isDisabled: Bool
}

internal struct StatusBarProfileOption: Equatable, Sendable, Identifiable {
    let id: UUID
    let name: String
    let isSelected: Bool
}

internal struct StatusBarProfileStripData: Equatable, Sendable {
    let label: String
    let activeName: String
    let helpText: String
    let options: [StatusBarProfileOption]
    let isDark: Bool
}

/// Uniform summary row projected from `WorkspaceModuleRegistry.primaryModules`.
/// Any future module added to `WorkspaceModuleRegistry` plugs into this exact row contract
/// without redesigning or crowding the menu bar popover.
internal struct StatusBarModulePulseItem: Equatable, Sendable, Identifiable {
    let moduleID: WorkspaceModuleID
    let title: String
    let dotTone: StatusBarPulseTone?
    let summaryText: String
    let summaryTone: StatusBarPulseTone
    let monospaced: Bool
    let isDimmed: Bool
    let inlineAction: StatusBarInlineAction?
    let secondaryInlineAction: StatusBarInlineAction?
    let isDark: Bool

    var id: WorkspaceModuleID { moduleID }

    init(
        moduleID: WorkspaceModuleID,
        title: String,
        dotTone: StatusBarPulseTone?,
        summaryText: String,
        summaryTone: StatusBarPulseTone,
        monospaced: Bool,
        isDimmed: Bool,
        inlineAction: StatusBarInlineAction?,
        secondaryInlineAction: StatusBarInlineAction? = nil,
        isDark: Bool
    ) {
        self.moduleID = moduleID
        self.title = title
        self.dotTone = dotTone
        self.summaryText = summaryText
        self.summaryTone = summaryTone
        self.monospaced = monospaced
        self.isDimmed = isDimmed
        self.inlineAction = inlineAction
        self.secondaryInlineAction = secondaryInlineAction
        self.isDark = isDark
    }
}

internal struct StatusBarHeaderData: Equatable, Sendable {
    let statusLabel: String
    let dotTone: StatusBarPulseTone
    let isDark: Bool

    var showsHealthyGreenDot: Bool {
        dotTone == .green
    }
}

internal struct StatusBarAlertData: Equatable, Sendable {
    let severity: ProxySentinelSeverity
    let title: String
    let targetModule: WorkspaceModuleID
    let isDark: Bool
}

internal struct StatusBarErrorData: Equatable, Sendable {
    let summary: String
    let copyHelpText: String
    let retryTitle: String
    let isRetrying: Bool
    let isLaunchError: Bool
}

internal struct StatusBarFooterData: Equatable, Sendable {
    let openMainWindowLabel: String
    let settingsLabel: String
    let quitLabel: String
    let isDark: Bool
}

internal struct StatusBarPopoverSnapshot: Equatable, Sendable {
    let effectiveScheme: ColorScheme
    let palette: AccentPalette
    let header: StatusBarHeaderData
    let alert: StatusBarAlertData?
    let profileStrip: StatusBarProfileStripData?
    let modules: [StatusBarModulePulseItem]
    let activeError: StatusBarErrorData?
    let footer: StatusBarFooterData

    var isDark: Bool { effectiveScheme == .dark }

    init(
        effectiveScheme: ColorScheme,
        palette: AccentPalette,
        header: StatusBarHeaderData,
        alert: StatusBarAlertData?,
        profileStrip: StatusBarProfileStripData? = nil,
        modules: [StatusBarModulePulseItem],
        activeError: StatusBarErrorData?,
        footer: StatusBarFooterData
    ) {
        self.effectiveScheme = effectiveScheme
        self.palette = palette
        self.header = header
        self.alert = alert
        self.profileStrip = profileStrip
        self.modules = modules
        self.activeError = activeError
        self.footer = footer
    }
}

internal struct StatusBarPopoverActions: Sendable {
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onInlineAction: @MainActor @Sendable (StatusBarInlineActionKind) -> Void
    let onSelectProfile: @MainActor @Sendable (UUID) -> Void
    let onRetryError: @MainActor @Sendable () -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void
    let onQuit: @MainActor @Sendable () -> Void

    init(
        onSelectModule: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void,
        onInlineAction: @escaping @MainActor @Sendable (StatusBarInlineActionKind) -> Void,
        onSelectProfile: @escaping @MainActor @Sendable (UUID) -> Void = { _ in },
        onRetryError: @escaping @MainActor @Sendable () -> Void,
        onOpenMainWindow: @escaping @MainActor @Sendable () -> Void,
        onQuit: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onSelectModule = onSelectModule
        self.onInlineAction = onInlineAction
        self.onSelectProfile = onSelectProfile
        self.onRetryError = onRetryError
        self.onOpenMainWindow = onOpenMainWindow
        self.onQuit = onQuit
    }
}

// MARK: - Thin Observable Adapter (Reads Minimal In-Memory Fields Only, Zero Disk I/O)

internal struct MenuBarPopoverContainerView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var proxySentinelViewModel: ProxySentinelViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    @Bindable var usageViewModel: UsageViewModel
    @Bindable var logsViewModel: LogsViewModel
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var systemScheme
    @State private var probeRevealPhase: ProbingRevealPhase = .hidden
    @State private var isProxyEnvCopied = false
    @State private var copyEnvResetTask: Task<Void, Never>? = nil

    var body: some View {
        let effectiveScheme: ColorScheme = switch preferencesController.appearance {
        case .system: systemScheme
        case .light: .light
        case .dark: .dark
        }
        let isDark = effectiveScheme == .dark
        let l10n = preferencesController.l10n
        let activeSweepRunID = proxySentinelViewModel.activeSweepRunID
        let isProbeRevealed = probeRevealPhase.isRevealed(for: activeSweepRunID)

        let snapshot = Self.buildSnapshot(
            effectiveScheme: effectiveScheme,
            palette: preferencesController.palette,
            l10n: l10n,
            isDark: isDark,
            proxyHub: proxyHubViewModel,
            sentinel: proxySentinelViewModel,
            antigravity: antigravityViewModel,
            usage: usageViewModel,
            logs: logsViewModel,
            isProbeRevealed: isProbeRevealed,
            isProxyEnvCopied: isProxyEnvCopied
        )

        let isLaunchError = snapshot.activeError?.isLaunchError ?? false
        let actions = StatusBarPopoverActions(
            onSelectModule: onSelectModule,
            onInlineAction: { [proxyHubViewModel, proxySentinelViewModel, antigravityViewModel, l10n] kind in
                switch kind {
                case .probeProxy, .cancelProbeProxy, .probeProxyConfirmed:
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
                case .copyProxyEnv, .copyProxyEnvConfirmed:
                    let command = proxyHubViewModel.shellProxyExportCommand(shell: .posix)
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(command, forType: .string)
                    triggerCopyEnvHitstop()
                case .launchAntigravity:
                    antigravityViewModel.toggleLaunch(l10n: l10n)
                case .cancelLaunchAntigravity:
                    antigravityViewModel.cancelLaunch()
                case .launchAgyCLI:
                    antigravityViewModel.requestLaunch(target: .cli, l10n: l10n)
                case .cancelLaunchAgyCLI:
                    antigravityViewModel.cancelTarget(.cli)
                }
            },
            onSelectProfile: { [proxyHubViewModel, l10n] profileID in
                if let selected = proxyHubViewModel.selectProfile(id: profileID) {
                    HimalayaToastCenter.shared.show(
                        l10n.proxyProfileSwitchedToast(selected.name),
                        tone: .success,
                        deduplicationKey: "statusbar.proxy.profile.switch"
                    )
                }
            },
            onRetryError: { [antigravityViewModel, proxySentinelViewModel, l10n] in
                if isLaunchError {
                    if antigravityViewModel.lastLaunchErrorMessage == nil && antigravityViewModel.lastAgyCLIErrorMessage != nil {
                        antigravityViewModel.requestLaunch(target: .cli, l10n: l10n)
                    } else {
                        antigravityViewModel.toggleLaunch(l10n: l10n)
                    }
                } else {
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
                }
            },
            onOpenMainWindow: onOpenMainWindow,
            onQuit: {
                NSApp.terminate(nil)
            }
        )

        MenuBarPopoverContentView(snapshot: snapshot, actions: actions)
            .preferredColorScheme(preferencesController.preferredColorScheme)
            .environment(
                \.himalayaTheme,
                HimalayaTheme(
                    palette: preferencesController.palette,
                    colorScheme: effectiveScheme
                )
            )
            .task(id: activeSweepRunID) {
                await updateProbeRevealPhase(for: activeSweepRunID)
            }
            .onDisappear {
                copyEnvResetTask?.cancel()
                copyEnvResetTask = nil
            }
    }

    private func triggerCopyEnvHitstop() {
        isProxyEnvCopied = true
        copyEnvResetTask?.cancel()
        copyEnvResetTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1400))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            isProxyEnvCopied = false
            copyEnvResetTask = nil
        }
    }

    private func updateProbeRevealPhase(for taskID: UInt64) async {
        guard taskID != 0 else {
            probeRevealPhase = .hidden
            return
        }
        probeRevealPhase = .waiting(taskID: taskID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && proxySentinelViewModel.activeSweepRunID == taskID {
            probeRevealPhase = .revealed(taskID: taskID)
        }
    }

    static func buildSnapshot(
        effectiveScheme: ColorScheme,
        palette: AccentPalette,
        l10n: L10n,
        isDark: Bool,
        proxyHub: ProxyHubViewModel,
        sentinel: ProxySentinelViewModel,
        antigravity: AntigravityViewModel,
        usage: UsageViewModel,
        logs: LogsViewModel,
        isProbeRevealed: Bool,
        isProxyEnvCopied: Bool = false
    ) -> StatusBarPopoverSnapshot {
        let alertSnap = sentinel.alertSnapshot
        let launchError = antigravity.lastLaunchErrorMessage ?? antigravity.lastAgyCLIErrorMessage
        let activeErrorMessage = launchError ?? proxyHub.activeErrorMessage
        let hasActiveError = (activeErrorMessage?.isEmpty == false)
        let hasVerifiedEgress = sentinel.lastEgress != nil

        // Fail-closed global header posture: only .green when healthy + verified egress + zero active errors
        let header: StatusBarHeaderData = {
            if hasActiveError || alertSnap.severity == .critical {
                return StatusBarHeaderData(
                    statusLabel: l10n.menuBarStatusCritical,
                    dotTone: .red,
                    isDark: isDark
                )
            }
            if alertSnap.severity == .warning {
                return StatusBarHeaderData(
                    statusLabel: l10n.menuBarStatusWarning,
                    dotTone: .amber,
                    isDark: isDark
                )
            }
            if alertSnap.severity == .healthy && hasVerifiedEgress {
                return StatusBarHeaderData(
                    statusLabel: l10n.menuBarStatusHealthy,
                    dotTone: .green,
                    isDark: isDark
                )
            }
            return StatusBarHeaderData(
                statusLabel: l10n.menuBarStatusStandby,
                dotTone: .neutral,
                isDark: isDark
            )
        }()

        let alert: StatusBarAlertData? = {
            guard let cause = alertSnap.primaryCause,
                  alertSnap.severity == .critical || alertSnap.severity == .warning
            else {
                return nil
            }
            return StatusBarAlertData(
                severity: alertSnap.severity,
                title: l10n.sentinelAlertBannerTitle(for: cause),
                targetModule: .proxy,
                isDark: isDark
            )
        }()

        let profileStrip: StatusBarProfileStripData? = {
            guard proxyHub.profiles.count >= 2 else { return nil }
            let matchedID = proxyHub.matchedProfile?.id
            let activeName = proxyHub.matchedProfile?.name
                ?? proxyHub.activeProfile?.name
                ?? l10n.proxyProfileUnsaved
            let options = proxyHub.profiles.map { profile in
                StatusBarProfileOption(
                    id: profile.id,
                    name: profile.name,
                    isSelected: profile.id == matchedID
                )
            }
            return StatusBarProfileStripData(
                label: l10n.proxyProfilesLabel,
                activeName: activeName,
                helpText: l10n.proxyProfileSwitchHelp,
                options: options,
                isDark: isDark
            )
        }()

        let modules: [StatusBarModulePulseItem] = WorkspaceModuleRegistry.primaryModules.map { descriptor in
            switch descriptor.id {
            case .proxy:
                return buildProxyRow(
                    title: descriptor.title(l10n: l10n),
                    proxyHub: proxyHub,
                    sentinel: sentinel,
                    alertSnap: alertSnap,
                    isProbeRevealed: isProbeRevealed,
                    isProxyEnvCopied: isProxyEnvCopied,
                    l10n: l10n,
                    isDark: isDark
                )
            case .antigravity:
                return buildAntigravityRow(
                    title: descriptor.title(l10n: l10n),
                    antigravity: antigravity,
                    l10n: l10n,
                    isDark: isDark
                )
            case .usage:
                return buildUsageRow(
                    title: descriptor.title(l10n: l10n),
                    usage: usage,
                    l10n: l10n,
                    isDark: isDark
                )
            case .logs:
                return buildLogsRow(
                    title: descriptor.title(l10n: l10n),
                    logs: logs,
                    l10n: l10n,
                    isDark: isDark
                )
            case .settings:
                return StatusBarModulePulseItem(
                    moduleID: .settings,
                    title: descriptor.title(l10n: l10n),
                    dotTone: nil,
                    summaryText: "",
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
        }

        let activeError: StatusBarErrorData? = {
            guard let activeErrorMessage, !activeErrorMessage.isEmpty else { return nil }
            let isLaunchErr = (launchError != nil)
            let isRetrying = isLaunchErr
                ? (antigravity.isBusy || antigravity.processState.isRunning)
                : sentinel.isSweeping
            return StatusBarErrorData(
                summary: activeErrorMessage,
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: isRetrying,
                isLaunchError: isLaunchErr
            )
        }()

        let footer = StatusBarFooterData(
            openMainWindowLabel: l10n.openHimalaya,
            settingsLabel: l10n.moduleSettings,
            quitLabel: l10n.quitHimalaya,
            isDark: isDark
        )

        return StatusBarPopoverSnapshot(
            effectiveScheme: effectiveScheme,
            palette: palette,
            header: header,
            alert: alert,
            profileStrip: profileStrip,
            modules: modules,
            activeError: activeError,
            footer: footer
        )
    }

    // MARK: - Per-Module Pulse Summary Builders

    private static func buildProxyRow(
        title: String,
        proxyHub: ProxyHubViewModel,
        sentinel: ProxySentinelViewModel,
        alertSnap: ProxySentinelAlertSnapshot,
        isProbeRevealed: Bool,
        isProxyEnvCopied: Bool,
        l10n: L10n,
        isDark: Bool
    ) -> StatusBarModulePulseItem {
        let dotTone: StatusBarPulseTone = switch alertSnap.severity {
        case .healthy where sentinel.lastEgress != nil: .green
        case .warning: .amber
        case .critical: .red
        case .healthy, .neutral: .neutral
        }

        // Concise 1-line pulse: Country + primary latency (e.g. "US · 419 ms") or honest status fallback
        let primaryLatencyMs: Int? = {
            for target in sentinel.enabledTargets {
                if let sample = sentinel.latestSampleByTargetID[target.id],
                   let ms = sample.latencyMs
                {
                    return ms
                }
            }
            return sentinel.lastEgress?.latencyMs
        }()

        let summaryText: String
        let summaryTone: StatusBarPulseTone
        let monospaced: Bool
        if alertSnap.severity == .critical {
            switch alertSnap.menuBarShortTag {
            case .leak:
                summaryText = l10n.menuBarShortLeak
            case .offline, .none:
                summaryText = l10n.menuBarShortOffline
            }
            summaryTone = .red
            monospaced = false
        } else if let egress = sentinel.lastEgress, let country = egress.countryCode {
            if let ms = primaryLatencyMs {
                summaryText = "\(country) · \(HimalayaLatencyCapsule.formatLatencyMs(ms))"
            } else {
                summaryText = "\(country) · \(egress.maskedIP)"
            }
            summaryTone = alertSnap.severity == .warning ? .amber : .neutral
            monospaced = true
        } else {
            summaryText = proxyHub.endpointDisplayString()
            summaryTone = .neutral
            monospaced = true
        }

        let isConfirmed = (sentinel.confirmBadge == .sweep && !sentinel.isSweeping)
        let action: StatusBarInlineAction
        if isProbeRevealed {
            action = StatusBarInlineAction(
                kind: .cancelProbeProxy,
                helpText: l10n.cancel,
                isDisabled: false
            )
        } else if isConfirmed {
            action = StatusBarInlineAction(
                kind: .probeProxyConfirmed,
                helpText: l10n.sentinelSweepCompletedShort,
                isDisabled: false
            )
        } else {
            action = StatusBarInlineAction(
                kind: .probeProxy,
                helpText: l10n.menuBarTestProxy,
                isDisabled: false
            )
        }

        let copyEnvAction = StatusBarInlineAction(
            kind: isProxyEnvCopied ? .copyProxyEnvConfirmed : .copyProxyEnv,
            helpText: isProxyEnvCopied ? l10n.menuBarProxyEnvCopied : l10n.menuBarCopyProxyEnv,
            isDisabled: false
        )

        return StatusBarModulePulseItem(
            moduleID: .proxy,
            title: title,
            dotTone: dotTone,
            summaryText: summaryText,
            summaryTone: summaryTone,
            monospaced: monospaced,
            isDimmed: sentinel.isSweeping && isProbeRevealed,
            inlineAction: action,
            secondaryInlineAction: copyEnvAction,
            isDark: isDark
        )
    }

    private static func buildAntigravityRow(
        title: String,
        antigravity: AntigravityViewModel,
        l10n: L10n,
        isDark: Bool
    ) -> StatusBarModulePulseItem {
        let hasInstalledApp = !antigravity.discoveredApps.isEmpty
        let hasCLI = antigravity.discoveredAgyCLI != nil
        let isAppGateActive = antigravity.appLifecycle.isGating || antigravity.launchGateMachine.isBusy
        let isAppLaunching = antigravity.appLifecycle.isLaunching || antigravity.processState.isLaunching
        let isCLIGatingOrLaunching = antigravity.cliLifecycle.isGating || antigravity.cliLifecycle.isLaunching
        let isCLIRunning = antigravity.cliLifecycle.isRunning
        let launchDisabled = antigravity.isRunningDiagnostics || antigravity.isInstallingHomebrew

        let cliAction: StatusBarInlineAction? = {
            if isCLIGatingOrLaunching {
                return StatusBarInlineAction(
                    kind: .cancelLaunchAgyCLI,
                    helpText: l10n.menuBarCancelLaunchAgyCLI,
                    isDisabled: false
                )
            }
            if hasCLI && !isCLIRunning && !antigravity.cliLifecycle.isStopping {
                return StatusBarInlineAction(
                    kind: .launchAgyCLI,
                    helpText: l10n.menuBarLaunchAgyCLI,
                    isDisabled: launchDisabled
                )
            }
            return nil
        }()

        if !hasInstalledApp {
            if isCLIRunning {
                return StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: title,
                    dotTone: .green,
                    summaryText: l10n.menuBarAgyCLIRunning,
                    summaryTone: .neutral,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    secondaryInlineAction: cliAction,
                    isDark: isDark
                )
            }
            if isCLIGatingOrLaunching {
                return StatusBarModulePulseItem(
                    moduleID: .antigravity,
                    title: title,
                    dotTone: .accent,
                    summaryText: l10n.menuBarAntigravityLaunching,
                    summaryTone: .accent,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    secondaryInlineAction: cliAction,
                    isDark: isDark
                )
            }
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .amber,
                summaryText: l10n.menuBarAntigravityNotInstalled,
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                secondaryInlineAction: cliAction,
                isDark: isDark
            )
        }

        if isAppGateActive || isAppLaunching {
            let summary = isCLIRunning
                ? "\(l10n.menuBarAntigravityLaunching) · CLI"
                : l10n.menuBarAntigravityLaunching
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .accent,
                summaryText: summary,
                summaryTone: .accent,
                monospaced: false,
                isDimmed: false,
                inlineAction: StatusBarInlineAction(
                    kind: .cancelLaunchAntigravity,
                    helpText: l10n.cancelLaunchAntigravity,
                    isDisabled: false
                ),
                secondaryInlineAction: cliAction,
                isDark: isDark
            )
        }

        switch antigravity.processState {
        case .running(let pid):
            let summary: String = if isCLIRunning {
                "PID \(pid) · CLI"
            } else if isCLIGatingOrLaunching {
                "PID \(pid) · CLI…"
            } else {
                "PID \(pid)"
            }
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .green,
                summaryText: summary,
                summaryTone: .neutral,
                monospaced: true,
                isDimmed: false,
                inlineAction: nil,
                secondaryInlineAction: cliAction,
                isDark: isDark
            )
        case .launching:
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .accent,
                summaryText: l10n.menuBarAntigravityLaunching,
                summaryTone: .accent,
                monospaced: false,
                isDimmed: false,
                inlineAction: StatusBarInlineAction(
                    kind: .cancelLaunchAntigravity,
                    helpText: l10n.cancelLaunchAntigravity,
                    isDisabled: false
                ),
                secondaryInlineAction: cliAction,
                isDark: isDark
            )
        case .notRunning:
            let dotTone: StatusBarPulseTone = if isCLIRunning {
                .green
            } else if isCLIGatingOrLaunching {
                .accent
            } else {
                .neutral
            }
            let summaryText: String = if isCLIRunning {
                l10n.menuBarAgyCLIRunning
            } else if isCLIGatingOrLaunching {
                l10n.menuBarAntigravityLaunching
            } else {
                l10n.menuBarAntigravityNotRunning
            }
            let summaryTone: StatusBarPulseTone = isCLIGatingOrLaunching ? .accent : .neutral
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: dotTone,
                summaryText: summaryText,
                summaryTone: summaryTone,
                monospaced: false,
                isDimmed: false,
                inlineAction: StatusBarInlineAction(
                    kind: .launchAntigravity,
                    helpText: l10n.launchAntigravity,
                    isDisabled: launchDisabled
                ),
                secondaryInlineAction: cliAction,
                isDark: isDark
            )
        }
    }

    private static func buildUsageRow(
        title: String,
        usage: UsageViewModel,
        l10n: L10n,
        isDark: Bool
    ) -> StatusBarModulePulseItem {
        let snap = usage.snapshot
        guard !snap.isEmpty else {
            return StatusBarModulePulseItem(
                moduleID: .usage,
                title: title,
                dotTone: nil,
                summaryText: l10n.menuBarUsageIdle,
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }

        let tokens = UsageViewModel.formatCCSwitchTokens(snap.totalTokens)
        let summaryText: String = if snap.pricedRequests > 0 {
            "\(tokens) · \(UsageViewModel.formatCostUSD(snap.totalCostUSD))"
        } else {
            tokens
        }
        return StatusBarModulePulseItem(
            moduleID: .usage,
            title: title,
            dotTone: nil,
            summaryText: summaryText,
            summaryTone: .neutral,
            monospaced: true,
            isDimmed: false,
            inlineAction: nil,
            isDark: isDark
        )
    }

    private static func buildLogsRow(
        title: String,
        logs: LogsViewModel,
        l10n: L10n,
        isDark: Bool
    ) -> StatusBarModulePulseItem {
        let entries = logs.snapshot.entries
        var errorCount = 0
        var warnCount = 0
        for entry in entries {
            switch entry.level {
            case .error:
                errorCount += 1
            case .warning:
                warnCount += 1
            case .info, .debug:
                break
            }
        }

        if errorCount > 0 {
            return StatusBarModulePulseItem(
                moduleID: .logs,
                title: title,
                dotTone: .red,
                summaryText: l10n.menuBarLogsErrors(count: errorCount),
                summaryTone: .red,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }
        if warnCount > 0 {
            return StatusBarModulePulseItem(
                moduleID: .logs,
                title: title,
                dotTone: .amber,
                summaryText: l10n.menuBarLogsWarnings(count: warnCount),
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }
        if !entries.isEmpty {
            return StatusBarModulePulseItem(
                moduleID: .logs,
                title: title,
                dotTone: nil,
                summaryText: l10n.menuBarLogsEntries(count: entries.count),
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }
        return StatusBarModulePulseItem(
            moduleID: .logs,
            title: title,
            dotTone: nil,
            summaryText: l10n.menuBarLogsQuiet,
            summaryTone: .neutral,
            monospaced: false,
            isDimmed: false,
            inlineAction: nil,
            isDark: isDark
        )
    }
}

// MARK: - Pure Modular Workbench Pulse Popover Root View (ViewModel-Free, Offscreen-Testable)

internal struct MenuBarPopoverContentView: View, Equatable {
    static let popoverWidth: CGFloat = 344

    let snapshot: StatusBarPopoverSnapshot
    let actions: StatusBarPopoverActions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: MenuBarPopoverContentView, rhs: MenuBarPopoverContentView) -> Bool {
        lhs.snapshot == rhs.snapshot
    }

    var body: some View {
        let isDark = snapshot.isDark
        let hasAlert = snapshot.alert != nil
        let hasError = snapshot.activeError != nil

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                // Zone 1 · Minimal Brand & Global Health Header + Conditional Clickable Alert Strip
                VStack(alignment: .leading, spacing: HimalayaSpacing.sm) {
                    StatusBarHeaderView(data: snapshot.header)
                        .equatable()

                    if let alert = snapshot.alert {
                        StatusBarAlertBannerView(data: alert) {
                            actions.onSelectModule(alert.targetModule)
                        }
                        .equatable()
                        .transition(.opacity)
                    }
                }
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: hasAlert)

                // Zone 1.75 · Progressive-Disclosure Proxy Profile Quick-Switch (Only When >= 2 Profiles)
                if let profileStrip = snapshot.profileStrip {
                    StatusBarProfileStripView(
                        data: profileStrip,
                        onSelectProfile: actions.onSelectProfile
                    )
                    .equatable()
                    .padding(.top, 10)
                }

                // Zone 2 · Single Quiet Sanctuary Modular Workbench Pulse List
                StatusBarModulePulseCardView(
                    modules: snapshot.modules,
                    isDark: isDark,
                    onSelectModule: actions.onSelectModule,
                    onInlineAction: actions.onInlineAction
                )
                .equatable()
                .padding(.top, snapshot.profileStrip != nil ? 10 : 14)

                // Zone 2.5 · Temporary Error Card (Only When Active)
                if let error = snapshot.activeError {
                    HimalayaErrorCardView(
                        summary: error.summary,
                        copyHelpText: error.copyHelpText,
                        retryTitle: error.retryTitle,
                        isRetrying: error.isRetrying,
                        onRetry: actions.onRetryError
                    )
                    .transition(.opacity)
                    .padding(.top, HimalayaSpacing.md)
                }
            }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: hasError)
            .padding(.top, HimalayaSpacing.lg)
            .padding(.horizontal, HimalayaSpacing.lg)
            .padding(.bottom, 14)

            // Zone 3 · Full-Bleed Module-Agnostic Utility Footer
            StatusBarUtilityFooterView(
                data: snapshot.footer,
                onOpenMainWindow: actions.onOpenMainWindow,
                onOpenSettings: { actions.onSelectModule(.settings) },
                onQuit: actions.onQuit
            )
            .equatable()
            .padding(.bottom, HimalayaSpacing.xxs)
        }
        .frame(width: Self.popoverWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(HimalayaColor.canvas(isDark))
    }
}

// MARK: - Zone 1: Minimal Brand & Global Posture Header

private struct StatusBarHeaderView: View, Equatable {
    let data: StatusBarHeaderData

    @Environment(\.himalayaTheme) private var theme

    nonisolated static func == (lhs: StatusBarHeaderView, rhs: StatusBarHeaderView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let dotColor = resolvedToneColor(data.dotTone, isDark: data.isDark, accent: theme.accent)

        HStack(spacing: HimalayaSpacing.sm) {
            HimalayaPeakMark(style: .micro, size: 18)
                .equatable()
            HimalayaWordmark(fontSize: 14)
                .equatable()

            Spacer(minLength: HimalayaSpacing.sm)

            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(data.statusLabel)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(data.isDark))
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(height: 28)
    }
}

// MARK: - Zone 1.5: Borderless Clickable Alert Strip

private struct StatusBarAlertBannerView: View, Equatable {
    let data: StatusBarAlertData
    let onTap: @MainActor @Sendable () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated static func == (lhs: StatusBarAlertBannerView, rhs: StatusBarAlertBannerView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isCritical = data.severity == .critical
        let tint = isCritical
            ? HimalayaColor.statusRed(data.isDark)
            : HimalayaColor.statusAmber(data.isDark)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let baseOpacity = data.isDark ? 0.14 : 0.08
        let hoverOpacity = data.isDark ? 0.20 : 0.13

        Button(action: triggerTap) {
            HStack(alignment: .center, spacing: HimalayaSpacing.sm) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 12)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)

                Text(data.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(data.isDark))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HimalayaIcon("chevron.right", size: 10)
                    .foregroundStyle(tint.opacity(0.75))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(tint.opacity(isHovered ? hoverOpacity : baseOpacity), in: shape)
            .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
        .accessibilityElement(children: .combine)
    }

    private func triggerTap() {
        HimalayaHaptics.tap()
        onTap()
    }
}

// MARK: - Zone 1.75: Progressive-Disclosure Proxy Profile Quick-Switch

private struct StatusBarProfileStripView: View, Equatable {
    let data: StatusBarProfileStripData
    let onSelectProfile: @MainActor @Sendable (UUID) -> Void

    nonisolated static func == (lhs: StatusBarProfileStripView, rhs: StatusBarProfileStripView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let options = data.options
        let selectHandler = onSelectProfile

        HStack(spacing: HimalayaSpacing.sm) {
            Text(data.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(data.isDark))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            HimalayaMenuButton(data.activeName) {
                ForEach(options) { @Sendable option in
                    StatusBarProfileMenuItemView(option: option, onSelect: selectHandler)
                }
            }
            .help(data.helpText)
            .accessibilityLabel(data.helpText)
        }
    }
}

private struct StatusBarProfileMenuItemView: View {
    let option: StatusBarProfileOption
    let onSelect: @MainActor @Sendable (UUID) -> Void

    nonisolated init(
        option: StatusBarProfileOption,
        onSelect: @escaping @MainActor @Sendable (UUID) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(option.id)
        } label: {
            if option.isSelected {
                Label(option.name, systemImage: "checkmark")
            } else {
                Text(verbatim: option.name)
            }
        }
    }
}

// MARK: - Zone 2: Extensible Quiet Sanctuary Module Pulse List Card

private struct StatusBarModulePulseCardView: View, Equatable {
    let modules: [StatusBarModulePulseItem]
    let isDark: Bool
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onInlineAction: @MainActor @Sendable (StatusBarInlineActionKind) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    nonisolated static func == (lhs: StatusBarModulePulseCardView, rhs: StatusBarModulePulseCardView) -> Bool {
        lhs.modules == rhs.modules && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let lastID = modules.last?.id
        let selectHandler = onSelectModule
        let inlineHandler = onInlineAction

        VStack(spacing: 0) {
            ForEach(modules) { @Sendable item in
                StatusBarModulePulseRowView(
                    item: item,
                    showsBottomDivider: item.id != lastID,
                    onSelect: selectHandler,
                    onInlineAction: inlineHandler
                )
                .equatable()
            }
        }
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }
}

/// Single extensible 46pt module pulse row (DisplayLink-safe `nonisolated init`).
private struct StatusBarModulePulseRowView: View, Equatable {
    let item: StatusBarModulePulseItem
    let showsBottomDivider: Bool
    let onSelect: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onInlineAction: @MainActor @Sendable (StatusBarInlineActionKind) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRowHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        item: StatusBarModulePulseItem,
        showsBottomDivider: Bool,
        onSelect: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void,
        onInlineAction: @escaping @MainActor @Sendable (StatusBarInlineActionKind) -> Void
    ) {
        self.item = item
        self.showsBottomDivider = showsBottomDivider
        self.onSelect = onSelect
        self.onInlineAction = onInlineAction
    }

    nonisolated static func == (lhs: StatusBarModulePulseRowView, rhs: StatusBarModulePulseRowView) -> Bool {
        lhs.item == rhs.item && lhs.showsBottomDivider == rhs.showsBottomDivider
    }

    var body: some View {
        let isDark = item.isDark
        let summaryColor: Color = switch item.summaryTone {
        case .neutral:
            HimalayaColor.textSecondary(isDark)
        case .green:
            HimalayaColor.statusGreen(isDark)
        case .amber:
            HimalayaColor.statusAmber(isDark)
        case .red:
            HimalayaColor.statusRed(isDark)
        case .accent:
            theme.accent
        }

        VStack(spacing: 0) {
            HStack(spacing: 6) {
                // Clickable module navigation body
                Button(action: triggerSelect) {
                    HStack(spacing: 10) {
                        WorkspaceModuleIconView(moduleID: item.moduleID, size: 16, isSelected: false)
                            .equatable()

                        Text(item.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        HStack(spacing: 5) {
                            if let dotTone = item.dotTone {
                                Circle()
                                    .fill(resolvedToneColor(dotTone, isDark: isDark, accent: theme.accent))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                            }

                            if item.monospaced {
                                Text(verbatim: item.summaryText)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(summaryColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            } else {
                                Text(item.summaryText)
                                    .font(.system(size: 12, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(summaryColor)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        .opacity(item.isDimmed ? 0.42 : 1.0)
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: item.isDimmed)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .focused($isFocused)
                .accessibilityLabel("\(item.title), \(item.summaryText)")
                .onChange(of: isFocused) { _, focused in
                    isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
                }

                // Right spine: optional secondary micro-action + primary 28pt slot (or quiet navigation chevron)
                if item.secondaryInlineAction != nil || item.inlineAction != nil {
                    let isDual = item.secondaryInlineAction != nil && item.inlineAction != nil
                    HStack(spacing: 2) {
                        if let secondary = item.secondaryInlineAction {
                            StatusBarInlineActionButton(
                                action: secondary,
                                isDark: isDark,
                                compactHitWidth: isDual,
                                onTrigger: { onInlineAction(secondary.kind) }
                            )
                        }
                        if let action = item.inlineAction {
                            StatusBarInlineActionButton(
                                action: action,
                                isDark: isDark,
                                compactHitWidth: isDual,
                                onTrigger: { onInlineAction(action.kind) }
                            )
                        }
                    }
                } else {
                    HimalayaIcon("chevron.right", size: 10)
                        .foregroundStyle(
                            isRowHovered
                                ? HimalayaColor.textSecondary(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .frame(width: 34, height: 28)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .frame(height: 46)
            .background(isRowHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear)
            .overlay(
                HimalayaFocusRing(
                    shape: RoundedRectangle(cornerRadius: 8, style: .continuous),
                    isVisible: isKeyboardFocused
                )
                .padding(2)
            )
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isRowHovered)
            .onHover { isRowHovered = $0 }

            if showsBottomDivider {
                Rectangle()
                    .fill(HimalayaColor.shellDivider(isDark))
                    .frame(height: 1)
                    .padding(.leading, 38)
                    .padding(.trailing, 12)
                    .accessibilityHidden(true)
            }
        }
    }

    private func triggerSelect() {
        HimalayaHaptics.tap()
        onSelect(item.moduleID)
    }
}

private struct StatusBarInlineActionButton: View {
    let action: StatusBarInlineAction
    let isDark: Bool
    var compactHitWidth: Bool = false
    let onTrigger: @MainActor @Sendable () -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let red = HimalayaColor.statusRed(isDark)
        let effectiveHovered = isHovered && !action.isDisabled

        let (symbolName, fgColor, bgColor): (String, Color, Color) = {
            switch action.kind {
            case .probeProxy:
                return (
                    "bolt",
                    effectiveHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark),
                    effectiveHovered ? HimalayaColor.selectedNeutral(isDark) : HimalayaColor.hoverNeutral(isDark)
                )
            case .copyProxyEnv:
                return (
                    "doc.on.doc",
                    effectiveHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark),
                    effectiveHovered ? HimalayaColor.selectedNeutral(isDark) : HimalayaColor.hoverNeutral(isDark)
                )
            case .cancelProbeProxy, .cancelLaunchAntigravity, .cancelLaunchAgyCLI:
                return (
                    "xmark",
                    red,
                    red.opacity(effectiveHovered ? (isDark ? 0.24 : 0.16) : (isDark ? 0.15 : 0.10))
                )
            case .probeProxyConfirmed, .copyProxyEnvConfirmed:
                return (
                    "checkmark",
                    green,
                    green.opacity(isDark ? 0.16 : 0.11)
                )
            case .launchAntigravity:
                return (
                    "play.fill",
                    theme.accent,
                    theme.accent.opacity(effectiveHovered ? (isDark ? 0.24 : 0.17) : (isDark ? 0.15 : 0.11))
                )
            case .launchAgyCLI:
                return (
                    "terminal",
                    effectiveHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark),
                    effectiveHovered ? HimalayaColor.selectedNeutral(isDark) : HimalayaColor.hoverNeutral(isDark)
                )
            }
        }()

        Button(action: trigger) {
            HimalayaIcon(symbolName, size: 11.5)
                .foregroundStyle(fgColor)
                .frame(width: 28, height: 28)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(width: compactHitWidth ? 30 : 34, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(action.isDisabled)
        .opacity(action.isDisabled ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .help(action.helpText)
        .accessibilityLabel(action.helpText)
        .onHover { hovering in
            isHovered = hovering && !action.isDisabled
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func trigger() {
        HimalayaHaptics.tap()
        onTrigger()
    }
}

// MARK: - Zone 3: Full-Bleed Module-Agnostic Utility Footer

private struct StatusBarUtilityFooterView: View, Equatable {
    let data: StatusBarFooterData
    let onOpenMainWindow: @MainActor @Sendable () -> Void
    let onOpenSettings: @MainActor @Sendable () -> Void
    let onQuit: @MainActor @Sendable () -> Void

    nonisolated static func == (lhs: StatusBarUtilityFooterView, rhs: StatusBarUtilityFooterView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(HimalayaColor.shellDivider(data.isDark))
                .frame(height: 1)
                .accessibilityHidden(true)

            HStack(spacing: HimalayaSpacing.xxs) {
                MenuBarFooterActionButton(
                    title: data.openMainWindowLabel,
                    systemImage: "macwindow",
                    helpText: data.openMainWindowLabel,
                    isDark: data.isDark,
                    action: onOpenMainWindow
                )

                Spacer(minLength: HimalayaSpacing.xxs)

                MenuBarFooterIconButton(
                    systemImage: "gearshape",
                    helpText: data.settingsLabel,
                    isDestructiveHover: false,
                    isDark: data.isDark,
                    action: onOpenSettings
                )

                MenuBarFooterIconButton(
                    systemImage: "power",
                    helpText: data.quitLabel,
                    isDestructiveHover: true,
                    isDark: data.isDark,
                    action: onQuit
                )
            }
            .padding(.horizontal, HimalayaSpacing.sm)
            .frame(height: HimalayaHitTarget.minimum)
        }
    }
}

private struct MenuBarFooterActionButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let systemImage: String
    let helpText: String
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let fgColor = isHovered
            ? HimalayaColor.textPrimary(isDark)
            : HimalayaColor.textSecondary(isDark)

        Button(action: triggerAction) {
            HStack(spacing: 6) {
                HimalayaIcon(systemImage, size: 12)
                    .foregroundStyle(fgColor)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(fgColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(
                isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                in: shape
            )
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .help(helpText)
        .accessibilityLabel(title)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

private struct MenuBarFooterIconButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let systemImage: String
    let helpText: String
    let isDestructiveHover: Bool
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let iconColor: Color = if isHovered {
            isDestructiveHover ? HimalayaColor.statusRed(isDark) : HimalayaColor.textPrimary(isDark)
        } else {
            HimalayaColor.textSecondary(isDark)
        }

        Button(action: triggerAction) {
            HimalayaIcon(systemImage, size: 12.5)
                .foregroundStyle(iconColor)
                .frame(width: 30, height: 30)
                .background(
                    isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: shape
                )
                .overlay(
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                )
                .frame(minWidth: 38, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Shared Tone Color Helper

private func resolvedToneColor(_ tone: StatusBarPulseTone, isDark: Bool, accent: Color) -> Color {
    switch tone {
    case .neutral:
        return HimalayaColor.textTertiary(isDark)
    case .green:
        return HimalayaColor.statusGreen(isDark)
    case .amber:
        return HimalayaColor.statusAmber(isDark)
    case .red:
        return HimalayaColor.statusRed(isDark)
    case .accent:
        return accent
    }
}
