import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Root view of the V9 Cloud Compute ("云算力") workspace module.
/// - Uses `HimalayaPageScaffold` with `.workbench` full-width layout aligned with the header rail.
/// - Supports Push navigation to `ComputeConfigCenterView` (`G` to enter, `Esc` to return).
/// - Zero terminal black boxes on the primary screen; delegates logs to `.logs` (`⌘5`).
public struct ComputeModuleView: View {
    @Bindable public var viewModel: ComputeViewModel
    public let l10n: L10n
    public let onOpenLogs: () -> Void
    public let onOpenProxySettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isBalancePopoverPresented = false
    @State private var activeSheetWasOAuth = false

    public init(
        viewModel: ComputeViewModel,
        l10n: L10n = L10n(.system),
        onOpenLogs: @escaping () -> Void = {},
        onOpenProxySettings: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.l10n = l10n
        self.onOpenLogs = onOpenLogs
        self.onOpenProxySettings = onOpenProxySettings
    }

    public var body: some View {
        let isConfigRoute = (viewModel.activeRoute == .configCenter)
        let isCompact = viewModel.stageUXMachine.isCompactLayout

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.compute.rawValue,
            title: isConfigRoute ? l10n.computeConfigTitle : l10n.moduleCompute,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .compute, size: 20)
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                if isConfigRoute {
                    ComputeConfigCenterView(
                        viewModel: viewModel,
                        l10n: l10n,
                        isCompact: isCompact,
                        onOpenProxySettings: onOpenProxySettings
                    )
                    .transition(.opacity)
                } else {
                    ComputeExternalBillingStrip(
                        viewModel: viewModel,
                        l10n: l10n,
                        isCompact: isCompact
                    )

                    ComputeStaleCodingAgentsStrip(
                        viewModel: viewModel,
                        l10n: l10n,
                        isCompact: isCompact
                    )

                    ComputeStageCardView(
                        viewModel: viewModel,
                        l10n: l10n,
                        isCompact: isCompact,
                        onOpenProxySettings: onOpenProxySettings,
                        onOpenLogs: onOpenLogs
                    )

                    ComputeRecentRunsView(
                        viewModel: viewModel,
                        l10n: l10n
                    )
                }
            }
            .onGeometryChange(for: CGFloat.self) { @Sendable proxy in
                proxy.size.width
            } action: { width in
                viewModel.updateContentWidth(width)
            }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.activeRoute)
        }
        .headerBadge {
            if !isConfigRoute {
                balanceCapsuleTrigger
            }
        }
        .headerUtilities {
            if isConfigRoute {
                HStack(spacing: 8) {
                    HimalayaSecondaryButton(l10n.computeConfigBack, systemImage: "chevron.left") {
                        viewModel.returnToStageFromConfigCenter()
                    }
                    // Single right-aligned Check All button; idle spinner slot collapses to 0pt preserving centered text
                    ComputeCheckAllHeaderButton(
                        title: viewModel.preflightCheckMachine.isChecking
                            ? l10n.computeConfigCancelCheck
                            : l10n.computeConfigCheckAll,
                        isChecking: viewModel.preflightCheckMachine.isChecking
                    ) {
                        viewModel.startCheckAllConfigItems()
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ComputeConfigHeaderButton(
                        title: l10n.computeHeaderConfigButton,
                        helpText: l10n.computeHeaderConfigHelp,
                        hasProblems: viewModel.hasConfigProblems
                    ) {
                        viewModel.openConfigCenter()
                    }

                    HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                        Button(l10n.computeViewLogsAction) {
                            onOpenLogs()
                        }
                        Button(l10n.computeCopySummaryAction) {
                            viewModel.copyConfigurationSummary()
                        }
                    }
                }
            }
        }
        .sheet(item: $viewModel.activeSheet, onDismiss: handleSheetDismissed) { sheet in
            ComputeSheetRouterView(
                sheet: sheet,
                viewModel: viewModel,
                l10n: l10n
            )
        }
        .onChange(of: viewModel.activeSheet) { _, next in
            if case .oauth = next {
                activeSheetWasOAuth = true
            } else if next != nil {
                activeSheetWasOAuth = false
            }
        }
        .background(commandReturnHook)
        .onKeyPress { keyPress in
            handleWorkspaceKeyPress(keyPress)
        }
        .task {
            await viewModel.bootstrapIfNeeded()
        }
        .onDisappear {
            viewModel.sendUXEvent(.disappear)
        }
        .onChange(of: viewModel.stageUXMachine.balanceHoverPhase.isVisible) { _, visible in
            if isBalancePopoverPresented != visible {
                isBalancePopoverPresented = visible
            }
        }
        .onChange(of: isBalancePopoverPresented) { _, presented in
            if !presented && viewModel.stageUXMachine.balanceHoverPhase.isVisible {
                viewModel.sendUXEvent(.dismissBalanceHover)
            }
        }
    }

    // MARK: - Balance Capsule + 350ms Hovercard

    private var balanceCapsuleTrigger: some View {
        let isDark = colorScheme == .dark
        let account = viewModel.activeAccount
        let initial = account?.email.first.map { String($0).uppercased() } ?? "?"
        let balanceLabel: String = {
            guard let account else { return l10n.computeBalanceUnavailable }
            if account.isExpired { return l10n.computeBalanceExpired }
            if let cu = account.lastKnownBalanceCU {
                return "\(String(format: "%.1f", cu)) CU"
            }
            return "—"
        }()

        return Button {
            HimalayaHaptics.tap()
            viewModel.openConfigCenter(pane: .account)
        } label: {
            HStack(spacing: 6) {
                Text(initial)
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(account == nil ? HimalayaColor.textTertiary(isDark) : theme.accent)
                    .frame(width: 16, height: 16)
                    .background(
                        account == nil
                            ? HimalayaColor.segmentedTrack(isDark)
                            : theme.accent.opacity(0.18),
                        in: Circle()
                    )

                Text(balanceLabel)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                if account?.isExpired == true {
                    Circle()
                        .fill(HimalayaColor.statusAmber(isDark))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 4)
            .padding(.trailing, 9)
            .frame(height: HimalayaControlHeight.badge)
            .overlay(
                Capsule(style: .circular)
                    .strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeBalanceTooltip)
        .onHover { hovering in
            if hovering {
                viewModel.sendUXEvent(.balancePointerEntered)
            } else {
                viewModel.sendUXEvent(.balancePointerLeft)
            }
        }
        .popover(isPresented: $isBalancePopoverPresented, arrowEdge: .bottom) {
            balanceHovercardContent(account: account, isDark: isDark)
                .onHover { hovering in
                    if hovering {
                        viewModel.sendUXEvent(.balancePointerEntered)
                    } else {
                        viewModel.sendUXEvent(.balancePointerLeft)
                    }
                }
        }
    }

    private func balanceHovercardContent(account: ComputeAccountSummary?, isDark: Bool) -> some View {
        let floorStr = String(format: "%.1f CU", viewModel.guardsConfig.balanceFloorCU)
        let syncedStr = account?.lastSyncedAt.map { ComputeViewModel.formatClockHHMM($0) } ?? "—"

        return VStack(alignment: .leading, spacing: 8) {
            Text(account?.email ?? l10n.computeBalanceUnavailable)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .lineLimit(1)

            HStack {
                Text(l10n.computeBalanceFloorLabel)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                Text(floorStr)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }

            HStack {
                Text(l10n.computeBalanceLastSynced)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                Text(syncedStr)
                    .font(.system(size: 12))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }

            HimalayaRowDivider()

            HimalayaSecondaryButton(l10n.computeBalanceManageLink, fullWidth: true) {
                viewModel.openConfigCenter(pane: .account)
            }
        }
        .padding(12)
        .frame(width: 248)
    }

    // MARK: - Keyboard Shortcuts (⌘↩ via Command Shortcut; Single-Key G & Esc via Text-Safe .onKeyPress)

    private var commandReturnHook: some View {
        Button(l10n.computeStartRun) {
            _ = viewModel.handleCommandReturn()
        }
        .keyboardShortcut(.return, modifiers: .command)
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func handleSheetDismissed() {
        if activeSheetWasOAuth && viewModel.oauthPhase != .idle {
            viewModel.cancelOAuthFlow()
        }
        activeSheetWasOAuth = false
    }

    private func handleWorkspaceKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let isEditingText = NSApp?.keyWindow?.firstResponder is NSTextView
        if keyPress.key == .escape {
            let canInterceptWhileEditing = viewModel.stageUXMachine.popoverPhase.isVisible
                || viewModel.pipelineMachine.isStarting
            if isEditingText && !canInterceptWhileEditing {
                return .ignored
            }
            if viewModel.handleEscape() {
                HimalayaHaptics.tap()
                return .handled
            }
            return .ignored
        }
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(),
              !isEditingText,
              keyPress.modifiers.isEmpty
        else {
            return .ignored
        }
        if keyPress.characters.lowercased() == "g", viewModel.handleOpenConfigShortcut() {
            HimalayaHaptics.snap()
            return .handled
        }
        return .ignored
    }
}

// MARK: - Header Controls

private struct ComputeConfigHeaderButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let helpText: String
    let hasProblems: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .padding(.horizontal, 12)
                .frame(height: HimalayaControlHeight.standard)
                .background(
                    isHovered
                        ? HimalayaColor.controlSurfaceHover(isDark)
                        : HimalayaColor.controlSurface(isDark),
                    in: shape
                )
                .overlay(
                    shape.strokeBorder(
                        HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                        lineWidth: 1
                    )
                )
                .overlay(alignment: .topLeading) {
                    if hasProblems {
                        Circle()
                            .fill(HimalayaColor.statusRed(isDark))
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle().stroke(HimalayaColor.canvas(isDark), lineWidth: 1.5)
                            )
                            .offset(x: -2, y: -2)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(helpText)
        .accessibilityLabel(helpText)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeCheckAllHeaderButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let title: String
    let isChecking: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        Button {
            HimalayaHaptics.tap()
            action()
        } label: {
            HStack(spacing: 0) {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: isChecking,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: theme.accent,
                    trailingSpacing: 6
                )
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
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
                shape.strokeBorder(
                    HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast),
                    lineWidth: 1
                )
            )
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeStaleCodingAgentsStrip: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isCleaning = viewModel.codingAgentActionPhase == .cleaning
        if viewModel.hasStaleCodingAgentBindings {
            HStack(spacing: 10) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeAgentsStaleBannerText)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                HimalayaSecondaryButton(
                    l10n.computeAgentsCleanupAction,
                    isDisabled: isCleaning
                ) {
                    viewModel.cleanupCodingAgents(agents: nil)
                }
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 40)
        }
    }
}
