import SwiftUI
import HimalayaCore
import HimalayaDesign
import HimalayaInfra

public struct AntigravityModuleView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let l10n: L10n
    public let onOpenLogs: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onOpenLogs: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onOpenLogs = onOpenLogs
    }

    public var body: some View {
        let shouldShowErrorSlot = viewModel.activeOperation?.failureSummary == nil
        let showDrawer = viewModel.engineMode == .isolatedCopy && viewModel.injectionMonitor.isDrawerOpen

        ZStack {
            HimalayaScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if viewModel.discoveredApps.isEmpty {
                        AntigravityEmptyInstallCardView(viewModel: viewModel, l10n: l10n)
                    } else {
                        AntigravityHeroStageCardView(viewModel: viewModel, l10n: l10n)

                        if let operation = viewModel.activeOperation {
                            AntigravityOperationStepperCardView(
                                operation: operation,
                                l10n: l10n,
                                onOpenLogs: onOpenLogs,
                                onForceUninstall: operation.canEscalateToForceUninstall ? {
                                    viewModel.requestUninstall(mode: .force)
                                } : nil
                            ) {
                                viewModel.dismissActiveOperation()
                            }
                            .onHover { viewModel.setOperationCardHovered($0) }
                            .onDisappear { viewModel.setOperationCardHovered(false) }
                            .padding(.bottom, 4)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        AntigravityRuntimeModeCardView(viewModel: viewModel, l10n: l10n)
                        AntigravitySecurityCardView(viewModel: viewModel, l10n: l10n)
                    }
                    ReservedErrorSlot(message: shouldShowErrorSlot ? viewModel.errorMessage : nil)
                }
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.activeOperation != nil)
                .padding(.horizontal, 28)
                .padding(.vertical, 18)
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
            }

            if showDrawer {
                InjectionMonitorDrawerOverlayView(
                    viewModel: viewModel.injectionMonitor,
                    l10n: l10n
                )
                .zIndex(1)
                .transition(.opacity)
            }
        }
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: showDrawer)
        .sheet(isPresented: $viewModel.isUninstallSheetPresented) {
            AntigravityUninstallSheetView(viewModel: viewModel, l10n: l10n)
        }
    }
}

// MARK: - Live Multi-Step Operation Stepper Card

private struct AntigravityOperationStepperCardView: View {
    let operation: AntigravityOperationRun
    let l10n: L10n
    let onOpenLogs: (() -> Void)?
    let onForceUninstall: (() -> Void)?
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let isDark = colorScheme == .dark
        let titleText = Self.headerTitle(for: operation, l10n: l10n)
        let progressColor: Color = if operation.isFinished {
            operation.succeeded ? HimalayaColor.statusGreen(isDark) : HimalayaColor.statusRed(isDark)
        } else {
            theme.accent
        }

        ConcentricCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    headerStatusIndicator(isDark: isDark)

                    Text(titleText)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 8)

                    if operation.isFinished, let totalMs = operation.totalDurationMs {
                        Text(verbatim: Self.formatDuration(totalMs))
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                    } else {
                        Text(verbatim: "\(operation.completedStepCount) / \(operation.steps.count)")
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                    }

                    if operation.isFinished {
                        if !operation.succeeded, let onForceUninstall {
                            HimalayaDestructiveButton(
                                l10n.forceUninstallMenuItem,
                                systemImage: "bolt.slash",
                                prominence: .subtle,
                                action: onForceUninstall
                            )
                        }

                        if let onOpenLogs {
                            HimalayaSecondaryButton(
                                l10n.viewLogs,
                                systemImage: "doc.text.magnifyingglass",
                                action: onOpenLogs
                            )
                        }

                        HimalayaIconButton(
                            systemImage: "xmark",
                            helpText: l10n.dismiss,
                            action: onDismiss
                        )
                    }
                }
                .padding(.horizontal, 4)

                GeometryReader { proxy in
                    let barWidth = max(0, proxy.size.width * operation.progressFraction)
                    ZStack(alignment: .leading) {
                        Capsule(style: .circular)
                            .fill(HimalayaColor.segmentedTrack(isDark))
                        Capsule(style: .circular)
                            .fill(progressColor)
                            .frame(width: barWidth)
                    }
                }
                .frame(height: 2)
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 4) {
                    ForEach(operation.steps) { @Sendable step in
                        OperationStepRowView(step: step, isDark: isDark)
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 2)
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder
    private func headerStatusIndicator(isDark: Bool) -> some View {
        if !operation.isFinished {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.68)
                .frame(width: 14, height: 14)
        } else if operation.succeeded {
            HimalayaIcon("checkmark.circle.fill", size: 14)
                .foregroundStyle(HimalayaColor.statusGreen(isDark))
                .frame(width: 14, height: 14)
        } else {
            HimalayaIcon("xmark.circle.fill", size: 14)
                .foregroundStyle(HimalayaColor.statusRed(isDark))
                .frame(width: 14, height: 14)
        }
    }

    private static func headerTitle(for operation: AntigravityOperationRun, l10n: L10n) -> String {
        switch (operation.kind, operation.isFinished, operation.succeeded) {
        case (.buildCopy, false, _):
            return l10n.operationBuildCopyTitle
        case (.buildCopy, true, true):
            return l10n.operationBuildCopyDoneTitle
        case (.buildCopy, true, false):
            return l10n.operationBuildCopyFailedTitle
        case (.cleanBuildCopy, false, _):
            return l10n.operationCleanBuildTitle
        case (.cleanBuildCopy, true, true):
            return l10n.operationCleanBuildDoneTitle
        case (.cleanBuildCopy, true, false):
            return l10n.operationCleanBuildFailedTitle
        case (.uninstall, false, _):
            return l10n.operationUninstallTitle
        case (.uninstall, true, true):
            return l10n.operationUninstallDoneTitle
        case (.uninstall, true, false):
            return l10n.operationUninstallFailedTitle
        case (.forceUninstall, false, _):
            return l10n.operationForceUninstallTitle
        case (.forceUninstall, true, true):
            return l10n.operationForceUninstallDoneTitle
        case (.forceUninstall, true, false):
            return l10n.operationForceUninstallFailedTitle
        case (.launch, false, _):
            return l10n.operationLaunchTitle
        case (.launch, true, true):
            return l10n.operationLaunchDoneTitle
        case (.launch, true, false):
            return l10n.operationLaunchFailedTitle
        }
    }

    nonisolated static func formatDuration(_ ms: Int) -> String {
        if ms >= 1000 {
            return String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), Double(ms) / 1000.0)
        }
        return "\(ms) ms"
    }
}

private struct OperationStepRowView: View, Equatable {
    let step: OperationStepItem
    let isDark: Bool

    nonisolated init(step: OperationStepItem, isDark: Bool) {
        self.step = step
        self.isDark = isDark
    }

    var body: some View {
        let titleColor: Color = switch step.status {
        case .running, .succeeded:
            HimalayaColor.textPrimary(isDark)
        case .failed:
            HimalayaColor.statusRed(isDark)
        case .pending, .skipped:
            HimalayaColor.textTertiary(isDark)
        }
        let titleWeight: Font.Weight = (step.status == .running || step.status == .failed) ? .medium : .regular

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                stepIcon
                    .frame(width: 14, height: 14)

                Text(step.title)
                    .font(.system(size: 12.5, weight: titleWeight))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Spacer(minLength: 8)

                if step.status != .failed, let detail = step.detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if let durationMs = step.durationMs, step.status != .pending && step.status != .running {
                    Text(verbatim: AntigravityOperationStepperCardView.formatDuration(durationMs))
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                        .frame(minWidth: 58, alignment: .trailing)
                }
            }
            .frame(minHeight: 22)

            if step.status == .failed, let detail = step.detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .padding(.leading, 22)
                    .padding(.bottom, 2)
            }
        }
    }

    @ViewBuilder
    private var stepIcon: some View {
        switch step.status {
        case .pending:
            HimalayaIcon("circle", size: 11)
                .foregroundStyle(HimalayaColor.textTertiary(isDark).opacity(0.65))
        case .running:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.58)
        case .succeeded:
            HimalayaIcon("checkmark.circle.fill", size: 12.5)
                .foregroundStyle(HimalayaColor.statusGreen(isDark))
        case .skipped:
            HimalayaIcon("minus.circle", size: 12)
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
        case .failed:
            HimalayaIcon("xmark.circle.fill", size: 12.5)
                .foregroundStyle(HimalayaColor.statusRed(isDark))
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
                            proxyHub.testProxy(l10n: l10n)
                        }
                    }

                    Spacer(minLength: 12)

                    HStack(spacing: 8) {
                        if viewModel.engineMode == .isolatedCopy {
                            InjectionMonitorTriggerButton(
                                errorCount: viewModel.injectionMonitor.badgeErrorCount,
                                isActive: viewModel.injectionMonitor.isDrawerOpen,
                                helpText: l10n.injectionMonitorOpenHelp
                            ) {
                                viewModel.injectionMonitor.toggleDrawer()
                            }
                        }

                        HimalayaPrimaryButton(
                            l10n.launch,
                            systemImage: "play.fill",
                            size: .hero,
                            isLoading: viewModel.isLaunching,
                            isDisabled: viewModel.isBusy && !viewModel.isLaunching
                        ) {
                            viewModel.launchAntigravity(l10n: l10n)
                        }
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
                        HStack(spacing: 8) {
                            RuntimeCopyStatusBadge(
                                status: viewModel.runtimeCopyStatus,
                                pathTooltip: viewModel.runtimeBadgeTooltip(l10n: l10n),
                                l10n: l10n,
                                isDark: isDark
                            )

                            if viewModel.runtimeCopyStatus != .notBuilt {
                                HimalayaIconButton(
                                    systemImage: "folder",
                                    helpText: l10n.revealInFinder
                                ) {
                                    viewModel.revealRuntimeCopyInFinder()
                                }
                            }

                            HimalayaSecondaryButton(
                                viewModel.runtimeCopyStatus == .notBuilt ? l10n.buildCopy : l10n.rebuildCopy,
                                systemImage: "hammer",
                                isLoading: viewModel.isRebuilding,
                                isConfirmed: viewModel.isRebuildCopyConfirmed,
                                isDisabled: viewModel.isBusy && !viewModel.isRebuilding
                            ) {
                                viewModel.rebuildRuntimeCopy(mode: .standard, l10n: l10n)
                            }

                            HimalayaIconMenuButton(
                                systemImage: "ellipsis",
                                helpText: l10n.runtimeMoreActionsHelp,
                                isDisabled: viewModel.isBusy
                            ) {
                                Button {
                                    viewModel.cleanBuildRuntimeCopy(l10n: l10n)
                                } label: {
                                    Label(l10n.cleanBuildCopy, systemImage: "arrow.triangle.2.circlepath")
                                }

                                Divider()

                                Button {
                                    viewModel.requestUninstall(mode: .standard)
                                } label: {
                                    Label(l10n.uninstallRuntimeMenuItem, systemImage: "trash")
                                }

                                Button(role: .destructive) {
                                    viewModel.requestUninstall(mode: .force)
                                } label: {
                                    Label(l10n.forceUninstallMenuItem, systemImage: "bolt.slash")
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct RuntimeCopyStatusBadge: View {
    let status: RuntimeCopyStatus
    let pathTooltip: String
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        let shape = Capsule(style: .circular)
        let (dotColor, title): (Color, String) = switch status {
        case .ready:
            (HimalayaColor.statusGreen(isDark), l10n.runtimeCopyReady)
        case .needsUpdate:
            (HimalayaColor.statusAmber(isDark), l10n.runtimeCopyNeedsUpdate)
        case .notBuilt:
            (HimalayaColor.textTertiary(isDark), l10n.notBuiltYet)
        }

        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)

            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: HimalayaControlHeight.badge)
        .background(HimalayaColor.segmentedTrack(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
        .help(pathTooltip)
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
