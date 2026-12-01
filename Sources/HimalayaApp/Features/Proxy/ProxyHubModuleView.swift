import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct ProxyHubModuleView: View {
    @Bindable public var viewModel: ProxyHubViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: ProxyHubViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shouldShowTelemetry = !(viewModel.sourceMode == .managedSingBox && !viewModel.singBoxStatus.isInstalled)

        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(l10n.moduleProxy)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                ProxySourceDeckView(viewModel: viewModel, l10n: l10n)

                if shouldShowTelemetry {
                    ProxyTelemetryCardView(viewModel: viewModel, l10n: l10n)
                }

                if viewModel.sourceMode == .managedSingBox {
                    ProxyHubSingBoxCards(viewModel: viewModel, l10n: l10n)
                } else {
                    ProxyHubExternalCard(viewModel: viewModel, l10n: l10n)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $viewModel.activeSheet) { sheet in
            switch sheet {
            case .templateEditor:
                TemplateEditorSheet(viewModel: viewModel, l10n: l10n)
            case .configPreview:
                ConfigPreviewSheet(viewModel: viewModel, l10n: l10n)
            }
        }
    }
}

// MARK: - 1:1 Source Selector Deck (Pure Source Choice, Zero Status Duplication)

private struct ProxySourceDeckView: View {
    @Bindable var viewModel: ProxyHubViewModel
    let l10n: L10n

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            ProxySourceCardButton(
                title: l10n.modeManagedSingBox,
                systemImage: "cpu",
                isSelected: viewModel.sourceMode == .managedSingBox
            ) {
                selectMode(.managedSingBox)
            }

            ProxySourceCardButton(
                title: l10n.modeExternalProxy,
                systemImage: "network",
                isSelected: viewModel.sourceMode == .external
            ) {
                selectMode(.external)
            }
        }
    }

    private func selectMode(_ mode: ProxySourceMode) {
        guard viewModel.sourceMode != mode else { return }
        HimalayaHaptics.snap()
        withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
            viewModel.sourceMode = mode
        }
    }
}

private struct ProxySourceCardButton: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let chipShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let borderColor: Color = if isSelected {
            theme.accent.opacity(isDark ? 0.52 : 0.44)
        } else if isHovered {
            HimalayaColor.borderControl(isDark)
        } else {
            HimalayaColor.borderSubtle(isDark)
        }
        let chipFill: Color = isSelected
            ? theme.accent.opacity(isDark ? 0.14 : 0.10)
            : HimalayaColor.segmentedTrack(isDark)
        let chipForeground: Color = isSelected
            ? theme.accent
            : HimalayaColor.textSecondary(isDark)

        Button(action: action) {
            HStack(spacing: 10) {
                HimalayaIcon(systemImage, size: 13)
                    .foregroundStyle(chipForeground)
                    .frame(width: 26, height: 26)
                    .background(chipFill, in: chipShape)

                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                ZStack {
                    Circle()
                        .strokeBorder(
                            isSelected ? theme.accent : HimalayaColor.borderControl(isDark),
                            lineWidth: 1.5
                        )
                        .background(
                            Circle()
                                .fill(isSelected ? theme.accent : Color.clear)
                        )
                        .frame(width: 16, height: 16)

                    if isSelected {
                        Circle()
                            .fill(theme.accentForeground)
                            .frame(width: 6, height: 6)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity)
            .frame(height: HimalayaControlHeight.rowMin)
            .background(HimalayaColor.cardSurface(isDark), in: shape)
            .overlay(alignment: .top) {
                if !isSelected {
                    Rectangle()
                        .fill(HimalayaColor.topSpecular(isDark))
                        .frame(height: 1)
                        .padding(.horizontal, 14)
                        .allowsHitTesting(false)
                }
            }
            .overlay(
                shape.strokeBorder(borderColor, lineWidth: isSelected ? 1.5 : 1)
            )
            .shadow(
                color: Color.black.opacity(isDark ? 0.18 : 0.04),
                radius: 2,
                x: 0,
                y: 1
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
    }
}
