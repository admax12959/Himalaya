import HimalayaCore
import HimalayaDesign
import HimalayaInfra
import SwiftUI

private enum LaunchArgumentsSheetPresentation: Equatable, Sendable {
    case hidden
    case presented

    var isPresented: Bool {
        get { self == .presented }
        set { self = newValue ? .presented : .hidden }
    }
}

private enum ActivityPopoverPresentation: Equatable, Sendable {
    case hidden
    case presented

    var isPresented: Bool {
        get { self == .presented }
        set { self = newValue ? .presented : .hidden }
    }
}

private enum GateBoxLayoutOrientation: Equatable, Sendable {
    case horizontal
    case stacked

    static let breakpoint: CGFloat = 420
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> GateBoxLayoutOrientation {
        width < breakpoint ? .stacked : .horizontal
    }

    static func classify(width: CGFloat, current: GateBoxLayoutOrientation) -> GateBoxLayoutOrientation {
        switch current {
        case .horizontal:
            return width < (breakpoint - hysteresisHalfBand) ? .stacked : .horizontal
        case .stacked:
            return width >= (breakpoint + hysteresisHalfBand) ? .horizontal : .stacked
        }
    }
}

private enum NarrowRowOrientation: Equatable, Sendable {
    case inline
    case stacked

    static let breakpoint: CGFloat = 440
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> NarrowRowOrientation {
        width < breakpoint ? .stacked : .inline
    }

    static func classify(width: CGFloat, current: NarrowRowOrientation) -> NarrowRowOrientation {
        switch current {
        case .inline:
            return width < (breakpoint - hysteresisHalfBand) ? .stacked : .inline
        case .stacked:
            return width >= (breakpoint + hysteresisHalfBand) ? .inline : .stacked
        }
    }
}

public struct AntigravityModuleView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let proxyHub: ProxyHubViewModel
    public let l10n: L10n
    public let onNavigateToProxy: (() -> Void)?

    @State private var argumentsSheet: LaunchArgumentsSheetPresentation = .hidden
    @State private var activityPopover: ActivityPopoverPresentation = .hidden

    public init(
        viewModel: AntigravityViewModel,
        proxyHub: ProxyHubViewModel,
        l10n: L10n = L10n(.system),
        onNavigateToProxy: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.proxyHub = proxyHub
        self.l10n = l10n
        self.onNavigateToProxy = onNavigateToProxy
    }

    public init(
        viewModel: AntigravityViewModel,
        l10n: L10n,
        onNavigateToProxy: (() -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.proxyHub = viewModel.proxyHub
        self.l10n = l10n
        self.onNavigateToProxy = onNavigateToProxy
    }

    public var body: some View {
        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.antigravity.rawValue,
            title: l10n.moduleAntigravity
        ) {
            WorkspaceModuleIconView(moduleID: .antigravity, size: 20)
        } content: {
            if viewModel.discoveredApps.isEmpty {
                AntigravityNotInstalledCardView(viewModel: viewModel, l10n: l10n)
            } else {
                AntigravityHeroDirectLaunchCard(
                    viewModel: viewModel,
                    l10n: l10n,
                    onNavigateToProxy: onNavigateToProxy
                )
            }

            AntigravityNetworkCheckCard(
                viewModel: viewModel,
                l10n: l10n,
                onNavigateToProxy: onNavigateToProxy
            )

            AntigravityLaunchPolicyCard(
                viewModel: viewModel,
                l10n: l10n,
                onOpenArgumentsSheet: {
                    argumentsSheet = .presented
                }
            )

            AntigravityCLILaunchCard(
                viewModel: viewModel,
                l10n: l10n
            )
        }
        .headerStatus {
            AntigravityHeaderActivitySlot(
                viewModel: viewModel,
                l10n: l10n,
                popoverState: $activityPopover
            )
        }
        .sheet(isPresented: $argumentsSheet.isPresented) {
            LaunchArgumentsSheet(
                config: proxyHub.config,
                sourceAppPath: viewModel.selectedSourceApp?.path ?? "/Applications/Antigravity.app",
                agyCLIPath: viewModel.discoveredAgyCLI?.path,
                l10n: l10n
            ) {
                argumentsSheet = .hidden
            }
        }
        .onChange(of: viewModel.isActivityPillVisible) { _, visible in
            if !visible {
                activityPopover = .hidden
            }
        }
    }
}

// MARK: - Header Status Activity Pill (34pt, Zero Canvas Displacement, Popover Details & Cancel)

private struct AntigravityHeaderActivitySlot: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n
    @Binding var popoverState: ActivityPopoverPresentation

    var body: some View {
        if viewModel.isActivityPillVisible {
            AntigravityActivityPillButton(
                viewModel: viewModel,
                l10n: l10n,
                isPopoverOpen: popoverState.isPresented
            ) {
                popoverState = popoverState.isPresented ? .hidden : .presented
            }
            .popover(isPresented: $popoverState.isPresented, arrowEdge: .bottom) {
                AntigravityActivityPopoverContent(viewModel: viewModel, l10n: l10n)
            }
        }
    }
}

private struct AntigravityActivityPillButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let viewModel: AntigravityViewModel
    let l10n: L10n
    let isPopoverOpen: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let isCanceling = viewModel.diagnosticsMachine.isCanceling
        let progress = resolvedProgressFraction
        let ringTint = isCanceling ? HimalayaColor.statusRed(isDark) : theme.accent
        let labelText = resolvedLabelText

        Button(action: triggerAction) {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .stroke(
                            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                            lineWidth: 2
                        )
                    Circle()
                        .trim(from: 0, to: max(0.08, progress))
                        .stroke(ringTint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: progress)
                }
                .frame(width: 15, height: 15)
                .accessibilityHidden(true)

                Text(verbatim: labelText)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 12)
            .frame(minWidth: 152, maxWidth: 196, alignment: .leading)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                (isHovered || isPopoverOpen)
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
        .accessibilityLabel(labelText)
        .help(l10n.diagActivityPillHelp)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered || isPopoverOpen)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private var resolvedProgressFraction: Double {
        if viewModel.isInstallingHomebrew {
            return 0.45
        }
        let completed = viewModel.diagnosticsMachine.completedProbeCount
        return Double(completed) / Double(NetworkDiagnosticsMachine.probeCount)
    }

    private var resolvedLabelText: String {
        if viewModel.isInstallingHomebrew {
            return l10n.agInstallingHomebrew
        }
        switch viewModel.diagnosticsMachine.state {
        case .canceling:
            return l10n.diagCanceling
        case .running(_, _, let activeProbe, _, _):
            let completed = viewModel.diagnosticsMachine.completedProbeCount
            let shortName = l10n.diagProbeShortTitle(activeProbe)
            return "\(shortName) · \(completed)/\(NetworkDiagnosticsMachine.probeCount)"
        case .untested, .completed, .stale:
            return l10n.diagVerdictRunning
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

private struct AntigravityActivityPopoverContent: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme

    let viewModel: AntigravityViewModel
    let l10n: L10n

    var body: some View {
        let isDark = colorScheme == .dark
        let displayRows = viewModel.diagnosticsMachine.displayRows
        let isCanceling = viewModel.diagnosticsMachine.isCanceling

        VStack(alignment: .leading, spacing: 10) {
            if viewModel.isInstallingHomebrew {
                Text(l10n.agInstallingHomebrew)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                HStack(spacing: 8) {
                    Spacer(minLength: 8)
                    HimalayaSecondaryButton(l10n.cancel) {
                        viewModel.cancelHomebrewInstall()
                    }
                }
            } else {
                Text(l10n.sectionNetworkDiagnostics)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                let popoverL10n = l10n
                let accent = theme.accent
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(DiagnosticProbeID.allCases) { @Sendable probe in
                        ActivityStepPopoverRow(
                            title: popoverL10n.diagProbeTitle(probe),
                            phase: displayRows[probe.rawValue],
                            accentColor: accent,
                            isDark: isDark
                        )
                    }
                }

                HimalayaRowDivider()

                HStack(spacing: 10) {
                    Text(isCanceling ? l10n.diagActivityCancelingHint : l10n.diagActivityCancelHint)
                        .font(.system(size: 11.5))
                        .foregroundStyle(
                            isCanceling
                                ? HimalayaColor.statusRed(isDark)
                                : HimalayaColor.textTertiary(isDark)
                        )
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HimalayaSecondaryButton(
                        isCanceling ? l10n.diagCanceling : l10n.cancel,
                        isDisabled: !viewModel.diagnosticsMachine.isRunning
                    ) {
                        viewModel.toggleNetworkDiagnostics(l10n: l10n)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 286)
    }
}

private struct ActivityStepPopoverRow: View {
    let title: String
    let phase: DiagnosticRowPhase
    let accentColor: Color
    let isDark: Bool

    nonisolated init(
        title: String,
        phase: DiagnosticRowPhase,
        accentColor: Color,
        isDark: Bool
    ) {
        self.title = title
        self.phase = phase
        self.accentColor = accentColor
        self.isDark = isDark
    }

    var body: some View {
        let textColor: Color = switch phase {
        case .idle, .queued:
            HimalayaColor.textTertiary(isDark)
        case .running, .finished:
            HimalayaColor.textPrimary(isDark)
        }

        HStack(spacing: 8) {
            LeadingIndicatorSlot(
                idleContent: indicatorContent,
                isLoading: phase == .running,
                isConfirmed: false,
                checkmarkSize: 11,
                checkmarkColor: HimalayaColor.statusGreen(isDark),
                spinnerTint: accentColor,
                trailingSpacing: 0
            )

            Text(title)
                .font(.system(size: 12, weight: phase == .running ? .medium : .regular))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(height: 24)
    }

    private var indicatorContent: LeadingIndicatorIdleContent {
        switch phase {
        case .idle, .queued:
            return .symbol(name: "circle", size: 10.5, color: HimalayaColor.textTertiary(isDark).opacity(0.65))
        case .running:
            return .symbol(name: "circle", size: 10.5, color: accentColor)
        case .finished(let result):
            switch result.severity {
            case .pass:
                return .symbol(name: "checkmark.circle.fill", size: 12, color: HimalayaColor.statusGreen(isDark))
            case .warn:
                return .symbol(name: "exclamationmark.triangle.fill", size: 12, color: HimalayaColor.statusAmber(isDark))
            case .fail:
                return .symbol(name: "xmark.circle.fill", size: 12, color: HimalayaColor.statusRed(isDark))
            case .skipped:
                return .symbol(name: "minus.circle", size: 12, color: HimalayaColor.textTertiary(isDark))
            }
        }
    }
}

// MARK: - Not Installed State Card

private struct AntigravityNotInstalledCardView: View {
    let viewModel: AntigravityViewModel
    let l10n: L10n

    @State private var actionsLayout: NarrowRowOrientation = .inline
    @State private var hasMeasuredActionsWidth = false

    var body: some View {
        ConcentricCard {
            VStack(spacing: 12) {
                HimalayaEmptyStateView(
                    kind: .initial,
                    title: l10n.agNotInstalledTitle,
                    message: l10n.agNotInstalledSubtitle
                ) {
                    AntigravityModuleMark(size: 22, isSelected: true)
                }

                ZStack {
                    if actionsLayout == .stacked {
                        VStack(spacing: 8) {
                            HimalayaPrimaryButton(
                                l10n.downloadAntigravity,
                                systemImage: "arrow.down.circle",
                                fullWidth: true
                            ) {
                                viewModel.openOfficialDownload()
                            }

                            HStack(spacing: 8) {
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
                                    isConfirmed: viewModel.isRescanConfirmed,
                                    isDisabled: viewModel.isBusy
                                ) {
                                    viewModel.rescanInstalledApps()
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            HimalayaPrimaryButton(
                                l10n.downloadAntigravity,
                                systemImage: "arrow.down.circle"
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
                                isConfirmed: viewModel.isRescanConfirmed,
                                isDisabled: viewModel.isBusy
                            ) {
                                viewModel.rescanInstalledApps()
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 8)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next: NarrowRowOrientation
                    if hasMeasuredActionsWidth {
                        next = NarrowRowOrientation.classify(width: width, current: actionsLayout)
                    } else {
                        hasMeasuredActionsWidth = true
                        next = NarrowRowOrientation.classify(width: width)
                    }
                    if actionsLayout != next {
                        actionsLayout = next
                    }
                }

                if case .failed(let message) = viewModel.homebrewState {
                    HimalayaErrorCardView(
                        summary: message,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyAction,
                        retryTitle: l10n.retryAction,
                        onRetry: {
                            viewModel.installWithHomebrew()
                        }
                    )
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                }
            }
        }
    }
}

// MARK: - Hero Card · Compliant Direct Launch (Zero-Displacement Gate Slot)

private struct AntigravityHeroDirectLaunchCard: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n
    let onNavigateToProxy: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe

    @State private var gateOrientation: GateBoxLayoutOrientation = .horizontal
    @State private var hasMeasuredGateWidth = false

    var body: some View {
        let isDark = colorScheme == .dark
        let apps = viewModel.discoveredApps
        let selectedApp = viewModel.selectedSourceApp
        let versionBadgeText = formattedVersionBadge(for: selectedApp)
        let onSelectApp: @MainActor @Sendable (DiscoveredApp) -> Void = { app in
            viewModel.selectedSourceApp = app
        }

        ConcentricCard {
            VStack(alignment: .leading, spacing: 6) {
                // Card Header
                HStack(spacing: 8) {
                    Text(l10n.agDirectLaunchHeroTitle)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 6)

                    HimalayaBadge(
                        l10n.agZeroModifyBadge,
                        tone: .green,
                        leading: .symbol("checkmark.shield")
                    )

                    FeatureDemoTrigger(
                        kind: .directOriginalLaunch,
                        title: l10n.agDirectLaunchHeroTitle,
                        subtitle: l10n.agDirectLaunchDemo
                    )
                }
                .padding(.horizontal, 4)
                .frame(minHeight: 36)

                HimalayaRowDivider()

                // Target App Selector + Version/Arch Badge + Rescan
                HStack(spacing: 8) {
                    HimalayaMenuButton(
                        selectedApp?.path ?? "/Applications/Antigravity.app",
                        truncationMode: .middle,
                        isDisabled: viewModel.isBusy
                    ) {
                        ForEach(apps) { @Sendable app in
                            SourceAppMenuButton(app: app, onSelect: onSelectApp)
                        }
                    }
                    .frame(maxWidth: .infinity)

                    HimalayaBadge(versionBadgeText, tone: .neutral, monospaced: true)

                    HimalayaIconButton(
                        systemImage: "arrow.clockwise",
                        helpText: l10n.rescan,
                        isConfirmed: viewModel.isRescanConfirmed,
                        isDisabled: viewModel.isBusy
                    ) {
                        viewModel.rescanInstalledApps()
                    }
                }
                .padding(.horizontal, 4)
                .frame(minHeight: HimalayaControlHeight.rowMin)

                // Gate Status + 40pt Hero Launch CTA (Deterministic Orientation, Fixed 18+2+16pt Text Height)
                gateActionContainer(isDark: isDark)
            }
        }
    }

    @ViewBuilder
    private func gateActionContainer(isDark: Bool) -> some View {
        let innerShape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)

        ZStack {
            if gateOrientation == .stacked {
                VStack(alignment: .leading, spacing: 10) {
                    gateStatusTextBlock(isDark: isDark)
                    heroLaunchButton(fullWidth: true)
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    gateStatusTextBlock(isDark: isDark)
                    heroLaunchButton(fullWidth: false)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(HimalayaColor.segmentedTrack(isDark), in: innerShape)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: GateBoxLayoutOrientation
            if hasMeasuredGateWidth {
                next = GateBoxLayoutOrientation.classify(width: width, current: gateOrientation)
            } else {
                hasMeasuredGateWidth = true
                next = GateBoxLayoutOrientation.classify(width: width)
            }
            if gateOrientation != next {
                gateOrientation = next
            }
        }
    }

    @ViewBuilder
    private func gateStatusTextBlock(isDark: Bool) -> some View {
        let gateMeta = resolvedGateDisplay(isDark: isDark)

        // Strictly locked 2-line height (18pt + 2pt + 16pt = 36pt) guarantees ΔminY == 0pt across all states.
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                HimalayaIcon(gateMeta.line1Icon, size: 12.5)
                    .foregroundStyle(gateMeta.line1IconColor)
                    .frame(width: LeadingIndicatorSlot.slotSize, height: LeadingIndicatorSlot.slotSize)
                    .accessibilityHidden(true)

                Text(verbatim: gateMeta.line1Text)
                    .font(
                        gateMeta.line1Monospaced
                            ? .system(size: 13, weight: .medium, design: .monospaced)
                            : .system(size: 13, weight: .medium)
                    )
                    .monospacedDigit()
                    .foregroundStyle(gateMeta.line1Color)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(height: 18, alignment: .leading)

            HStack(spacing: 8) {
                Text(verbatim: gateMeta.line2Text)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(gateMeta.line2Color)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if gateMeta.showProxyLink, let onNavigateToProxy {
                    InlineGateLinkButton(title: l10n.agGoToProxyHub, action: onNavigateToProxy)
                }

                if gateMeta.showDetailsLink && viewModel.hasTechnicalDetails {
                    InlineGateLinkButton(title: l10n.showDetails) {
                        viewModel.openTechnicalDetails()
                    }
                }
            }
            .frame(height: 16, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func heroLaunchButton(fullWidth: Bool) -> some View {
        let isGateActive = viewModel.launchGateMachine.isBusy
        let isLaunching = viewModel.processState.isLaunching
        let isRunning = viewModel.processState.isRunning
        let isDisabled = isLaunching
            || isRunning
            || viewModel.isInstallingHomebrew
            || (viewModel.isRunningDiagnostics && !isGateActive)

        HeroDirectLaunchButton(
            launchLabel: l10n.launchAntigravity,
            cancelLabel: l10n.agCancelLaunch,
            launchingLabel: l10n.agLaunching,
            runningLabel: l10n.agRunning,
            isGateActive: isGateActive,
            isLaunching: isLaunching,
            isRunning: isRunning,
            isDisabled: isDisabled,
            fullWidth: fullWidth
        ) {
            viewModel.toggleLaunch(l10n: l10n)
        }
        .accessibilityIdentifier("antigravity.hero.launchButton")
        .smokeLayoutReport(.antigravityHeroButton, using: smokeLayoutProbe)
    }

    private struct GateDisplayMeta {
        let line1Icon: String
        let line1IconColor: Color
        let line1Text: String
        let line1Color: Color
        let line1Monospaced: Bool
        let line2Text: String
        let line2Color: Color
        let showProxyLink: Bool
        let showDetailsLink: Bool
    }

    private func resolvedGateDisplay(isDark: Bool) -> GateDisplayMeta {
        let cfg = viewModel.proxyHub.config
        let endpointText: String = switch cfg.routingMode {
        case .direct:
            l10n.routingModeDirectShort
        case .externalProxy:
            cfg.portMode == .socks5Only
                ? "\(l10n.portModeSocks5Only) · \(viewModel.proxyHub.endpointDisplayString())"
                : "SOCKS5 · \(viewModel.proxyHub.endpointDisplayString())"
        }
        let defaultLine1Color = HimalayaColor.textPrimary(isDark)
        let secondaryColor = HimalayaColor.textSecondary(isDark)
        let tertiaryColor = HimalayaColor.textTertiary(isDark)
        let green = HimalayaColor.statusGreen(isDark)
        let amber = HimalayaColor.statusAmber(isDark)
        let red = HimalayaColor.statusRed(isDark)

        if case .blocked(let reason) = viewModel.launchGateMachine.state, reason != .cancelled {
            let showProxy = (reason == .unreachable || reason == .httpOnlyPort || reason == .authRequired)
            let detailLine = viewModel.lastLaunchErrorMessage ?? l10n.gateBlockedReason(
                reason,
                host: viewModel.proxyHub.config.formattedHostForURL,
                port: viewModel.proxyHub.config.effectiveSocksPort
            )
            return GateDisplayMeta(
                line1Icon: "exclamationmark.triangle.fill",
                line1IconColor: red,
                line1Text: "\(l10n.agGateBlockedPrefix) · \(reason.rawValue)",
                line1Color: red,
                line1Monospaced: false,
                line2Text: detailLine,
                line2Color: secondaryColor,
                showProxyLink: showProxy,
                showDetailsLink: true
            )
        }

        if case .checkingConflict = viewModel.launchGateMachine.state {
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: tertiaryColor,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateCheckingConflict,
                line2Color: secondaryColor,
                showProxyLink: false,
                showDetailsLink: false
            )
        }

        if case .runningDiagnostics = viewModel.launchGateMachine.state {
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: tertiaryColor,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateRunning,
                line2Color: secondaryColor,
                showProxyLink: false,
                showDetailsLink: false
            )
        }

        switch viewModel.processState {
        case .launching:
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: tertiaryColor,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateLaunching,
                line2Color: secondaryColor,
                showProxyLink: false,
                showDetailsLink: false
            )
        case .running(let pid):
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: green,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agRunningWithPID(pid),
                line2Color: green,
                showProxyLink: false,
                showDetailsLink: false
            )
        case .notRunning:
            break
        }

        if !viewModel.preLaunchGateEnabled {
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: tertiaryColor,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateDisabledHint,
                line2Color: amber,
                showProxyLink: false,
                showDetailsLink: false
            )
        }

        switch viewModel.diagnosticsMachine.verdict {
        case .ready:
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: green,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGatePassedHint,
                line2Color: secondaryColor,
                showProxyLink: false,
                showDetailsLink: false
            )
        case .restricted:
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: amber,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateRestrictedHint,
                line2Color: amber,
                showProxyLink: false,
                showDetailsLink: false
            )
        case .blocked(let reason):
            let showProxy = (reason == .unreachable || reason == .httpOnlyPort || reason == .authRequired)
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: red,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateStaleBlockedHint,
                line2Color: red,
                showProxyLink: showProxy,
                showDetailsLink: true
            )
        case .none:
            return GateDisplayMeta(
                line1Icon: "network",
                line1IconColor: tertiaryColor,
                line1Text: endpointText,
                line1Color: defaultLine1Color,
                line1Monospaced: true,
                line2Text: l10n.agGateDefaultHint,
                line2Color: secondaryColor,
                showProxyLink: false,
                showDetailsLink: false
            )
        }
    }

    private func formattedVersionBadge(for app: DiscoveredApp?) -> String {
        if let version = app?.version, !version.isEmpty {
            return "\(version) · \(viewModel.architectureLabel)"
        }
        return viewModel.architectureLabel
    }
}

private struct SourceAppMenuButton: View {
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

private struct InlineGateLinkButton: View {
    @Environment(\.himalayaTheme) private var theme

    let title: String
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)

        Button(action: triggerAction) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.accent)
                .underline(isHovered)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4)
                .frame(height: 16)
                .overlay(HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused))
                .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .onHover { isHovered = $0 }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Width-Locked 40pt Hero CTA (Strict 5-Step Modifier Order + Focus Ring)

private struct HeroDirectLaunchButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let launchLabel: String
    let cancelLabel: String
    let launchingLabel: String
    let runningLabel: String
    let isGateActive: Bool
    let isLaunching: Bool
    let isRunning: Bool
    let isDisabled: Bool
    let fullWidth: Bool
    let action: () -> Void

    @State private var isHovered = false
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control + 1, style: .continuous)
        let fillColor = isRunning ? HimalayaColor.statusGreen(isDark) : theme.accent
        let fgColor = isRunning ? Color.white : theme.accentForeground
        let effectiveHovered = isHovered && !isDisabled

        let activeLabel: String = if isRunning {
            runningLabel
        } else if isLaunching {
            launchingLabel
        } else if isGateActive {
            cancelLabel
        } else {
            launchLabel
        }

        let idleSymbol: String = if isRunning {
            "checkmark"
        } else if isGateActive {
            "xmark"
        } else {
            "play.fill"
        }

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(name: idleSymbol, size: 13.5),
                    isLoading: isGateActive || isLaunching,
                    isConfirmed: false,
                    checkmarkSize: 13.5,
                    checkmarkColor: Color.white,
                    spinnerTint: fgColor,
                    trailingSpacing: 6
                )

                ZStack {
                    Text(launchLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(cancelLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(launchingLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(runningLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                        .hidden()
                    Text(activeLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .foregroundStyle(fgColor)
            .padding(.horizontal, 18)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(height: HimalayaControlHeight.hero)
            .background(fillColor.opacity(effectiveHovered ? 0.92 : 1.0), in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(Color.white.opacity(isDark ? 0.14 : 0.22), lineWidth: 1)
                    HimalayaFocusRing(shape: shape, isVisible: isKeyboardFocused, isSolidSurface: true)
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

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Card 02 · Launch Policy (3 Homogeneous 48pt Single-Line Setting Rows)

private struct AntigravityLaunchPolicyCard: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n
    let onOpenArgumentsSheet: () -> Void

    var body: some View {
        let isBusy = viewModel.isBusy

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionLaunchPolicy)

            ConcentricCard {
                HimalayaToggleRow(l10n.preLaunchGate, isOn: $viewModel.preLaunchGateEnabled) {
                    FeatureDemoTrigger(
                        kind: .preLaunchGate,
                        title: l10n.preLaunchGate,
                        subtitle: l10n.preLaunchGateDemo
                    )
                }
                .disabled(isBusy)

                HimalayaRowDivider()

                HimalayaToggleRow(l10n.blockUDP, isOn: $viewModel.blockUDP) {
                    FeatureDemoTrigger(
                        kind: .blockUDP,
                        title: l10n.blockUDP,
                        subtitle: l10n.blockUDPDemo
                    )
                }
                .disabled(isBusy)

                HimalayaRowDivider()

                LabeledRow(l10n.agEffectiveArgumentsLabel, helpText: l10n.agEffectiveArgumentsHelp) {
                    HimalayaSecondaryButton(
                        l10n.agViewArgumentsButton,
                        systemImage: "terminal",
                        action: onOpenArgumentsSheet
                    )
                }
            }
        }
    }
}

// MARK: - Card 03 · Antigravity CLI (`agy`) Terminal Login & Launch

private struct AntigravityCLILaunchCard: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var rowLayout: NarrowRowOrientation = .inline
    @State private var hasMeasuredRowWidth = false

    var body: some View {
        let isDark = colorScheme == .dark
        let cli = viewModel.discoveredAgyCLI
        let isLaunching = viewModel.agyCLIFeedback == .launching
        let isLaunched = viewModel.agyCLIFeedback == .launched
        let isCopied = viewModel.agyCLIFeedback == .copied
        let badgeText = cli.map { Self.displayPath($0.path) } ?? l10n.agAgyNotDetected
        let badgeTone: HimalayaBadgeTone = (cli != nil) ? .green : .neutral

        VStack(alignment: .leading, spacing: 0) {
            HimalayaSectionHeader(l10n.sectionAgyCLI)

            ConcentricCard {
                ZStack(alignment: .leading) {
                    if rowLayout == .stacked {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(l10n.agAgyTerminalLaunchLabel)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .help(l10n.agAgyTerminalLaunchHelp)

                                Spacer(minLength: 6)

                                HimalayaBadge(badgeText, tone: badgeTone, monospaced: cli != nil)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 196, alignment: .trailing)
                                    .help(badgeText)
                            }

                            HStack(spacing: 8) {
                                Spacer(minLength: 0)

                                HimalayaSecondaryButton(
                                    l10n.agAgyLaunchTerminalButton,
                                    systemImage: "terminal",
                                    isLoading: isLaunching,
                                    isConfirmed: isLaunched,
                                    isDisabled: cli == nil || isLaunching
                                ) {
                                    viewModel.launchAgyCLIInTerminal(l10n: l10n)
                                }

                                HimalayaIconButton(
                                    systemImage: "doc.on.doc",
                                    helpText: l10n.agAgyCopyCommandHelp,
                                    isConfirmed: isCopied
                                ) {
                                    viewModel.copyAgyCLICommand(l10n: l10n)
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        LabeledRow(l10n.agAgyTerminalLaunchLabel, helpText: l10n.agAgyTerminalLaunchHelp) {
                            HStack(spacing: 8) {
                                HimalayaBadge(badgeText, tone: badgeTone, monospaced: cli != nil)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 180, alignment: .trailing)
                                    .help(badgeText)

                                HimalayaSecondaryButton(
                                    l10n.agAgyLaunchTerminalButton,
                                    systemImage: "terminal",
                                    isLoading: isLaunching,
                                    isConfirmed: isLaunched,
                                    isDisabled: cli == nil || isLaunching
                                ) {
                                    viewModel.launchAgyCLIInTerminal(l10n: l10n)
                                }

                                HimalayaIconButton(
                                    systemImage: "doc.on.doc",
                                    helpText: l10n.agAgyCopyCommandHelp,
                                    isConfirmed: isCopied
                                ) {
                                    viewModel.copyAgyCLICommand(l10n: l10n)
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { width in
                    guard width > 0 else { return }
                    let next: NarrowRowOrientation
                    if hasMeasuredRowWidth {
                        next = NarrowRowOrientation.classify(width: width, current: rowLayout)
                    } else {
                        hasMeasuredRowWidth = true
                        next = NarrowRowOrientation.classify(width: width)
                    }
                    if rowLayout != next {
                        rowLayout = next
                    }
                }
            }

            if let errorMessage = viewModel.lastAgyCLIErrorMessage {
                HimalayaErrorCardView(
                    summary: errorMessage,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyAction
                )
                .padding(.top, 12)
            }
        }
    }

    private static func displayPath(_ rawPath: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if rawPath.hasPrefix(home + "/") {
            return "~" + rawPath.dropFirst(home.count)
        }
        return rawPath
    }
}
