import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct SettingsModuleView: View {
    @Bindable public var preferencesController: AppPreferencesController
    @Bindable public var appUpdateViewModel: AppUpdateViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(
        preferencesController: AppPreferencesController,
        appUpdateViewModel: AppUpdateViewModel,
        l10n: L10n
    ) {
        self.preferencesController = preferencesController
        self.appUpdateViewModel = appUpdateViewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(l10n.moduleSettings)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                SettingsAppearanceCardView(
                    preferencesController: preferencesController,
                    l10n: l10n
                )
                SettingsWorkspaceCardView(
                    preferencesController: preferencesController,
                    l10n: l10n
                )
                SettingsUpdatesCardView(
                    preferencesController: preferencesController,
                    viewModel: appUpdateViewModel,
                    l10n: l10n
                )
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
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

private struct SettingsAppearanceCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let selectedPalette = preferencesController.palette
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
            HimalayaSectionHeader(index: "01", title: l10n.sectionAppearance)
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
                        ForEach(AccentPalette.allCases, id: \.self) { @Sendable palette in
                            AccentSwatchButton(
                                palette: palette,
                                isSelected: selectedPalette == palette,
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
                    .frame(width: 196)
                }
            }
        }
    }
}

private struct AccentSwatchButton: View {
    let palette: AccentPalette
    let isSelected: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable (AccentPalette) -> Void

    nonisolated init(
        palette: AccentPalette,
        isSelected: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable (AccentPalette) -> Void
    ) {
        self.palette = palette
        self.isSelected = isSelected
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let color = HimalayaTheme.accentColor(for: palette, isDark: isDark)

        Button(action: triggerSelection) {
            ZStack {
                if isSelected {
                    Circle()
                        .strokeBorder(color, lineWidth: 2)
                        .frame(width: 24, height: 24)
                }
                Circle()
                    .fill(color)
                    .frame(width: 16, height: 16)
            }
            .frame(width: HimalayaHitTarget.minimum, height: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityLabel(palette.rawValue)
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
            HimalayaSectionHeader(index: "02", title: l10n.sectionWorkspace)
            ConcentricCard {
                HimalayaToggleRow(l10n.autoCollapseSidebar, isOn: $preferencesController.autoCollapseSidebar)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.menuBarIcon, isOn: $preferencesController.menuBarEnabled)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.launchAtLogin, isOn: $preferencesController.launchAtLogin)
            }

            ReservedErrorSlot(message: preferencesController.launchAtLoginError)
                .padding(.top, 8)
        }
    }
}

// MARK: - Card 03 · App Updates

private struct SettingsUpdatesCardView: View {
    @Bindable var preferencesController: AppPreferencesController
    let viewModel: AppUpdateViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let statusPresentation = Self.statusLine(for: viewModel, l10n: l10n, isDark: isDark, accent: theme.accent)
        let showRelaunchCTA = viewModel.isRelaunchScheduled || viewModel.isStagedReady
        let showInstallCTA = !showRelaunchCTA && (viewModel.isDownloading || viewModel.machine.baseline == .available)
        let showProgressBar = viewModel.isDownloading || viewModel.isRelaunchScheduled

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "03", title: l10n.sectionUpdates)
            ConcentricCard {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: viewModel.versionDisplayText)
                                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)

                            if let statusPresentation {
                                Text(verbatim: statusPresentation.text)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(statusPresentation.color)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }

                        Spacer(minLength: 12)

                        HStack(spacing: 6) {
                            if showRelaunchCTA {
                                HimalayaPrimaryButton(
                                    l10n.restartToUpdate,
                                    systemImage: "arrow.clockwise.circle",
                                    size: .standard,
                                    isLoading: viewModel.isRelaunchScheduled,
                                    isDisabled: viewModel.isBusy || viewModel.isRelaunchScheduled
                                ) {
                                    viewModel.relaunchToApplyStagedUpdate()
                                }
                            } else if showInstallCTA {
                                HimalayaPrimaryButton(
                                    l10n.downloadAndUpdate,
                                    systemImage: "arrow.down.circle",
                                    size: .standard,
                                    isLoading: viewModel.isDownloading,
                                    isDisabled: viewModel.isBusy
                                ) {
                                    viewModel.installAvailableUpdate()
                                }
                            } else {
                                HimalayaSecondaryButton(
                                    l10n.checkForUpdates,
                                    systemImage: "arrow.triangle.2.circlepath",
                                    isLoading: viewModel.isChecking,
                                    isConfirmed: viewModel.isUpToDate,
                                    isDisabled: viewModel.isBusy
                                ) {
                                    viewModel.checkForUpdates()
                                }
                            }

                            HimalayaIconButton(
                                systemImage: "arrow.up.right.square",
                                helpText: l10n.openReleaseNotes
                            ) {
                                viewModel.openReleasePage()
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .frame(minHeight: HimalayaControlHeight.rowMin)

                    if showProgressBar {
                        GeometryReader { proxy in
                            let barWidth = max(0, proxy.size.width * viewModel.overallProgressFraction)
                            ZStack(alignment: .leading) {
                                Capsule(style: .circular)
                                    .fill(HimalayaColor.segmentedTrack(isDark))
                                Capsule(style: .circular)
                                    .fill(viewModel.isRelaunchScheduled ? HimalayaColor.statusGreen(isDark) : theme.accent)
                                    .frame(width: barWidth)
                            }
                        }
                        .frame(height: 2)
                        .padding(.horizontal, 4)
                        .padding(.bottom, 6)
                    }
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.updateAutoCheck, isOn: $preferencesController.autoCheckForUpdates)

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.updateAutoDownload, isOn: $preferencesController.autoDownloadUpdates)
                    .disabled(!preferencesController.autoCheckForUpdates)
                    .opacity(preferencesController.autoCheckForUpdates ? 1.0 : 0.5)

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

            ReservedErrorSlot(message: viewModel.errorMessage)
                .padding(.top, 8)
        }
    }

    private static func statusLine(
        for viewModel: AppUpdateViewModel,
        l10n: L10n,
        isDark: Bool,
        accent: Color
    ) -> (text: String, color: Color)? {
        if viewModel.isRelaunchScheduled {
            return (l10n.updateReadyToRelaunch, HimalayaColor.statusGreen(isDark))
        }
        if case .checking = viewModel.state {
            return (l10n.updateChecking, HimalayaColor.textSecondary(isDark))
        }
        if case .downloading(_, _, let stage) = viewModel.state {
            let pct = Int((min(max(viewModel.installProgress, 0.0), 1.0) * 100.0).rounded())
            return ("\(l10n.updateStageTitle(stage)) · \(pct)%", HimalayaColor.textSecondary(isDark))
        }
        if viewModel.isStagedReady, let tag = viewModel.stagedManifest?.release.tagName {
            return (l10n.updateStagedReady(tag), HimalayaColor.statusGreen(isDark))
        }
        if case .upToDate = viewModel.state {
            return (l10n.updateUpToDate, HimalayaColor.statusGreen(isDark))
        }
        if viewModel.machine.baseline == .available, let tag = viewModel.availableRelease?.tagName {
            return (l10n.updateAvailable(tag), accent)
        }
        if viewModel.isOpenedInstaller {
            return (l10n.updateInstallerOpened, HimalayaColor.statusGreen(isDark))
        }
        return nil
    }
}
