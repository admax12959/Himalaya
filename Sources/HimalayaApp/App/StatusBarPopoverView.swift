import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Immutable Equatable Snapshot Projections (Zero-Waste Observation Isolation)

internal struct StatusBarHeaderData: Equatable, Sendable {
    let egressLabel: String
    let hasVerifiedEgress: Bool
    let severity: ProxySentinelSeverity
    let hasActiveError: Bool
    let isDark: Bool

    var showsHealthyGreenDot: Bool {
        severity == .healthy && hasVerifiedEgress && !hasActiveError
    }
}

internal struct StatusBarAlertData: Equatable, Sendable {
    let severity: ProxySentinelSeverity
    let title: String
    let isDark: Bool
}

internal struct StatusBarTargetCellData: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let valueText: String
    let status: ProbeTargetStatus?
    let isProbingDimmed: Bool
    let isDark: Bool
}

internal struct StatusBarEnvironmentData: Equatable, Sendable {
    let ipv6ValueText: String
    let ipv6Status: IPv6LeakStatus
    let timezoneTitle: String
    let timezoneValueText: String
    let isTimezoneMismatched: Bool
    let isDark: Bool
}

internal enum StatusBarDirectLaunchVisualKind: Equatable, Sendable {
    case running
    case launching
    case notInstalled
    case notRunning
}

internal struct StatusBarDirectLaunchData: Equatable, Sendable {
    let title: String
    let valueText: String
    let kind: StatusBarDirectLaunchVisualKind
    let monospaced: Bool
    let isDark: Bool
}

internal struct StatusBarErrorData: Equatable, Sendable {
    let summary: String
    let copyHelpText: String
    let retryTitle: String
    let isRetrying: Bool
    let isLaunchError: Bool
}

internal enum StatusBarActionLaunchMode: Equatable, Sendable {
    /// Antigravity is already running: hide launch button and let Probe span full width.
    case hiddenAlreadyRunning
    /// Launch gate or process startup in-flight: show subtle destructive Cancel Launch CTA.
    case cancelLaunch
    /// Antigravity not running: show accent Launch Antigravity CTA.
    case launch(isDisabled: Bool)
}

internal struct StatusBarActionBarData: Equatable, Sendable {
    let testLabel: String
    let cancelLabel: String
    let confirmedLabel: String
    let launchLabel: String
    let cancelLaunchLabel: String
    let isProbing: Bool
    let isCancelingProbe: Bool
    let isProbeConfirmed: Bool
    let launchMode: StatusBarActionLaunchMode
}

internal struct StatusBarFooterData: Equatable, Sendable {
    let configureProxyLabel: String
    let configureProxyHelp: String
    let openMainWindowLabel: String
    let quitLabel: String
    let isDark: Bool
}

internal struct StatusBarPopoverSnapshot: Equatable, Sendable {
    let effectiveScheme: ColorScheme
    let palette: AccentPalette
    let header: StatusBarHeaderData
    let alert: StatusBarAlertData?
    let targets: [StatusBarTargetCellData]
    let environment: StatusBarEnvironmentData
    let directLaunch: StatusBarDirectLaunchData
    let activeError: StatusBarErrorData?
    let actionBar: StatusBarActionBarData
    let footer: StatusBarFooterData

    var isDark: Bool { effectiveScheme == .dark }
}

internal struct StatusBarPopoverActions: Sendable {
    let onToggleProbe: @MainActor @Sendable () -> Void
    let onLaunch: @MainActor @Sendable () -> Void
    let onCancelLaunch: @MainActor @Sendable () -> Void
    let onRetryError: @MainActor @Sendable () -> Void
    let onOpenProxyConfig: @MainActor @Sendable () -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void
    let onQuit: @MainActor @Sendable () -> Void
}

// MARK: - Thin Observable Adapter (Reads Minimal Fields Only)

internal struct MenuBarPopoverContainerView: View {
    @Bindable var preferencesController: AppPreferencesController
    @Bindable var proxyHubViewModel: ProxyHubViewModel
    @Bindable var proxySentinelViewModel: ProxySentinelViewModel
    @Bindable var antigravityViewModel: AntigravityViewModel
    let onOpenMainWindow: @MainActor @Sendable () -> Void
    let onOpenProxyConfig: @MainActor @Sendable () -> Void

    @Environment(\.colorScheme) private var systemScheme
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
            isProbeRevealed: isProbeRevealed
        )

        let isLaunchError = snapshot.activeError?.isLaunchError ?? false
        let actions = StatusBarPopoverActions(
            onToggleProbe: { [proxySentinelViewModel, l10n] in
                proxySentinelViewModel.toggleSweep(l10n: l10n)
            },
            onLaunch: { [antigravityViewModel, l10n] in
                antigravityViewModel.toggleLaunch(l10n: l10n)
            },
            onCancelLaunch: { [antigravityViewModel] in
                antigravityViewModel.cancelLaunch()
            },
            onRetryError: { [antigravityViewModel, proxySentinelViewModel, l10n] in
                if isLaunchError {
                    antigravityViewModel.toggleLaunch(l10n: l10n)
                } else {
                    proxySentinelViewModel.toggleSweep(l10n: l10n)
                }
            },
            onOpenProxyConfig: onOpenProxyConfig,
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
        isProbeRevealed: Bool
    ) -> StatusBarPopoverSnapshot {
        let alertSnap = sentinel.alertSnapshot
        let launchError = antigravity.lastLaunchErrorMessage
        let activeErrorMessage = launchError ?? proxyHub.activeErrorMessage
        let hasActiveError = (activeErrorMessage?.isEmpty == false)

        let lastEgress = sentinel.lastEgress
        let egressLabel: String = {
            if let egress = lastEgress, let country = egress.countryCode {
                return "\(country) · \(egress.maskedIP)"
            }
            return proxyHub.endpointDisplayString()
        }()

        let header = StatusBarHeaderData(
            egressLabel: egressLabel,
            hasVerifiedEgress: lastEgress != nil,
            severity: alertSnap.severity,
            hasActiveError: hasActiveError,
            isDark: isDark
        )

        let alert: StatusBarAlertData? = {
            guard let cause = alertSnap.primaryCause,
                  alertSnap.severity == .critical || alertSnap.severity == .warning
            else {
                return nil
            }
            return StatusBarAlertData(
                severity: alertSnap.severity,
                title: l10n.sentinelAlertBannerTitle(for: cause),
                isDark: isDark
            )
        }()

        let targets: [StatusBarTargetCellData] = sentinel.enabledTargets.prefix(4).map { target in
            let sample = sentinel.latestSampleByTargetID[target.id]
            let valueText: String = {
                guard let sample else { return "—" }
                switch sample.status {
                case .ok, .highLatency:
                    return sample.latencyMs.map { HimalayaLatencyCapsule.formatLatencyMs($0) } ?? "—"
                case .restricted:
                    return l10n.sentinelStatusRestricted
                case .unreachable:
                    return l10n.sentinelStatusUnreachable
                }
            }()
            let isProbing = sentinel.isProbingTarget(target.id)
            return StatusBarTargetCellData(
                id: target.id,
                name: target.name,
                valueText: valueText,
                status: sample?.status,
                isProbingDimmed: isProbing && isProbeRevealed,
                isDark: isDark
            )
        }

        let ipv6Status = sentinel.leakTruthState.ipv6
        let tzReport = sentinel.timezoneReport
        let tzValueText: String
        let tzMismatched: Bool
        switch tzReport.status {
        case .untested:
            tzValueText = l10n.sentinelTimezoneUntested
            tzMismatched = false
        case .unavailable:
            tzValueText = l10n.sentinelTimezoneUnavailable
            tzMismatched = false
        case .aligned:
            tzValueText = l10n.menuBarTimezoneAlignedShort
            tzMismatched = false
        case .mismatched(let hours):
            tzValueText = l10n.sentinelTimezoneDeltaBadge(hours: hours)
            tzMismatched = true
        }

        let environment = StatusBarEnvironmentData(
            ipv6ValueText: Self.stripLeadingIPv6Prefix(l10n.sentinelLeakIPv6StatusTitle(ipv6Status)),
            ipv6Status: ipv6Status,
            timezoneTitle: l10n.menuBarTimezoneShortTitle,
            timezoneValueText: tzValueText,
            isTimezoneMismatched: tzMismatched,
            isDark: isDark
        )

        let isGateActive = antigravity.launchGateMachine.isBusy
        let isLaunching = antigravity.processState.isLaunching
        let isRunning = antigravity.processState.isRunning
        let hasInstalledApp = !antigravity.discoveredApps.isEmpty

        let directLaunch: StatusBarDirectLaunchData = {
            if !hasInstalledApp {
                return StatusBarDirectLaunchData(
                    title: l10n.menuBarAntigravityTitle,
                    valueText: l10n.menuBarAntigravityNotInstalled,
                    kind: .notInstalled,
                    monospaced: false,
                    isDark: isDark
                )
            }
            if isGateActive || isLaunching {
                return StatusBarDirectLaunchData(
                    title: l10n.menuBarAntigravityTitle,
                    valueText: l10n.menuBarAntigravityLaunching,
                    kind: .launching,
                    monospaced: false,
                    isDark: isDark
                )
            }
            switch antigravity.processState {
            case .running(let pid):
                return StatusBarDirectLaunchData(
                    title: l10n.menuBarAntigravityTitle,
                    valueText: l10n.menuBarAntigravityRunning(pid: pid),
                    kind: .running,
                    monospaced: true,
                    isDark: isDark
                )
            case .launching:
                return StatusBarDirectLaunchData(
                    title: l10n.menuBarAntigravityTitle,
                    valueText: l10n.menuBarAntigravityLaunching,
                    kind: .launching,
                    monospaced: false,
                    isDark: isDark
                )
            case .notRunning:
                return StatusBarDirectLaunchData(
                    title: l10n.menuBarAntigravityTitle,
                    valueText: l10n.menuBarAntigravityNotRunning,
                    kind: .notRunning,
                    monospaced: false,
                    isDark: isDark
                )
            }
        }()

        let activeError: StatusBarErrorData? = {
            guard let activeErrorMessage, !activeErrorMessage.isEmpty else { return nil }
            let isLaunchErr = (launchError != nil)
            let isRetrying = isLaunchErr
                ? (antigravity.isBusy || isRunning)
                : sentinel.isSweeping
            return StatusBarErrorData(
                summary: activeErrorMessage,
                copyHelpText: l10n.copyError,
                retryTitle: l10n.retry,
                isRetrying: isRetrying,
                isLaunchError: isLaunchErr
            )
        }()

        let launchMode: StatusBarActionLaunchMode = {
            if isGateActive || isLaunching {
                return .cancelLaunch
            }
            if isRunning {
                return .hiddenAlreadyRunning
            }
            let disabled = !hasInstalledApp
                || antigravity.isRunningDiagnostics
                || antigravity.isInstallingHomebrew
            return .launch(isDisabled: disabled)
        }()

        let actionBar = StatusBarActionBarData(
            testLabel: l10n.menuBarTestProxy,
            cancelLabel: l10n.cancel,
            confirmedLabel: l10n.sentinelSweepCompletedShort,
            launchLabel: l10n.launchAntigravity,
            cancelLaunchLabel: l10n.cancelLaunchAntigravity,
            isProbing: sentinel.isSweeping,
            isCancelingProbe: isProbeRevealed,
            isProbeConfirmed: sentinel.confirmBadge == .sweep && !sentinel.isSweeping,
            launchMode: launchMode
        )

        let footer = StatusBarFooterData(
            configureProxyLabel: l10n.sentinelConfigureProxy,
            configureProxyHelp: l10n.sentinelConfigureProxyHelp,
            openMainWindowLabel: l10n.openHimalaya,
            quitLabel: l10n.quitHimalaya,
            isDark: isDark
        )

        return StatusBarPopoverSnapshot(
            effectiveScheme: effectiveScheme,
            palette: palette,
            header: header,
            alert: alert,
            targets: targets,
            environment: environment,
            directLaunch: directLaunch,
            activeError: activeError,
            actionBar: actionBar,
            footer: footer
        )
    }

    /// Removes a redundant leading `"IPv6"` prefix when rendering next to the dedicated `"IPv6"` key label.
    nonisolated static func stripLeadingIPv6Prefix(_ text: String) -> String {
        guard text.hasPrefix("IPv6") else { return text }
        var remainder = text.dropFirst(4)
        while let first = remainder.first, first == " " || first == "-" || first == ":" {
            remainder = remainder.dropFirst()
        }
        return remainder.isEmpty ? text : String(remainder)
    }
}

// MARK: - Pure Spatial Popover Root View (ViewModel-Free, Offscreen-Testable)

internal struct MenuBarPopoverContentView: View, Equatable {
    static let popoverWidth: CGFloat = 360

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
                // Tier 1 · Header + Conditional Borderless Alert Strip
                VStack(alignment: .leading, spacing: HimalayaSpacing.sm) {
                    StatusBarHeaderView(data: snapshot.header)
                        .equatable()

                    if let alert = snapshot.alert {
                        StatusBarAlertBannerView(data: alert)
                            .equatable()
                            .transition(.opacity)
                    }
                }
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: hasAlert)

                // Tier 2 · Single Quiet Sanctuary Status Card
                StatusBarSanctuaryCardView(
                    targets: snapshot.targets,
                    environment: snapshot.environment,
                    directLaunch: snapshot.directLaunch,
                    isDark: isDark
                )
                .equatable()
                .padding(.top, HimalayaSpacing.lg)

                // Tier 2.5 · Temporary Error Card (Only When Active)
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

                // Tier 3 · Primary Action Row (34pt visual inside 44pt hit target -> 11 + 5 = 16pt optical gap)
                StatusBarActionRowView(
                    data: snapshot.actionBar,
                    onToggleProbe: actions.onToggleProbe,
                    onLaunch: actions.onLaunch,
                    onCancelLaunch: actions.onCancelLaunch
                )
                .equatable()
                .padding(.top, 11)
            }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: hasError)
            .padding(.top, HimalayaSpacing.lg)
            .padding(.horizontal, HimalayaSpacing.lg)
            .padding(.bottom, 11)

            // Tier 4 · Full-Bleed Utility Footer (1px full-width shellDivider + borderless 44pt actions)
            StatusBarUtilityFooterView(
                data: snapshot.footer,
                onOpenProxyConfig: actions.onOpenProxyConfig,
                onOpenMainWindow: actions.onOpenMainWindow,
                onQuit: actions.onQuit
            )
            .equatable()
            .padding(.bottom, HimalayaSpacing.xxs)
        }
        .frame(width: Self.popoverWidth)
        .background(HimalayaColor.canvas(isDark).ignoresSafeArea())
    }
}

// MARK: - Tier 1: Borderless Header

private struct StatusBarHeaderView: View, Equatable {
    let data: StatusBarHeaderData

    var body: some View {
        let dotColor: Color = {
            if data.showsHealthyGreenDot {
                return HimalayaColor.statusGreen(data.isDark)
            }
            switch data.severity {
            case .warning:
                return HimalayaColor.statusAmber(data.isDark)
            case .critical:
                return HimalayaColor.statusRed(data.isDark)
            case .healthy, .neutral:
                return HimalayaColor.textTertiary(data.isDark)
            }
        }()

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

                Text(verbatim: data.egressLabel)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(data.isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement(children: .combine)
        }
        .frame(height: 28)
    }
}

// MARK: - Tier 1.5: Borderless Conditional Alert Strip

private struct StatusBarAlertBannerView: View, Equatable {
    let data: StatusBarAlertData

    var body: some View {
        let isCritical = data.severity == .critical
        let tint = isCritical
            ? HimalayaColor.statusRed(data.isDark)
            : HimalayaColor.statusAmber(data.isDark)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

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
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(data.isDark ? 0.14 : 0.08), in: shape)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Tier 2: Single Quiet Sanctuary Status Card

private struct StatusBarSanctuaryCardView: View, Equatable {
    let targets: [StatusBarTargetCellData]
    let environment: StatusBarEnvironmentData
    let directLaunch: StatusBarDirectLaunchData
    let isDark: Bool

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    nonisolated static func == (lhs: StatusBarSanctuaryCardView, rhs: StatusBarSanctuaryCardView) -> Bool {
        lhs.targets == rhs.targets
            && lhs.environment == rhs.environment
            && lhs.directLaunch == rhs.directLaunch
            && lhs.isDark == rhs.isDark
    }

    var body: some View {
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            if !targets.isEmpty {
                StatusBarTargetGridView(targets: targets)
                    .equatable()
                    .padding(.horizontal, HimalayaSpacing.md)
                    .padding(.vertical, HimalayaSpacing.sm)

                insetHairline
            }

            StatusBarEnvironmentRowView(data: environment)
                .equatable()
                .padding(.horizontal, HimalayaSpacing.md)
                .padding(.vertical, 9)

            insetHairline

            StatusBarDirectLaunchRowView(data: directLaunch)
                .equatable()
                .padding(.horizontal, HimalayaSpacing.md)
                .padding(.vertical, HimalayaSpacing.xs)
        }
        .background(HimalayaColor.cardSurface(isDark), in: shape)
        .overlay(
            shape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
    }

    private var insetHairline: some View {
        Rectangle()
            .fill(HimalayaColor.shellDivider(isDark))
            .frame(height: 1)
            .padding(.horizontal, HimalayaSpacing.md)
            .accessibilityHidden(true)
    }
}

private struct StatusBarTargetGridView: View, Equatable {
    let targets: [StatusBarTargetCellData]

    var body: some View {
        VStack(spacing: 2) {
            if !targets.isEmpty {
                HStack(spacing: 14) {
                    StatusBarTargetCellView(cell: targets[0])
                        .equatable()
                    if targets.count > 1 {
                        StatusBarTargetCellView(cell: targets[1])
                            .equatable()
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: 28)
                            .accessibilityHidden(true)
                    }
                }
            }

            if targets.count > 2 {
                HStack(spacing: 14) {
                    StatusBarTargetCellView(cell: targets[2])
                        .equatable()
                    if targets.count > 3 {
                        StatusBarTargetCellView(cell: targets[3])
                            .equatable()
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: 28)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }
}

private struct StatusBarTargetCellView: View, Equatable {
    let cell: StatusBarTargetCellData

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: StatusBarTargetCellView, rhs: StatusBarTargetCellView) -> Bool {
        lhs.cell == rhs.cell
    }

    var body: some View {
        let dotColor: Color = switch cell.status {
        case .ok:
            HimalayaColor.statusGreen(cell.isDark)
        case .highLatency:
            HimalayaColor.statusAmber(cell.isDark)
        case .restricted, .unreachable:
            HimalayaColor.statusRed(cell.isDark)
        case .none:
            HimalayaColor.textTertiary(cell.isDark)
        }

        let valueColor: Color = switch cell.status {
        case .ok, .none:
            HimalayaColor.textSecondary(cell.isDark)
        case .highLatency:
            HimalayaColor.statusAmber(cell.isDark)
        case .restricted, .unreachable:
            HimalayaColor.statusRed(cell.isDark)
        }

        HStack(spacing: 5) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)

            Text(verbatim: cell.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(cell.isDark))
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 4)

            Text(verbatim: cell.valueText)
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .frame(minWidth: 46, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
                .opacity(cell.isProbingDimmed ? 0.42 : 1.0)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: cell.isProbingDimmed)
                .lineLimit(1)
        }
        .frame(height: 28)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct StatusBarEnvironmentRowView: View, Equatable {
    let data: StatusBarEnvironmentData

    var body: some View {
        let ipv6Color: Color = switch data.ipv6Status {
        case .leaked:
            HimalayaColor.statusRed(data.isDark)
        case .localInterfaceExposed, .inconclusive:
            HimalayaColor.statusAmber(data.isDark)
        case .verifiedClean:
            HimalayaColor.statusGreen(data.isDark)
        case .untested, .passiveNoLocalIPv6, .unavailable:
            HimalayaColor.textSecondary(data.isDark)
        }

        let tzColor: Color = data.isTimezoneMismatched
            ? HimalayaColor.statusAmber(data.isDark)
            : HimalayaColor.textSecondary(data.isDark)

        HStack(spacing: HimalayaSpacing.sm) {
            HStack(spacing: 4) {
                Text(verbatim: "IPv6")
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(data.isDark))
                    .fixedSize(horizontal: true, vertical: false)

                Text(verbatim: data.ipv6ValueText)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(ipv6Color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: HimalayaSpacing.sm)

            HStack(spacing: 4) {
                Text(verbatim: data.timezoneTitle)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(HimalayaColor.textTertiary(data.isDark))
                    .fixedSize(horizontal: true, vertical: false)

                Text(verbatim: data.timezoneValueText)
                    .font(.system(size: 11, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(tzColor)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

private struct StatusBarDirectLaunchRowView: View, Equatable {
    let data: StatusBarDirectLaunchData

    @Environment(\.himalayaTheme) private var theme

    nonisolated static func == (lhs: StatusBarDirectLaunchRowView, rhs: StatusBarDirectLaunchRowView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let dotColor: Color = switch data.kind {
        case .running:
            HimalayaColor.statusGreen(data.isDark)
        case .launching:
            theme.accent
        case .notInstalled:
            HimalayaColor.statusAmber(data.isDark)
        case .notRunning:
            HimalayaColor.textTertiary(data.isDark)
        }

        let valueColor: Color = switch data.kind {
        case .running:
            HimalayaColor.textPrimary(data.isDark)
        case .launching:
            theme.accent
        case .notInstalled, .notRunning:
            HimalayaColor.textSecondary(data.isDark)
        }

        HStack(spacing: HimalayaSpacing.sm) {
            Text(data.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(data.isDark))
                .lineLimit(1)

            Spacer(minLength: HimalayaSpacing.sm)

            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                if data.monospaced {
                    Text(verbatim: data.valueText)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                        .lineLimit(1)
                } else {
                    Text(data.valueText)
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(valueColor)
                        .lineLimit(1)
                }
            }
        }
        .frame(height: 28)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Tier 3: Primary Action Row (Zero Redundant Disabled Running CTA)

private struct StatusBarActionRowView: View, Equatable {
    let data: StatusBarActionBarData
    let onToggleProbe: @MainActor @Sendable () -> Void
    let onLaunch: @MainActor @Sendable () -> Void
    let onCancelLaunch: @MainActor @Sendable () -> Void

    nonisolated static func == (lhs: StatusBarActionRowView, rhs: StatusBarActionRowView) -> Bool {
        lhs.data == rhs.data
    }

    var body: some View {
        let isSingleFullWidth = (data.launchMode == .hiddenAlreadyRunning)

        HStack(spacing: HimalayaSpacing.sm) {
            MenuBarProbeActionButton(
                testLabel: data.testLabel,
                cancelLabel: data.cancelLabel,
                confirmedLabel: data.confirmedLabel,
                isProbing: data.isProbing,
                isCancelingMode: data.isCancelingProbe,
                isConfirmed: data.isProbeConfirmed,
                fullWidth: isSingleFullWidth,
                action: onToggleProbe
            )

            switch data.launchMode {
            case .hiddenAlreadyRunning:
                EmptyView()

            case .cancelLaunch:
                HimalayaDestructiveButton(
                    data.cancelLaunchLabel,
                    systemImage: "xmark",
                    prominence: .subtle,
                    fullWidth: true,
                    action: onCancelLaunch
                )

            case .launch(let isDisabled):
                HimalayaPrimaryButton(
                    data.launchLabel,
                    systemImage: "play.fill",
                    size: .standard,
                    isLoading: false,
                    isDisabled: isDisabled,
                    fullWidth: true,
                    action: onLaunch
                )
            }
        }
    }
}

/// Width-locked 34pt menu bar Test / Cancel / Confirmed button with a single 150ms gate
/// (`isCancelingMode` driven by `ProbingRevealPhase` — never stacked with `LeadingIndicatorSlot` spinner delay).
/// Never disabled while sweeping so clicking immediately cancels.
private struct MenuBarProbeActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let testLabel: String
    let cancelLabel: String
    let confirmedLabel: String
    let isProbing: Bool
    let isCancelingMode: Bool
    let isConfirmed: Bool
    let fullWidth: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let green = HimalayaColor.statusGreen(isDark)
        let red = HimalayaColor.statusRed(isDark)
        let iconName = isCancelingMode ? "xmark" : "bolt"
        let liveLabel: String = if isCancelingMode {
            cancelLabel
        } else if isConfirmed && !isProbing {
            confirmedLabel
        } else {
            testLabel
        }
        let textColor: Color = if isCancelingMode {
            red
        } else if isConfirmed && !isProbing {
            green
        } else {
            HimalayaColor.textPrimary(isDark)
        }

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: iconName,
                        size: 12,
                        color: isCancelingMode ? red : HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: false,
                    isConfirmed: isConfirmed && !isProbing && !isCancelingMode,
                    checkmarkSize: 12,
                    checkmarkColor: green,
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(testLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(confirmedLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(liveLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(minWidth: fullWidth ? nil : 96, maxWidth: fullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isCancelingMode
                    ? red.opacity(isHovered ? (isDark ? 0.22 : 0.15) : (isDark ? 0.14 : 0.09))
                    : (isHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark)),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        isCancelingMode
                            ? red.opacity(0.36)
                            : (isConfirmed && !isProbing
                                ? green.opacity(0.65)
                                : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)),
                        lineWidth: 1
                    )
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused)
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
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

// MARK: - Tier 4: Full-Bleed Borderless Utility Footer

private struct StatusBarUtilityFooterView: View, Equatable {
    let data: StatusBarFooterData
    let onOpenProxyConfig: @MainActor @Sendable () -> Void
    let onOpenMainWindow: @MainActor @Sendable () -> Void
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
                    title: data.configureProxyLabel,
                    systemImage: "slider.horizontal.3",
                    helpText: data.configureProxyHelp,
                    isDark: data.isDark,
                    action: onOpenProxyConfig
                )

                MenuBarFooterActionButton(
                    title: data.openMainWindowLabel,
                    systemImage: "macwindow",
                    helpText: data.openMainWindowLabel,
                    isDark: data.isDark,
                    action: onOpenMainWindow
                )

                Spacer(minLength: HimalayaSpacing.xxs)

                MenuBarFooterIconButton(
                    systemImage: "power",
                    helpText: data.quitLabel,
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
    let isDark: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let iconColor = isHovered
            ? HimalayaColor.statusRed(isDark)
            : HimalayaColor.textSecondary(isDark)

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
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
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
