import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct SettingsModuleView: View {
    @Bindable public var preferencesController: AppPreferencesController
    public let appUpdateViewModel: AppUpdateViewModel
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "03", title: l10n.sectionUpdates)
            ConcentricCard {
                SettingsUpdateStatusRowView(
                    viewModel: viewModel,
                    l10n: l10n
                )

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

            SettingsUpdateErrorSlotView(viewModel: viewModel)
        }
    }
}

private struct SettingsUpdateErrorSlotView: View {
    let viewModel: AppUpdateViewModel

    var body: some View {
        ReservedErrorSlot(message: viewModel.errorMessage)
            .padding(.top, 8)
    }
}

private struct SettingsUpdateStatusRowView: View {
    let viewModel: AppUpdateViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let statusPresentation = Self.statusLine(for: viewModel, l10n: l10n, isDark: isDark, accent: theme.accent)
        let showProgressBar = viewModel.isDownloading
            || viewModel.isLaunchingRelaunchSwap
            || viewModel.isRelaunchScheduled
        let hasStagedBundle = viewModel.machine.baseline.isStagedReady && viewModel.stagedManifest != nil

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
                    if viewModel.isDownloading {
                        HimalayaSecondaryButton(
                            l10n.cancel,
                            systemImage: "xmark"
                        ) {
                            viewModel.cancelActiveUpdate()
                        }
                        .accessibilityLabel(l10n.cancelUpdate)
                    } else if viewModel.isLaunchingRelaunchSwap || viewModel.isRelaunchScheduled {
                        HimalayaPrimaryButton(
                            l10n.restartToUpdate,
                            systemImage: "arrow.clockwise.circle",
                            size: .standard,
                            isLoading: true,
                            isDisabled: true
                        ) {}
                    } else if viewModel.hasSupersedingUpdate {
                        HimalayaPrimaryButton(
                            l10n.downloadAndUpdate,
                            systemImage: "arrow.down.circle",
                            size: .standard,
                            isDisabled: viewModel.isBusy
                        ) {
                            viewModel.installAvailableUpdate()
                        }

                        if let stagedTag = viewModel.stagedManifest?.release.tagName {
                            HimalayaIconButton(
                                systemImage: "arrow.clockwise.circle",
                                helpText: l10n.restartToUpdateVersion(stagedTag)
                            ) {
                                viewModel.relaunchToApplyStagedUpdate()
                            }
                        }
                    } else if hasStagedBundle {
                        HimalayaPrimaryButton(
                            l10n.restartToUpdate,
                            systemImage: "arrow.clockwise.circle",
                            size: .standard,
                            isDisabled: viewModel.isBusy
                        ) {
                            viewModel.relaunchToApplyStagedUpdate()
                        }

                        HimalayaIconButton(
                            systemImage: "arrow.triangle.2.circlepath",
                            helpText: l10n.checkForUpdates,
                            isLoading: viewModel.isChecking,
                            isConfirmed: viewModel.isUpToDateConfirmed,
                            isDisabled: viewModel.isBusy
                        ) {
                            viewModel.checkForUpdates()
                        }
                    } else if viewModel.machine.baseline == .available {
                        HimalayaPrimaryButton(
                            l10n.downloadAndUpdate,
                            systemImage: "arrow.down.circle",
                            size: .standard,
                            isDisabled: viewModel.isBusy
                        ) {
                            viewModel.installAvailableUpdate()
                        }
                    } else {
                        HimalayaSecondaryButton(
                            l10n.checkForUpdates,
                            systemImage: "arrow.triangle.2.circlepath",
                            isLoading: viewModel.isChecking,
                            isConfirmed: viewModel.isUpToDateConfirmed,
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
                SettingsUpdateProgressBarView(
                    fraction: viewModel.overallProgressFraction,
                    isIndeterminate: viewModel.isProgressIndeterminate,
                    isRelaunchScheduled: viewModel.isRelaunchScheduled,
                    accessibilityLabel: l10n.updateProgressAccessibilityLabel,
                    accessibilityValue: statusPresentation?.text ?? "\(viewModel.displayProgressPercent)%"
                )
                .padding(.horizontal, 4)
                .padding(.bottom, 6)
                .transition(.opacity)
            }
        }
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: showProgressBar)
    }

    private static func statusLine(
        for viewModel: AppUpdateViewModel,
        l10n: L10n,
        isDark: Bool,
        accent: Color
    ) -> (text: String, color: Color)? {
        if viewModel.isRelaunchScheduled {
            let text: String
            if let tag = viewModel.targetVersionTag {
                text = l10n.updateReadyToRelaunchVersion(tag)
            } else {
                text = l10n.updateReadyToRelaunch
            }
            return (text, HimalayaColor.statusGreen(isDark))
        }
        if viewModel.isLaunchingRelaunchSwap {
            let versionSuffix = viewModel.targetVersionTag.map { " \($0)" } ?? ""
            let text = "\(l10n.updateStageTitle(.schedulingSwap))\(versionSuffix) · \(viewModel.displayProgressPercent)%"
            return (text, HimalayaColor.textSecondary(isDark))
        }
        if case .downloading(_, _, let stage) = viewModel.state {
            let versionSuffix = viewModel.targetVersionTag.map { " \($0)" } ?? ""
            let stageTitle = l10n.updateStageTitle(stage)
            if stage == .downloading {
                if viewModel.isProgressIndeterminate {
                    if viewModel.downloadReceivedBytes > 0 {
                        let received = formatSingleBytes(viewModel.downloadReceivedBytes)
                        return ("\(stageTitle)\(versionSuffix) · \(received)", HimalayaColor.textSecondary(isDark))
                    }
                    return ("\(stageTitle)\(versionSuffix)", HimalayaColor.textSecondary(isDark))
                }
                if let expected = viewModel.downloadExpectedBytes, expected > 0 {
                    let bytes = formatBytePair(received: viewModel.downloadReceivedBytes, expected: expected)
                    return ("\(stageTitle)\(versionSuffix) · \(bytes) · \(viewModel.displayProgressPercent)%", HimalayaColor.textSecondary(isDark))
                }
            }
            return ("\(stageTitle)\(versionSuffix) · \(viewModel.displayProgressPercent)%", HimalayaColor.textSecondary(isDark))
        }
        if viewModel.hasSupersedingUpdate, let latestTag = viewModel.availableRelease?.tagName {
            if let stagedTag = viewModel.stagedManifest?.release.tagName {
                return (l10n.updateNewerAvailable(stagedTag: stagedTag, latestTag: latestTag), accent)
            }
            return (l10n.updateAvailable(latestTag), accent)
        }
        let hasStagedBundle = viewModel.machine.baseline.isStagedReady && viewModel.stagedManifest != nil
        if hasStagedBundle, let tag = viewModel.stagedManifest?.release.tagName {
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

    private static func formatSingleBytes(_ bytes: Int64) -> String {
        let clamped = max(0, bytes)
        if clamped >= 1_000_000 {
            let mb = Double(clamped) / 1_000_000.0
            return String(format: "%.1f MB", mb)
        }
        let kb = max(1, Int((Double(clamped) / 1_000.0).rounded()))
        return "\(kb) KB"
    }

    private static func formatBytePair(received: Int64, expected: Int64) -> String {
        let clampedReceived = max(0, min(received, expected))
        if expected >= 1_000_000 {
            let recvMB = Double(clampedReceived) / 1_000_000.0
            let expMB = Double(expected) / 1_000_000.0
            return String(format: "%.1f / %.1f MB", recvMB, expMB)
        }
        let recvKB = Int((Double(clampedReceived) / 1_000.0).rounded())
        let expKB = max(1, Int((Double(expected) / 1_000.0).rounded()))
        return "\(recvKB) / \(expKB) KB"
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

    var body: some View {
        let isDark = colorScheme == .dark
        let trackColor = isDark ? HimalayaColor.segmentedTrack(true) : Color.black.opacity(0.09)
        let fillColor = isRelaunchScheduled ? HimalayaColor.statusGreen(isDark) : theme.accent
        let clampedFraction = min(max(fraction, 0.0), 1.0)

        GeometryReader { proxy in
            let barWidth = max(0, proxy.size.width * clampedFraction)
            ZStack(alignment: .leading) {
                Capsule(style: .circular)
                    .fill(trackColor)

                if isIndeterminate {
                    IndeterminateProgressFillView(
                        fillColor: fillColor,
                        reduceMotion: reduceMotion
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
        .frame(height: 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct IndeterminateProgressFillView: View {
    let fillColor: Color
    let reduceMotion: Bool

    @State private var atTrailingEdge = false

    var body: some View {
        if reduceMotion {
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
            }
            .clipShape(Capsule(style: .circular))
        }
    }
}
