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
        let isCompact = viewModel.isCompactLayout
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
                    ComputeSlotSwitcherBarView(viewModel: viewModel, l10n: l10n, isCompact: isCompact)
                    ComputeStageCardView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, onOpenProxySettings: onOpenProxySettings, onOpenLogs: onOpenLogs)
                    if showRecentRuns {
                        ComputeRecentRunsView(viewModel: viewModel, l10n: l10n).transition(.opacity)
                    }
                }
            }
            .onGeometryChange(for: ComputeWidthZone.self) { @Sendable proxy in
                ComputeWidthZone.classify(Double(proxy.size.width))
            } action: { zone in
                viewModel.sendUXEvent(.widthZoneChanged(zone))
            }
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
        .background(workspaceShortcutHooks)
        .onKeyPress { handleWorkspaceKeyPress($0) }
        .task { await viewModel.bootstrapIfNeeded() }
        .onDisappear { viewModel.sendUXEvent(.disappear) }
    }

    // MARK: - Balance Capsule + 350ms Hovercard

    private var balanceCapsuleTrigger: some View {
        let isDark = colorScheme == .dark
        let accounts = viewModel.accounts
        let isMultiAccount = accounts.count >= 2
        let slotAccount = viewModel.accountSummary(for: viewModel.selectedSlotID) ?? viewModel.activeAccount
        let validAccounts = accounts.filter { !$0.isExpired }
        let anyExpired = accounts.contains(where: \.isExpired)
        let managedRate = viewModel.totalActiveRateCUPerHour
        let externalRate = viewModel.externalTotalCUPerHour
        let singleInitial: String = slotAccount?.email.first.map { String($0).uppercased() } ?? "?"
        let hasUsableAccount = isMultiAccount ? !validAccounts.isEmpty : (slotAccount != nil && slotAccount?.isExpired == false)
        let balanceLabel: String = {
            if isMultiAccount {
                let balances = validAccounts.compactMap { acct -> Double? in
                    viewModel.usageSnapshot(for: acct.id)?.balanceCU ?? acct.lastKnownBalanceCU
                }
                if !balances.isEmpty {
                    let sum = balances.reduce(0, +)
                    if managedRate > 0 {
                        return "\(String(format: "%.1f", sum)) CU · \(String(format: "%.1f", managedRate))/h"
                    }
                    return "\(String(format: "%.1f", sum)) CU"
                }
                return (validAccounts.isEmpty && anyExpired) ? l10n.computeBalanceExpired : "—"
            }
            if let account = slotAccount {
                let liveCU = viewModel.usageSnapshot(for: account.id)?.balanceCU ?? account.lastKnownBalanceCU
                return account.isExpired ? l10n.computeBalanceExpired : (liveCU.map { "\(String(format: "%.1f", $0)) CU" } ?? "—")
            }
            return l10n.computeBalanceUnavailable
        }()
        let tooltipText: String = {
            var parts: [String] = [
                isMultiAccount
                    ? l10n.computeBalanceMultiAccountSummary(validCount: validAccounts.count, totalCount: accounts.count)
                    : (slotAccount?.email ?? l10n.computeBalanceTooltip)
            ]
            if managedRate > 0 {
                parts.append("\(l10n.computeBalanceManagedBurnLabel): \(String(format: "%.1f", managedRate)) \(l10n.computeCUPerHourUnit)")
            }
            if externalRate > 0 {
                parts.append("\(l10n.computeBalanceExternalBurnLabel): \(String(format: "%.1f", externalRate)) \(l10n.computeCUPerHourUnit)")
            }
            return parts.joined(separator: " · ")
        }()
        let accessibilitySummary: String = {
            let scope = isMultiAccount
                ? l10n.computeBalanceMultiAccountSummary(validCount: validAccounts.count, totalCount: accounts.count)
                : (slotAccount?.email ?? l10n.computeBalanceUnavailable)
            return "\(l10n.computeBalanceTooltip), \(scope), \(balanceLabel)"
        }()
        let capsuleShape = Capsule(style: .circular)

        return Button {
            HimalayaHaptics.tap(); viewModel.openConfigCenter(pane: .account)
        } label: {
            HStack(spacing: 6) {
                Group {
                    if isMultiAccount {
                        HimalayaIcon("person.2.fill", size: 9)
                    } else {
                        Text(singleInitial).font(.system(size: 9.5, weight: .bold))
                    }
                }
                .foregroundStyle(!hasUsableAccount ? HimalayaColor.textTertiary(isDark) : theme.accent)
                .frame(width: 16, height: 16)
                .background(!hasUsableAccount ? HimalayaColor.segmentedTrack(isDark) : theme.accent.opacity(0.18), in: Circle())
                .accessibilityHidden(true)

                Text(balanceLabel).font(.system(size: 12, weight: .medium)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                if anyExpired || externalRate > 0 {
                    Circle().fill(HimalayaColor.statusAmber(isDark)).frame(width: 6, height: 6).accessibilityHidden(true)
                }
            }
            .padding(.leading, 4).padding(.trailing, 9)
            .frame(height: HimalayaControlHeight.badge)
            .overlay(capsuleShape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
            .contentShape(capsuleShape)
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .himalayaKeyboardFocusRing(shape: capsuleShape)
        .help(tooltipText)
        .accessibilityLabel(accessibilitySummary)
        .onHover { viewModel.sendUXEvent($0 ? .balancePointerEntered : .balancePointerLeft) }
        .popover(isPresented: $viewModel.isBalancePopoverPresented, arrowEdge: .bottom) {
            balanceHovercardContent(account: slotAccount, managedRate: managedRate, externalRate: externalRate, isDark: isDark)
                .onHover { viewModel.sendUXEvent($0 ? .balancePointerEntered : .balancePointerLeft) }
        }
    }

    private func balanceHovercardContent(account: ComputeAccountSummary?, managedRate: Double, externalRate: Double, isDark: Bool) -> some View {
        let isMultiAccount = viewModel.accounts.count >= 2
        let accent = theme.accent
        let accountRows: [ComputeBalanceAccountRowModel] = isMultiAccount ? viewModel.accounts.map { acct in
            let liveCU = acct.isExpired ? nil : (viewModel.usageSnapshot(for: acct.id)?.balanceCU ?? acct.lastKnownBalanceCU)
            return ComputeBalanceAccountRowModel(
                id: acct.id,
                badge: viewModel.accountBadge(for: acct.id) ?? "?",
                email: acct.email,
                balanceText: acct.isExpired ? l10n.computeBalanceExpired : (liveCU.map { String(format: "%.1f CU", $0) } ?? "—"),
                activeCountText: {
                    let count = viewModel.activeSlotCount(forAccount: acct.id)
                    return count > 0 ? l10n.computeAccountActiveSlotsBadge(count) : nil
                }(),
                isExpired: acct.isExpired
            )
        } : []

        return ComputePopoverContainer(width: isMultiAccount ? 288 : 256, padding: 12, spacing: 8) {
            if isMultiAccount {
                Text(l10n.computeBalanceAllAccountsHeader)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(accountRows) { @Sendable row in
                        ComputeBalanceAccountRowView(row: row, isDark: isDark, accent: accent)
                    }
                }
            } else {
                Text(account?.email ?? l10n.computeBalanceUnavailable).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
            }
            if managedRate > 0 || externalRate > 0 {
                HimalayaRowDivider()
                if managedRate > 0 {
                    HStack {
                        Text(l10n.computeBalanceManagedBurnLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer()
                        Text("\(String(format: "%.1f", managedRate)) \(l10n.computeCUPerHourUnit)")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    }
                }
                if externalRate > 0 {
                    HStack {
                        Text(l10n.computeBalanceExternalBurnLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        Spacer()
                        Text("\(String(format: "%.1f", externalRate)) \(l10n.computeCUPerHourUnit)")
                            .font(.system(size: 12, weight: .medium)).monospacedDigit()
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    }
                }
            }
            HimalayaRowDivider()
            HStack {
                Text(l10n.computeBalanceFloorLabel).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                Spacer()
                Text(viewModel.guardsConfig.balanceFloorCU > 0 ? String(format: "%.1f CU", viewModel.guardsConfig.balanceFloorCU) : l10n.computeGuardFloorOffShort)
                    .font(.system(size: 12, weight: .medium))
                    .monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
            if !isMultiAccount {
                HStack {
                    Text(l10n.computeBalanceLastSynced).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    Spacer()
                    Text(account?.lastSyncedAt.map(ComputeViewModel.formatClockHHMM) ?? "—").font(.system(size: 12))
                        .monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
            }
            HimalayaRowDivider()
            HimalayaSecondaryButton(l10n.computeBalanceManageLink, fullWidth: true) { viewModel.openConfigCenter(pane: .account) }
        }
    }

    private var workspaceShortcutHooks: some View {
        let canUseStageShortcuts = (
            viewModel.activeRoute == .stage
                && viewModel.activeSheet == nil
                && viewModel.activePopoverToken == nil
                && !viewModel.isBalanceHoverVisible
        )
        let canCloseSelectedIdleSlot = viewModel.slotTabs.first(where: \.isSelected)?.canCloseDirectly == true
        return ZStack {
            Button(l10n.computeStartRun) { _ = viewModel.handleCommandReturn() }
                .keyboardShortcut(.return, modifiers: .command)
            if canUseStageShortcuts {
                Button(l10n.computeSlotNewAction) {
                    guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                    HimalayaHaptics.tap()
                    _ = viewModel.createNewSlotFromSwitcher()
                }
                .keyboardShortcut("t", modifiers: .command)

                // Only intercept ⌘W when the selected slot is actually idle & closeable;
                // otherwise pass ⌘W through to macOS native File > Close Window without interrupting any active GPU.
                if canCloseSelectedIdleSlot {
                    Button(l10n.computeSlotCloseHelp) {
                        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                        if viewModel.closeSelectedSlotIfIdle() { HimalayaHaptics.tap() }
                    }
                    .keyboardShortcut("w", modifiers: .command)
                }

                if viewModel.slots.count > 1 {
                    Button("Next Slot") {
                        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                        HimalayaHaptics.snap()
                        viewModel.selectNextSlot()
                    }
                    .keyboardShortcut("]", modifiers: [.command, .shift])

                    Button("Previous Slot") {
                        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                        HimalayaHaptics.snap()
                        viewModel.selectPreviousSlot()
                    }
                    .keyboardShortcut("[", modifiers: [.command, .shift])

                    Button("Cycle Next Slot") {
                        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                        HimalayaHaptics.snap()
                        viewModel.selectNextSlot()
                    }
                    .keyboardShortcut(.tab, modifiers: .control)

                    Button("Cycle Previous Slot") {
                        guard HimalayaKeyboardSafety.canHandleCustomKeyEvent(), !(NSApp?.keyWindow?.firstResponder is NSTextView) else { return }
                        HimalayaHaptics.snap()
                        viewModel.selectPreviousSlot()
                    }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                }
            }
        }
        .opacity(0).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
    }

    private func handleSheetDismissed() {
        if activeSheetWasOAuth && viewModel.oauthPhase != .idle { viewModel.cancelOAuthFlow() }
        activeSheetWasOAuth = false
    }

    private func handleWorkspaceKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let isEditingText = NSApp?.keyWindow?.firstResponder is NSTextView
        if keyPress.key == .escape {
            let canIntercept = viewModel.activePopoverToken != nil || viewModel.pipelineMachine.isStarting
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
        .himalayaKeyboardFocusRing(shape: shape)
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

// MARK: - DisplayLink-Safe Multi-Account Balance Row

private struct ComputeBalanceAccountRowModel: Identifiable, Sendable, Equatable {
    let id: String
    let badge: String
    let email: String
    let balanceText: String
    let activeCountText: String?
    let isExpired: Bool
}

private struct ComputeBalanceAccountRowView: View {
    let row: ComputeBalanceAccountRowModel
    let isDark: Bool
    let accent: Color

    nonisolated init(row: ComputeBalanceAccountRowModel, isDark: Bool, accent: Color) {
        self.row = row
        self.isDark = isDark
        self.accent = accent
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(row.badge)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 17, height: 17)
                .background(accent.opacity(0.16), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(row.email)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let activeCountText = row.activeCountText {
                    Text(activeCountText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            Text(row.balanceText)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(row.isExpired ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
    }
}

// MARK: - Top Compact Slot Switcher Bar (DisplayLink-Safe, Minimalist Single-Idle Mode)

private struct ComputeSlotSwitcherBarView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let accent = theme.accent
        let tabs = viewModel.slotTabs
        let isSingleIdle = (tabs.count == 1
            && tabs[0].phase == .idle
            && !tabs[0].isBilling
            && !tabs[0].isSniperActive
            && tabs[0].statusTone == nil)
        let currentL10n = l10n
        let compactLayout = isCompact
        let isReduceMotion = reduceMotion

        let onSelect: @MainActor @Sendable (ComputeSlotID) -> Void = { [viewModel] id in
            HimalayaHaptics.snap()
            _ = viewModel.selectSlot(id)
        }
        let onClose: @MainActor @Sendable (ComputeSlotID) -> Void = { [viewModel] id in
            HimalayaHaptics.tap()
            _ = viewModel.closeSlot(id)
        }
        let onRequestStop: @MainActor @Sendable (ComputeSlotID) -> Void = { [viewModel] id in
            HimalayaHaptics.tap()
            viewModel.presentStopConfirmation(for: id)
        }
        let onCancelSniper: @MainActor @Sendable (ComputeSlotID) -> Void = { [viewModel] id in
            HimalayaHaptics.tap()
            viewModel.cancelSniper(for: id)
        }
        let onCancelLaunch: @MainActor @Sendable (ComputeSlotID) -> Void = { [viewModel] id in
            HimalayaHaptics.tap()
            viewModel.cancelSlot(id)
        }
        let onCreateSlot: @MainActor @Sendable () -> Void = { [viewModel] in
            HimalayaHaptics.tap()
            _ = viewModel.createNewSlotFromSwitcher()
        }

        Group {
            if isSingleIdle {
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ComputeNewSlotActionButton(
                        title: currentL10n.computeSlotNewAction,
                        helpText: currentL10n.computeSlotNewHelp,
                        isCompact: false,
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        accent: accent,
                        action: onCreateSlot
                    )
                }
            } else {
                HStack(spacing: 8) {
                    ScrollViewReader { scrollProxy in
                        HimalayaScrollView(.horizontal, indicators: .hidden) {
                            HStack(spacing: 6) {
                                ForEach(tabs) { @Sendable tab in
                                    ComputeSlotTabPillView(
                                        tab: tab,
                                        isCompact: compactLayout,
                                        isDark: isDark,
                                        increasedContrast: increasedContrast,
                                        accent: accent,
                                        reduceMotion: isReduceMotion,
                                        l10n: currentL10n,
                                        onSelect: { onSelect(tab.id) },
                                        onClose: { onClose(tab.id) },
                                        onRequestStop: { onRequestStop(tab.id) },
                                        onCancelSniper: { onCancelSniper(tab.id) },
                                        onCancelLaunch: { onCancelLaunch(tab.id) }
                                    )
                                    .id(tab.id)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onAppear {
                            scrollProxy.scrollTo(viewModel.selectedSlotID, anchor: .trailing)
                        }
                        .onChange(of: viewModel.selectedSlotID) { _, nextID in
                            withAnimation(HimalayaMotion.fast(reduceMotion: reduceMotion)) {
                                scrollProxy.scrollTo(nextID, anchor: .trailing)
                            }
                        }
                    }

                    ComputeNewSlotActionButton(
                        title: currentL10n.computeSlotNewAction,
                        helpText: currentL10n.computeSlotNewHelp,
                        isCompact: compactLayout,
                        isDark: isDark,
                        increasedContrast: increasedContrast,
                        accent: accent,
                        action: onCreateSlot
                    )
                }
            }
        }
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isSingleIdle)
    }
}

private struct ComputeNewSlotActionButton: View {
    let title: String
    let helpText: String
    let isCompact: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let accent: Color
    let action: @MainActor @Sendable () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    nonisolated init(
        title: String,
        helpText: String,
        isCompact: Bool,
        isDark: Bool,
        increasedContrast: Bool,
        accent: Color,
        action: @escaping @MainActor @Sendable () -> Void
    ) {
        self.title = title
        self.helpText = helpText
        self.isCompact = isCompact
        self.isDark = isDark
        self.increasedContrast = increasedContrast
        self.accent = accent
        self.action = action
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let borderColor = isHovered ? accent.opacity(0.65) : HimalayaColor.borderControl(isDark, increasedContrast: increasedContrast)
        let bgColor = isHovered ? HimalayaColor.cardSurface(isDark) : Color.clear

        Button(action: action) {
            HStack(spacing: 5) {
                HimalayaIcon("plus", size: 11)
                    .foregroundStyle(isHovered ? accent : HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)
                if !isCompact {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, isCompact ? 10 : 11)
            .frame(height: 32)
            .background(bgColor, in: shape)
            .overlay(
                shape.strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2]))
                    .foregroundStyle(borderColor)
                    .allowsHitTesting(false)
            )
            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .himalayaKeyboardFocusRing(shape: shape)
        .help(helpText)
        .accessibilityLabel(isCompact ? "\(title), \(helpText)" : title)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeSlotTabPillView: View {
    let tab: ComputeSlotTabSnapshot
    let isCompact: Bool
    let isDark: Bool
    let increasedContrast: Bool
    let accent: Color
    let reduceMotion: Bool
    let l10n: L10n
    let onSelect: @MainActor @Sendable () -> Void
    let onClose: @MainActor @Sendable () -> Void
    let onRequestStop: @MainActor @Sendable () -> Void
    let onCancelSniper: @MainActor @Sendable () -> Void
    let onCancelLaunch: @MainActor @Sendable () -> Void

    @State private var isHovered = false
    @State private var isCloseVisible = false
    @State private var isCloseHovered = false
    @State private var closeGraceTask: Task<Void, Never>?

    nonisolated init(
        tab: ComputeSlotTabSnapshot,
        isCompact: Bool,
        isDark: Bool,
        increasedContrast: Bool,
        accent: Color,
        reduceMotion: Bool,
        l10n: L10n,
        onSelect: @escaping @MainActor @Sendable () -> Void,
        onClose: @escaping @MainActor @Sendable () -> Void,
        onRequestStop: @escaping @MainActor @Sendable () -> Void,
        onCancelSniper: @escaping @MainActor @Sendable () -> Void,
        onCancelLaunch: @escaping @MainActor @Sendable () -> Void
    ) {
        self.tab = tab
        self.isCompact = isCompact
        self.isDark = isDark
        self.increasedContrast = increasedContrast
        self.accent = accent
        self.reduceMotion = reduceMotion
        self.l10n = l10n
        self.onSelect = onSelect
        self.onClose = onClose
        self.onRequestStop = onRequestStop
        self.onCancelSniper = onCancelSniper
        self.onCancelLaunch = onCancelLaunch
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let bgColor: Color = if tab.isSelected {
            HimalayaColor.cardSurface(isDark)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            HimalayaColor.controlSurface(isDark)
        }
        let borderColor: Color = if tab.isSelected {
            accent.opacity(isDark ? 0.72 : 0.65)
        } else {
            HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast)
        }
        let showCloseAffordance = tab.canCloseDirectly && (tab.isSelected || isCloseVisible || isCloseHovered)
        let shortMeta = resolvedShortMeta()
        let accountTooltip = resolvedAccountTooltip()

        HStack(spacing: 2) {
            Button(action: onSelect) {
                HStack(spacing: isCompact ? 4 : 6) {
                    statusDotView
                    Text(tab.displayAlias)
                        .font(.system(size: isCompact ? 11.5 : 12, weight: tab.isSelected ? .semibold : .medium))
                        .foregroundStyle(tab.isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                    Text(shortMeta)
                        .font(.system(size: isCompact ? 10.5 : 11.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(tab.has412ConcurrencyHint ? HimalayaColor.statusRed(isDark) : HimalayaColor.textTertiary(isDark))
                        .lineLimit(1)
                    if let badge = tab.accountBadge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, isCompact ? 4 : 5)
                            .padding(.vertical, 1.5)
                            .background(accent.opacity(isDark ? 0.18 : 0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .help(accountTooltip)
                    }
                    if tab.isCodingAgentOwner && tab.isRunning {
                        Text(l10n.computeSlotAgentOwnerBadge)
                            .font(.system(size: isCompact ? 9.5 : 10, weight: .semibold))
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                            .padding(.horizontal, isCompact ? 4 : 5)
                            .padding(.vertical, 1.5)
                            .background(HimalayaColor.statusGreen(isDark).opacity(isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .help(l10n.computeSlotAgentOwnerHelp)
                    }
                }
                .padding(.leading, isCompact ? 7 : 10)
                .padding(.trailing, tab.canCloseDirectly ? 2 : (isCompact ? 7 : 10))
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .himalayaKeyboardFocusRing(shape: shape)
            .help(accountTooltip.isEmpty ? "\(tab.displayAlias) · \(shortMeta)" : "\(tab.displayAlias) · \(shortMeta) · \(accountTooltip)")
            .accessibilityLabel("\(tab.displayAlias), \(shortMeta)")
            .accessibilityAddTraits(tab.isSelected ? .isSelected : [])

            if tab.canCloseDirectly {
                let closeShape = RoundedRectangle(cornerRadius: 5, style: .continuous)
                Button(action: onClose) {
                    HimalayaIcon("xmark", size: 8.5)
                        .foregroundStyle(isCloseHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textTertiary(isDark))
                        .frame(width: 18, height: 24)
                        .background(isCloseHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: closeShape)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .himalayaKeyboardFocusRing(shape: closeShape)
                .padding(.trailing, 4)
                .opacity(showCloseAffordance ? 1.0 : 0.34)
                .help(l10n.computeSlotCloseHelp)
                .accessibilityLabel(l10n.computeSlotCloseAccessibility(alias: tab.displayAlias))
                .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: showCloseAffordance)
                .onHover { hovering in
                    isCloseHovered = hovering
                    if hovering {
                        closeGraceTask?.cancel()
                        isCloseVisible = true
                    } else if !isHovered {
                        scheduleCloseCoyoteHide()
                    }
                }
            }
        }
        .frame(height: 32)
        .background(bgColor, in: shape)
        .overlay(shape.strokeBorder(borderColor, lineWidth: 1).allowsHitTesting(false))
        .frame(minHeight: HimalayaHitTarget.minimum)
        .contentShape(Rectangle())
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: tab.isSelected)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                closeGraceTask?.cancel()
                isCloseVisible = true
            } else if !isCloseHovered {
                scheduleCloseCoyoteHide()
            }
        }
        .onDisappear {
            closeGraceTask?.cancel()
            closeGraceTask = nil
        }
        .contextMenu {
            if tab.canCloseDirectly {
                Button(l10n.computeSlotCloseHelp, role: .destructive, action: onClose)
            } else if tab.canCancelWithoutStopConfirmation {
                Button(l10n.computeSlotCancelLaunchMenuAction, action: onCancelLaunch)
            } else if tab.isBilling && !tab.isHandedOff {
                Button(l10n.computeSlotStopMenuAction, role: .destructive, action: onRequestStop)
            } else if tab.isSniperActive {
                Button(l10n.computeSlotCancelSniperMenuAction, action: onCancelSniper)
            }
        }
    }

    @ViewBuilder
    private var statusDotView: some View {
        if let tone = tab.statusTone {
            Circle()
                .fill(tone.color(isDark: isDark))
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        } else {
            Circle()
                .strokeBorder(HimalayaColor.textTertiary(isDark).opacity(0.65), lineWidth: 1.2)
                .frame(width: 6.5, height: 6.5)
                .accessibilityHidden(true)
        }
    }

    private func resolvedShortMeta() -> String {
        if tab.isAwaitingDriveConsent {
            return l10n.computeSlotMetaAwaitingDrive
        }
        if tab.isDriveMountTimedOut {
            return l10n.computeSlotMetaDriveTimedOut
        }
        if tab.isRunning {
            return "\(tab.accelerator.cliFlagValue) · :\(tab.localPort)"
        }
        if tab.isParkedForShuttle {
            return l10n.computeSlotMetaParked(gpu: tab.accelerator.cliFlagValue)
        }
        if tab.isStopping {
            return l10n.computeSlotMetaStopping
        }
        if tab.phase == .starting {
            return l10n.computeSlotMetaStarting
        }
        if tab.isSniperActive {
            return l10n.computeSlotMetaSniping(gpu: tab.accelerator.cliFlagValue)
        }
        if tab.has412ConcurrencyHint {
            return l10n.computeSlotMeta412
        }
        return l10n.computeSlotMetaIdle(port: tab.localPort)
    }

    private func resolvedAccountTooltip() -> String {
        guard let email = tab.accountEmail, !email.isEmpty else { return "" }
        if let bal = tab.accountBalanceCU {
            return "\(email) · \(String(format: "%.1f CU", bal))"
        }
        return email
    }

    private func scheduleCloseCoyoteHide() {
        closeGraceTask?.cancel()
        closeGraceTask = Task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            if !isHovered && !isCloseHovered {
                isCloseVisible = false
            }
        }
    }
}
