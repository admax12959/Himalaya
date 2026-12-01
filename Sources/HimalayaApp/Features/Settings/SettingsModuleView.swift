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
    let viewModel: AppUpdateViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let statusPresentation = Self.statusLine(for: viewModel.state, l10n: l10n, isDark: isDark, accent: theme.accent)
        let showInstallCTA: Bool = switch viewModel.state {
        case .updateAvailable, .installing, .readyToRelaunch:
            true
        case .idle, .checking, .upToDate, .openedInstaller, .failed:
            false
        }
        let showProgressBar = viewModel.isInstalling || viewModel.isReadyToRelaunch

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
                            if showInstallCTA {
                                HimalayaPrimaryButton(
                                    l10n.downloadAndUpdate,
                                    systemImage: "arrow.down.circle",
                                    size: .standard,
                                    isLoading: viewModel.isInstalling || viewModel.isReadyToRelaunch,
                                    isDisabled: viewModel.isBusy || viewModel.isReadyToRelaunch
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
                    .padding(.horizontal, 6)
                    .frame(minHeight: HimalayaControlHeight.rowMin)

                    if showProgressBar {
                        GeometryReader { proxy in
                            let barWidth = max(0, proxy.size.width * viewModel.overallProgressFraction)
                            ZStack(alignment: .leading) {
                                Capsule(style: .circular)
                                    .fill(HimalayaColor.segmentedTrack(isDark))
                                Capsule(style: .circular)
                                    .fill(viewModel.isReadyToRelaunch ? HimalayaColor.statusGreen(isDark) : theme.accent)
                                    .frame(width: barWidth)
                            }
                        }
                        .frame(height: 2)
                        .padding(.horizontal, 6)
                        .padding(.bottom, 6)
                    }
                }
            }

            ReservedErrorSlot(message: viewModel.errorMessage)
                .padding(.top, 8)
        }
    }

    private static func statusLine(
        for state: AppUpdateMachine.State,
        l10n: L10n,
        isDark: Bool,
        accent: Color
    ) -> (text: String, color: Color)? {
        switch state {
        case .idle, .failed:
            return nil
        case .checking:
            return (l10n.updateChecking, HimalayaColor.textSecondary(isDark))
        case .upToDate:
            return (l10n.updateUpToDate, HimalayaColor.statusGreen(isDark))
        case .updateAvailable(let release):
            return (l10n.updateAvailable(release.tagName), accent)
        case .installing(_, let stage, let progress):
            let pct = Int((min(max(progress, 0.0), 1.0) * 100.0).rounded())
            return ("\(l10n.updateStageTitle(stage)) · \(pct)%", HimalayaColor.textSecondary(isDark))
        case .readyToRelaunch:
            return (l10n.updateReadyToRelaunch, HimalayaColor.statusGreen(isDark))
        case .openedInstaller:
            return (l10n.updateInstallerOpened, HimalayaColor.statusGreen(isDark))
        }
    }
}
