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
    case launchAntigravity
    case cancelLaunchAntigravity
}

internal struct StatusBarInlineAction: Equatable, Sendable {
    let kind: StatusBarInlineActionKind
    let helpText: String
    let isDisabled: Bool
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
    let liveComputeCostSlotID: ComputeSlotID?
    let liveComputeCostPrefix: String?
    let isDark: Bool

    init(
        moduleID: WorkspaceModuleID,
        title: String,
        dotTone: StatusBarPulseTone?,
        summaryText: String,
        summaryTone: StatusBarPulseTone,
        monospaced: Bool,
        isDimmed: Bool,
        inlineAction: StatusBarInlineAction?,
        liveComputeCostSlotID: ComputeSlotID? = nil,
        liveComputeCostPrefix: String? = nil,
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
        self.liveComputeCostSlotID = liveComputeCostSlotID
        self.liveComputeCostPrefix = liveComputeCostPrefix
        self.isDark = isDark
    }

    var id: WorkspaceModuleID { moduleID }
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

internal struct StatusBarComputeSlotItem: Equatable, Sendable, Identifiable {
    let slotID: ComputeSlotID
    let label: String
    let metaText: String
    let accountBadge: String?
    let dotTone: StatusBarPulseTone?
    let helpText: String
    let isDark: Bool

    var id: ComputeSlotID { slotID }
}

internal struct StatusBarPopoverSnapshot: Equatable, Sendable {
    let effectiveScheme: ColorScheme
    let palette: AccentPalette
    let header: StatusBarHeaderData
    let alert: StatusBarAlertData?
    let modules: [StatusBarModulePulseItem]
    let computeSlots: [StatusBarComputeSlotItem]
    let computeSlotsOverflowCount: Int
    let computeSlotsOverflowLabel: String?
    let activeError: StatusBarErrorData?
    let footer: StatusBarFooterData

    init(
        effectiveScheme: ColorScheme,
        palette: AccentPalette,
        header: StatusBarHeaderData,
        alert: StatusBarAlertData?,
        modules: [StatusBarModulePulseItem],
        computeSlots: [StatusBarComputeSlotItem] = [],
        computeSlotsOverflowCount: Int = 0,
        computeSlotsOverflowLabel: String? = nil,
        activeError: StatusBarErrorData?,
        footer: StatusBarFooterData
    ) {
        self.effectiveScheme = effectiveScheme
        self.palette = palette
        self.header = header
        self.alert = alert
        self.modules = modules
        self.computeSlots = computeSlots
        self.computeSlotsOverflowCount = computeSlotsOverflowCount
        self.computeSlotsOverflowLabel = computeSlotsOverflowLabel
        self.activeError = activeError
        self.footer = footer
    }

    var isDark: Bool { effectiveScheme == .dark }
}

internal struct StatusBarPopoverActions: Sendable {
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onSelectComputeSlot: (@MainActor @Sendable (ComputeSlotID) -> Void)?
    let readLiveComputeCostCU: (@MainActor @Sendable (ComputeSlotID) -> Double?)?
    let onInlineAction: @MainActor @Sendable (StatusBarInlineActionKind) -> Void
    let onRetryError: @MainActor @Sendable () -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void
    let onQuit: @MainActor @Sendable () -> Void

    init(
        onSelectModule: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void,
        onSelectComputeSlot: (@MainActor @Sendable (ComputeSlotID) -> Void)? = nil,
        readLiveComputeCostCU: (@MainActor @Sendable (ComputeSlotID) -> Double?)? = nil,
        onInlineAction: @escaping @MainActor @Sendable (StatusBarInlineActionKind) -> Void,
        onRetryError: @escaping @MainActor @Sendable () -> Void,
        onOpenMainWindow: @escaping @MainActor @Sendable () -> Void,
        onQuit: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onSelectModule = onSelectModule
        self.onSelectComputeSlot = onSelectComputeSlot
        self.readLiveComputeCostCU = readLiveComputeCostCU
        self.onInlineAction = onInlineAction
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
    var computeViewModel: ComputeViewModel?
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var probeRevealPhase: ProbingRevealPhase = .hidden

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
            compute: computeViewModel,
            isProbeRevealed: isProbeRevealed
        )

        let isLaunchError = snapshot.activeError?.isLaunchError ?? false
        let actions = StatusBarPopoverActions(
            onSelectModule: onSelectModule,
            onSelectComputeSlot: { [computeViewModel, onSelectModule] slotID in
                if let computeViewModel {
                    _ = computeViewModel.selectSlot(slotID)
                    if computeViewModel.activeRoute != .stage {
                        computeViewModel.returnToStageFromConfigCenter()
                    }
                }
                onSelectModule(.compute)
            },
            readLiveComputeCostCU: { [computeViewModel] slotID in
                computeViewModel?.liveBilledCostCU(for: slotID)
            },
            onInlineAction: { [proxySentinelViewModel, antigravityViewModel, l10n] kind in
                switch kind {
                case .probeProxy, .cancelProbeProxy, .probeProxyConfirmed:
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
                case .launchAntigravity:
                    antigravityViewModel.toggleLaunch(l10n: l10n)
                case .cancelLaunchAntigravity:
                    antigravityViewModel.cancelLaunch()
                }
            },
            onRetryError: { [antigravityViewModel, proxySentinelViewModel, l10n] in
                if isLaunchError {
                    antigravityViewModel.toggleLaunch(l10n: l10n)
                } else {
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
                }
            },
            onOpenMainWindow: onOpenMainWindow,
            onQuit: {
                SafeAppTermination.requestSafeTermination(reason: "status-bar-quit")
            }
        )

        MenuBarPopoverContentView(snapshot: snapshot, actions: actions)
            .preferredColorScheme(preferencesController.preferredColorScheme)
            .environment(
                \.himalayaTheme,
                HimalayaTheme(
                    palette: preferencesController.palette,
                    colorScheme: effectiveScheme,
                    increasedContrast: colorSchemeContrast == .increased
                )
            )
            .task(id: activeSweepRunID) {
                await updateProbeRevealPhase(for: activeSweepRunID)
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
        compute: ComputeViewModel? = nil,
        isProbeRevealed: Bool
    ) -> StatusBarPopoverSnapshot {
        let alertSnap = sentinel.alertSnapshot
        let launchError = antigravity.lastLaunchErrorMessage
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

        // P0-5: Read telemetry-free `compute.menuBarSummary` AT MOST ONCE per snapshot build.
        let computeSummary = compute?.menuBarSummary

        let modules: [StatusBarModulePulseItem] = WorkspaceModuleRegistry.primaryModules.map { descriptor in
            switch descriptor.id {
            case .proxy:
                return buildProxyRow(
                    title: descriptor.title(l10n: l10n),
                    proxyHub: proxyHub,
                    sentinel: sentinel,
                    alertSnap: alertSnap,
                    isProbeRevealed: isProbeRevealed,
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
            case .compute:
                return buildComputeRow(
                    title: descriptor.title(l10n: l10n),
                    compute: compute,
                    summary: computeSummary,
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

        let slotProjection = buildComputeSlotItems(summary: computeSummary, l10n: l10n, isDark: isDark)

        return StatusBarPopoverSnapshot(
            effectiveScheme: effectiveScheme,
            palette: palette,
            header: header,
            alert: alert,
            modules: modules,
            computeSlots: slotProjection.items,
            computeSlotsOverflowCount: slotProjection.overflowCount,
            computeSlotsOverflowLabel: slotProjection.overflowLabel,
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

        return StatusBarModulePulseItem(
            moduleID: .proxy,
            title: title,
            dotTone: dotTone,
            summaryText: summaryText,
            summaryTone: summaryTone,
            monospaced: monospaced,
            isDimmed: sentinel.isSweeping && isProbeRevealed,
            inlineAction: action,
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
        let isGateActive = antigravity.launchGateMachine.isBusy
        let isLaunching = antigravity.processState.isLaunching

        if !hasInstalledApp {
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .amber,
                summaryText: l10n.menuBarAntigravityNotInstalled,
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }

        if isGateActive || isLaunching {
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
                isDark: isDark
            )
        }

        switch antigravity.processState {
        case .running(let pid):
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .green,
                summaryText: "PID \(pid)",
                summaryTone: .neutral,
                monospaced: true,
                isDimmed: false,
                inlineAction: nil,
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
                isDark: isDark
            )
        case .notRunning:
            let launchDisabled = antigravity.isRunningDiagnostics || antigravity.isInstallingHomebrew
            return StatusBarModulePulseItem(
                moduleID: .antigravity,
                title: title,
                dotTone: .neutral,
                summaryText: l10n.menuBarAntigravityNotRunning,
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: StatusBarInlineAction(
                    kind: .launchAntigravity,
                    helpText: l10n.launchAntigravity,
                    isDisabled: launchDisabled
                ),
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

    private static func buildComputeRow(
        title: String,
        compute: ComputeViewModel?,
        summary: ComputeMenuBarSummary?,
        l10n: L10n,
        isDark: Bool
    ) -> StatusBarModulePulseItem {
        guard let compute, let summary else {
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: nil,
                summaryText: l10n.menuBarComputeIdle,
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }
        let activeMultiCount = summary.billingSlotCount + summary.sniperActiveSlotCount + summary.parkedSlotCount
        if activeMultiCount >= 2 || summary.activeRunningSlotCount >= 2 {
            let aggregateTone: StatusBarPulseTone = switch summary.sidebarBadgeTone {
            case .red: .red
            case .amber: .amber
            case .green: .green
            case .neutral: .accent
            case nil: .neutral
            }
            let activeNonStoppingCount = max(
                summary.activeRunningSlotCount,
                max(0, summary.billingSlotCount - summary.stoppingSlotCount)
            )
            let summaryText = l10n.menuBarComputeMultiSlotSummary(
                running: activeNonStoppingCount,
                stopping: summary.stoppingSlotCount,
                sniper: summary.sniperActiveSlotCount,
                parked: summary.parkedSlotCount,
                totalRateCU: summary.totalActiveRateCUPerHour
            )
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: aggregateTone,
                summaryText: summaryText,
                summaryTone: aggregateTone,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }

        let targetSlot = compute.slots.first(where: { $0.coordinatorPhase != .idle || $0.statusTone != nil }) ?? compute.selectedSlot
        let gpuLabel = (targetSlot.activeAllocationAccelerator ?? targetSlot.effectiveExecutionConfig.accelerator).cliFlagValue
        switch targetSlot.pipelineMachine.state {
        case .ready:
            let rateStr = "\(String(format: "%.1f", compute.currentRateCUPerHour(for: targetSlot.id))) \(l10n.computeCUPerHourUnit)"
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .green,
                summaryText: "\(gpuLabel) · \(rateStr)",
                summaryTone: .green,
                monospaced: true,
                isDimmed: false,
                inlineAction: nil,
                liveComputeCostSlotID: targetSlot.id,
                liveComputeCostPrefix: gpuLabel,
                isDark: isDark
            )
        case .channelUnavailable:
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .amber,
                summaryText: "\(gpuLabel) · \(l10n.menuBarComputeChannelUnavailable)",
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .workloadFailed(_, _, let reason, _):
            let statusCopy = (reason == .driveMountTimedOut) ? l10n.menuBarComputeDriveTimedOut : l10n.menuBarComputeWorkloadFailed
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .amber,
                summaryText: "\(gpuLabel) · \(statusCopy)",
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .recoveringTunnel:
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .amber,
                summaryText: l10n.menuBarComputeReconnecting,
                summaryTone: .amber,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .mountingDrive:
            let driveState = targetSlot.driveConsentMachine.state
            switch driveState {
            case .awaitingUserConsent, .linkExpired:
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: "\(gpuLabel) · \(l10n.menuBarComputeAwaitingDrive)",
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            case .verifyingMount:
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .accent,
                    summaryText: "\(gpuLabel) · \(l10n.computeDriveVerifyingBadge)",
                    summaryTone: .accent,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            default:
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .accent,
                    summaryText: "\(gpuLabel) · \(l10n.menuBarComputeStarting)",
                    summaryTone: .accent,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
        case .preflight, .allocating, .bootstrapping, .exposing, .reattaching:
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .accent,
                summaryText: "\(gpuLabel) · \(l10n.menuBarComputeStarting)",
                summaryTone: .accent,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .parkedForShuttle(_, let keepaliveActive, _):
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: keepaliveActive ? .accent : nil,
                summaryText: "\(gpuLabel) · \(keepaliveActive ? l10n.menuBarComputeShuttleKeepalive : l10n.menuBarComputeShuttleOffline)",
                summaryTone: keepaliveActive ? .accent : .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .handedOff(_, let toDeviceName, _):
            let displayDevice = toDeviceName.isEmpty ? l10n.computeShuttleOtherMacFallback : toDeviceName
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: nil,
                summaryText: l10n.menuBarComputeHandedOff(device: displayDevice),
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .windingDown, .canceling:
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .accent,
                summaryText: "\(gpuLabel) · \(l10n.menuBarComputeStopping)",
                summaryTone: .accent,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .sessionLost:
            let extCount = compute.externalSessionsOrdered.count
            if extCount > 0 {
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: l10n.computeExternalSummary(count: extCount, rateCU: compute.externalTotalCUPerHour, compact: true),
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .red,
                summaryText: l10n.menuBarComputeSessionLost,
                summaryTone: .red,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .failed:
            if targetSlot.sniperMachine.state.isActive {
                let retryState = targetSlot.sniperMachine.state
                let retryDetail: String = if case .armed = retryState {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying)"
                } else if retryState.currentAttempt > 0 {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying) (\(retryState.currentAttempt)/\(retryState.maxAttempts))"
                } else {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying)"
                }
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: retryDetail,
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
            let extCount = compute.externalSessionsOrdered.count
            if extCount > 0 {
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: l10n.computeExternalSummary(count: extCount, rateCU: compute.externalTotalCUPerHour, compact: true),
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: .red,
                summaryText: l10n.menuBarComputeFailed,
                summaryTone: .red,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        case .idle, .receipt:
            if targetSlot.sniperMachine.state.isActive {
                let retryState = targetSlot.sniperMachine.state
                let sniperDetail: String = if case .armed = retryState {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying)"
                } else if retryState.currentAttempt > 0 {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying) (\(retryState.currentAttempt)/\(retryState.maxAttempts))"
                } else {
                    "\(gpuLabel) · \(l10n.menuBarComputeAutoRetrying)"
                }
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: sniperDetail,
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
            let extCount = compute.externalSessionsOrdered.count
            if extCount > 0 {
                return StatusBarModulePulseItem(
                    moduleID: .compute,
                    title: title,
                    dotTone: .amber,
                    summaryText: l10n.computeExternalSummary(count: extCount, rateCU: compute.externalTotalCUPerHour, compact: true),
                    summaryTone: .amber,
                    monospaced: false,
                    isDimmed: false,
                    inlineAction: nil,
                    isDark: isDark
                )
            }
            return StatusBarModulePulseItem(
                moduleID: .compute,
                title: title,
                dotTone: nil,
                summaryText: l10n.menuBarComputeIdle,
                summaryTone: .neutral,
                monospaced: false,
                isDimmed: false,
                inlineAction: nil,
                isDark: isDark
            )
        }
    }

    private static func buildComputeSlotItems(
        summary: ComputeMenuBarSummary?,
        l10n: L10n,
        isDark: Bool
    ) -> (items: [StatusBarComputeSlotItem], overflowCount: Int, overflowLabel: String?) {
        guard let summary, summary.totalSlotCount >= 2 else { return ([], 0, nil) }
        let relevantTabs = summary.slotTabs.filter { tab in
            tab.isBilling || tab.isSniperActive || tab.isParkedForShuttle || tab.phase == .starting || tab.isStopping || tab.statusTone == .red
        }
        guard !relevantTabs.isEmpty else { return ([], 0, nil) }

        let visibleLimit = 4
        let overflowCount = max(0, relevantTabs.count - visibleLimit)
        let overflowLabel = overflowCount > 0 ? l10n.menuBarComputeSlotsOverflow(count: overflowCount) : nil
        let items = relevantTabs.prefix(visibleLimit).map { tab in
            let tone: StatusBarPulseTone? = switch tab.statusTone {
            case .green: .green
            case .amber: .amber
            case .red: .red
            case .neutral: .accent
            case nil: nil
            }
            // Deduplicate GPU name: left label already shows `Alias · GPU`, so right meta stays crisp.
            let metaText: String = if tab.isAwaitingDriveConsent {
                l10n.computeSlotMetaAwaitingDrive
            } else if tab.isDriveMountTimedOut {
                l10n.computeSlotMetaDriveTimedOut
            } else if tab.isRunning {
                ":\(tab.localPort)"
            } else if tab.isStopping {
                l10n.computeSlotMetaStopping
            } else if tab.phase == .starting {
                l10n.computeSlotMetaStarting
            } else if tab.isParkedForShuttle {
                l10n.menuBarComputeSlotMetaParked
            } else if tab.isSniperActive {
                l10n.menuBarComputeSlotMetaSniping
            } else if tab.has412ConcurrencyHint {
                l10n.computeSlotMeta412
            } else if tab.statusTone == .red {
                l10n.menuBarComputeSlotMetaFailed
            } else {
                ":\(tab.localPort)"
            }
            return StatusBarComputeSlotItem(
                slotID: tab.id,
                label: "\(tab.displayAlias) · \(tab.accelerator.cliFlagValue)",
                metaText: metaText,
                accountBadge: tab.accountBadge,
                dotTone: tone,
                helpText: l10n.menuBarComputeSlotSelectHelp(alias: tab.displayAlias),
                isDark: isDark
            )
        }
        return (items, overflowCount, overflowLabel)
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

                // Zone 2 · Single Quiet Sanctuary Modular Workbench Pulse List
                StatusBarModulePulseCardView(
                    modules: snapshot.modules,
                    computeSlots: snapshot.computeSlots,
                    computeSlotsOverflowLabel: snapshot.computeSlotsOverflowLabel,
                    isDark: isDark,
                    onSelectModule: actions.onSelectModule,
                    onSelectComputeSlot: actions.onSelectComputeSlot,
                    readLiveComputeCostCU: actions.readLiveComputeCostCU,
                    onInlineAction: actions.onInlineAction
                )
                .equatable()
                .padding(.top, 14)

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

// MARK: - Zone 2: Extensible Quiet Sanctuary Module Pulse List Card

private struct StatusBarModulePulseCardView: View, Equatable {
    let modules: [StatusBarModulePulseItem]
    let computeSlots: [StatusBarComputeSlotItem]
    let computeSlotsOverflowLabel: String?
    let isDark: Bool
    let onSelectModule: @MainActor @Sendable (WorkspaceModuleID) -> Void
    let onSelectComputeSlot: (@MainActor @Sendable (ComputeSlotID) -> Void)?
    let readLiveComputeCostCU: (@MainActor @Sendable (ComputeSlotID) -> Double?)?
    let onInlineAction: @MainActor @Sendable (StatusBarInlineActionKind) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    nonisolated static func == (lhs: StatusBarModulePulseCardView, rhs: StatusBarModulePulseCardView) -> Bool {
        lhs.modules == rhs.modules
            && lhs.computeSlots == rhs.computeSlots
            && lhs.computeSlotsOverflowLabel == rhs.computeSlotsOverflowLabel
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let lastID = modules.last?.id
        let selectHandler = onSelectModule
        let selectSlotHandler = onSelectComputeSlot
        let liveCostReader = readLiveComputeCostCU
        let inlineHandler = onInlineAction
        let slots = computeSlots
        let overflowLabel = computeSlotsOverflowLabel

        VStack(spacing: 0) {
            ForEach(modules) { @Sendable item in
                let hasSubSlots = (item.moduleID == .compute && !slots.isEmpty)
                StatusBarModulePulseRowView(
                    item: item,
                    showsBottomDivider: item.id != lastID && !hasSubSlots,
                    readLiveComputeCostCU: liveCostReader,
                    onSelect: selectHandler,
                    onInlineAction: inlineHandler
                )
                .equatable()

                if hasSubSlots {
                    StatusBarComputeSlotsSubListView(
                        slots: slots,
                        overflowLabel: overflowLabel,
                        showsBottomDivider: item.id != lastID,
                        isDark: isDark,
                        onSelectSlot: { slotID in
                            if let selectSlotHandler {
                                selectSlotHandler(slotID)
                            } else {
                                selectHandler(.compute)
                            }
                        },
                        onSelectOverflow: {
                            selectHandler(.compute)
                        }
                    )
                    .equatable()
                }
            }
        }
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
    }
}

/// DisplayLink-safe per-slot compact sub-list rendered under the Compute pulse row when 2+ slots exist.
private struct StatusBarComputeSlotsSubListView: View, Equatable {
    let slots: [StatusBarComputeSlotItem]
    let overflowLabel: String?
    let showsBottomDivider: Bool
    let isDark: Bool
    let onSelectSlot: @MainActor @Sendable (ComputeSlotID) -> Void
    let onSelectOverflow: @MainActor @Sendable () -> Void

    nonisolated init(
        slots: [StatusBarComputeSlotItem],
        overflowLabel: String?,
        showsBottomDivider: Bool,
        isDark: Bool,
        onSelectSlot: @escaping @MainActor @Sendable (ComputeSlotID) -> Void,
        onSelectOverflow: @escaping @MainActor @Sendable () -> Void
    ) {
        self.slots = slots
        self.overflowLabel = overflowLabel
        self.showsBottomDivider = showsBottomDivider
        self.isDark = isDark
        self.onSelectSlot = onSelectSlot
        self.onSelectOverflow = onSelectOverflow
    }

    nonisolated static func == (lhs: StatusBarComputeSlotsSubListView, rhs: StatusBarComputeSlotsSubListView) -> Bool {
        lhs.slots == rhs.slots
            && lhs.overflowLabel == rhs.overflowLabel
            && lhs.showsBottomDivider == rhs.showsBottomDivider
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let selectHandler = onSelectSlot
        let overflowHandler = onSelectOverflow
        VStack(spacing: 0) {
            ForEach(slots) { @Sendable slot in
                StatusBarComputeSlotRowView(slot: slot, onSelect: selectHandler)
                    .equatable()
            }
            if let overflowLabel {
                StatusBarComputeSlotsOverflowRowView(
                    label: overflowLabel,
                    isDark: isDark,
                    onTap: overflowHandler
                )
                .equatable()
            }
            if showsBottomDivider {
                Rectangle()
                    .fill(HimalayaColor.shellDivider(isDark))
                    .frame(height: 1)
                    .padding(.leading, 38)
                    .padding(.trailing, 12)
                    .accessibilityHidden(true)
            }
        }
        .padding(.bottom, 4)
    }
}

private struct StatusBarComputeSlotsOverflowRowView: View, Equatable {
    let label: String
    let isDark: Bool
    let onTap: @MainActor @Sendable () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    nonisolated init(label: String, isDark: Bool, onTap: @escaping @MainActor @Sendable () -> Void) {
        self.label = label
        self.isDark = isDark
        self.onTap = onTap
    }

    nonisolated static func == (lhs: StatusBarComputeSlotsOverflowRowView, rhs: StatusBarComputeSlotsOverflowRowView) -> Bool {
        lhs.label == rhs.label && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button {
            HimalayaHaptics.tap()
            onTap()
        } label: {
            HStack(spacing: 6) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                Spacer(minLength: 6)
                HimalayaIcon("chevron.right", size: 9)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark).opacity(0.75))
                    .accessibilityHidden(true)
            }
            .padding(.leading, 38)
            .padding(.trailing, 14)
            .frame(height: 24)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct StatusBarComputeSlotRowView: View, Equatable {
    let slot: StatusBarComputeSlotItem
    let onSelect: @MainActor @Sendable (ComputeSlotID) -> Void

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        slot: StatusBarComputeSlotItem,
        onSelect: @escaping @MainActor @Sendable (ComputeSlotID) -> Void
    ) {
        self.slot = slot
        self.onSelect = onSelect
    }

    nonisolated static func == (lhs: StatusBarComputeSlotRowView, rhs: StatusBarComputeSlotRowView) -> Bool {
        lhs.slot == rhs.slot
    }

    var body: some View {
        let isDark = slot.isDark
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            onSelect(slot.slotID)
        } label: {
            HStack(spacing: 6) {
                if let dotTone = slot.dotTone {
                    Circle()
                        .fill(resolvedToneColor(dotTone, isDark: isDark, accent: theme.accent))
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                } else {
                    Circle()
                        .strokeBorder(HimalayaColor.textTertiary(isDark).opacity(0.6), lineWidth: 1)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                }

                Text(slot.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if let badge = slot.accountBadge {
                    Text(badge)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(theme.accent.opacity(isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }

                Spacer(minLength: 6)

                Text(verbatim: slot.metaText)
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
            }
            .padding(.leading, 38)
            .padding(.trailing, 14)
            .frame(height: 26)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .overlay(
                HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                    .padding(.horizontal, 6)
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .help(slot.helpText)
        .accessibilityLabel("\(slot.label), \(slot.metaText)")
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }
}

/// Single extensible 46pt module pulse row (DisplayLink-safe `nonisolated init`).
private struct StatusBarModulePulseRowView: View, Equatable {
    let item: StatusBarModulePulseItem
    let showsBottomDivider: Bool
    let readLiveComputeCostCU: (@MainActor @Sendable (ComputeSlotID) -> Double?)?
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
        readLiveComputeCostCU: (@MainActor @Sendable (ComputeSlotID) -> Double?)? = nil,
        onSelect: @escaping @MainActor @Sendable (WorkspaceModuleID) -> Void,
        onInlineAction: @escaping @MainActor @Sendable (StatusBarInlineActionKind) -> Void
    ) {
        self.item = item
        self.showsBottomDivider = showsBottomDivider
        self.readLiveComputeCostCU = readLiveComputeCostCU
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

                            if let slotID = item.liveComputeCostSlotID,
                               let prefix = item.liveComputeCostPrefix,
                               let readLiveComputeCostCU
                            {
                                StatusBarComputeLiveCostLeaf(
                                    prefix: prefix,
                                    fallbackText: item.summaryText,
                                    slotID: slotID,
                                    readCostCU: readLiveComputeCostCU,
                                    color: summaryColor
                                )
                            } else if item.monospaced {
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

                // Right spine: uniform 28pt slot (either micro-action button or quiet navigation chevron)
                if let action = item.inlineAction {
                    StatusBarInlineActionButton(
                        action: action,
                        isDark: isDark,
                        onTrigger: { onInlineAction(action.kind) }
                    )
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

/// Pure 1Hz leaf text isolating single-slot live CU cost observation away from `MenuBarPopoverContainerView`.
private struct StatusBarComputeLiveCostLeaf: View {
    let prefix: String
    let fallbackText: String
    let slotID: ComputeSlotID
    let readCostCU: @MainActor @Sendable (ComputeSlotID) -> Double?
    let color: Color

    var body: some View {
        let displayText: String = if let costCU = readCostCU(slotID) {
            "\(prefix) · \(String(format: "%.2f CU", costCU))"
        } else {
            fallbackText
        }
        Text(verbatim: displayText)
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

private struct StatusBarInlineActionButton: View {
    let action: StatusBarInlineAction
    let isDark: Bool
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
            case .cancelProbeProxy, .cancelLaunchAntigravity:
                return (
                    "xmark",
                    red,
                    red.opacity(effectiveHovered ? (isDark ? 0.24 : 0.16) : (isDark ? 0.15 : 0.10))
                )
            case .probeProxyConfirmed:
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
            }
        }()

        Button(action: trigger) {
            HimalayaIcon(symbolName, size: 11.5)
                .foregroundStyle(fgColor)
                .frame(width: 28, height: 28)
                .background(bgColor, in: shape)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .frame(width: 34, height: 44)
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
