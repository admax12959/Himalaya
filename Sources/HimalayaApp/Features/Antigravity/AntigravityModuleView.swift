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

private enum CockpitHoverPhase: Equatable, Sendable {
    case idle
    case hovering
}

private enum KineticShockwavePhase: Equatable, Sendable {
    case resting
    case liftoffBurst
    case touchdownImplode
}

private enum CockpitStageWidthTier: Equatable, Sendable {
    case regular
    case compact

    static let breakpoint: CGFloat = 460
    static let hysteresisHalfBand: CGFloat = 7

    static func classify(width: CGFloat) -> CockpitStageWidthTier {
        width < breakpoint ? .compact : .regular
    }

    static func classify(width: CGFloat, current: CockpitStageWidthTier) -> CockpitStageWidthTier {
        switch current {
        case .regular:
            return width < (breakpoint - hysteresisHalfBand) ? .compact : .regular
        case .compact:
            return width >= (breakpoint + hysteresisHalfBand) ? .regular : .compact
        }
    }
}

public struct AntigravityModuleView: View {
    @Bindable public var viewModel: AntigravityViewModel
    public let proxyHub: ProxyHubViewModel
    public let l10n: L10n
    public let onNavigateToProxy: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var argumentsSheet: LaunchArgumentsSheetPresentation = .hidden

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
        let isDetailsRoute = viewModel.activeRoute == .diagnosticsDetails

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.antigravity.rawValue,
            title: isDetailsRoute ? l10n.agDetailsHeaderTitle : l10n.moduleAntigravity,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .antigravity, size: 20)
        } content: {
            if isDetailsRoute {
                AntigravityDiagnosticsDetailView(
                    viewModel: viewModel,
                    l10n: l10n,
                    onNavigateToProxy: onNavigateToProxy
                )
                .transition(.opacity)
            } else {
                AntigravityCockpitStageView(
                    viewModel: viewModel,
                    l10n: l10n,
                    onOpenDiagnosticsDetails: {
                        withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                            viewModel.activeRoute = .diagnosticsDetails
                        }
                    }
                )
                .transition(.opacity)
            }
        }
        .headerUtilities {
            if isDetailsRoute {
                HimalayaSecondaryButton(l10n.agDetailsBackTitle, systemImage: "chevron.left") {
                    withAnimation(HimalayaMotion.standard(reduceMotion: reduceMotion)) {
                        viewModel.activeRoute = .cockpit
                    }
                }
            } else {
                HStack(spacing: 6) {
                    if viewModel.selectedTarget == .cli {
                        HimalayaIconButton(
                            systemImage: "doc.on.doc",
                            helpText: l10n.agAgyCopyCommandHelp,
                            isConfirmed: viewModel.agyCLIFeedback == .copied
                        ) {
                            viewModel.copyAgyCLICommand(l10n: l10n)
                        }
                    }

                    AntigravityParamsHeaderButton(
                        title: l10n.agParamsButton,
                        helpText: l10n.agParamsButtonHelp,
                        hasCustomSettings: proxyHub.config.hasCustomAntigravityLaunchSettings
                    ) {
                        argumentsSheet = .presented
                    }
                }
            }
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: viewModel.activeRoute)
        .sheet(isPresented: $argumentsSheet.isPresented) {
            LaunchArgumentsSheet(
                viewModel: viewModel,
                l10n: l10n
            ) {
                argumentsSheet = .hidden
            }
        }
    }
}

// MARK: - Top-Right Compact Parameters Button

private struct AntigravityParamsHeaderButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let helpText: String
    let hasCustomSettings: Bool
    let action: () -> Void

    @State private var hoverPhase: CockpitHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let isHovered = hoverPhase == .hovering

        Button(action: triggerAction) {
            HStack(spacing: 6) {
                HimalayaIcon("slider.horizontal.3", size: 12)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: true, vertical: false)

                if hasCustomSettings {
                    Circle()
                        .fill(theme.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered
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
        .accessibilityLabel(helpText)
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .onHover { hoverPhase = $0 ? .hovering : .idle }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Single-Focal Serene Cockpit Stage

private struct AntigravityCockpitStageView: View {
    @Bindable var viewModel: AntigravityViewModel
    let l10n: L10n
    let onOpenDiagnosticsDetails: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.smokeLayoutProbe) private var smokeLayoutProbe

    @State private var widthTier: CockpitStageWidthTier = .regular
    @State private var hasMeasuredWidth = false
    @State private var orbHoverPhase: CockpitHoverPhase = .idle
    @State private var revealPhase: ProbingRevealPhase = .hidden
    @State private var shockwavePhase: KineticShockwavePhase = .resting
    @State private var shockwaveTask: Task<Void, Never>?
    @State private var uptimeTick: Date = Date()

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let stageShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let target = viewModel.selectedTarget
        let lifecycle = viewModel.lifecycle(for: target)
        let settleFeedback = viewModel.settleFeedback(for: target)
        let activeRunID = viewModel.diagnosticsMachine.activeRunID
        let isDiagRevealed = revealPhase.isRevealed(for: activeRunID)
        let isAppMissing = (target == .app && viewModel.discoveredApps.isEmpty)
        let canStop = viewModel.canStopTarget(target)
        let isStopPreview = (orbHoverPhase == .hovering && lifecycle.isRunning && canStop)
        let auraColor = resolvedStageAuraColor(
            lifecycle: lifecycle,
            settleFeedback: settleFeedback,
            isStopPreview: isStopPreview,
            isHovered: orbHoverPhase == .hovering,
            isDark: isDark
        )
        let stagePaddingH: CGFloat = widthTier == .compact ? 16 : 28

        VStack(spacing: 0) {
            // 1. Floating App | CLI Pill Switcher (Each segment carries its own live semantic status dot)
            AntigravityTargetPillSwitcher(
                selectedTarget: $viewModel.selectedTarget,
                appDotTone: targetSegmentDotTone(for: .app),
                cliDotTone: targetSegmentDotTone(for: .cli),
                l10n: l10n
            )
            .padding(.top, 20)

            Spacer(minLength: 16)

            // 2. Single Grand 112pt Kinetic Orb + 3-Beat Anti-Gravity Motion Choreography
            AntigravityKineticOrbStage(
                target: target,
                lifecycle: lifecycle,
                settleFeedback: settleFeedback,
                isDiagRevealed: isDiagRevealed,
                completedProbes: viewModel.diagnosticsMachine.completedProbeCount,
                totalProbes: NetworkDiagnosticsMachine.probeCount,
                isAppMissing: isAppMissing,
                isStopPreview: isStopPreview,
                hoverPhase: $orbHoverPhase,
                shockwavePhase: shockwavePhase,
                accessibilityLabel: resolvedOrbAccessibilityLabel(
                    target: target,
                    lifecycle: lifecycle,
                    isAppMissing: isAppMissing
                ),
                helpText: resolvedOrbHelpText(
                    target: target,
                    lifecycle: lifecycle,
                    isAppMissing: isAppMissing
                )
            ) {
                handlePrimaryStageAction(target: target, isAppMissing: isAppMissing)
            }

            // 3. Locked 2-Line Status Block (Constant 44pt Height -> Zero Vertical Displacement)
            VStack(spacing: 4) {
                Text(verbatim: resolvedStageTitle(
                    target: target,
                    lifecycle: lifecycle,
                    settleFeedback: settleFeedback,
                    isDiagRevealed: isDiagRevealed,
                    isAppMissing: isAppMissing,
                    isStopPreview: isStopPreview
                ))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(height: 22)

                Text(verbatim: resolvedStageSubtitle(
                    target: target,
                    lifecycle: lifecycle,
                    settleFeedback: settleFeedback,
                    isAppMissing: isAppMissing
                ))
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(
                    (lifecycle.isBlocked || lifecycle.isFailed)
                        ? HimalayaColor.statusRed(isDark)
                        : HimalayaColor.textSecondary(isDark)
                )
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(height: 18)
            }
            .padding(.top, 16)
            .frame(maxWidth: .infinity)

            // 4. Crisp Unified Primary Pill CTA (Anchored for --gui-smoke Zero-Displacement Gate)
            AntigravityStageCTAButton(
                presentation: resolvedCTAPresentation(
                    target: target,
                    lifecycle: lifecycle,
                    settleFeedback: settleFeedback,
                    isDiagRevealed: isDiagRevealed,
                    isAppMissing: isAppMissing,
                    isStopPreview: isStopPreview,
                    isDark: isDark
                ),
                hoverPhase: $orbHoverPhase
            ) {
                handlePrimaryStageAction(target: target, isAppMissing: isAppMissing)
            }
            .accessibilityIdentifier("antigravity.hero.launchButton")
            .smokeLayoutReport(.antigravityHeroButton, using: smokeLayoutProbe)
            .padding(.top, 12)

            if isAppMissing {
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
                .padding(.top, 10)
            }

            Spacer(minLength: 16)

            // 5. Bottom Progressive Disclosure Diagnostics Capsule
            AntigravityDiagnosticsCapsuleButton(
                dotTone: resolvedCapsuleDotTone(isDiagRevealed: isDiagRevealed),
                summaryText: resolvedCapsuleSummaryText(isDiagRevealed: isDiagRevealed),
                inspectLabel: l10n.agCheckCapsuleInspect,
                helpText: l10n.agCheckCapsuleHelp,
                isCompact: widthTier == .compact,
                action: onOpenDiagnosticsDetails
            )
            .accessibilityIdentifier("antigravity.diagnostics.runButton")
            .smokeLayoutReport(.antigravityDiagnosticsButton, using: smokeLayoutProbe)
            .padding(.bottom, 20)
        }
        .padding(.horizontal, stagePaddingH)
        .frame(maxWidth: .infinity, minHeight: 416)
        .background(
            ZStack {
                stageShape.fill(HimalayaColor.cardSurface(isDark))
                stageShape.fill(
                    RadialGradient(
                        colors: [auraColor, Color.clear],
                        center: UnitPoint(x: 0.5, y: 0.44),
                        startRadius: 12,
                        endRadius: 210
                    )
                )
            }
        )
        .overlay(
            stageShape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: auraColor)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { width in
            guard width > 0 else { return }
            let next: CockpitStageWidthTier
            if hasMeasuredWidth {
                next = CockpitStageWidthTier.classify(width: width, current: widthTier)
            } else {
                hasMeasuredWidth = true
                next = CockpitStageWidthTier.classify(width: width)
            }
            if widthTier != next {
                widthTier = next
            }
        }
        .task(id: activeRunID) {
            await updateRevealPhase(for: activeRunID)
        }
        .task(id: lifecycle.managedPID) {
            guard lifecycle.isRunning else { return }
            uptimeTick = Date()
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                uptimeTick = Date()
            }
        }
        .onChange(of: viewModel.selectedTarget) { _, _ in
            orbHoverPhase = .idle
            shockwavePhase = .resting
        }
        .onChange(of: settleFeedback) { _, nextFeedback in
            triggerShockwave(for: nextFeedback)
        }
        .onDisappear {
            shockwaveTask?.cancel()
            shockwaveTask = nil
            revealPhase = .hidden
            orbHoverPhase = .idle
        }
    }

    // MARK: - Actions & Choreography Drivers

    private func handlePrimaryStageAction(target: AntigravityLaunchTarget, isAppMissing: Bool) {
        if isAppMissing {
            viewModel.openOfficialDownload()
            return
        }
        viewModel.primaryAction(for: target, l10n: l10n)
    }

    private func triggerShockwave(for feedback: AntigravityTargetSettleFeedback) {
        shockwaveTask?.cancel()
        shockwaveTask = nil
        guard !reduceMotion else {
            shockwavePhase = .resting
            return
        }
        switch feedback {
        case .justIgnited:
            shockwavePhase = .resting
            shockwaveTask = Task { @MainActor in
                withAnimation(.easeOut(duration: 0.22)) {
                    shockwavePhase = .liftoffBurst
                }
                do {
                    try await Task.sleep(for: .milliseconds(260))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                shockwavePhase = .resting
            }
        case .justStopped:
            shockwavePhase = .resting
            shockwaveTask = Task { @MainActor in
                withAnimation(.easeOut(duration: 0.20)) {
                    shockwavePhase = .touchdownImplode
                }
                do {
                    try await Task.sleep(for: .milliseconds(240))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                shockwavePhase = .resting
            }
        case .none:
            shockwavePhase = .resting
        }
    }

    private func updateRevealPhase(for runID: UInt64) async {
        guard runID != 0 else {
            revealPhase = .hidden
            return
        }
        revealPhase = .waiting(taskID: runID)
        do {
            try await Task.sleep(for: .milliseconds(150))
        } catch {
            return
        }
        if !Task.isCancelled && viewModel.diagnosticsMachine.activeRunID == runID {
            revealPhase = .revealed(taskID: runID)
        }
    }

    // MARK: - Pure Presentation Projections

    private func targetSegmentDotTone(for target: AntigravityLaunchTarget) -> TargetSegmentDotTone {
        let machine = viewModel.lifecycle(for: target)
        let settle = viewModel.settleFeedback(for: target)
        if case .justIgnited = settle {
            return .green
        }
        switch machine.state {
        case .running:
            return .green
        case .gating, .launching, .stopping:
            return .accent
        case .blocked, .failed:
            return .red
        case .idle:
            return .hidden
        }
    }

    private func resolvedStageAuraColor(
        lifecycle: AntigravityTargetLifecycleMachine,
        settleFeedback: AntigravityTargetSettleFeedback,
        isStopPreview: Bool,
        isHovered: Bool,
        isDark: Bool
    ) -> Color {
        let strength: Double = isDark ? 0.16 : 0.11
        if case .justIgnited = settleFeedback {
            return HimalayaColor.statusGreen(isDark).opacity(strength)
        }
        switch lifecycle.state {
        case .running:
            return isStopPreview
                ? HimalayaColor.statusRed(isDark).opacity(strength)
                : HimalayaColor.statusGreen(isDark).opacity(strength)
        case .gating, .launching:
            return theme.accent.opacity(strength)
        case .stopping:
            return HimalayaColor.statusAmber(isDark).opacity(strength)
        case .blocked, .failed:
            return HimalayaColor.statusRed(isDark).opacity(strength * 0.85)
        case .idle:
            return isHovered ? theme.accent.opacity(strength * 0.75) : Color.clear
        }
    }

    private func resolvedStageTitle(
        target: AntigravityLaunchTarget,
        lifecycle: AntigravityTargetLifecycleMachine,
        settleFeedback: AntigravityTargetSettleFeedback,
        isDiagRevealed: Bool,
        isAppMissing: Bool,
        isStopPreview: Bool
    ) -> String {
        if isAppMissing {
            return l10n.agNotInstalledTitle
        }
        if case .justIgnited = settleFeedback {
            return l10n.agTargetLaunchedTitle(target)
        }
        switch lifecycle.state {
        case .gating:
            if isDiagRevealed {
                return l10n.agTargetCheckingTitle(
                    completed: viewModel.diagnosticsMachine.completedProbeCount,
                    total: NetworkDiagnosticsMachine.probeCount
                )
            }
            return l10n.agOneClickLaunch(target)
        case .launching:
            return l10n.agTargetLaunchingTitle(target)
        case .running:
            return isStopPreview ? l10n.agStopTarget(target) : l10n.agTargetRunningTitle(target)
        case .stopping:
            return l10n.agTargetStoppingTitle(target)
        case .blocked(let reason):
            return l10n.agBlockedStageTitle(reason)
        case .failed:
            return l10n.agTargetFailedTitle
        case .idle:
            if settleFeedback == .justStopped {
                return l10n.agTargetStoppedTitle(target)
            }
            return l10n.agOneClickLaunch(target)
        }
    }

    private func resolvedStageSubtitle(
        target: AntigravityLaunchTarget,
        lifecycle: AntigravityTargetLifecycleMachine,
        settleFeedback: AntigravityTargetSettleFeedback,
        isAppMissing: Bool
    ) -> String {
        if isAppMissing {
            return l10n.agNotInstalledSubtitle
        }
        let endpoint = viewModel.proxyHub.endpointDisplayString()
        let baseMeta: String = switch target {
        case .app:
            endpoint
        case .cli:
            "\(l10n.agParamsTerminalName(viewModel.proxyHub.config.launchOverrides.agyTerminalApp)) · \(endpoint)"
        }

        if case .justIgnited(let pid) = settleFeedback {
            return "PID \(pid)"
        }
        switch lifecycle.state {
        case .running(let pid, let ignitedAt):
            let uptime = AntigravityViewModel.formatUptime(since: ignitedAt, now: uptimeTick)
            return "PID \(pid) · \(uptime)"
        case .stopping(let pid):
            return "PID \(pid)"
        case .blocked:
            return l10n.agTargetBlockedTapHint
        case .failed(let message):
            return message
        case .idle, .gating, .launching:
            return baseMeta
        }
    }

    private func resolvedOrbAccessibilityLabel(
        target: AntigravityLaunchTarget,
        lifecycle: AntigravityTargetLifecycleMachine,
        isAppMissing: Bool
    ) -> String {
        if isAppMissing { return l10n.downloadAntigravity }
        switch lifecycle.state {
        case .gating, .launching: return l10n.agCancelCheck
        case .running: return l10n.agStopTarget(target)
        case .stopping: return l10n.agStopping
        case .blocked, .failed: return l10n.retry
        case .idle: return l10n.agOneClickLaunch(target)
        }
    }

    private func resolvedOrbHelpText(
        target: AntigravityLaunchTarget,
        lifecycle: AntigravityTargetLifecycleMachine,
        isAppMissing: Bool
    ) -> String {
        resolvedOrbAccessibilityLabel(target: target, lifecycle: lifecycle, isAppMissing: isAppMissing)
    }

    private func resolvedCTAPresentation(
        target: AntigravityLaunchTarget,
        lifecycle: AntigravityTargetLifecycleMachine,
        settleFeedback: AntigravityTargetSettleFeedback,
        isDiagRevealed: Bool,
        isAppMissing: Bool,
        isStopPreview: Bool,
        isDark: Bool
    ) -> StageCTAPresentation {
        if isAppMissing {
            return StageCTAPresentation(
                title: l10n.downloadAntigravity,
                symbol: "arrow.down.circle",
                tone: .accent,
                isLoading: false,
                isConfirmed: false,
                isDisabled: false
            )
        }
        if case .justIgnited = settleFeedback {
            return StageCTAPresentation(
                title: l10n.agTargetReadyHitstop,
                symbol: "checkmark",
                tone: .green,
                isLoading: false,
                isConfirmed: true,
                isDisabled: true
            )
        }
        switch lifecycle.state {
        case .gating:
            return StageCTAPresentation(
                title: isDiagRevealed ? l10n.agCancelCheck : l10n.agOneClickLaunch(target),
                symbol: isDiagRevealed ? "xmark" : "play.fill",
                tone: isDiagRevealed ? .neutral : .accent,
                isLoading: true,
                isConfirmed: false,
                isDisabled: false
            )
        case .launching:
            return StageCTAPresentation(
                title: l10n.agLaunching,
                symbol: "play.fill",
                tone: .accent,
                isLoading: true,
                isConfirmed: false,
                isDisabled: false
            )
        case .running:
            return StageCTAPresentation(
                title: l10n.agStopTarget(target),
                symbol: "stop.fill",
                tone: isStopPreview ? .destructiveFilled : .destructiveOutline,
                isLoading: false,
                isConfirmed: false,
                isDisabled: false
            )
        case .stopping:
            return StageCTAPresentation(
                title: l10n.agStopping,
                symbol: "stop.fill",
                tone: .warningOutline,
                isLoading: true,
                isConfirmed: false,
                isDisabled: true
            )
        case .blocked, .failed:
            return StageCTAPresentation(
                title: l10n.retry,
                symbol: "arrow.clockwise",
                tone: .accent,
                isLoading: false,
                isConfirmed: false,
                isDisabled: false
            )
        case .idle:
            return StageCTAPresentation(
                title: l10n.agOneClickLaunch(target),
                symbol: "play.fill",
                tone: .accent,
                isLoading: false,
                isConfirmed: false,
                isDisabled: viewModel.isInstallingHomebrew
            )
        }
    }

    private func resolvedCapsuleDotTone(isDiagRevealed: Bool) -> TargetSegmentDotTone {
        switch viewModel.diagnosticsMachine.state {
        case .running(_, _, _, _, let previous):
            if isDiagRevealed {
                return .accent
            }
            return previous.map(dotTone(for:)) ?? .neutral
        case .canceling:
            return .accent
        case .untested:
            return .neutral
        case .stale:
            return .amber
        case .completed(let result):
            return dotTone(for: result)
        }
    }

    private func dotTone(for result: DiagnosticSessionResult) -> TargetSegmentDotTone {
        let appV = result.appVerdict
        let cliV = result.cliVerdict
        if case .blocked = appV, case .blocked = cliV {
            return .red
        }
        if case .blocked = appV {
            return .amber
        }
        if case .blocked = cliV {
            return .amber
        }
        if case .restricted = appV {
            return .amber
        }
        if case .restricted = cliV {
            return .amber
        }
        return .green
    }

    private func resolvedCapsuleSummaryText(isDiagRevealed: Bool) -> String {
        switch viewModel.diagnosticsMachine.state {
        case .untested:
            return l10n.agCheckCapsuleUntested
        case .running(_, _, _, _, let previous):
            if isDiagRevealed {
                return l10n.agCheckCapsuleChecking(
                    completed: viewModel.diagnosticsMachine.completedProbeCount,
                    total: NetworkDiagnosticsMachine.probeCount
                )
            }
            if let previous {
                return summaryText(for: previous)
            }
            return l10n.agCheckCapsuleUntested
        case .canceling:
            return l10n.diagCanceling
        case .stale:
            return l10n.agCheckCapsuleStale
        case .completed(let result):
            return summaryText(for: result)
        }
    }

    private func summaryText(for result: DiagnosticSessionResult) -> String {
        let duration = AntigravityViewModel.formatDuration(result.elapsedMs)
        let country = result.rows.first(where: { $0.probe == .egressGeo })?.egressCountryCode
        let appV = result.appVerdict
        let cliV = result.cliVerdict

        if case .blocked(let reason) = appV, case .blocked = cliV {
            return l10n.agCheckCapsuleBlocked(reason: reason)
        }
        if case .blocked = appV {
            return l10n.agCheckCapsulePartial(duration: duration)
        }
        if case .blocked = cliV {
            return l10n.agCheckCapsulePartial(duration: duration)
        }
        if case .restricted = appV {
            return l10n.agCheckCapsuleRestricted(country: country, duration: duration)
        }
        if case .restricted = cliV {
            return l10n.agCheckCapsuleRestricted(country: country, duration: duration)
        }
        return l10n.agCheckCapsuleReady(country: country, duration: duration)
    }
}

// MARK: - Floating App | CLI Pill Switcher with Live Independent Status Dots

private enum TargetSegmentDotTone: Equatable, Sendable {
    case hidden
    case neutral
    case accent
    case green
    case amber
    case red
}

private struct AntigravityTargetPillSwitcher: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Binding var selectedTarget: AntigravityLaunchTarget
    let appDotTone: TargetSegmentDotTone
    let cliDotTone: TargetSegmentDotTone
    let l10n: L10n

    @Namespace private var pillNamespace

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let trackShape = Capsule(style: .circular)
        let selected = selectedTarget
        let dotApp = appDotTone
        let dotCLI = cliDotTone
        let appTitle = l10n.agTabApp
        let cliTitle = l10n.agTabCLI
        let ns = pillNamespace
        let binding = $selectedTarget
        let reduce = reduceMotion
        let onSelect: @MainActor @Sendable (AntigravityLaunchTarget) -> Void = { next in
            guard binding.wrappedValue != next else { return }
            HimalayaHaptics.snap()
            withAnimation(HimalayaMotion.standard(reduceMotion: reduce)) {
                binding.wrappedValue = next
            }
        }

        HStack(spacing: 2) {
            ForEach(AntigravityLaunchTarget.allCases) { @Sendable target in
                TargetPillSegmentButton(
                    target: target,
                    title: target == .app ? appTitle : cliTitle,
                    dotTone: target == .app ? dotApp : dotCLI,
                    isSelected: selected == target,
                    isDark: isDark,
                    namespace: ns,
                    onSelect: onSelect
                )
            }
        }
        .padding(.horizontal, 3)
        .background {
            trackShape
                .fill(HimalayaColor.segmentedTrack(isDark))
                .frame(height: 36)
                .overlay(
                    trackShape.strokeBorder(
                        HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                )
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l10n.agTargetSwitcherA11y)
    }
}

private struct TargetPillSegmentButton: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let target: AntigravityLaunchTarget
    let title: String
    let dotTone: TargetSegmentDotTone
    let isSelected: Bool
    let isDark: Bool
    let namespace: Namespace.ID
    let onSelect: @MainActor @Sendable (AntigravityLaunchTarget) -> Void

    @State private var hoverPhase: CockpitHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    nonisolated init(
        target: AntigravityLaunchTarget,
        title: String,
        dotTone: TargetSegmentDotTone,
        isSelected: Bool,
        isDark: Bool,
        namespace: Namespace.ID,
        onSelect: @escaping @MainActor @Sendable (AntigravityLaunchTarget) -> Void
    ) {
        self.target = target
        self.title = title
        self.dotTone = dotTone
        self.isSelected = isSelected
        self.isDark = isDark
        self.namespace = namespace
        self.onSelect = onSelect
    }

    var body: some View {
        let thumbShape = Capsule(style: .circular)
        let increasedContrast = colorSchemeContrast == .increased
        let isHovered = (hoverPhase == .hovering && !isSelected)

        Button {
            onSelect(target)
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(
                        (isSelected || isHovered)
                            ? HimalayaColor.textPrimary(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .fixedSize(horizontal: true, vertical: false)

                if dotTone != .hidden {
                    Circle()
                        .fill(resolvedDotColor)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 28)
            .background {
                ZStack {
                    if isHovered {
                        thumbShape.fill(HimalayaColor.hoverNeutral(isDark))
                    }
                    if isSelected {
                        thumbShape
                            .fill(HimalayaColor.cardSurface(isDark))
                            .overlay(
                                thumbShape.strokeBorder(
                                    HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                                    lineWidth: 1
                                )
                            )
                            .shadow(
                                color: Color.black.opacity(isDark ? 0.28 : 0.08),
                                radius: 2,
                                x: 0,
                                y: 1
                            )
                            .matchedGeometryEffect(id: "agTargetPillThumb", in: namespace)
                    }
                }
            }
            .overlay(HimalayaFocusRing(shape: thumbShape, isVisible: isKeyboardFocused))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .focused($isFocused)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .onHover { hoverPhase = ($0 && !isSelected) ? .hovering : .idle }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private var resolvedDotColor: Color {
        switch dotTone {
        case .hidden: return Color.clear
        case .neutral: return HimalayaColor.textTertiary(isDark)
        case .accent: return theme.accent
        case .green: return HimalayaColor.statusGreen(isDark)
        case .amber: return HimalayaColor.statusAmber(isDark)
        case .red: return HimalayaColor.statusRed(isDark)
        }
    }
}

// MARK: - 112pt Kinetic Anti-Gravity Orb + 3-Beat Choreography (Pure SwiftUI, Zero Canvas)

private struct AntigravityKineticOrbStage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let target: AntigravityLaunchTarget
    let lifecycle: AntigravityTargetLifecycleMachine
    let settleFeedback: AntigravityTargetSettleFeedback
    let isDiagRevealed: Bool
    let completedProbes: Int
    let totalProbes: Int
    let isAppMissing: Bool
    let isStopPreview: Bool
    @Binding var hoverPhase: CockpitHoverPhase
    let shockwavePhase: KineticShockwavePhase
    let accessibilityLabel: String
    let helpText: String
    let action: () -> Void

    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let orbShape = Circle()
        let isHitstop: Bool = {
            if case .justIgnited = settleFeedback { return true }
            return false
        }()
        let isRunning = lifecycle.isRunning
        let isGating = lifecycle.isGating
        let isLaunching = lifecycle.isLaunching
        let isStopping = lifecycle.isStopping
        let isBlockedOrFailed = lifecycle.isBlocked || lifecycle.isFailed
        let isInteractive = !isStopping && !isHitstop
        let isHovered = hoverPhase == .hovering && isInteractive

        let orbBorderColor: Color = if isHitstop {
            HimalayaColor.statusGreen(isDark)
        } else if isRunning {
            isStopPreview ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusGreen(isDark)
        } else if isGating || isLaunching {
            theme.accent
        } else if isStopping {
            HimalayaColor.statusAmber(isDark)
        } else if isBlockedOrFailed {
            HimalayaColor.statusRed(isDark)
        } else if isHovered {
            theme.accent
        } else {
            HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        }

        let progressFraction: CGFloat = max(
            0.14,
            CGFloat(completedProbes) / CGFloat(max(1, totalProbes))
        )

        let orbScale: CGFloat = if reduceMotion {
            1.0
        } else if shockwavePhase == .liftoffBurst {
            1.06
        } else if shockwavePhase == .touchdownImplode {
            0.94
        } else if isHovered {
            1.03
        } else {
            1.0
        }

        // Strict integer vertical offset for zero-G levitation (never subpixel)
        let glyphVerticalOffset: CGFloat = (!reduceMotion && isRunning && !isStopPreview) ? -2 : 0

        ZStack {
            // Beat 2: Double Expanding Liftoff Shockwaves / Touchdown Implosion Ring (Zero Canvas)
            if !reduceMotion {
                Circle()
                    .stroke(
                        shockwavePhase == .touchdownImplode
                            ? HimalayaColor.statusAmber(isDark)
                            : HimalayaColor.statusGreen(isDark),
                        lineWidth: 2
                    )
                    .frame(width: 112, height: 112)
                    .scaleEffect(
                        shockwavePhase == .liftoffBurst
                            ? 1.56
                            : (shockwavePhase == .touchdownImplode ? 0.78 : 0.94)
                    )
                    .opacity(shockwavePhase == .resting ? 0 : 0.45)
                    .allowsHitTesting(false)

                Circle()
                    .stroke(theme.accent, lineWidth: 1.5)
                    .frame(width: 112, height: 112)
                    .scaleEffect(shockwavePhase == .liftoffBurst ? 1.82 : 0.94)
                    .opacity(shockwavePhase == .liftoffBurst ? 0.25 : 0)
                    .allowsHitTesting(false)
            }

            // Living Running Halo Ring
            if isRunning && !isHitstop {
                Circle()
                    .stroke(
                        (isStopPreview ? HimalayaColor.statusRed(isDark) : HimalayaColor.statusGreen(isDark)).opacity(0.42),
                        lineWidth: 2
                    )
                    .frame(width: 126, height: 126)
                    .allowsHitTesting(false)
            }

            // 150ms-Gated Radial Gate Progress Arc
            if isGating && isDiagRevealed {
                ZStack {
                    Circle()
                        .stroke(
                            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                            lineWidth: 2.5
                        )
                    Circle()
                        .trim(from: 0, to: progressFraction)
                        .stroke(theme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: progressFraction)
                }
                .frame(width: 132, height: 132)
                .allowsHitTesting(false)
            }

            // 112pt Clickable Kinetic Orb
            Button(action: triggerAction) {
                ZStack {
                    orbShape
                        .fill(HimalayaColor.canvas(isDark))
                        .shadow(
                            color: Color.black.opacity(isDark ? 0.30 : 0.08),
                            radius: isHovered ? 12 : 6,
                            x: 0,
                            y: isHovered ? 4 : 2
                        )

                    orbCenterGlyph(
                        isDark: isDark,
                        isHitstop: isHitstop,
                        isRunning: isRunning,
                        isStopping: isStopping,
                        isBlockedOrFailed: isBlockedOrFailed
                    )
                    .offset(y: glyphVerticalOffset)
                    .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: glyphVerticalOffset)
                }
                .frame(width: 112, height: 112)
                .overlay(
                    ZStack {
                        orbShape.strokeBorder(orbBorderColor, lineWidth: isRunning || isHitstop ? 2 : 1.5)
                        HimalayaFocusRing(shape: orbShape, isVisible: isKeyboardFocused)
                    }
                )
                .scaleEffect(orbScale)
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: orbScale)
                .contentShape(orbShape)
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .focusEffectDisabled()
            .focused($isFocused)
            .disabled(!isInteractive)
            .accessibilityLabel(accessibilityLabel)
            .help(helpText)
            .onHover { hovering in
                hoverPhase = (hovering && isInteractive) ? .hovering : .idle
            }
            .onChange(of: isFocused) { _, focused in
                isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
            }
        }
        .frame(width: 144, height: 144)
    }

    @ViewBuilder
    private func orbCenterGlyph(
        isDark: Bool,
        isHitstop: Bool,
        isRunning: Bool,
        isStopping: Bool,
        isBlockedOrFailed: Bool
    ) -> some View {
        if isHitstop {
            HimalayaIcon("checkmark", size: 34)
                .foregroundStyle(HimalayaColor.statusGreen(isDark))
                .accessibilityHidden(true)
        } else if isRunning && isStopPreview {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(HimalayaColor.statusRed(isDark))
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
        } else if isBlockedOrFailed {
            HimalayaIcon("xmark", size: 30)
                .foregroundStyle(HimalayaColor.statusRed(isDark))
                .accessibilityHidden(true)
        } else if target == .app {
            AntigravityModuleMark(
                size: 48,
                isSelected: true,
                useBrandGradient: !isStopping && !isAppMissing,
                overrideColor: isStopping
                    ? HimalayaColor.statusAmber(isDark)
                    : (isAppMissing ? HimalayaColor.textTertiary(isDark) : nil)
            )
        } else {
            AntigravityCLIMark(
                size: 44,
                useBrandGradient: !isRunning && !isStopping,
                accentColor: isRunning
                    ? HimalayaColor.statusGreen(isDark)
                    : (isStopping ? HimalayaColor.statusAmber(isDark) : nil)
            )
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Unified Primary Pill CTA

private enum StageCTATone: Equatable, Sendable {
    case accent
    case green
    case neutral
    case destructiveOutline
    case destructiveFilled
    case warningOutline
}

private struct StageCTAPresentation: Equatable, Sendable {
    let title: String
    let symbol: String
    let tone: StageCTATone
    let isLoading: Bool
    let isConfirmed: Bool
    let isDisabled: Bool
}

private struct AntigravityStageCTAButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let presentation: StageCTAPresentation
    @Binding var hoverPhase: CockpitHoverPhase
    let action: () -> Void

    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let isHovered = hoverPhase == .hovering && !presentation.isDisabled

        let colors = resolvedColors(isDark: isDark, increasedContrast: increasedContrast, isHovered: isHovered)

        Button(action: triggerAction) {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .symbol(name: presentation.symbol, size: 12, color: colors.foreground),
                    isLoading: presentation.isLoading,
                    isConfirmed: presentation.isConfirmed,
                    checkmarkSize: 12,
                    checkmarkColor: colors.foreground,
                    spinnerTint: colors.foreground,
                    trailingSpacing: 6
                )

                Text(verbatim: presentation.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.foreground)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 18)
            .frame(minWidth: 136, minHeight: 36, maxHeight: 36)
            .background(colors.background, in: shape)
            .overlay(
                ZStack {
                    shape.strokeBorder(colors.border, lineWidth: 1)
                    HimalayaFocusRing(
                        shape: shape,
                        isVisible: isKeyboardFocused,
                        isSolidSurface: colors.isSolid
                    )
                }
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .focusEffectDisabled()
        .focused($isFocused)
        .disabled(presentation.isDisabled)
        .opacity(presentation.isDisabled && !presentation.isConfirmed ? HimalayaOpacity.disabled : 1.0)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            hoverPhase = (hovering && !presentation.isDisabled) ? .hovering : .idle
        }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func resolvedColors(
        isDark: Bool,
        increasedContrast: Bool,
        isHovered: Bool
    ) -> (background: Color, foreground: Color, border: Color, isSolid: Bool) {
        let green = HimalayaColor.statusGreen(isDark)
        let red = HimalayaColor.statusRed(isDark)
        let amber = HimalayaColor.statusAmber(isDark)

        switch presentation.tone {
        case .accent:
            return (
                background: theme.accent.opacity(isHovered ? 0.90 : 1.0),
                foreground: theme.accentForeground,
                border: Color.white.opacity(isDark ? 0.14 : 0.22),
                isSolid: true
            )
        case .green:
            return (
                background: green,
                foreground: Color.white,
                border: Color.white.opacity(isDark ? 0.14 : 0.22),
                isSolid: true
            )
        case .neutral:
            return (
                background: isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark),
                foreground: HimalayaColor.textPrimary(isDark),
                border: HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                isSolid: false
            )
        case .destructiveOutline:
            return (
                background: isHovered ? red.opacity(isDark ? 0.18 : 0.10) : HimalayaColor.canvas(isDark),
                foreground: red,
                border: red.opacity(isDark ? 0.45 : 0.38),
                isSolid: false
            )
        case .destructiveFilled:
            return (
                background: red.opacity(isDark ? 0.24 : 0.14),
                foreground: red,
                border: red.opacity(isDark ? 0.58 : 0.48),
                isSolid: false
            )
        case .warningOutline:
            return (
                background: HimalayaColor.canvas(isDark),
                foreground: amber,
                border: amber.opacity(0.45),
                isSolid: false
            )
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}

// MARK: - Bottom Progressive Disclosure Diagnostics Capsule

private struct AntigravityDiagnosticsCapsuleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let dotTone: TargetSegmentDotTone
    let summaryText: String
    let inspectLabel: String
    let helpText: String
    let isCompact: Bool
    let action: () -> Void

    @State private var hoverPhase: CockpitHoverPhase = .idle
    @State private var isKeyboardFocused = false
    @FocusState private var isFocused: Bool

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = Capsule(style: .circular)
        let isHovered = hoverPhase == .hovering

        Button(action: triggerAction) {
            HStack(spacing: 8) {
                Circle()
                    .fill(resolvedDotColor(isDark: isDark))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)

                Text(verbatim: summaryText)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !isCompact {
                    Text(verbatim: inspectLabel)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .fixedSize(horizontal: true, vertical: false)
                }

                HimalayaIcon("chevron.right", size: 10.5)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(height: HimalayaControlHeight.standard)
            .background(
                isHovered
                    ? HimalayaColor.controlSurfaceHover(isDark)
                    : HimalayaColor.canvas(isDark),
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
        .accessibilityLabel("\(summaryText) · \(inspectLabel)")
        .help(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: hoverPhase)
        .onHover { hoverPhase = $0 ? .hovering : .idle }
        .onChange(of: isFocused) { _, focused in
            isKeyboardFocused = focused && HimalayaFocusOrigin.isKeyboardOrProgrammaticFocus()
        }
    }

    private func resolvedDotColor(isDark: Bool) -> Color {
        switch dotTone {
        case .hidden, .neutral: return HimalayaColor.textTertiary(isDark)
        case .accent: return theme.accent
        case .green: return HimalayaColor.statusGreen(isDark)
        case .amber: return HimalayaColor.statusAmber(isDark)
        case .red: return HimalayaColor.statusRed(isDark)
        }
    }

    private func triggerAction() {
        HimalayaHaptics.tap()
        action()
    }
}
