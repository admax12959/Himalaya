import AppKit
import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

public struct SettingsModuleView: View {
    @Bindable public var preferencesController: AppPreferencesController
    public let appUpdateViewModel: AppUpdateViewModel
    public let mcpServerController: MCPServerController?
    public let l10n: L10n

    public init(
        preferencesController: AppPreferencesController,
        appUpdateViewModel: AppUpdateViewModel,
        mcpServerController: MCPServerController? = nil,
        l10n: L10n
    ) {
        self.preferencesController = preferencesController
        self.appUpdateViewModel = appUpdateViewModel
        self.mcpServerController = mcpServerController
        self.l10n = l10n
    }

    public var body: some View {
        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.settings.rawValue,
            title: l10n.moduleSettings,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .settings, size: 20)
        } content: {
            SettingsAppearanceCardView(
                preferencesController: preferencesController,
                l10n: l10n
            )
            SettingsWorkspaceCardView(
                preferencesController: preferencesController,
                l10n: l10n
            )
            SettingsDataAndLogsCardView(
                preferencesController: preferencesController,
                l10n: l10n
            )
            SettingsMCPServerCardView(
                preferencesController: preferencesController,
                mcpServerController: mcpServerController,
                l10n: l10n
            )
            SettingsUpdatesCardView(
                preferencesController: preferencesController,
                viewModel: appUpdateViewModel,
                l10n: l10n
            )
        }
    }
}

// MARK: - Card 01 · Appearance

private struct LanguageMenuOption: Identifiable, Sendable, Equatable {
    let id: AppLanguage
    let title: String

    nonisolated static func title(for language: AppLanguage, l10n: L10n) -> String {
        language == .system ? l10n.languageSystem : language.nativeDisplayName
    }

    nonisolated static func allOptions(l10n: L10n) -> [LanguageMenuOption] {
        var result: [LanguageMenuOption] = []
        result.reserveCapacity(AppLanguage.allCases.count)
        for lang in AppLanguage.allCases {
            result.append(LanguageMenuOption(id: lang, title: title(for: lang, l10n: l10n)))
        }
        return result
    }
}

private struct AccentSwatchOption: Identifiable, Sendable, Equatable {
    let id: AccentPalette
    let name: String

    nonisolated static func allOptions(l10n: L10n) -> [AccentSwatchOption] {
        AccentPalette.allCases.map { palette in
            AccentSwatchOption(id: palette, name: l10n.accentPaletteName(palette))
        }
    }
}

private struct SettingsAppearanceCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let selectedPalette = preferencesController.palette
        let swatchOptions = AccentSwatchOption.allOptions(l10n: l10n)
        let currentLanguageTitle = LanguageMenuOption.title(for: preferencesController.language, l10n: l10n)
        let languageOptions = LanguageMenuOption.allOptions(l10n: l10n)
        let onSelectPalette: @MainActor @Sendable (AccentPalette) -> Void = { palette in
            guard preferencesController.palette != palette else { return }
            preferencesController.palette = palette
        }
        let onSelectLanguage: @MainActor @Sendable (AppLanguage) -> Void = { lang in
            guard preferencesController.language != lang else { return }
            preferencesController.language = lang
        }

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionAppearance)
            ConcentricCard {
                LabeledRow(l10n.themeLabel) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.system, title: l10n.themeSystem),
                            HimalayaSegmentedOption(.light, title: l10n.themeLight),
                            HimalayaSegmentedOption(.dark, title: l10n.themeDark)
                        ],
                        selection: $preferencesController.appearance
                    )
                }

                HimalayaRowDivider()

                LabeledRow(l10n.accentLabel) {
                    HStack(spacing: 4) {
                        ForEach(swatchOptions) { @Sendable option in
                            AccentSwatchButton(
                                palette: option.id,
                                label: option.name,
                                isSelected: selectedPalette == option.id,
                                isDark: isDark,
                                onSelect: onSelectPalette
                            )
                        }
                    }
                }

                HimalayaRowDivider()

                LabeledRow(l10n.languageLabel) {
                    HimalayaMenuButton(currentLanguageTitle) {
                        ForEach(languageOptions) { @Sendable option in
                            LanguageMenuItemButton(option: option, onSelect: onSelectLanguage)
                        }
                    }
                    .frame(minWidth: 168, maxWidth: 204)
                }
            }
        }
    }
}

private struct AccentSwatchButton: View {
    let palette: AccentPalette
    let label: String
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (AccentPalette) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        palette: AccentPalette,
        label: String,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (AccentPalette) -> Void
    ) {
        self.palette = palette
        self.label = label
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let color = HimalayaTheme.accentColor(for: palette, isDark: isDark)
        let ringShape = Circle()

        Button(action: triggerSelection) {
            ZStack {
                if isSelected {
                    ringShape
                        .strokeBorder(color, lineWidth: 2)
                        .frame(width: 24, height: 24)
                } else if isHovered {
                    ringShape
                        .strokeBorder(color.opacity(0.55), lineWidth: 1.5)
                        .frame(width: 24, height: 24)
                }

                Circle()
                    .fill(color)
                    .frame(width: 16, height: 16)
                    .scaleEffect(isHovered && !isSelected && !reduceMotion ? 1.08 : 1.0)
            }
            .frame(width: 28, height: 28)
            .overlay(
                HimalayaFocusRing(shape: ringShape, isVisible: isKeyboardFocused)
            )
            .frame(width: HimalayaHitTarget.minimum, height: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .accessibilityLabel(label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help(label)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerSelection() {
        HimalayaHaptics.snap()
        onSelect(palette)
    }
}

private struct LanguageMenuItemButton: View {
    let option: LanguageMenuOption
    let onSelect: @MainActor @Sendable (AppLanguage) -> Void

    nonisolated init(
        option: LanguageMenuOption,
        onSelect: @escaping @MainActor @Sendable (AppLanguage) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button(option.title) {
            onSelect(option.id)
        }
    }
}

// MARK: - Card 02 · Workspace

private struct SettingsWorkspaceCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let l10n: L10n

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionWorkspace)
            ConcentricCard {
                HimalayaToggleRow(l10n.autoCollapseSidebar, isOn: $preferencesController.autoCollapseSidebar)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.menuBarIcon, isOn: $preferencesController.menuBarEnabled)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.launchAtLogin, isOn: $preferencesController.launchAtLogin)
            }

            if let loginError = preferencesController.launchAtLoginError, !loginError.isEmpty {
                HimalayaErrorCardView(
                    title: l10n.launchAtLoginRevertedTitle,
                    summary: loginError,
                    details: nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )
                .padding(.top, 8)
            }
        }
    }
}

// MARK: - Card 03 · Data & Logs (Usage Auto-Refresh & Global Log Level)

private struct UsageRefreshIntervalOption: Identifiable, Sendable, Equatable {
    let id: UsageRefreshInterval
    let title: String
    let isSelected: Bool

    nonisolated init(id: UsageRefreshInterval, title: String, isSelected: Bool) {
        self.id = id
        self.title = title
        self.isSelected = isSelected
    }
}

private struct UsageRefreshIntervalMenuItemButton: View {
    let option: UsageRefreshIntervalOption
    let onSelect: @MainActor @Sendable (UsageRefreshInterval) -> Void

    nonisolated init(
        option: UsageRefreshIntervalOption,
        onSelect: @escaping @MainActor @Sendable (UsageRefreshInterval) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(option.id)
        } label: {
            if option.isSelected {
                Label(option.title, systemImage: "checkmark")
            } else {
                Text(option.title)
            }
        }
    }
}

private struct ProxyMonitorIntervalOption: Identifiable, Sendable, Equatable {
    let id: ProxyMonitorInterval
    let title: String
    let isSelected: Bool

    nonisolated init(id: ProxyMonitorInterval, title: String, isSelected: Bool) {
        self.id = id
        self.title = title
        self.isSelected = isSelected
    }
}

private struct ProxyMonitorIntervalMenuItemButton: View {
    let option: ProxyMonitorIntervalOption
    let onSelect: @MainActor @Sendable (ProxyMonitorInterval) -> Void

    nonisolated init(
        option: ProxyMonitorIntervalOption,
        onSelect: @escaping @MainActor @Sendable (ProxyMonitorInterval) -> Void
    ) {
        self.option = option
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            onSelect(option.id)
        } label: {
            if option.isSelected {
                Label(option.title, systemImage: "checkmark")
            } else {
                Text(option.title)
            }
        }
    }
}

private struct SettingsDataAndLogsCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let l10n: L10n

    var body: some View {
        let currentInterval = preferencesController.usageRefreshInterval
        let refreshOptions = UsageRefreshInterval.allCases.map { interval in
            UsageRefreshIntervalOption(
                id: interval,
                title: l10n.usageRefreshIntervalOptionLabel(interval),
                isSelected: interval == currentInterval
            )
        }
        let onSelectRefreshInterval: @MainActor @Sendable (UsageRefreshInterval) -> Void = { interval in
            guard preferencesController.usageRefreshInterval != interval else { return }
            preferencesController.usageRefreshInterval = interval
        }
        let currentProxyInterval = preferencesController.proxyMonitorInterval
        let proxyIntervalOptions = ProxyMonitorInterval.allCases.map { interval in
            ProxyMonitorIntervalOption(
                id: interval,
                title: l10n.sentinelMonitorIntervalTitle(interval),
                isSelected: interval == currentProxyInterval
            )
        }
        let onSelectProxyInterval: @MainActor @Sendable (ProxyMonitorInterval) -> Void = { interval in
            guard preferencesController.proxyMonitorInterval != interval else { return }
            preferencesController.proxyMonitorInterval = interval
        }
        let logLevelOptions: [HimalayaSegmentedOption<AppLogLevel>] = [
            HimalayaSegmentedOption(.debug, title: AppLogLevel.debug.displayName),
            HimalayaSegmentedOption(.info, title: AppLogLevel.info.displayName),
            HimalayaSegmentedOption(.warning, title: AppLogLevel.warning.displayName),
            HimalayaSegmentedOption(.error, title: AppLogLevel.error.displayName)
        ]

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionDataAndLogs)
            ConcentricCard {
                LabeledRow(l10n.settingsUsageRefreshInterval, helpText: l10n.usageRefreshIntervalHelp) {
                    HimalayaMenuButton(l10n.usageRefreshIntervalOptionLabel(currentInterval)) {
                        ForEach(refreshOptions) { @Sendable option in
                            UsageRefreshIntervalMenuItemButton(option: option, onSelect: onSelectRefreshInterval)
                        }
                    }
                    .frame(minWidth: 140, maxWidth: 204)
                }

                HimalayaRowDivider()

                LabeledRow(l10n.sentinelMonitorIntervalLabel, helpText: l10n.sentinelMonitorIntervalHelp) {
                    HimalayaMenuButton(l10n.sentinelMonitorIntervalTitle(currentProxyInterval)) {
                        ForEach(proxyIntervalOptions) { @Sendable option in
                            ProxyMonitorIntervalMenuItemButton(option: option, onSelect: onSelectProxyInterval)
                        }
                    }
                    .frame(minWidth: 140, maxWidth: 204)
                }

                HimalayaRowDivider()

                LabeledRow(l10n.settingsLogLevel, helpText: l10n.settingsLogLevelHelp) {
                    HimalayaSegmentedControl(
                        options: logLevelOptions,
                        selection: $preferencesController.logLevel
                    )
                }
            }
        }
    }
}

// MARK: - Card 04 · App Updates (Constant Single-Line Zero-Jump Status Row, P0-2)

private enum ReleaseNotesSheetPhase: Sendable, Equatable {
    case hidden
    case presented

    var isPresented: Bool {
        get { self == .presented }
        set { self = newValue ? .presented : .hidden }
    }
}

private struct SettingsUpdatesCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let viewModel: AppUpdateViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var releaseNotesSheetPhase: ReleaseNotesSheetPhase = .hidden

    private var visibleUpdateError: String? {
        guard !viewModel.isChecking,
              !viewModel.isDownloading,
              !viewModel.isLaunchingRelaunchSwap,
              !viewModel.isRelaunchScheduled,
              !viewModel.isSwitchingChannel else {
            return nil
        }
        if let message = viewModel.errorMessage, !message.isEmpty {
            return message
        }
        switch viewModel.state {
        case .failed, .backoff:
            return l10n.updateCheckFailedShort
        default:
            return nil
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionUpdates)
            ConcentricCard {
                SettingsUpdateStatusRowView(
                    viewModel: viewModel,
                    l10n: l10n,
                    onOpenReleaseNotes: {
                        releaseNotesSheetPhase = .presented
                    }
                )

                HimalayaRowDivider()

                SettingsUpdateChannelRowView(
                    viewModel: viewModel,
                    l10n: l10n
                )

                if viewModel.isRunningPrereleaseOnStricterChannel {
                    HStack(spacing: 6) {
                        HimalayaIcon("info.circle", size: 11.5)
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .accessibilityHidden(true)
                        Text(l10n.updatePrereleaseStricterChannelNotice(for: viewModel.updateChannel))
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 8)
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.updateAutoCheck, isOn: $preferencesController.autoCheckForUpdates)

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.updateAutoDownload, isOn: $preferencesController.autoDownloadUpdates)
                    .disabled(!preferencesController.autoCheckForUpdates)

                HimalayaRowDivider()

                LabeledRow(l10n.updateNetworkRoute) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.automatic, title: l10n.updateRouteAutomatic),
                            HimalayaSegmentedOption(.appProxyOnly, title: l10n.updateRouteProxyOnly),
                            HimalayaSegmentedOption(.systemDirect, title: l10n.updateRouteSystem)
                        ],
                        selection: $preferencesController.updateProxyPolicy
                    )
                }
            }

            if let updateError = visibleUpdateError {
                HimalayaErrorCardView(
                    title: l10n.updateCheckFailedShort,
                    summary: updateError,
                    details: nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError,
                    retryTitle: l10n.retry,
                    isRetrying: viewModel.isChecking,
                    onRetry: {
                        viewModel.checkForUpdates()
                    }
                )
                .padding(.top, 8)
            }
        }
        .sheet(isPresented: $releaseNotesSheetPhase.isPresented) {
            ReleaseNotesSheet(
                viewModel: viewModel,
                l10n: l10n,
                onClose: {
                    releaseNotesSheetPhase = .hidden
                }
            )
        }
    }
}

private enum SettingsUpdateRowWidthTier: Equatable, Sendable {
    case regular
    case compact

    static let breakpoint: CGFloat = 420
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> SettingsUpdateRowWidthTier {
        width < breakpoint ? .compact : .regular
    }

    static func classify(width: CGFloat, current: SettingsUpdateRowWidthTier) -> SettingsUpdateRowWidthTier {
        switch current {
        case .regular:
            return width < (breakpoint - hysteresisHalfBand) ? .compact : .regular
        case .compact:
            return width >= (breakpoint + hysteresisHalfBand) ? .regular : .compact
        }
    }
}

/// Strictly zero-displacement single-line update status row:
/// - Left: constant `Version` label (`13pt medium`, `rowMin = 48pt` homogeneous with sibling setting rows;
///   collapses cleanly under `< 420pt` with hysteresis so version numbers never crush into `2...`).
/// - Right: monospaced status text (`height: 18`, `.settingsUpdateVersion`) + `minWidth: 112` action slot
///   (`.settingsUpdateAction`, Retry on failure, width-locked Cancel while checking past 150ms gate).
/// - Bottom inner rail: `2pt` progress track overlaid via `.overlay(alignment: .bottom)` toggled exclusively
///   by `.opacity(isDownloading ? 1 : 0)` for `0.0pt` vertical displacement across all 7 FSM states.
private struct SettingsUpdateStatusRowView: View {
    let viewModel: AppUpdateViewModel
    let l10n: L10n
    let onOpenReleaseNotes: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe

    @State private var widthTier: SettingsUpdateRowWidthTier = .regular
    @State private var hasMeasuredWidth = false
    @State private var checkRevealPhase: ProbingRevealPhase = .hidden
    @State private var checkSessionCounter: UInt64 = 0

    private struct StatusPresentation {
        let text: String
        let color: Color
        let helpText: String?
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isCompactWidth = widthTier == .compact
        let statusPresentation = Self.statusLine(
            for: viewModel,
            l10n: l10n,
            isDark: isDark,
            accent: theme.accent,
            isCompactWidth: isCompactWidth
        )
        let isDownloading = viewModel.isDownloading
            || viewModel.isLaunchingRelaunchSwap
            || viewModel.isRelaunchScheduled
        let hasStagedBundle = viewModel.machine.baseline.isStagedReady && viewModel.stagedManifest != nil
        let showCheckingCancel = viewModel.isChecking && checkRevealPhase.isRevealed(for: checkSessionCounter)
        let showsRetryButton: Bool = {
            switch viewModel.state {
            case .failed, .backoff:
                return true
            case .checking:
                return viewModel.activeCheckPresentation == .retrying
            default:
                return false
            }
        }()

        HStack(alignment: .center, spacing: isCompactWidth ? 6 : 12) {
            if !isCompactWidth {
                HStack(spacing: 8) {
                    Text(l10n.settingsVersionLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .layoutPriority(1)

                    if viewModel.currentReleaseStage.isPrerelease {
                        HimalayaBadge(
                            l10n.releaseStageBadge(viewModel.currentReleaseStage),
                            tone: Self.stageBadgeTone(for: viewModel.currentReleaseStage),
                            monospaced: true
                        )
                    }
                }

                Spacer(minLength: 8)
            }

            HStack(alignment: .center, spacing: isCompactWidth ? 6 : 10) {
                statusTextView(presentation: statusPresentation, isCompactWidth: isCompactWidth)
                    .accessibilityIdentifier("settings.updates.versionText")
                    .smokeLayoutReport(.settingsUpdateVersion, using: smokeLayoutProbe)

                if isCompactWidth && viewModel.currentReleaseStage.isPrerelease {
                    HimalayaBadge(
                        l10n.releaseStageBadge(viewModel.currentReleaseStage),
                        tone: Self.stageBadgeTone(for: viewModel.currentReleaseStage),
                        monospaced: true
                    )
                }

                if isCompactWidth {
                    Spacer(minLength: 4)
                }

                HStack(spacing: 6) {
                    if viewModel.hasSupersedingUpdate, let stagedTag = viewModel.stagedManifest?.release.tagName {
                        HimalayaIconButton(
                            systemImage: "arrow.clockwise.circle",
                            helpText: l10n.restartToUpdateVersion(stagedTag),
                            isDisabled: viewModel.isBusy || viewModel.isSwitchingChannel
                        ) {
                            viewModel.relaunchToApplyStagedUpdate()
                        }
                    } else if hasStagedBundle && !isDownloading {
                        if showCheckingCancel {
                            HimalayaIconButton(
                                systemImage: "xmark",
                                helpText: l10n.cancelUpdate,
                                isDisabled: false
                            ) {
                                viewModel.cancelActiveUpdate()
                            }
                        } else {
                            HimalayaIconButton(
                                systemImage: "arrow.triangle.2.circlepath",
                                helpText: l10n.checkForUpdates,
                                isLoading: viewModel.isChecking,
                                isDisabled: (viewModel.isBusy && !viewModel.isChecking) || viewModel.isSwitchingChannel
                            ) {
                                if viewModel.isChecking {
                                    viewModel.cancelActiveUpdate()
                                } else {
                                    viewModel.checkForUpdates()
                                }
                            }
                        }
                    }

                    // Right action slot anchored to minWidth: 112pt, alignment: .trailing (P0-2).
                    // Width-locked Check/Retry <-> Cancel button exposes liveness cancellation while checking
                    // with strict 0.0pt horizontal displacement across idle <-> checking and failed <-> retrying.
                    ZStack(alignment: .trailing) {
                        if viewModel.isDownloading {
                            HimalayaSecondaryButton(
                                l10n.cancel,
                                systemImage: "xmark",
                                isDisabled: false
                            ) {
                                viewModel.cancelActiveUpdate()
                            }
                            .accessibilityLabel(l10n.cancelUpdate)
                        } else if viewModel.isLaunchingRelaunchSwap || viewModel.isRelaunchScheduled {
                            HimalayaPrimaryButton(
                                l10n.restartToUpdate,
                                systemImage: "arrow.clockwise.circle",
                                size: .standard,
                                isLoading: viewModel.isLaunchingRelaunchSwap,
                                isConfirmed: viewModel.isRelaunchScheduled,
                                isDisabled: true
                            ) {}
                        } else if viewModel.hasSupersedingUpdate {
                            HimalayaPrimaryButton(
                                l10n.downloadAndUpdate,
                                systemImage: "arrow.down.circle",
                                size: .standard,
                                isDisabled: viewModel.isBusy || viewModel.isSwitchingChannel
                            ) {
                                viewModel.installAvailableUpdate()
                            }
                        } else if hasStagedBundle {
                            HimalayaPrimaryButton(
                                l10n.restartToUpdate,
                                systemImage: "arrow.clockwise.circle",
                                size: .standard,
                                isDisabled: viewModel.isBusy || viewModel.isSwitchingChannel
                            ) {
                                viewModel.relaunchToApplyStagedUpdate()
                            }
                        } else if viewModel.machine.baseline == .available {
                            HimalayaPrimaryButton(
                                l10n.downloadAndUpdate,
                                systemImage: "arrow.down.circle",
                                size: .standard,
                                isDisabled: viewModel.isBusy || viewModel.isSwitchingChannel
                            ) {
                                viewModel.installAvailableUpdate()
                            }
                        } else if showsRetryButton {
                            SettingsUpdateCheckActionButton(
                                idleLabel: l10n.retry,
                                idleSymbol: "arrow.clockwise",
                                cancelLabel: l10n.cancel,
                                cancelAccessibilityLabel: l10n.cancelUpdate,
                                isChecking: viewModel.isChecking,
                                isCancelingMode: showCheckingCancel,
                                isDisabled: (viewModel.isBusy && !viewModel.isChecking) || viewModel.isSwitchingChannel,
                                onTrigger: { viewModel.checkForUpdates() },
                                onCancel: { viewModel.cancelActiveUpdate() }
                            )
                        } else {
                            SettingsUpdateCheckActionButton(
                                idleLabel: l10n.checkForUpdates,
                                idleSymbol: "arrow.triangle.2.circlepath",
                                cancelLabel: l10n.cancel,
                                cancelAccessibilityLabel: l10n.cancelUpdate,
                                isChecking: viewModel.isChecking,
                                isCancelingMode: showCheckingCancel,
                                isDisabled: (viewModel.isBusy && !viewModel.isChecking) || viewModel.isSwitchingChannel,
                                onTrigger: { viewModel.checkForUpdates() },
                                onCancel: { viewModel.cancelActiveUpdate() }
                            )
                        }
                    }
                    .frame(minWidth: 112, alignment: .trailing)
                    .accessibilityIdentifier("settings.updates.actionButton")
                    .smokeLayoutReport(.settingsUpdateAction, using: smokeLayoutProbe)

                    HimalayaIconButton(
                        systemImage: "doc.text",
                        helpText: l10n.releaseNotesTitle,
                        isDisabled: viewModel.isLaunchingRelaunchSwap || viewModel.isRelaunchScheduled
                    ) {
                        onOpenReleaseNotes()
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 4)
        .frame(height: HimalayaControlHeight.rowMin)
        .overlay(alignment: .bottom) {
            SettingsUpdateProgressBarView(
                fraction: viewModel.overallProgressFraction,
                isIndeterminate: viewModel.isProgressIndeterminate,
                isRelaunchScheduled: viewModel.isRelaunchScheduled,
                accessibilityLabel: l10n.updateProgressAccessibilityLabel,
                accessibilityValue: "\(viewModel.displayProgressPercent)%"
            )
            .padding(.horizontal, 4)
            .opacity(isDownloading ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(!isDownloading)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isDownloading)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: SettingsUpdateRowWidthTier
            if hasMeasuredWidth {
                next = SettingsUpdateRowWidthTier.classify(width: width, current: widthTier)
            } else {
                hasMeasuredWidth = true
                next = SettingsUpdateRowWidthTier.classify(width: width)
            }
            if widthTier != next {
                widthTier = next
            }
        }
        .task(id: viewModel.isChecking) {
            await updateCheckRevealPhase(isChecking: viewModel.isChecking)
        }
        .accessibilityIdentifier("settings.updates.statusRow")
        .smokeLayoutReport(.settingsUpdateRow, using: smokeLayoutProbe)
    }

    private func updateCheckRevealPhase(isChecking: Bool) async {
        guard isChecking else {
            checkRevealPhase = .hidden
            return
        }
        checkSessionCounter &+= 1
        let session = checkSessionCounter
        checkRevealPhase = .waiting(taskID: session)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && viewModel.isChecking && checkSessionCounter == session {
            checkRevealPhase = .revealed(taskID: session)
        }
    }

    @ViewBuilder
    private func statusTextView(presentation: StatusPresentation, isCompactWidth: Bool) -> some View {
        let label = Text(verbatim: presentation.text)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .contentTransition(reduceMotion ? .identity : .numericText())
            .foregroundStyle(presentation.color)
            .lineLimit(1)
            .minimumScaleFactor(isCompactWidth ? 0.85 : 1.0)
            .truncationMode(.tail)
            .frame(height: 18, alignment: isCompactWidth ? .leading : .trailing)
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: presentation.text)

        if let helpText = presentation.helpText, !helpText.isEmpty {
            label.help(helpText)
        } else {
            label
        }
    }

    private static func statusLine(
        for viewModel: AppUpdateViewModel,
        l10n: L10n,
        isDark: Bool,
        accent: Color,
        isCompactWidth: Bool
    ) -> StatusPresentation {
        let ver = viewModel.currentVersion
        if viewModel.isRelaunchScheduled {
            let text = viewModel.targetVersionTag.map { l10n.updateReadyToRelaunchVersion($0) }
                ?? l10n.updateReadyToRelaunch
            return StatusPresentation(text: text, color: HimalayaColor.statusGreen(isDark), helpText: nil)
        }
        if viewModel.isLaunchingRelaunchSwap {
            return StatusPresentation(
                text: l10n.updateStageTitle(.schedulingSwap),
                color: HimalayaColor.textSecondary(isDark),
                helpText: nil
            )
        }
        if viewModel.isDownloading {
            return StatusPresentation(
                text: l10n.updateDownloadingPercent(viewModel.displayProgressPercent),
                color: HimalayaColor.textSecondary(isDark),
                helpText: viewModel.targetVersionTag.map { l10n.updateAvailable($0) }
            )
        }
        if viewModel.isChecking {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateCheckingShort)",
                color: HimalayaColor.textSecondary(isDark),
                helpText: l10n.updateChecking
            )
        }
        if viewModel.hasSupersedingUpdate, let latestTag = viewModel.availableRelease?.tagName {
            let help = viewModel.stagedManifest.map {
                l10n.updateNewerAvailable(stagedTag: $0.release.tagName, latestTag: latestTag)
            } ?? l10n.updateAvailable(latestTag)
            return StatusPresentation(
                text: isCompactWidth ? "→ \(latestTag)" : "\(ver) → \(latestTag)",
                color: accent,
                helpText: help
            )
        }
        let hasStagedBundle = viewModel.machine.baseline.isStagedReady && viewModel.stagedManifest != nil
        if hasStagedBundle, let tag = viewModel.stagedManifest?.release.tagName {
            if viewModel.isCurrentUpdateSkipped {
                return StatusPresentation(
                    text: isCompactWidth ? "→ \(tag)" : "\(ver) → \(tag) · \(l10n.updateSkippedShort)",
                    color: HimalayaColor.textSecondary(isDark),
                    helpText: l10n.updateSkippedHelp(tag)
                )
            }
            return StatusPresentation(
                text: isCompactWidth ? "→ \(tag)" : "\(ver) → \(tag) · \(l10n.updateStagedShort)",
                color: HimalayaColor.statusGreen(isDark),
                helpText: l10n.updateStagedReady(tag)
            )
        }
        if case .upToDate = viewModel.state, viewModel.upToDateStatusPhase == .showingUpToDate {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateUpToDateShort)",
                color: HimalayaColor.statusGreen(isDark),
                helpText: l10n.updateUpToDate
            )
        }
        if viewModel.machine.baseline == .available, let tag = viewModel.availableRelease?.tagName {
            if viewModel.isCurrentUpdateSkipped {
                return StatusPresentation(
                    text: isCompactWidth ? "→ \(tag)" : "\(ver) → \(tag) · \(l10n.updateSkippedShort)",
                    color: HimalayaColor.textSecondary(isDark),
                    helpText: l10n.updateSkippedHelp(tag)
                )
            }
            return StatusPresentation(
                text: isCompactWidth ? "→ \(tag)" : "\(ver) → \(tag)",
                color: accent,
                helpText: l10n.updateAvailable(tag)
            )
        }
        if case .failed = viewModel.state {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateCheckFailedShort)",
                color: HimalayaColor.statusRed(isDark),
                helpText: viewModel.errorMessage ?? l10n.updateCheckFailedShort
            )
        }
        if case .backoff = viewModel.state {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateCheckFailedShort)",
                color: HimalayaColor.statusAmber(isDark),
                helpText: viewModel.errorMessage ?? l10n.updateCheckFailedShort
            )
        }
        if viewModel.isOpenedInstaller {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateInstallerOpened)",
                color: HimalayaColor.statusGreen(isDark),
                helpText: l10n.updateInstallerOpened
            )
        }
        if let error = viewModel.errorMessage, !error.isEmpty {
            return StatusPresentation(
                text: isCompactWidth ? ver : "\(ver) · \(l10n.updateCheckFailedShort)",
                color: HimalayaColor.statusRed(isDark),
                helpText: error
            )
        }
        if let checkedTime = viewModel.lastCheckedTimeText {
            return StatusPresentation(
                text: ver,
                color: HimalayaColor.textTertiary(isDark),
                helpText: l10n.updateLastCheckedAt(checkedTime)
            )
        }
        return StatusPresentation(
            text: isCompactWidth ? ver : "\(ver) · \(l10n.updateNeverCheckedShort)",
            color: HimalayaColor.textTertiary(isDark),
            helpText: l10n.updateLastCheckedNever
        )
    }

    private static func stageBadgeTone(for stage: AppReleaseStage) -> HimalayaBadgeTone {
        switch stage {
        case .nightly, .alpha:
            return .amber
        case .beta, .rc:
            return .accent
        case .stable:
            return .neutral
        }
    }
}

private struct SettingsUpdateChannelRowView: View {
    let viewModel: AppUpdateViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var pickerSelection: AppUpdateChannel
    @State private var widthTier: SettingsUpdateRowWidthTier = .regular
    @State private var hasMeasuredWidth = false

    init(viewModel: AppUpdateViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
        self._pickerSelection = State(initialValue: viewModel.updateChannel)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let isCompactWidth = widthTier == .compact
        let isInteractionDisabled = viewModel.isSwitchingChannel
            || viewModel.isLaunchingRelaunchSwap
            || viewModel.isRelaunchScheduled
        let channelOptions: [HimalayaSegmentedOption<AppUpdateChannel>] = [
            HimalayaSegmentedOption(.stable, title: l10n.updateChannelTitle(.stable)),
            HimalayaSegmentedOption(.beta, title: l10n.updateChannelTitle(.beta)),
            HimalayaSegmentedOption(.nightly, title: l10n.updateChannelTitle(.nightly))
        ]

        let headerView = HStack(spacing: 2) {
            Text(l10n.updateChannelLabel)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .layoutPriority(1)

            HimalayaHelpPopoverTrigger(
                accessibilityLabel: l10n.updateChannelHelpTitle,
                helpText: l10n.updateChannelHelpTooltip,
                arrowEdge: .trailing
            ) {
                UpdateChannelHelpPopoverContent(l10n: l10n)
            }
        }

        let controlView = HimalayaSegmentedControl(
            options: channelOptions,
            selection: $pickerSelection
        )
        .disabled(isInteractionDisabled)

        channelRowContainer(
            isCompactWidth: isCompactWidth,
            headerView: headerView,
            controlView: controlView
        )
        .padding(.horizontal, 4)
        .frame(minHeight: HimalayaControlHeight.rowMin)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: SettingsUpdateRowWidthTier
            if hasMeasuredWidth {
                next = SettingsUpdateRowWidthTier.classify(width: width, current: widthTier)
            } else {
                hasMeasuredWidth = true
                next = SettingsUpdateRowWidthTier.classify(width: width)
            }
            if widthTier != next {
                widthTier = next
            }
        }
        .onChange(of: pickerSelection) { _, newChannel in
            guard newChannel != viewModel.updateChannel else { return }
            viewModel.selectUpdateChannel(newChannel)
            if !viewModel.isSwitchingChannel && pickerSelection != viewModel.updateChannel {
                pickerSelection = viewModel.updateChannel
            }
        }
        .onChange(of: viewModel.isSwitchingChannel) { _, switching in
            if !switching && pickerSelection != viewModel.updateChannel {
                pickerSelection = viewModel.updateChannel
            }
        }
        .onChange(of: viewModel.updateChannel) { _, committed in
            if pickerSelection != committed {
                pickerSelection = committed
            }
        }
    }

    @ViewBuilder
    private func channelRowContainer<Header: View, Control: View>(
        isCompactWidth: Bool,
        headerView: Header,
        controlView: Control
    ) -> some View {
        if isCompactWidth {
            VStack(alignment: .leading, spacing: 6) {
                headerView
                controlView
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 6)
        } else {
            HStack(spacing: 12) {
                headerView
                Spacer(minLength: 8)
                controlView
            }
        }
    }
}

private struct UpdateChannelHelpPopoverContent: View {
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private struct ChannelScopeItem: Identifiable, Sendable {
        let id: AppUpdateChannel
        let title: String
        let description: String
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let items: [ChannelScopeItem] = [
            ChannelScopeItem(
                id: .stable,
                title: l10n.updateChannelTitle(.stable),
                description: l10n.updateChannelScopeDescription(.stable)
            ),
            ChannelScopeItem(
                id: .beta,
                title: l10n.updateChannelTitle(.beta),
                description: l10n.updateChannelScopeDescription(.beta)
            ),
            ChannelScopeItem(
                id: .nightly,
                title: l10n.updateChannelTitle(.nightly),
                description: l10n.updateChannelScopeDescription(.nightly)
            )
        ]

        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.updateChannelHelpTitle)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            Rectangle()
                .fill(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast))
                .frame(height: 1)

            ForEach(items) { @Sendable item in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.title)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    Text(verbatim: item.description)
                        .font(.system(size: 11))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(width: 280, alignment: .leading)
    }
}

/// Width-locked Check / Retry <-> Cancel button matching `HimalayaSecondaryButton` visual tokens
/// and 5-step modifier order so `idle <-> checking` and `failed <-> retrying` incur 0.0pt shift.
private struct SettingsUpdateCheckActionButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let idleLabel: String
    let idleSymbol: String
    let cancelLabel: String
    let cancelAccessibilityLabel: String
    let isChecking: Bool
    let isCancelingMode: Bool
    let isDisabled: Bool
    let onTrigger: () -> Void
    let onCancel: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let effectiveHovered = isHovered && !isDisabled

        Button(action: handleTap) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(
                        name: isCancelingMode ? "xmark" : idleSymbol,
                        size: 12,
                        color: HimalayaColor.textSecondary(isDark)
                    ),
                    isLoading: isChecking,
                    isConfirmed: false,
                    checkmarkSize: 12,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: HimalayaColor.textSecondary(isDark),
                    trailingSpacing: 6
                )

                ZStack {
                    Text(idleLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 13, weight: .medium))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(isCancelingMode ? cancelLabel : idleLabel)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                effectiveHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.controlSurface(isDark),
                in: shape
            )
            .overlay(
                ZStack {
                    shape.strokeBorder(
                        HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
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
        .disabled(isDisabled)
        .opacity(isDisabled ? HimalayaOpacity.disabled : 1.0)
        .accessibilityLabel(isCancelingMode ? cancelAccessibilityLabel : idleLabel)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: effectiveHovered)
        .onHover { hovering in
            guard !isDisabled else {
                isHovered = false
                return
            }
            isHovered = hovering
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func handleTap() {
        HimalayaHaptics.tap()
        if isChecking {
            onCancel()
        } else {
            onTrigger()
        }
    }
}

private struct SettingsUpdateProgressBarView: View {
    let fraction: Double
    let isIndeterminate: Bool
    let isRelaunchScheduled: Bool
    let accessibilityLabel: String
    let accessibilityValue: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        let isDark = colorScheme == .dark
        let trackColor = isDark ? HimalayaColor.segmentedTrack(true) : Color.black.opacity(0.09)
        let fillColor = isRelaunchScheduled ? HimalayaColor.statusGreen(isDark) : theme.accent
        let clampedFraction = min(max(fraction, 0.0), 1.0)
        let pauseMotion = reduceMotion || controlActiveState == .inactive

        GeometryReader { proxy in
            let barWidth = max(0, proxy.size.width * clampedFraction)
            ZStack(alignment: .leading) {
                Capsule(style: .circular)
                    .fill(trackColor)

                if isIndeterminate {
                    IndeterminateProgressFillView(
                        fillColor: fillColor,
                        pauseMotion: pauseMotion
                    )
                } else {
                    Capsule(style: .circular)
                        .fill(fillColor)
                        .frame(width: barWidth)
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: clampedFraction)
                }
            }
            .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isRelaunchScheduled)
        }
        .frame(height: 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct IndeterminateProgressFillView: View {
    let fillColor: Color
    let pauseMotion: Bool

    @State private var atTrailingEdge = false

    var body: some View {
        if pauseMotion {
            Capsule(style: .circular)
                .fill(fillColor.opacity(0.42))
        } else {
            GeometryReader { proxy in
                let width = proxy.size.width
                let capsuleWidth = min(width, max(36, width * 0.32))
                let maxOffset = max(0, width - capsuleWidth)
                Capsule(style: .circular)
                    .fill(fillColor)
                    .frame(width: capsuleWidth)
                    .offset(x: atTrailingEdge ? maxOffset : 0)
                    .onAppear {
                        atTrailingEdge = false
                        withAnimation(.easeInOut(duration: 1.15).repeatForever(autoreverses: true)) {
                            atTrailingEdge = true
                        }
                    }
                    .onDisappear {
                        atTrailingEdge = false
                    }
            }
            .clipShape(Capsule(style: .circular))
        }
    }
}

// MARK: - Card · Local MCP Server Integration

private struct SettingsMCPServerCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let mcpServerController: MCPServerController?
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    private var effectivePhase: MCPServerLifecyclePhase {
        if let controller = mcpServerController {
            return controller.phase
        }
        return preferencesController.mcpServerEnabled
            ? .running(socketPath: preferencesController.paths.mcpSocketURL.path)
            : .stopped
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let phase = effectivePhase
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                HimalayaSectionHeader(l10n.sectionMCPServer)
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.sectionMCPServer,
                    helpText: l10n.sectionMCPServer,
                    arrowEdge: .trailing
                ) {
                    Text(l10n.mcpHelpText)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 280, alignment: .leading)
                        .padding(12)
                }
                Spacer(minLength: 0)
            }

            ConcentricCard {
                HimalayaToggleRow(l10n.mcpEnableLabel, isOn: $preferencesController.mcpServerEnabled)

                HimalayaRowDivider()

                LabeledRow(l10n.mcpStatusLabel) {
                    switch phase {
                    case .running:
                        HimalayaBadge(l10n.mcpStatusRunning, tone: .green)
                    case .stopped:
                        HimalayaBadge(l10n.mcpStatusStopped, tone: .neutral)
                    case .failed:
                        HimalayaBadge(l10n.mcpStatusFailed, tone: .red)
                    }
                }

                if preferencesController.mcpServerEnabled {
                    HimalayaRowDivider()

                    LabeledRow(l10n.mcpClientConfigLabel) {
                        HimalayaSecondaryButton(l10n.mcpCopyConfigAction, systemImage: "doc.on.doc") {
                            let snippet = MCPServerController.clientConfigSnippet()
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(snippet, forType: .string)
                            HimalayaHaptics.tap()
                            HimalayaToastCenter.shared.show(
                                l10n.mcpCopiedConfigToast,
                                tone: .success,
                                deduplicationKey: "settings.mcp.copy"
                            )
                        }
                    }
                }
            }

            if case .failed(let errorMessage) = phase {
                HimalayaErrorCardView(
                    title: l10n.mcpStatusFailed,
                    summary: errorMessage,
                    details: nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )
                .padding(.top, 8)
            }
        }
    }
}
