import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Push-navigated V9 Configuration & Credentials Center.
/// - Single 1-line readiness summary (no 6-cell matrix).
/// - Left 184pt 4-category navigation (`< 600pt ±7pt` degrades to 4-segment `HimalayaSegmentedControl`).
/// - Single `ConcentricCard` per category (2-4 rows), fail-closed unchecked gray rings, optional Cloudflare `– 可选`.
struct ComputeConfigCenterView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let onOpenProxySettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isDark = colorScheme == .dark
        let paneOptions: [HimalayaSegmentedOption<ComputeConfigPane>] = [
            HimalayaSegmentedOption(.account, title: l10n.computeConfigPaneAccount),
            HimalayaSegmentedOption(.keysAndPublic, title: l10n.computeConfigPaneKeys),
            HimalayaSegmentedOption(.networkAndEnv, title: l10n.computeConfigPaneNetwork),
            HimalayaSegmentedOption(.costGuards, title: l10n.computeConfigPaneGuards)
        ]

        let bodyContent = Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 16) {
                    readinessSummaryLine(isDark: isDark)

                    HimalayaScrollView(.horizontal, indicators: .hidden) {
                        HimalayaSegmentedControl(
                            options: paneOptions,
                            selection: $viewModel.selectedConfigPane
                        )
                    }

                    if let inlineErr = viewModel.configCenterInlineError {
                        HimalayaErrorCardView(
                            summary: inlineErr.summary,
                            details: inlineErr.details,
                            showDetailsLabel: l10n.showDetails,
                            hideDetailsLabel: l10n.hideDetails,
                            copyHelpText: l10n.copyError
                        )
                    }

                    activePaneCard(isDark: isDark)
                }
            } else {
                let selectedPane = viewModel.selectedConfigPane
                let navModels: [ComputeConfigPaneNavModel] = ComputeConfigPane.allCases.map { pane in
                    ComputeConfigPaneNavModel(
                        pane: pane,
                        title: paneTitle(for: pane),
                        systemImage: paneIcon(for: pane),
                        isSelected: selectedPane == pane,
                        hasProblem: paneHasProblem(pane)
                    )
                }
                let onSelectPane: @MainActor @Sendable (ComputeConfigPane) -> Void = { [viewModel] pane in
                    HimalayaHaptics.snap()
                    viewModel.selectedConfigPane = pane
                }

                HStack(alignment: .top, spacing: 32) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(navModels) { @Sendable item in
                            ComputeConfigNavItem(
                                pane: item.pane,
                                title: item.title,
                                systemImage: item.systemImage,
                                isSelected: item.isSelected,
                                hasProblem: item.hasProblem,
                                isDark: isDark
                            ) {
                                onSelectPane(item.pane)
                            }
                        }
                    }
                    .frame(width: 184, alignment: .leading)

                    VStack(alignment: .leading, spacing: 16) {
                        readinessSummaryLine(isDark: isDark)
                        if let inlineErr = viewModel.configCenterInlineError {
                            HimalayaErrorCardView(
                                summary: inlineErr.summary,
                                details: inlineErr.details,
                                showDetailsLabel: l10n.showDetails,
                                hideDetailsLabel: l10n.hideDetails,
                                copyHelpText: l10n.copyError
                            )
                        }
                        activePaneCard(isDark: isDark)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }

        return bodyContent
            .onChange(of: viewModel.selectedConfigPane) { _, _ in
                if viewModel.secretRemovePhase != .idle {
                    viewModel.resetSecretRemovePhase()
                }
                if viewModel.configCenterInlineError != nil {
                    viewModel.clearConfigCenterInlineError()
                }
            }
            .onDisappear {
                if viewModel.secretRemovePhase != .idle {
                    viewModel.resetSecretRemovePhase()
                }
            }
    }

    // MARK: - Single-Line Fail-Closed Readiness Summary

    @ViewBuilder
    private func readinessSummaryLine(isDark: Bool) -> some View {
        let summary = viewModel.preflightCheckMachine.readinessSummary

        HStack(spacing: 10) {
            switch summary {
            case .checking(let completed, let total):
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: theme.accent
                )
                Text(l10n.computeConfigSummaryChecking(completed: completed, total: total))
                    .font(.system(size: 14, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

            case .allReady:
                HimalayaIcon("checkmark.circle.fill", size: 15)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeConfigSummaryAllReady)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))

            case .incompleteUnchecked(let count):
                Circle()
                    .strokeBorder(HimalayaColor.textTertiary(isDark), lineWidth: 1.4)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(l10n.computeConfigSummaryUnchecked(count))
                    .font(.system(size: 14, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))

            case .hasProblems(let problemItems):
                let firstNames = problemItems.prefix(2).map { l10n.computeCheckItemName($0) }.joined(separator: l10n.computeListSeparator)
                HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeConfigSummaryProblems(count: problemItems.count, firstNames: firstNames))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.tail)

                if let firstProblem = problemItems.first, firstProblem.pane != viewModel.selectedConfigPane {
                    HimalayaSecondaryButton(l10n.computeConfigGoToFix) {
                        viewModel.selectedConfigPane = firstProblem.pane
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 34)
        .animation(HimalayaMotion.fast(reduceMotion: reduceMotion), value: summary)
    }

    // MARK: - Active Category Single ConcentricCard

    @ViewBuilder
    private func activePaneCard(isDark: Bool) -> some View {
        switch viewModel.selectedConfigPane {
        case .account:
            accountPane(isDark: isDark)
        case .keysAndPublic:
            keysAndPublicPane(isDark: isDark)
        case .networkAndEnv:
            networkAndEnvPane(isDark: isDark)
        case .costGuards:
            costGuardsPane(isDark: isDark)
        }
    }

    private func accountPane(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                HimalayaSectionHeader(l10n.computeConfigPaneAccount)
                Spacer()
                HimalayaSecondaryButton(l10n.computeAddAccountAction, systemImage: "plus") {
                    viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil)
                }
            }

            ConcentricCard {
                let status = viewModel.preflightCheckMachine.status(for: .account)
                if viewModel.accounts.isEmpty {
                    adaptiveRow(l10n.computeCheckItemName(.account), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: status, l10n: l10n, isDark: isDark)
                        HimalayaSecondaryButton(l10n.computeAdoptExistingAccount) {
                            viewModel.adoptExistingKeyringAccount()
                        }
                        HimalayaPrimaryButton(l10n.computeFixSignIn) {
                            viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil)
                        }
                    }
                } else {
                    let currentL10n = l10n
                    let accountModels: [ComputeAccountRowModel] = viewModel.accounts.enumerated().map { index, account in
                        ComputeAccountRowModel(
                            account: account,
                            showLeadingDivider: index > 0,
                            checkStatus: account.isActive ? status : nil
                        )
                    }
                    let onReauthAccount: @MainActor @Sendable (String) -> Void = { [viewModel] id in
                        viewModel.beginOAuthAccountFlow(reauthorizingAccountID: id)
                    }
                    let onSwitchAccount: @MainActor @Sendable (ComputeAccountSummary) -> Void = { [viewModel] acct in
                        viewModel.presentSheet(.switchAccount(acct))
                    }
                    let onRemoveAccount: @MainActor @Sendable (ComputeAccountSummary) -> Void = { [viewModel] acct in
                        viewModel.presentSheet(.removeAccount(acct))
                    }
                    let isPipelineBusy = viewModel.pipelineMachine.isBusy

                    ForEach(accountModels) { @Sendable row in
                        ComputeAccountRow(
                            account: row.account,
                            showLeadingDivider: row.showLeadingDivider,
                            checkStatus: row.checkStatus,
                            isCompact: isCompact,
                            isPipelineBusy: isPipelineBusy,
                            l10n: currentL10n,
                            isDark: isDark,
                            onReauth: { onReauthAccount(row.account.id) },
                            onSwitch: { onSwitchAccount(row.account) },
                            onRemove: { onRemoveAccount(row.account) }
                        )
                    }
                }
            }
        }
    }

    private func keysAndPublicPane(isDark: Bool) -> some View {
        let hfStatus = viewModel.preflightCheckMachine.status(for: .hfToken)
        let cfStatus = viewModel.preflightCheckMachine.status(for: .cfToken)
        let sshStatus = viewModel.preflightCheckMachine.status(for: .sshKey)
        let hfMeta = viewModel.secretMetadata[.huggingFace]
        let cfMeta = viewModel.secretMetadata[.cloudflareTunnel]

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(l10n.computeConfigPaneKeys)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.computeConfigPaneKeys,
                    helpText: l10n.computeConfigPaneKeys,
                    arrowEdge: .trailing
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n.computeHFTokenGuide)
                        Text(l10n.computeCFTokenGuide)
                        Text(l10n.computeConfigKeysHelp)
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 268, alignment: .leading)
                    .padding(12)
                }
                Spacer()
            }
            .padding(.horizontal, 4)

            ConcentricCard {
                adaptiveRow(l10n.computeCheckItemName(.hfToken), helpText: l10n.computeHFTokenGuide, isDark: isDark) {
                    ComputeCheckStatusIndicator(status: hfStatus, l10n: l10n, isDark: isDark)
                    if let preview = hfMeta?.maskedPreview {
                        Text(preview)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                    HimalayaIconButton(
                        systemImage: "arrow.up.right.square",
                        helpText: l10n.computeHFTokenOpenPage
                    ) {
                        if let url = URL(string: "https://huggingface.co/settings/tokens") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    HimalayaSecondaryButton(hfMeta?.isPresent == true ? l10n.computeReplaceTokenAction : l10n.computeSetTokenAction) {
                        viewModel.resetSecretRemovePhase()
                        viewModel.presentSheet(.secretEditor(.huggingFace))
                    }
                    if hfMeta?.isPresent == true {
                        let confirming = viewModel.secretRemovePhase == .confirming(.huggingFace)
                        HimalayaDestructiveButton(
                            confirming ? l10n.computeConfirmRemoveAction : l10n.computeRemoveAction,
                            prominence: confirming ? .solid : .subtle
                        ) {
                            viewModel.handleRemoveSecretTap(kind: .huggingFace)
                        }
                    }
                }

                HimalayaRowDivider()

                adaptiveRow(l10n.computeCheckItemName(.cfToken), helpText: l10n.computeCFTokenGuide, isDark: isDark) {
                    ComputeCheckStatusIndicator(status: cfStatus, l10n: l10n, isDark: isDark)
                    if let preview = cfMeta?.maskedPreview {
                        Text(preview)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                    HimalayaIconButton(
                        systemImage: "arrow.up.right.square",
                        helpText: l10n.computeCFTokenOpenPage
                    ) {
                        if let url = URL(string: "https://one.dash.cloudflare.com/") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    HimalayaSecondaryButton(cfMeta?.isPresent == true ? l10n.computeReplaceTokenAction : l10n.computeSetTokenAction) {
                        viewModel.resetSecretRemovePhase()
                        viewModel.presentSheet(.secretEditor(.cloudflareTunnel))
                    }
                    if cfMeta?.isPresent == true {
                        let confirming = viewModel.secretRemovePhase == .confirming(.cloudflareTunnel)
                        HimalayaDestructiveButton(
                            confirming ? l10n.computeConfirmRemoveAction : l10n.computeRemoveAction,
                            prominence: confirming ? .solid : .subtle
                        ) {
                            viewModel.handleRemoveSecretTap(kind: .cloudflareTunnel)
                        }
                    }
                }

                HimalayaRowDivider()

                adaptiveRow(l10n.computeCheckItemName(.sshKey), isDark: isDark) {
                    ComputeCheckStatusIndicator(status: sshStatus, l10n: l10n, isDark: isDark)
                    HimalayaSecondaryButton(
                        viewModel.toolchainReport?.sshKeyStatus.isSupportedByColab == true
                            ? l10n.computeRegenerateKeyAction
                            : l10n.computeFixGenerateKey
                    ) {
                        let regen = viewModel.toolchainReport?.sshKeyStatus.isSupportedByColab == true
                        viewModel.ensureEd25519SSHKey(regenerate: regen)
                    }
                }
            }
        }
    }

    private func networkAndEnvPane(isDark: Bool) -> some View {
        let proxyStatus = viewModel.preflightCheckMachine.status(for: .proxy)
        let cliStatus = viewModel.preflightCheckMachine.status(for: .cliToolchain)
        let keyringStatus = viewModel.preflightCheckMachine.status(for: .keyring)
        let accentColor = theme.accent
        let installedLabel = l10n.computeAgentsInstalledLabel
        let notInstalledLabel = l10n.computeAgentsNotInstalledLabel
        let codingAgentStatuses = viewModel.codingAgentStatuses
        let enabledAgents = viewModel.agentPreferences.enabledAgents
        var agentChipModels: [ComputeCodingAgentChipModel] = []
        agentChipModels.reserveCapacity(CodingAgentKind.allCases.count)
        for agent in CodingAgentKind.allCases {
            let isInstalled = codingAgentStatuses[agent]?.isInstalled == true
            agentChipModels.append(
                ComputeCodingAgentChipModel(
                    agent: agent,
                    isInstalled: isInstalled,
                    isEnabled: enabledAgents.contains(agent),
                    helpText: "\(agent.displayName) · \(isInstalled ? installedLabel : notInstalledLabel)"
                )
            )
        }
        let onToggleAgent: @MainActor @Sendable (CodingAgentKind) -> Void = { [viewModel] agent in
            viewModel.toggleCodingAgentEnabled(agent)
        }

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HimalayaSectionHeader(l10n.computeConfigPaneNetwork)

                ConcentricCard {
                    adaptiveRow(l10n.computeCheckItemName(.proxy), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: proxyStatus, l10n: l10n, isDark: isDark)
                        Text(viewModel.proxyHub.endpointDisplayString())
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HimalayaSecondaryButton(l10n.computeOpenProxySettings) {
                            onOpenProxySettings()
                        }
                    }

                    HimalayaRowDivider()

                    adaptiveRow(l10n.computeCheckItemName(.cliToolchain), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: cliStatus, l10n: l10n, isDark: isDark)
                        if let version = viewModel.toolchainReport?.colabVersion {
                            Text(version)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                    }

                    HimalayaRowDivider()

                    LabeledRow(l10n.computeCheckItemName(.keyring)) {
                        ComputeCheckStatusIndicator(status: keyringStatus, l10n: l10n, isDark: isDark)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(l10n.computeAgentsSectionTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    HimalayaHelpPopoverTrigger(
                        accessibilityLabel: l10n.computeAgentsSectionTitle,
                        helpText: l10n.computeAgentsSectionTitle,
                        arrowEdge: .trailing
                    ) {
                        Text(l10n.computeAgentsHelpText)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: 240, alignment: .leading)
                            .padding(12)
                    }
                    Spacer()
                }
                .padding(.horizontal, 4)

                ConcentricCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n.computeAgentsToolsLabel)
                            .font(.system(size: 13))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) {
                            ForEach(agentChipModels) { @Sendable chip in
                                ComputeCodingAgentToggleChip(
                                    title: chip.agent.displayName,
                                    isInstalled: chip.isInstalled,
                                    isEnabled: chip.isEnabled,
                                    helpText: chip.helpText,
                                    isDark: isDark,
                                    accent: accentColor
                                ) {
                                    onToggleAgent(chip.agent)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 8)

                    HimalayaRowDivider()

                    LabeledRow(l10n.computeAgentsAutoImportLabel) {
                        Toggle(
                            l10n.computeAgentsAutoImportLabel,
                            isOn: $viewModel.agentPreferences.autoImportOnReady
                        )
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                    }

                    HimalayaRowDivider()

                    LabeledRow(l10n.computeAgentsAutoCleanupLabel) {
                        Toggle(
                            l10n.computeAgentsAutoCleanupLabel,
                            isOn: $viewModel.agentPreferences.autoCleanupOnStop
                        )
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                }
            }
        }
    }

    private func costGuardsPane(isDark: Bool) -> some View {
        let maxRunOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(60, title: "1h"),
            HimalayaSegmentedOption(120, title: "2h"),
            HimalayaSegmentedOption(240, title: "4h"),
            HimalayaSegmentedOption(480, title: "8h")
        ]
        let floorOptions: [HimalayaSegmentedOption<Double>] = [
            HimalayaSegmentedOption(0.0, title: "0 CU"),
            HimalayaSegmentedOption(5.0, title: "5 CU"),
            HimalayaSegmentedOption(10.0, title: "10 CU"),
            HimalayaSegmentedOption(20.0, title: "20 CU")
        ]
        let idleOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(15, title: "15m"),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m")
        ]
        let cfOptions: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(15, title: "15m"),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m"),
            HimalayaSegmentedOption(120, title: "120m")
        ]

        return VStack(alignment: .leading, spacing: 8) {
            HimalayaSectionHeader(l10n.computeConfigPaneGuards)

            ConcentricCard {
                adaptiveSegmentedRow(l10n.computeGuardMaxRunLabel, isDark: isDark) {
                    HimalayaSegmentedControl(options: maxRunOptions, selection: $viewModel.guardsConfig.maxRunMinutes)
                }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeGuardFloorLabel, isDark: isDark) {
                    HimalayaSegmentedControl(options: floorOptions, selection: $viewModel.guardsConfig.balanceFloorCU)
                }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeGuardDefaultIdleLabel, isDark: isDark) {
                    HimalayaSegmentedControl(options: idleOptions, selection: $viewModel.guardsConfig.defaultIdleMinutes)
                }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeGuardDefaultCFLabel, isDark: isDark) {
                    HimalayaSegmentedControl(options: cfOptions, selection: $viewModel.guardsConfig.defaultCloudflareMinutes)
                }
            }
        }
    }

    @ViewBuilder
    private func adaptiveRow<Controls: View>(
        _ label: String,
        helpText: String? = nil,
        isDark: Bool,
        @ViewBuilder controls: () -> Controls
    ) -> some View {
        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                let title = Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                if let helpText, !helpText.isEmpty {
                    title.help(helpText)
                } else {
                    title
                }
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) {
                    controls()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
        } else {
            LabeledRow(label, helpText: helpText) {
                HStack(spacing: 8) {
                    controls()
                }
            }
        }
    }

    @ViewBuilder
    private func adaptiveSegmentedRow<Control: View>(
        _ label: String,
        isDark: Bool,
        @ViewBuilder control: () -> Control
    ) -> some View {
        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                HimalayaScrollView(.horizontal, indicators: .hidden) {
                    control()
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 8)
            .frame(minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
        } else {
            LabeledRow(label) {
                control()
            }
        }
    }

    // MARK: - Helpers

    private func paneTitle(for pane: ComputeConfigPane) -> String {
        switch pane {
        case .account: return l10n.computeConfigPaneAccount
        case .keysAndPublic: return l10n.computeConfigPaneKeys
        case .networkAndEnv: return l10n.computeConfigPaneNetwork
        case .costGuards: return l10n.computeConfigPaneGuards
        }
    }

    private func paneIcon(for pane: ComputeConfigPane) -> String {
        switch pane {
        case .account: return "person.crop.circle"
        case .keysAndPublic: return "key"
        case .networkAndEnv: return "network"
        case .costGuards: return "shield"
        }
    }

    private func paneHasProblem(_ pane: ComputeConfigPane) -> Bool {
        ComputeCheckItemID.allCases
            .filter { $0.pane == pane }
            .contains { viewModel.preflightCheckMachine.status(for: $0).isFailed }
    }
}

// MARK: - Config Center Subcomponents

private struct ComputeConfigPaneNavModel: Identifiable, Sendable {
    let pane: ComputeConfigPane
    let title: String
    let systemImage: String
    let isSelected: Bool
    let hasProblem: Bool
    var id: ComputeConfigPane { pane }
}

private struct ComputeAccountRowModel: Identifiable, Sendable {
    let account: ComputeAccountSummary
    let showLeadingDivider: Bool
    let checkStatus: ComputeCheckStatus?
    var id: String { account.id }
}

private struct ComputeCodingAgentChipModel: Identifiable, Sendable {
    let agent: CodingAgentKind
    let isInstalled: Bool
    let isEnabled: Bool
    let helpText: String
    var id: CodingAgentKind { agent }
}

private struct ComputeCodingAgentToggleChip: View {
    let title: String
    let isInstalled: Bool
    let isEnabled: Bool
    let helpText: String
    let isDark: Bool
    let accent: Color
    let onToggle: @MainActor @Sendable () -> Void

    @State private var isHovered = false

    nonisolated init(
        title: String,
        isInstalled: Bool,
        isEnabled: Bool,
        helpText: String,
        isDark: Bool,
        accent: Color,
        onToggle: @escaping @MainActor @Sendable () -> Void
    ) {
        self.title = title
        self.isInstalled = isInstalled
        self.isEnabled = isEnabled
        self.helpText = helpText
        self.isDark = isDark
        self.accent = accent
        self.onToggle = onToggle
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let bgColor: Color = if isEnabled {
            accent.opacity(isDark ? 0.20 : 0.12)
        } else if isHovered {
            HimalayaColor.hoverNeutral(isDark)
        } else {
            HimalayaColor.segmentedTrack(isDark).opacity(0.6)
        }

        Button(action: onToggle) {
            HStack(spacing: 5) {
                Circle()
                    .fill(isInstalled ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textTertiary(isDark).opacity(0.45))
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 12, weight: isEnabled ? .semibold : .regular))
                    .foregroundStyle(isEnabled ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(bgColor, in: shape)
            .overlay(
                shape.strokeBorder(
                    isEnabled ? accent.opacity(0.45) : HimalayaColor.borderSubtle(isDark),
                    lineWidth: 1
                )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .accessibilityLabel(helpText)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeConfigNavItem: View {
    let pane: ComputeConfigPane
    let title: String
    let systemImage: String
    let isSelected: Bool
    let hasProblem: Bool
    let isDark: Bool
    let onSelect: @MainActor @Sendable () -> Void

    @State private var isHovered = false

    nonisolated init(
        pane: ComputeConfigPane,
        title: String,
        systemImage: String,
        isSelected: Bool,
        hasProblem: Bool,
        isDark: Bool,
        onSelect: @escaping @MainActor @Sendable () -> Void
    ) {
        self.pane = pane
        self.title = title
        self.systemImage = systemImage
        self.isSelected = isSelected
        self.hasProblem = hasProblem
        self.isDark = isDark
        self.onSelect = onSelect
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let bgColor: Color = isSelected
            ? HimalayaColor.selectedNeutral(isDark)
            : (isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear)

        Button(action: onSelect) {
            HStack(spacing: 9) {
                HimalayaIcon(systemImage, size: 13)
                    .foregroundStyle(isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)

                Spacer()

                if hasProblem {
                    Circle()
                        .fill(HimalayaColor.statusRed(isDark))
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(bgColor, in: shape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct ComputeCheckStatusIndicator: View {
    let status: ComputeCheckStatus
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .unchecked:
                Circle()
                    .strokeBorder(HimalayaColor.textTertiary(isDark), lineWidth: 1.4)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
                Text(l10n.computeCheckUnchecked)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))

            case .checking:
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark)
                )

            case .passed:
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: false,
                    isConfirmed: true,
                    checkmarkSize: 11,
                    checkmarkColor: HimalayaColor.statusGreen(isDark)
                )
                Text(l10n.computeCheckPassed)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))

            case .optionalUnset:
                Text(l10n.computeCheckOptionalUnset)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))

            case .failed(let kind):
                HimalayaIcon("xmark.circle.fill", size: 12)
                    .foregroundStyle(kind == .timeout ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeCheckFailureLabel(kind))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(kind == .timeout ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark))
            }
        }
    }
}

private struct ComputeAccountRow: View {
    let account: ComputeAccountSummary
    let showLeadingDivider: Bool
    let checkStatus: ComputeCheckStatus?
    let isCompact: Bool
    let isPipelineBusy: Bool
    let l10n: L10n
    let isDark: Bool
    let onReauth: @MainActor @Sendable () -> Void
    let onSwitch: @MainActor @Sendable () -> Void
    let onRemove: @MainActor @Sendable () -> Void

    nonisolated init(
        account: ComputeAccountSummary,
        showLeadingDivider: Bool,
        checkStatus: ComputeCheckStatus?,
        isCompact: Bool,
        isPipelineBusy: Bool,
        l10n: L10n,
        isDark: Bool,
        onReauth: @escaping @MainActor @Sendable () -> Void,
        onSwitch: @escaping @MainActor @Sendable () -> Void,
        onRemove: @escaping @MainActor @Sendable () -> Void
    ) {
        self.account = account
        self.showLeadingDivider = showLeadingDivider
        self.checkStatus = checkStatus
        self.isCompact = isCompact
        self.isPipelineBusy = isPipelineBusy
        self.l10n = l10n
        self.isDark = isDark
        self.onReauth = onReauth
        self.onSwitch = onSwitch
        self.onRemove = onRemove
    }

    var body: some View {
        VStack(spacing: 0) {
            if showLeadingDivider {
                HimalayaRowDivider()
            }
            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(account.email)
                            .font(.system(size: 13, weight: account.isActive ? .semibold : .regular))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Spacer(minLength: 8)

                        if let balance = account.lastKnownBalanceCU {
                            Text("\(String(format: "%.1f", balance)) CU")
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                    }

                    SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) {
                        if let checkStatus {
                            ComputeCheckStatusIndicator(status: checkStatus, l10n: l10n, isDark: isDark)
                        }

                        if !account.isActive {
                            HimalayaSecondaryButton(
                                l10n.computeSwitchAccountAction,
                                isDisabled: isPipelineBusy,
                                action: onSwitch
                            )
                        }

                        HimalayaSecondaryButton(l10n.computeReauthAccountAction, action: onReauth)

                        HimalayaDestructiveButton(
                            l10n.computeRemoveAction,
                            prominence: .subtle,
                            isDisabled: isPipelineBusy,
                            action: onRemove
                        )
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 8)
                .frame(minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
            } else {
                HStack(spacing: 10) {
                    Text(account.email)
                        .font(.system(size: 13, weight: account.isActive ? .semibold : .regular))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let balance = account.lastKnownBalanceCU {
                        Text("\(String(format: "%.1f", balance)) CU")
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }

                    Spacer(minLength: 8)

                    if let checkStatus {
                        ComputeCheckStatusIndicator(status: checkStatus, l10n: l10n, isDark: isDark)
                    }

                    if !account.isActive {
                        HimalayaSecondaryButton(
                            l10n.computeSwitchAccountAction,
                            isDisabled: isPipelineBusy,
                            action: onSwitch
                        )
                    }

                    HimalayaSecondaryButton(l10n.computeReauthAccountAction, action: onReauth)

                    HimalayaDestructiveButton(
                        l10n.computeRemoveAction,
                        prominence: .subtle,
                        isDisabled: isPipelineBusy,
                        action: onRemove
                    )
                }
                .padding(.horizontal, 4)
                .frame(minHeight: HimalayaControlHeight.rowMin)
            }
        }
    }
}
