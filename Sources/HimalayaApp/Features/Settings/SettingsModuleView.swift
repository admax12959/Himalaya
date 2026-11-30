import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct SettingsModuleView: View {
    @Bindable public var preferencesController: AppPreferencesController
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(preferencesController: AppPreferencesController, l10n: L10n) {
        self.preferencesController = preferencesController
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark

        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(l10n.moduleSettings)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                appearanceCard(isDark: isDark)
                workspaceCard
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func appearanceCard(isDark: Bool) -> some View {
        let appearanceBinding = Binding<AppAppearance>(
            get: { preferencesController.preferences.appearance },
            set: {
                guard preferencesController.preferences.appearance != $0 else { return }
                preferencesController.preferences.appearance = $0
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionAppearance)
            ConcentricCard {
                LabeledRow(l10n.themeLabel) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.system, title: l10n.themeSystem),
                            HimalayaSegmentedOption(.light, title: l10n.themeLight),
                            HimalayaSegmentedOption(.dark, title: l10n.themeDark)
                        ],
                        selection: appearanceBinding
                    )
                }

                HimalayaRowDivider()

                LabeledRow(l10n.accentLabel) {
                    HStack(spacing: 4) {
                        ForEach(AccentPalette.allCases, id: \.self) { palette in
                            accentSwatch(palette: palette, isDark: isDark)
                        }
                    }
                }

                HimalayaRowDivider()

                LabeledRow(l10n.languageLabel) {
                    HimalayaMenuButton(languageDisplayName(preferencesController.preferences.language)) {
                        ForEach(AppLanguage.allCases, id: \.self) { lang in
                            Button(languageDisplayName(lang)) {
                                preferencesController.preferences.language = lang
                            }
                        }
                    }
                    .frame(width: 196)
                }
            }
        }
    }

    private func accentSwatch(palette: AccentPalette, isDark: Bool) -> some View {
        let isSelected = preferencesController.preferences.palette == palette
        let color = HimalayaTheme.accentColor(for: palette, isDark: isDark)

        return Button {
            HimalayaHaptics.snap()
            preferencesController.preferences.palette = palette
        } label: {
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

    private var workspaceCard: some View {
        let autoCollapseBinding = Binding<Bool>(
            get: { preferencesController.preferences.autoCollapseSidebar },
            set: {
                guard preferencesController.preferences.autoCollapseSidebar != $0 else { return }
                preferencesController.preferences.autoCollapseSidebar = $0
            }
        )
        let menuBarBinding = Binding<Bool>(
            get: { preferencesController.preferences.menuBarEnabled },
            set: {
                guard preferencesController.preferences.menuBarEnabled != $0 else { return }
                preferencesController.preferences.menuBarEnabled = $0
            }
        )
        let launchAtLoginBinding = Binding<Bool>(
            get: { preferencesController.preferences.launchAtLogin },
            set: {
                guard preferencesController.preferences.launchAtLogin != $0 else { return }
                preferencesController.setLaunchAtLogin($0)
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.sectionWorkspace)
            ConcentricCard {
                HimalayaToggleRow(l10n.autoCollapseSidebar, isOn: autoCollapseBinding)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.menuBarIcon, isOn: menuBarBinding)
                HimalayaRowDivider()
                HimalayaToggleRow(l10n.launchAtLogin, isOn: launchAtLoginBinding)
            }
        }
    }

    private func languageDisplayName(_ lang: AppLanguage) -> String {
        lang == .system ? l10n.languageSystem : lang.nativeDisplayName
    }
}
