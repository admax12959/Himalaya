import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Root view of the V9 Cloud Compute ("云算力") workspace module.
public struct ComputeModuleView: View {
    @Bindable public var viewModel: ComputeViewModel
    public let l10n: L10n
    public let onOpenLogs: () -> Void
    public let onOpenProxySettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeSheetWasOAuth = false

    public init(
        viewModel: ComputeViewModel,
        l10n: L10n = L10n(.system),
        onOpenLogs: @escaping () -> Void = {},
        onOpenProxySettings: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel; self.l10n = l10n; self.onOpenLogs = onOpenLogs; self.onOpenProxySettings = onOpenProxySettings
    }

    public var body: some View {
        let isConfigRoute = (viewModel.activeRoute == .configCenter)
        let isCompact = viewModel.stageUXMachine.isCompactLayout
        let showRecentRuns = viewModel.pipelineMachine.state == .idle && viewModel.sniperMachine.state == .idle && !viewModel.recentRuns.isEmpty

        HimalayaPageScaffold(
            moduleKey: WorkspaceModuleID.compute.rawValue,
            title: isConfigRoute ? l10n.computeConfigTitle : l10n.moduleCompute,
            widthPolicy: .workbench
        ) {
            WorkspaceModuleIconView(moduleID: .compute, size: 20)
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                if isConfigRoute {
                    ComputeConfigCenterView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, onOpenProxySettings: onOpenProxySettings)
                        .transition(.opacity)
                } else {
                    ComputeExternalBillingStrip(viewModel: viewModel, l10n: l10n, isCompact: isCompact)
                    ComputeStaleCodingAgentsStrip(viewModel: viewModel, l10n: l10n, isCompact: isCompact)
                    ComputeStageCardView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, onOpenProxySettings: onOpenProxySettings, onOpenLogs: onOpenLogs)
                    if showRecentRuns {
                        ComputeRecentRunsView(viewModel: viewModel, l10n: l10n).transition(.opacity)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { @Sendable proxy in proxy.size.width } action: { viewModel.updateContentWidth($0) }
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.activeRoute)
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: showRecentRuns)
        }
        .headerBadge { if !isConfigRoute { balanceCapsuleTrigger } }
        .headerUtilities {
            if isConfigRoute {
                HimalayaSecondaryButton(l10n.computeConfigBack, systemImage: "chevron.left") { viewModel.returnToStageFromConfigCenter() }
            } else {
                HStack(spacing: 6) {
                    ComputeConfigHeaderButton(title: l10n.computeHeaderConfigButton, helpText: l10n.computeHeaderConfigHelp, hasProblems: viewModel.hasConfigProblems) {
                        viewModel.openConfigCenter()
                    }
                    HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                        Button(l10n.computeCopyDiagnosticBundleAction) { viewModel.copyDiagnosticBundle(l10n: l10n) }
                        Button(l10n.computeViewLogsAction) { onOpenLogs() }
                        Button(l10n.computeCopySummaryAction) { viewModel.copyConfigurationSummary() }
                    }
                }
            }
        }
        .sheet(item: $viewModel.activeSheet, onDismiss: handleSheetDismissed) { sheet in
            ComputeSheetRouterView(sheet: sheet, viewModel: viewModel, l10n: l10n, onOpenProxySettings: onOpenProxySettings)
        }
        .onChange(of: viewModel.activeSheet) { _, next in
            if case .oauth = next { activeSheetWasOAuth = true } else if next != nil { activeSheetWasOAuth = false }
        }
        .background(commandReturnHook)
        .onKeyPress { handleWorkspaceKeyPress($0) }
        .task { await viewModel.bootstrapIfNeeded() }
        .onDisappear { viewModel.sendUXEvent(.disappear) }
    }

    // MARK: - Balance Capsule + 350ms Hovercard

    private var balanceCapsuleTrigger: some View {
        let isDark = colorScheme == .dark
        let account = viewModel.activeAccount
        let initial = account?.email.first.map { String($0).uppercased() } ?? "?"
        let balanceLabel: String = if let account {
            account.isExpired ? l10n.computeBalanceExpired : (account.lastKnownBalanceCU.map { "\(String(format: "%.1f", $0)) CU" } ?? "—")
        } else {
            l10n.computeBalanceUnavailable
        }

        return Button {
            HimalayaHaptics.tap(); viewModel.openConfigCenter(pane: .account)
        } label: {
            HStack(spacing: 6) {
                Text(initial).font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(account == nil ? HimalayaColor.textTertiary(isDark) : theme.accent)
                    .frame(width: 16, height: 16)
                    .background(account == nil ? HimalayaColor.segmentedTrack(isDark) : theme.accent.opacity(0.18), in: Circle())
                Text(balanceLabel).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                if account?.isExpired == true {
                    Circle().fill(HimalayaColor.statusAmber(isDark)).frame(width: 6, height: 6).accessibilityHidden(true)
                }
            }
            .padding(.leading, 4).padding(.trailing, 9)
            .frame(height: HimalayaControlHeight.badge)
            .overlay(Capsule(style: .circular).strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
            .contentShape(Capsule())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeBalanceTooltip)
        .onHover { viewModel.sendUXEvent($0 ? .balancePointerEntered : .balancePointerLeft) }
        .popover(isPresented: $viewModel.isBalancePopoverPresented, arrowEdge: .bottom) {
            balanceHovercardContent(account: account, isDark: isDark)
                .onHover { viewModel.sendUXEvent($0 ? .balancePointerEntered : .balancePointerLeft) }
        }
    }

    private func balanceHovercardContent(account: ComputeAccountSummary?, isDark: Bool) -> some View {
        ComputePopoverContainer(width: 248, padding: 12, spacing: 8) {
            Text(account?.email ?? l10n.computeBalanceUnavailable).font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
            HStack {
                Text(l10n.computeBalanceFloorLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                Text(viewModel.guardsConfig.balanceFloorCU > 0 ? String(format: "%.1f CU", viewModel.guardsConfig.balanceFloorCU) : l10n.computeGuardFloorOffShort)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            HStack {
                Text(l10n.computeBalanceLastSynced).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                Text(account?.lastSyncedAt.map(ComputeViewModel.formatClockHHMM) ?? "—").font(.system(size: 12))
                    .monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            HimalayaRowDivider()
            HimalayaSecondaryButton(l10n.computeBalanceManageLink, fullWidth: true) { viewModel.openConfigCenter(pane: .account) }
        }
    }

    private var commandReturnHook: some View {
        Button(l10n.computeStartRun) { _ = viewModel.handleCommandReturn() }
            .keyboardShortcut(.return, modifiers: .command)
            .opacity(0).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func handleSheetDismissed() {
        if activeSheetWasOAuth && viewModel.oauthPhase != .idle { viewModel.cancelOAuthFlow() }
        activeSheetWasOAuth = false
    }

    private func handleWorkspaceKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let isEditingText = NSApp?.keyWindow?.firstResponder is NSTextView
        if keyPress.key == .escape {
            let canIntercept = viewModel.stageUXMachine.popoverPhase.isVisible || viewModel.pipelineMachine.isStarting
            if isEditingText && !canIntercept { return .ignored }
            if viewModel.handleEscape() { HimalayaHaptics.tap(); return .handled }
            return .ignored
        }
        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !isEditingText, keyPress.modifiers.isEmpty else { return .ignored }
        if keyPress.characters.lowercased() == "g", viewModel.handleOpenConfigShortcut() {
            HimalayaHaptics.snap(); return .handled
        }
        return .ignored
    }
}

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
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        Button { HimalayaHaptics.tap(); action() } label: {
            Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                .padding(.horizontal, 12).frame(height: HimalayaControlHeight.standard)
                .background(isHovered ? HimalayaColor.controlSurfaceHover(isDark) : HimalayaColor.controlSurface(isDark), in: shape)
                .overlay(shape.strokeBorder(HimalayaColor.borderControl(isDark, increasedContrast: colorSchemeContrast == .increased), lineWidth: 1).allowsHitTesting(false))
                .overlay(alignment: .topLeading) {
                    if hasProblems {
                        Circle().fill(HimalayaColor.statusRed(isDark)).frame(width: 7, height: 7)
                            .overlay(Circle().stroke(HimalayaColor.canvas(isDark), lineWidth: 1.5).allowsHitTesting(false))
                            .offset(x: -2, y: -2).accessibilityHidden(true).allowsHitTesting(false)
                    }
                }
                .frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(helpText).accessibilityLabel(helpText)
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
        if viewModel.hasStaleCodingAgentBindings {
            HStack(spacing: 10) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 14).foregroundStyle(HimalayaColor.statusAmber(isDark)).accessibilityHidden(true)
                Text(l10n.computeAgentsStaleBannerText).font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(isCompact ? 2 : 1).truncationMode(.tail)
                Spacer(minLength: 8)
                HimalayaSecondaryButton(l10n.computeAgentsCleanupAction, isDisabled: viewModel.codingAgentActionPhase == .cleaning) {
                    viewModel.cleanupCodingAgents(agents: nil)
                }
            }
            .padding(.horizontal, 4).frame(minHeight: 40)
        }
    }
}
