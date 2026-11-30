import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

public struct AntigravityModuleView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let l10n: L10n

    public init(viewModel: AntigravityViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        HimalayaScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if viewModel.discoveredApps.isEmpty {
                    AntigravityEmptyInstallCardView(viewModel: viewModel, l10n: l10n)
                } else {
                    AntigravityHeroStageCardView(viewModel: viewModel, l10n: l10n)
                    AntigravityRuntimeModeCardView(viewModel: viewModel, l10n: l10n)
                    AntigravitySecurityCardView(viewModel: viewModel, l10n: l10n)
                }
                ReservedErrorSlot(message: viewModel.errorMessage)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 18)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Empty / Not Installed State

private struct AntigravityEmptyInstallCardView: View {
    let viewModel: AntigravityViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        ConcentricCard {
            VStack(alignment: .center, spacing: 16) {
                AntigravityModuleMark(size: 36, isSelected: true)

                HStack(spacing: 8) {
                    Text(verbatim: "Antigravity")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))

                    Text(verbatim: viewModel.architectureLabel)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .padding(.horizontal, 8)
                        .frame(height: HimalayaControlHeight.badge)
                        .background(HimalayaColor.segmentedTrack(isDark), in: Capsule(style: .circular))
                }

                HStack(spacing: 10) {
                    HimalayaPrimaryButton(
                        l10n.downloadAntigravity,
                        systemImage: "arrow.down.circle",
                        size: .standard
                    ) {
                        viewModel.openOfficialDownload()
                    }

                    if viewModel.homebrewAvailable {
                        HimalayaSecondaryButton(
                            l10n.installViaHomebrew,
                            systemImage: "terminal",
                            isLoading: viewModel.isInstallingHomebrew,
                            isDisabled: viewModel.isBusy && !viewModel.isInstallingHomebrew
                        ) {
                            viewModel.installWithHomebrew()
                        }
                    }

                    HimalayaSecondaryButton(
                        l10n.rescan,
                        systemImage: "arrow.clockwise",
                        isConfirmed: viewModel.isRescanConfirmed
                    ) {
                        viewModel.rescanApps()
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }
}

// MARK: - Hero Stage Card

private struct AntigravityHeroStageCardView: View {
    let viewModel: AntigravityViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let proxyHub = viewModel.proxyHub

        ConcentricCard {
            ZStack(alignment: .trailing) {
                HimalayaPeakMark(style: .watermark, size: 120)
                    .offset(x: 10, y: 12)
                    .allowsHitTesting(false)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            AntigravityModuleMark(size: 20, isSelected: true)
                            Text(verbatim: "Antigravity")
                                .font(.system(size: 22, weight: .bold))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        StatusPill(
                            tone: proxyHub.statusPillTone,
                            text: proxyHub.statusPillText(l10n: l10n),
                            isLoading: proxyHub.isManualProbing,
                            isConfirmed: proxyHub.isStatusProbeConfirmed
                        ) {
                            proxyHub.testProxy()
                        }
                    }

                    Spacer(minLength: 12)

                    HimalayaPrimaryButton(
                        l10n.launch,
                        systemImage: "play.fill",
                        size: .hero,
                        isLoading: viewModel.isLaunching,
                        isDisabled: viewModel.isBusy && !viewModel.isLaunching
                    ) {
                        viewModel.launchAntigravity()
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 10)
            }
        }
    }
}

// MARK: - Card 01 · Runtime Mode

private struct AntigravityRuntimeModeCardView: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let apps = viewModel.discoveredApps
        let onSelectApp: @MainActor @Sendable (DiscoveredApp) -> Void = { app in
            viewModel.selectSourceApp(app)
        }

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionRunMode)
            ConcentricCard {
                LabeledRow(l10n.sectionRunMode) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.isolatedCopy, title: l10n.engineIsolatedCopy),
                            HimalayaSegmentedOption(.directOriginal, title: l10n.engineDirectOriginal)
                        ],
                        selection: $viewModel.engineMode
                    )
                }

                HimalayaRowDivider()

                LabeledRow(l10n.sourceAppLabel) {
                    HStack(spacing: 6) {
                        HimalayaMenuButton(
                            viewModel.selectedApp?.path ?? "",
                            truncationMode: .middle
                        ) {
                            ForEach(apps) { @Sendable app in
                                SourceAppMenuItemButton(app: app, onSelect: onSelectApp)
                            }
                        }
                        .frame(maxWidth: 280)

                        HimalayaIconButton(
                            systemImage: "arrow.clockwise",
                            helpText: l10n.rescan,
                            isConfirmed: viewModel.isRescanConfirmed
                        ) {
                            viewModel.rescanApps()
                        }
                    }
                }

                if viewModel.engineMode == .isolatedCopy {
                    HimalayaRowDivider()

                    LabeledRow(l10n.runtimeCopyLabel) {
                        HStack(spacing: 10) {
                            Text(verbatim: viewModel.runtimeCopyExists ? viewModel.runtimeCopyPath : l10n.notBuiltYet)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 220, alignment: .trailing)

                            HimalayaSecondaryButton(
                                l10n.rebuildCopy,
                                systemImage: "hammer",
                                isLoading: viewModel.isRebuilding,
                                isConfirmed: viewModel.isRebuildCopyConfirmed,
                                isDisabled: viewModel.isBusy && !viewModel.isRebuilding
                            ) {
                                viewModel.rebuildRuntimeCopy()
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct SourceAppMenuItemButton: View {
    let app: DiscoveredApp
    let onSelect: @MainActor @Sendable (DiscoveredApp) -> Void

    nonisolated init(
        app: DiscoveredApp,
        onSelect: @escaping @MainActor @Sendable (DiscoveredApp) -> Void
    ) {
        self.app = app
        self.onSelect = onSelect
    }

    var body: some View {
        Button(app.path) {
            onSelect(app)
        }
    }
}

// MARK: - Card 02 · Security Protection

private struct AntigravitySecurityCardView: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.sectionSecurity)
            ConcentricCard {
                HimalayaToggleRow(l10n.preLaunchGate, isOn: $viewModel.preLaunchGateEnabled) {
                    FeatureDemoTrigger(
                        kind: .preLaunchGate,
                        title: l10n.preLaunchGate,
                        subtitle: l10n.preLaunchGateDemo
                    )
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.blockUDP, isOn: $viewModel.blockUDP) {
                    FeatureDemoTrigger(
                        kind: .blockUDP,
                        title: l10n.blockUDP,
                        subtitle: l10n.blockUDPDemo
                    )
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.guardOriginalApp, isOn: $viewModel.guardOriginalApp) {
                    FeatureDemoTrigger(
                        kind: .guardOriginalApp,
                        title: l10n.guardOriginalApp,
                        subtitle: l10n.guardOriginalDemo
                    )
                }
            }
        }
    }
}
