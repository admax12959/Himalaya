import SwiftUI
import HimalayaCore
import HimalayaDesign

public struct AntigravityModuleView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    public init(viewModel: AntigravityViewModel, l10n: L10n) {
        self.viewModel = viewModel
        self.l10n = l10n
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if viewModel.discoveredApps.isEmpty {
                    emptyInstallCard
                } else {
                    heroStageCard
                    runtimeModeCard
                    securityCard
                }
                ReservedErrorSlot(message: viewModel.errorMessage)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 18)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Empty / Not Installed State

    private var emptyInstallCard: some View {
        let isDark = colorScheme == .dark

        return ConcentricCard {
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

                let downloadBtn = HimalayaPrimaryButton(
                    l10n.downloadAntigravity,
                    systemImage: "arrow.down.circle",
                    size: .standard
                ) {
                    viewModel.openOfficialDownload()
                }

                let brewBtn: HimalayaSecondaryButton? = viewModel.homebrewAvailable ? HimalayaSecondaryButton(
                    l10n.installViaHomebrew,
                    systemImage: "terminal",
                    isLoading: viewModel.isInstallingHomebrew
                ) {
                    viewModel.installWithHomebrew()
                } : nil

                let rescanBtn = HimalayaSecondaryButton(
                    l10n.rescan,
                    systemImage: "arrow.clockwise",
                    isConfirmed: viewModel.activeConfirmation == .rescan
                ) {
                    viewModel.rescanApps()
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        downloadBtn
                        if let brewBtn { brewBtn }
                        rescanBtn
                    }
                    VStack(spacing: 8) {
                        downloadBtn
                        HStack(spacing: 8) {
                            if let brewBtn { brewBtn }
                            rescanBtn
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        }
    }

    // MARK: - Hero Stage Card

    private var heroStageCard: some View {
        let isDark = colorScheme == .dark

        return ConcentricCard {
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
                            tone: viewModel.proxyHub.statusPillTone,
                            text: viewModel.proxyHub.statusPillText(l10n: l10n),
                            isLoading: viewModel.proxyHub.isManualProbing,
                            isConfirmed: viewModel.proxyHub.activeConfirmation == .statusProbe
                        ) {
                            viewModel.proxyHub.testProxy()
                        }
                    }

                    Spacer(minLength: 12)

                    HimalayaPrimaryButton(
                        l10n.launch,
                        systemImage: "play.fill",
                        size: .hero,
                        isLoading: viewModel.isLaunching
                    ) {
                        viewModel.launchAntigravity()
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 10)
            }
        }
    }

    // MARK: - Card 01 · Runtime Mode

    private var runtimeModeCard: some View {
        let isDark = colorScheme == .dark
        let engineBinding = Binding<AntigravityEngineMode>(
            get: { viewModel.proxyHub.config.engineMode },
            set: {
                guard viewModel.proxyHub.config.engineMode != $0 else { return }
                viewModel.proxyHub.config.engineMode = $0
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "01", title: l10n.sectionRunMode)
            ConcentricCard {
                LabeledRow(l10n.sectionRunMode) {
                    HimalayaSegmentedControl(
                        options: [
                            HimalayaSegmentedOption(.isolatedCopy, title: l10n.engineIsolatedCopy),
                            HimalayaSegmentedOption(.directOriginal, title: l10n.engineDirectOriginal)
                        ],
                        selection: engineBinding
                    )
                }

                HimalayaRowDivider()

                LabeledRow(l10n.sourceAppLabel) {
                    HStack(spacing: 6) {
                        HimalayaMenuButton(
                            viewModel.selectedApp?.path ?? "",
                            truncationMode: .middle
                        ) {
                            ForEach(viewModel.discoveredApps) { app in
                                Button(app.path) {
                                    viewModel.selectSourceApp(app)
                                }
                            }
                        }
                        .frame(maxWidth: 280)

                        HimalayaIconButton(
                            systemImage: "arrow.clockwise",
                            helpText: l10n.rescan,
                            isConfirmed: viewModel.activeConfirmation == .rescan
                        ) {
                            viewModel.rescanApps()
                        }
                    }
                }

                if viewModel.proxyHub.config.engineMode == .isolatedCopy {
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
                                isConfirmed: viewModel.activeConfirmation == .rebuildCopy
                            ) {
                                viewModel.rebuildRuntimeCopy()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Card 02 · Security Protection

    private var securityCard: some View {
        let gateBinding = Binding<Bool>(
            get: { viewModel.proxyHub.config.preLaunchGateEnabled },
            set: {
                guard viewModel.proxyHub.config.preLaunchGateEnabled != $0 else { return }
                viewModel.proxyHub.config.preLaunchGateEnabled = $0
            }
        )
        let udpBinding = Binding<Bool>(
            get: { viewModel.proxyHub.config.blockUDP },
            set: {
                guard viewModel.proxyHub.config.blockUDP != $0 else { return }
                viewModel.proxyHub.config.blockUDP = $0
            }
        )
        let guardBinding = Binding<Bool>(
            get: { viewModel.proxyHub.config.guardOriginalApp },
            set: {
                guard viewModel.proxyHub.config.guardOriginalApp != $0 else { return }
                viewModel.proxyHub.config.guardOriginalApp = $0
                viewModel.syncOriginalAppGuard()
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(index: "02", title: l10n.sectionSecurity)
            ConcentricCard {
                HimalayaToggleRow(l10n.preLaunchGate, isOn: gateBinding) {
                    FeatureDemoTrigger(
                        kind: .preLaunchGate,
                        title: l10n.preLaunchGate,
                        subtitle: l10n.preLaunchGateDemo
                    )
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.blockUDP, isOn: udpBinding) {
                    FeatureDemoTrigger(
                        kind: .blockUDP,
                        title: l10n.blockUDP,
                        subtitle: l10n.blockUDPDemo
                    )
                }

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.guardOriginalApp, isOn: guardBinding) {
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
