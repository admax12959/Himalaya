import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// Push-navigated V9 Configuration & Credentials Center.
struct ComputeConfigCenterView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let onOpenProxySettings: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @State private var isAdvancedLlamaExpanded = false

    var body: some View {
        let isDark = colorScheme == .dark
        let paneOptions: [HimalayaSegmentedOption<ComputeConfigPane>] = [
            HimalayaSegmentedOption(.account, title: l10n.computeConfigPaneAccount),
            HimalayaSegmentedOption(.keysAndPublic, title: l10n.computeConfigPaneKeys),
            HimalayaSegmentedOption(.networkAndEnv, title: l10n.computeConfigPaneNetwork),
            HimalayaSegmentedOption(.costGuards, title: l10n.computeConfigPaneGuards)
        ]

        Group {
            if isCompact {
                VStack(alignment: .leading, spacing: 16) {
                    HimalayaScrollView(.horizontal, indicators: .hidden) {
                        HimalayaSegmentedControl(options: paneOptions, selection: $viewModel.selectedConfigPane)
                    }
                    inlineErrorCard
                    activePaneCard(isDark: isDark)
                }
            } else {
                let navModels = buildNavModels(selectedPane: viewModel.selectedConfigPane)
                let onSelectPane: @MainActor @Sendable (ComputeConfigPane) -> Void = { [viewModel] pane in
                    HimalayaHaptics.snap(); viewModel.selectedConfigPane = pane
                }
                HStack(alignment: .top, spacing: 32) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(navModels) { @Sendable item in
                            ComputeSelectableRow(isSelected: item.isSelected, isDark: isDark, cornerRadius: 8, minHeight: 34, leadingPadding: 10, trailingPadding: 10) {
                                onSelectPane(item.pane)
                            } label: {
                                HStack(spacing: 9) {
                                    HimalayaIcon(item.systemImage, size: 13)
                                        .foregroundStyle(item.isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                                        .frame(width: 16).accessibilityHidden(true)
                                    Text(item.title).font(.system(size: 13, weight: item.isSelected ? .semibold : .medium))
                                        .foregroundStyle(item.isSelected ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
                                    Spacer()
                                    if item.hasProblem {
                                        Circle().fill(HimalayaColor.statusRed(isDark)).frame(width: 6, height: 6).accessibilityHidden(true)
                                    }
                                }
                            }
                        }
                    }
                    .frame(width: 184, alignment: .leading)

                    VStack(alignment: .leading, spacing: 16) {
                        inlineErrorCard
                        activePaneCard(isDark: isDark)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onChange(of: viewModel.selectedConfigPane) { _, _ in
            if viewModel.secretRemovePhase != .idle { viewModel.resetSecretRemovePhase() }
            if viewModel.configCenterInlineError != nil { viewModel.clearConfigCenterInlineError() }
        }
        .onDisappear {
            if viewModel.secretRemovePhase != .idle { viewModel.resetSecretRemovePhase() }
        }
    }

    @ViewBuilder
    private var inlineErrorCard: some View {
        if let inlineErr = viewModel.configCenterInlineError {
            HimalayaErrorCardView(summary: inlineErr.summary, details: inlineErr.details, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
        }
    }

    private func configCheckToolbarCluster<Accessory: View>(isDark: Bool, @ViewBuilder beforeRefresh: () -> Accessory = { EmptyView() }) -> some View {
        let isChecking = viewModel.preflightCheckMachine.isChecking
        return HStack(spacing: 8) {
            if let checkedAt = viewModel.lastConfigCheckedAt, !isChecking {
                Text(l10n.computeConfigCheckedAt(ComputeViewModel.formatClockHHMM(checkedAt)))
                    .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            }
            beforeRefresh()
            HimalayaIconButton(systemImage: "arrow.clockwise", helpText: l10n.computeConfigRecheckHelp, isLoading: isChecking) {
                viewModel.startCheckAllConfigItems()
            }
        }
    }

    @ViewBuilder
    private func activePaneCard(isDark: Bool) -> some View {
        switch viewModel.selectedConfigPane {
        case .account: accountPane(isDark: isDark)
        case .keysAndPublic: keysAndPublicPane(isDark: isDark)
        case .networkAndEnv: networkAndEnvPane(isDark: isDark)
        case .costGuards: costGuardsPane(isDark: isDark)
        }
    }

    private func accountPane(isDark: Bool) -> some View {
        let status = viewModel.preflightCheckMachine.status(for: .account)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                configCheckToolbarCluster(isDark: isDark)
                if !viewModel.accounts.isEmpty && status == .failed(.notAdopted) {
                    HimalayaSecondaryButton(l10n.computeAdoptExistingAccount) { viewModel.adoptExistingKeyringAccount() }
                }
                HimalayaSecondaryButton(l10n.computeAddAccountAction, systemImage: "plus") { viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil) }
            }
            ConcentricCard {
                if viewModel.accounts.isEmpty {
                    adaptiveRow(l10n.computeCheckItemName(.account), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: status, l10n: l10n, isDark: isDark)
                        HimalayaSecondaryButton(l10n.computeAdoptExistingAccount) { viewModel.adoptExistingKeyringAccount() }
                        HimalayaPrimaryButton(l10n.computeFixSignIn) { viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil) }
                    }
                } else {
                    let currentL10n = l10n
                    let accent = theme.accent
                    let rows = buildAccountRows(status: status)
                    let onCreateSlot: @MainActor @Sendable (String) -> Void = { [viewModel] accountID in
                        HimalayaHaptics.tap()
                        _ = viewModel.createNewSlotFromSwitcher(accountID: accountID)
                        viewModel.returnToStageFromConfigCenter()
                    }
                    let onReauth: @MainActor @Sendable (String) -> Void = { [viewModel] in viewModel.beginOAuthAccountFlow(reauthorizingAccountID: $0) }
                    let onSetDefault: @MainActor @Sendable (String) -> Void = { [viewModel] in viewModel.switchDefaultAccountInline(to: $0) }
                    let onRemove: @MainActor @Sendable (ComputeAccountSummary) -> Void = { [viewModel] in viewModel.presentSheet(.removeAccount($0)) }
                    let isAnyDefaultSwitchInFlight = (viewModel.switchingDefaultAccountID != nil)
                    ForEach(rows) { @Sendable row in
                        ComputeAccountRow(
                            account: row.account, accountBadge: row.accountBadge, liveBalanceCU: row.liveBalanceCU,
                            activeSlotCount: row.activeSlotCount, activeRateCU: row.activeRateCU,
                            showLeadingDivider: row.showLeadingDivider, checkStatus: row.checkStatus,
                            isSwitchingDefault: row.isSwitchingDefault,
                            isDefaultSwitchConfirmed: row.isDefaultSwitchConfirmed,
                            isAnyDefaultSwitchInFlight: isAnyDefaultSwitchInFlight,
                            isCompact: isCompact, l10n: currentL10n, isDark: isDark, accent: accent,
                            onCreateSlot: { onCreateSlot(row.account.id) },
                            onReauth: { onReauth(row.account.id) },
                            onSetDefault: { onSetDefault(row.account.id) },
                            onRemove: { onRemove(row.account) }
                        )
                    }
                }
            }
        }
    }

    private func buildNavModels(selectedPane: ComputeConfigPane) -> [ComputeConfigPaneNavModel] {
        var navModels: [ComputeConfigPaneNavModel] = []
        for pane in ComputeConfigPane.allCases {
            navModels.append(ComputeConfigPaneNavModel(pane: pane, title: paneTitle(for: pane), systemImage: paneIcon(for: pane), isSelected: selectedPane == pane, hasProblem: paneHasProblem(pane)))
        }
        return navModels
    }

    nonisolated internal static func resolvedAccountCheckStatus(
        account: ComputeAccountSummary,
        globalAccountCheckStatus: ComputeCheckStatus,
        hasVerifiedSync: Bool
    ) -> ComputeCheckStatus {
        if account.isExpired {
            return .failed(.expired)
        }
        if account.isActive {
            return globalAccountCheckStatus
        }
        switch globalAccountCheckStatus {
        case .checking:
            return .checking
        case .failed(let kind) where kind != .expired && kind != .notAdopted:
            return .failed(kind)
        case .unchecked, .passed, .failed:
            return hasVerifiedSync ? .passed : .unchecked
        }
    }

    private func buildAccountRows(status: ComputeCheckStatus) -> [ComputeAccountRowModel] {
        var rows: [ComputeAccountRowModel] = []
        for (idx, account) in viewModel.accounts.enumerated() {
            let liveCU = account.isExpired ? nil : (viewModel.usageSnapshot(for: account.id)?.balanceCU ?? account.lastKnownBalanceCU)
            let hasVerifiedSync = (viewModel.usageSnapshot(for: account.id) != nil || account.lastSyncedAt != nil)
            let rowStatus = Self.resolvedAccountCheckStatus(
                account: account,
                globalAccountCheckStatus: status,
                hasVerifiedSync: hasVerifiedSync
            )
            rows.append(ComputeAccountRowModel(
                account: account,
                accountBadge: viewModel.accountBadge(for: account.id),
                liveBalanceCU: liveCU,
                activeSlotCount: viewModel.activeSlotCount(forAccount: account.id),
                activeRateCU: viewModel.totalActiveRateCUPerHour(forAccount: account.id),
                showLeadingDivider: idx > 0,
                checkStatus: rowStatus,
                isSwitchingDefault: viewModel.switchingDefaultAccountID == account.id,
                isDefaultSwitchConfirmed: viewModel.defaultAccountSwitchConfirmedID == account.id
            ))
        }
        return rows
    }

    private func keysAndPublicPane(isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                configCheckToolbarCluster(isDark: isDark) {
                    HimalayaHelpPopoverTrigger(accessibilityLabel: l10n.computeConfigKeysHelpButton, helpText: l10n.computeConfigKeysHelpButton, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(l10n.computeHFTokenGuide); Text(l10n.computeCFTokenGuide); Text(l10n.computeSSHKeyGuide)
                            Text(l10n.computeConfigQuickTunnelNote)
                            Text(l10n.computeConfigKeysHelp).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        }
                        .font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true).frame(width: 268, alignment: .leading).padding(12)
                    }
                }
            }
            ConcentricCard {
                secretTokenRow(kind: .huggingFace, checkItem: .hfToken, guide: l10n.computeHFTokenGuide, openHelp: l10n.computeHFTokenOpenPage, pageURL: "https://huggingface.co/settings/tokens", isDark: isDark)
                HimalayaRowDivider()
                optionalCloudflareTokenRow(isDark: isDark)
                HimalayaRowDivider()
                adaptiveRow(l10n.computeCheckItemName(.sshKey), helpText: l10n.computeSSHKeyGuide, isDark: isDark) {
                    ComputeCheckStatusIndicator(status: viewModel.preflightCheckMachine.status(for: .sshKey), l10n: l10n, isDark: isDark)
                    let supported = viewModel.toolchainReport?.sshKeyStatus.isSupportedByColab == true
                    HimalayaSecondaryButton(supported ? l10n.computeRegenerateKeyAction : l10n.computeFixGenerateKey) {
                        viewModel.ensureEd25519SSHKey(regenerate: supported)
                    }
                }
            }

            larkWebhookSection(isDark: isDark)
                .padding(.top, 6)
        }
    }

    private func larkWebhookSection(isDark: Bool) -> some View {
        let provider = viewModel.larkWebhookConfig.provider
        let providerOpts: [HimalayaSegmentedOption<ColabWebhookProvider>] = ColabWebhookProvider.allCases.map { p in
            HimalayaSegmentedOption(p, title: l10n.computeWebhookProviderLabel(p))
        }
        let routeOpts: [HimalayaSegmentedOption<ColabLarkWebhookProxyRoute>] = [
            HimalayaSegmentedOption(.systemDirect, title: l10n.computeLarkWebhookRouteDirect),
            HimalayaSegmentedOption(.followAppProxy, title: l10n.computeLarkWebhookRouteProxy)
        ]
        let isSending: Bool = (viewModel.larkWebhookDeliveryPhase == .sending)
        let isURLMismatch: Bool = viewModel.isWebhookURLProviderMismatch

        return VStack(alignment: .leading, spacing: 8) {
            sectionHelpHeader(l10n.computeLarkWebhookSectionTitle, helpBody: l10n.computeLarkWebhookHelpText, popoverWidth: 288, isDark: isDark)
            ConcentricCard {
                LabeledRow(l10n.computeLarkWebhookEnableLabel) {
                    Toggle(l10n.computeLarkWebhookEnableLabel, isOn: $viewModel.larkWebhookConfig.enabled)
                        .labelsHidden()
                        .toggleStyle(HimalayaSwitchToggleStyle())
                }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeWebhookProviderFieldLabel, isDark: isDark) {
                    HimalayaSegmentedControl(options: providerOpts, selection: $viewModel.larkWebhookConfig.provider)
                }
                HimalayaRowDivider()
                optionalLarkSecretRow(
                    kind: .larkWebhookURL,
                    label: l10n.computeLarkWebhookURLLabel,
                    helpText: l10n.computeWebhookURLGuide(for: provider),
                    unsetBadge: l10n.computeLarkWebhookNotConfiguredBadge,
                    mismatchWarning: isURLMismatch,
                    isDark: isDark
                )
                if provider.supportsSigningSecret {
                    HimalayaRowDivider()
                    optionalLarkSecretRow(
                        kind: .larkWebhookSecret,
                        label: l10n.computeLarkWebhookSecretLabel,
                        helpText: l10n.computeWebhookSecretGuide(for: provider),
                        unsetBadge: l10n.computeLarkWebhookOptionalBadge,
                        mismatchWarning: false,
                        isDark: isDark
                    )
                }
                if viewModel.larkWebhookConfig.enabled {
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeLarkWebhookNotifySniperLabel) {
                        Toggle(l10n.computeLarkWebhookNotifySniperLabel, isOn: $viewModel.larkWebhookConfig.notifyOnSniperAcquire)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeLarkWebhookNotifyManualLabel) {
                        Toggle(l10n.computeLarkWebhookNotifyManualLabel, isOn: $viewModel.larkWebhookConfig.notifyOnManualAcquire)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeLarkWebhookNotifyReadyLabel) {
                        Toggle(l10n.computeLarkWebhookNotifyReadyLabel, isOn: $viewModel.larkWebhookConfig.notifyOnRuntimeReady)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeWebhookNotifyReclaimLabel, helpText: l10n.computeWebhookNotifyReclaimHelp) {
                        Toggle(l10n.computeWebhookNotifyReclaimLabel, isOn: $viewModel.larkWebhookConfig.notifyOnReclaim)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeWebhookNotifyErrorLabel, helpText: l10n.computeWebhookNotifyErrorHelp) {
                        Toggle(l10n.computeWebhookNotifyErrorLabel, isOn: $viewModel.larkWebhookConfig.notifyOnError)
                            .labelsHidden()
                            .toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    adaptiveSegmentedRow(l10n.computeLarkWebhookRouteLabel, isDark: isDark) {
                        HimalayaSegmentedControl(options: routeOpts, selection: $viewModel.larkWebhookConfig.proxyRoute)
                    }
                }
                HimalayaRowDivider()
                adaptiveRow(l10n.computeLarkWebhookTestAction, isDark: isDark) {
                    larkDeliveryStatusBadge(isDark: isDark)
                    HimalayaSecondaryButton(
                        l10n.computeLarkWebhookTestAction,
                        systemImage: "paperplane",
                        isLoading: isSending,
                        isDisabled: !viewModel.hasLarkWebhookURL || isURLMismatch || isSending
                    ) {
                        viewModel.triggerLarkWebhookTest()
                    }
                }
            }
            if case .failed(_, let errMsg) = viewModel.larkWebhookDeliveryPhase {
                HimalayaErrorCardView(
                    title: l10n.computeLarkWebhookSectionTitle,
                    summary: errMsg,
                    details: nil,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )
            }
        }
    }

    @ViewBuilder
    private func larkDeliveryStatusBadge(isDark: Bool) -> some View {
        switch viewModel.larkWebhookDeliveryPhase {
        case .idle, .sending:
            EmptyView()
        case .succeeded:
            HimalayaBadge(l10n.computeLarkWebhookTestSuccessBadge, tone: .green).fixedSize()
        case .failed:
            HimalayaBadge(l10n.mcpStatusFailed, tone: .red).fixedSize()
        }
    }

    private func optionalLarkSecretRow(
        kind: ComputeSecretKind,
        label: String,
        helpText: String,
        unsetBadge: String,
        mismatchWarning: Bool,
        isDark: Bool
    ) -> some View {
        let meta = viewModel.secretMetadata[kind]
        return adaptiveRow(label, helpText: helpText, isDark: isDark) {
            if meta?.isPresent == true {
                if mismatchWarning {
                    HimalayaBadge(l10n.computeWebhookURLMismatchBadge, tone: .amber).fixedSize()
                } else {
                    HimalayaBadge(l10n.computeLarkWebhookConfiguredBadge, tone: .green).fixedSize()
                }
                if let preview = meta?.maskedPreview {
                    Text(preview).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            } else {
                HimalayaBadge(unsetBadge, tone: .neutral).fixedSize()
            }
            HimalayaSecondaryButton(meta?.isPresent == true ? l10n.computeReplaceTokenAction : l10n.computeSetTokenAction) {
                viewModel.resetSecretRemovePhase(); viewModel.presentSheet(.secretEditor(kind))
            }
            if meta?.isPresent == true {
                let confirming = viewModel.secretRemovePhase == .confirming(kind)
                HimalayaDestructiveButton(confirming ? l10n.computeConfirmRemoveAction : l10n.computeRemoveAction, prominence: confirming ? .solid : .subtle) {
                    viewModel.handleRemoveSecretTap(kind: kind)
                }
            }
        }
    }

    private func secretTokenRow(kind: ComputeSecretKind, checkItem: ComputeCheckItemID, guide: String, openHelp: String, pageURL: String, isDark: Bool) -> some View {
        let meta = viewModel.secretMetadata[kind]
        return adaptiveRow(l10n.computeCheckItemName(checkItem), helpText: guide, isDark: isDark) {
            ComputeCheckStatusIndicator(status: viewModel.preflightCheckMachine.status(for: checkItem), l10n: l10n, isDark: isDark)
            if let preview = meta?.maskedPreview {
                Text(preview).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            }
            HimalayaIconButton(systemImage: "arrow.up.right.square", helpText: openHelp) {
                if let url = URL(string: pageURL) { NSWorkspace.shared.open(url) }
            }
            HimalayaSecondaryButton(meta?.isPresent == true ? l10n.computeReplaceTokenAction : l10n.computeSetTokenAction) {
                viewModel.resetSecretRemovePhase(); viewModel.presentSheet(.secretEditor(kind))
            }
            if meta?.isPresent == true {
                let confirming = viewModel.secretRemovePhase == .confirming(kind)
                HimalayaDestructiveButton(confirming ? l10n.computeConfirmRemoveAction : l10n.computeRemoveAction, prominence: confirming ? .solid : .subtle) {
                    viewModel.handleRemoveSecretTap(kind: kind)
                }
            }
        }
    }

    private func optionalCloudflareTokenRow(isDark: Bool) -> some View {
        let kind: ComputeSecretKind = .cloudflareTunnel
        let meta = viewModel.secretMetadata[kind]
        return adaptiveRow(l10n.computeCFTokenLabel, helpText: l10n.computeCFTokenGuide, isDark: isDark) {
            if meta?.isPresent == true {
                HimalayaBadge(l10n.computeCFTokenNamedActiveBadge, tone: .green).fixedSize()
                if let preview = meta?.maskedPreview {
                    Text(preview).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                }
            } else {
                HimalayaBadge(l10n.computeCFTokenDefaultQuickBadge, tone: .neutral).fixedSize()
            }
            HimalayaIconButton(systemImage: "arrow.up.right.square", helpText: l10n.computeCFTokenOpenPage) {
                if let url = URL(string: "https://one.dash.cloudflare.com/") { NSWorkspace.shared.open(url) }
            }
            HimalayaSecondaryButton(meta?.isPresent == true ? l10n.computeReplaceTokenAction : l10n.computeSetTokenAction) {
                viewModel.resetSecretRemovePhase(); viewModel.presentSheet(.secretEditor(kind))
            }
            if meta?.isPresent == true {
                let confirming = viewModel.secretRemovePhase == .confirming(kind)
                HimalayaDestructiveButton(confirming ? l10n.computeConfirmRemoveAction : l10n.computeRemoveAction, prominence: confirming ? .solid : .subtle) {
                    viewModel.handleRemoveSecretTap(kind: kind)
                }
            }
        }
    }

    private func networkAndEnvPane(isDark: Bool) -> some View {
        let accent = theme.accent
        let installedLabel = l10n.computeAgentsInstalledLabel, notInstalledLabel = l10n.computeAgentsNotInstalledLabel
        let statuses = viewModel.codingAgentStatuses, enabled = viewModel.agentPreferences.enabledAgents
        var chipModels: [ComputeCodingAgentChipModel] = []
        for agent in CodingAgentKind.allCases {
            let installed = statuses[agent]?.isInstalled == true
            chipModels.append(ComputeCodingAgentChipModel(agent: agent, isInstalled: installed, isEnabled: enabled.contains(agent), helpText: "\(agent.displayName) · \(installed ? installedLabel : notInstalledLabel)"))
        }
        let onToggle: @MainActor @Sendable (CodingAgentKind) -> Void = { [viewModel] in viewModel.toggleCodingAgentEnabled($0) }

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) { Spacer(minLength: 0); configCheckToolbarCluster(isDark: isDark) }
                ConcentricCard {
                    adaptiveRow(l10n.computeCheckItemName(.proxy), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: viewModel.preflightCheckMachine.status(for: .proxy), l10n: l10n, isDark: isDark)
                        Text(viewModel.proxyHub.endpointDisplayString()).font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.middle)
                        HimalayaSecondaryButton(l10n.computeOpenProxySettings, action: onOpenProxySettings)
                    }
                    HimalayaRowDivider()
                    adaptiveRow(l10n.computeCheckItemName(.cliToolchain), isDark: isDark) {
                        ComputeCheckStatusIndicator(status: viewModel.preflightCheckMachine.status(for: .cliToolchain), l10n: l10n, isDark: isDark)
                        if let version = viewModel.toolchainReport?.colabVersion {
                            Text(version).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                        }
                        toolchainRowAction(isDark: isDark)
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeCheckItemName(.keyring)) {
                        ComputeCheckStatusIndicator(status: viewModel.preflightCheckMachine.status(for: .keyring), l10n: l10n, isDark: isDark)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHelpHeader(l10n.computeAgentsSectionTitle, helpBody: l10n.computeAgentsHelpText, popoverWidth: 240, isDark: isDark)
                ConcentricCard {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n.computeAgentsToolsLabel).font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                        SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) {
                            ForEach(chipModels) { @Sendable chip in
                                ComputeCodingAgentToggleChip(title: chip.agent.displayName, isInstalled: chip.isInstalled, isEnabled: chip.isEnabled, helpText: chip.helpText, isDark: isDark, accent: accent) {
                                    onToggle(chip.agent)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 4).padding(.vertical, 8)
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeAgentsAutoImportLabel) {
                        Toggle(l10n.computeAgentsAutoImportLabel, isOn: $viewModel.agentPreferences.autoImportOnReady).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    HimalayaRowDivider()
                    LabeledRow(l10n.computeAgentsAutoCleanupLabel) {
                        Toggle(l10n.computeAgentsAutoCleanupLabel, isOn: $viewModel.agentPreferences.autoCleanupOnStop).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle())
                    }
                }
            }

            advancedLlamaArgsSection(isDark: isDark)
        }
        .onAppear {
            if !viewModel.draftConfig.extraLlamaArgs.isEmpty || !viewModel.isExtraLlamaArgsValid {
                isAdvancedLlamaExpanded = true
            }
        }
        .onChange(of: viewModel.draftConfig.extraLlamaArgs) { _, newValue in
            if ColabLlamaArgsSanitizer.validate(newValue) != nil {
                isAdvancedLlamaExpanded = true
            }
        }
    }

    private func advancedLlamaArgsSection(isDark: Bool) -> some View {
        let validationError = ColabLlamaArgsSanitizer.validate(viewModel.draftConfig.extraLlamaArgs)
        let fieldShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
        let borderColor = (validationError != nil)
            ? HimalayaColor.statusRed(isDark)
            : HimalayaColor.borderControl(isDark)
        let isEditingLocked = !viewModel.canEditInferenceParameters

        return ConcentricCard {
            adaptiveSegmentedRow(
                l10n.computeContextLengthLabel,
                helpButtonLabel: l10n.computeContextLengthLabel,
                helpBody: l10n.computeContextLengthHelp,
                isDark: isDark
            ) {
                ComputeContextLengthSegmentedControl(
                    selection: $viewModel.draftContextLength,
                    l10n: l10n,
                    isDisabled: isEditingLocked
                )
            }
            HimalayaRowDivider()
            DisclosureGroup(isExpanded: $isAdvancedLlamaExpanded) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text(l10n.computeExtraLlamaArgsLabel)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        HimalayaHelpPopoverTrigger(
                            accessibilityLabel: l10n.computeExtraLlamaArgsLabel,
                            helpText: l10n.computeExtraLlamaArgsLabel,
                            arrowEdge: .trailing
                        ) {
                            Text(l10n.computeExtraLlamaArgsHelp)
                                .font(.system(size: 12))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 268, alignment: .leading)
                                .padding(12)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        TextField(
                            l10n.computeExtraLlamaArgsPlaceholder,
                            text: $viewModel.draftConfig.extraLlamaArgs
                        )
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .disabled(isEditingLocked)
                        .padding(.horizontal, 10)
                        .frame(minHeight: HimalayaControlHeight.standard)
                        .background(HimalayaColor.controlSurface(isDark), in: fieldShape)
                        .overlay(fieldShape.strokeBorder(borderColor, lineWidth: 1).allowsHitTesting(false))
                        .himalayaKeyboardFocusRing(shape: fieldShape)
                        .accessibilityLabel(l10n.computeExtraLlamaArgsLabel)

                        if !viewModel.draftConfig.extraLlamaArgs.isEmpty {
                            HimalayaSecondaryButton(l10n.computeRemoveAction, isDisabled: isEditingLocked) {
                                viewModel.draftConfig.extraLlamaArgs = ""
                            }
                        }
                    }

                    if let validationError {
                        HStack(alignment: .top, spacing: 6) {
                            HimalayaIcon("exclamationmark.circle.fill", size: 12)
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeExtraLlamaArgsValidationMessage(validationError))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.horizontal, 4)
                .padding(.bottom, 4)
            } label: {
                HStack(spacing: 8) {
                    Text(l10n.computeAdvancedLlamaSectionTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    if validationError != nil {
                        Circle()
                            .fill(HimalayaColor.statusRed(isDark))
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.vertical, 4)
            }
            .padding(.horizontal, 4)
        }
    }

    /// One explicit action per toolchain state; every path opens the single toolchain manager sheet.
    @ViewBuilder
    private func toolchainRowAction(isDark: Bool) -> some View {
        if let report = viewModel.toolchainReport {
            let compat = report.compatibility
            if viewModel.isToolchainMutationInProgress {
                HimalayaSecondaryButton(l10n.toolchainViewProgressAction) { viewModel.openToolchainManager() }
            } else if compat == .notInstalled {
                HimalayaSecondaryButton(l10n.toolchainInstallShortAction) { viewModel.openToolchainManager() }
            } else if case .updateAvailable = compat {
                HStack(spacing: 5) {
                    Circle().fill(theme.accent).frame(width: 6, height: 6).accessibilityHidden(true)
                    Text(l10n.toolchainUpdateBadge).font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                HimalayaSecondaryButton(l10n.toolchainUpdateShortAction) { viewModel.openToolchainManager() }
            } else if compat.isHealthy && report.isColabCLIReady {
                HimalayaSecondaryButton(l10n.toolchainManageShortAction) { viewModel.openToolchainManager() }
            } else {
                HimalayaSecondaryButton(l10n.toolchainRepairShortAction) { viewModel.openToolchainManager() }
            }
        }
    }

    private func costGuardsPane(isDark: Bool) -> some View {
        let maxRunOpts: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(60, title: "1h"),
            HimalayaSegmentedOption(120, title: "2h"),
            HimalayaSegmentedOption(240, title: "4h"),
            HimalayaSegmentedOption(480, title: "8h"),
            HimalayaSegmentedOption(ComputeGuardsConfig.unlimitedMaxRunMinutes, title: l10n.computeGuardUnlimitedShort)
        ]
        let floorOpts: [HimalayaSegmentedOption<Double>] = [
            HimalayaSegmentedOption(5.0, title: "5 CU"),
            HimalayaSegmentedOption(10.0, title: "10 CU"),
            HimalayaSegmentedOption(20.0, title: "20 CU"),
            HimalayaSegmentedOption(0.0, title: l10n.computeGuardFloorOffShort)
        ]
        let idleOpts: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(15, title: "15m"),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m"),
            HimalayaSegmentedOption(ComputeGuardsConfig.neverIdleShutdownMinutes, title: l10n.computeGuardNeverShort)
        ]
        let cfOpts: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(ComputeGuardsConfig.sessionLifetimeCloudflareMinutes, title: l10n.computeCloudflareDurationSessionLifetimeShort),
            HimalayaSegmentedOption(30, title: "30m"),
            HimalayaSegmentedOption(60, title: "60m"),
            HimalayaSegmentedOption(120, title: "120m")
        ]
        let syncOpts: [HimalayaSegmentedOption<Int>] = [
            HimalayaSegmentedOption(60, title: "1m"),
            HimalayaSegmentedOption(180, title: "3m"),
            HimalayaSegmentedOption(300, title: "5m")
        ]

        return VStack(alignment: .leading, spacing: 14) {
            ConcentricCard {
                adaptiveSegmentedRow(l10n.computeGuardMaxRunLabel, isDark: isDark) { HimalayaSegmentedControl(options: maxRunOpts, selection: $viewModel.guardsConfig.maxRunMinutes) }
                HimalayaRowDivider()
                adaptiveSegmentedRow(
                    l10n.computeGuardFloorLabel,
                    helpButtonLabel: l10n.computeGuardFloorHelpButtonLabel,
                    helpBody: l10n.computeGuardFloorHelpText,
                    isDark: isDark
                ) {
                    HimalayaSegmentedControl(options: floorOpts, selection: $viewModel.guardsConfig.balanceFloorCU)
                }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeGuardDefaultIdleLabel, isDark: isDark) { HimalayaSegmentedControl(options: idleOpts, selection: $viewModel.guardsConfig.defaultIdleMinutes) }
                HimalayaRowDivider()
                adaptiveSegmentedRow(l10n.computeGuardDefaultCFLabel, isDark: isDark) { HimalayaSegmentedControl(options: cfOpts, selection: $viewModel.guardsConfig.defaultCloudflareMinutes) }
            }

            VStack(alignment: .leading, spacing: 8) {
                sectionHelpHeader(l10n.computeArtifactSyncSectionTitle, helpBody: l10n.computeArtifactSyncHelpText, popoverWidth: 268, isDark: isDark)
                ConcentricCard {
                    LabeledRow(l10n.computeArtifactSyncEnableLabel) {
                        Toggle(l10n.computeArtifactSyncEnableLabel, isOn: $viewModel.artifactSyncConfig.enabled).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle())
                    }
                    if viewModel.artifactSyncConfig.enabled {
                        HimalayaRowDivider()
                        adaptiveSegmentedRow(l10n.computeArtifactSyncIntervalLabel, isDark: isDark) {
                            HimalayaSegmentedControl(options: syncOpts, selection: $viewModel.artifactSyncConfig.intervalSeconds)
                        }
                        HimalayaRowDivider()
                        adaptiveRow(l10n.computeArtifactSyncFolderLabel, isDark: isDark) {
                            Text(viewModel.resolvedArtifactSyncBaseDirectoryDisplayPath).font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.middle)
                            HimalayaSecondaryButton(l10n.computeArtifactSyncChooseFolder) { viewModel.chooseArtifactSyncBaseDirectory() }
                            if viewModel.artifactSyncConfig.localBaseDirectoryPath != nil {
                                HimalayaSecondaryButton(l10n.computeArtifactSyncResetFolder) { viewModel.resetArtifactSyncBaseDirectoryToDefault() }
                            }
                        }
                    }
                }
            }
        }
    }

    private func sectionHelpHeader(_ title: String, helpBody: String, popoverWidth: CGFloat, isDark: Bool) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            HimalayaHelpPopoverTrigger(accessibilityLabel: title, helpText: title, arrowEdge: .trailing) {
                Text(helpBody).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true).frame(width: popoverWidth, alignment: .leading).padding(12)
            }
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func adaptiveRow<Controls: View>(_ label: String, helpText: String? = nil, isDark: Bool, @ViewBuilder controls: () -> Controls) -> some View {
        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .help(helpText ?? "")
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) { controls() }
            }
            .padding(.horizontal, 4).padding(.vertical, 8).frame(minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
        } else {
            LabeledRow(label, helpText: helpText) { HStack(spacing: 8) { controls() } }
        }
    }

    @ViewBuilder
    private func adaptiveSegmentedRow<Control: View>(
        _ label: String,
        helpButtonLabel: String? = nil,
        helpBody: String? = nil,
        isDark: Bool,
        @ViewBuilder control: () -> Control
    ) -> some View {
        let resolvedHelpLabel = helpButtonLabel ?? label
        if isCompact {
            VStack(alignment: .leading, spacing: (helpBody?.isEmpty == false) ? 2 : 8) {
                HStack(spacing: 0) {
                    Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    if let helpBody, !helpBody.isEmpty {
                        HimalayaHelpPopoverTrigger(accessibilityLabel: resolvedHelpLabel, helpText: resolvedHelpLabel, arrowEdge: .bottom) {
                            Text(helpBody).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true).frame(width: 268, alignment: .leading).padding(12)
                        }
                    }
                }
                HimalayaScrollView(.horizontal, indicators: .hidden) { control() }
            }
            .padding(.horizontal, 4).padding(.vertical, 8).frame(minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
        } else if let helpBody, !helpBody.isEmpty {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    Text(label)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(label)
                    HimalayaHelpPopoverTrigger(accessibilityLabel: resolvedHelpLabel, helpText: resolvedHelpLabel, arrowEdge: .bottom) {
                        Text(helpBody).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true).frame(width: 268, alignment: .leading).padding(12)
                    }
                }
                Spacer(minLength: 4)
                control()
                    .fixedSize(horizontal: true, vertical: false)
                    .layoutPriority(1)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: HimalayaControlHeight.rowMin)
        } else {
            LabeledRow(label) { control() }
        }
    }

    private func paneTitle(for pane: ComputeConfigPane) -> String {
        switch pane {
        case .account: l10n.computeConfigPaneAccount
        case .keysAndPublic: l10n.computeConfigPaneKeys
        case .networkAndEnv: l10n.computeConfigPaneNetwork
        case .costGuards: l10n.computeConfigPaneGuards
        }
    }

    private func paneIcon(for pane: ComputeConfigPane) -> String {
        switch pane { case .account: "person.crop.circle"; case .keysAndPublic: "key"; case .networkAndEnv: "network"; case .costGuards: "shield" }
    }

    private func paneHasProblem(_ pane: ComputeConfigPane) -> Bool {
        for item in ComputeCheckItemID.allCases where item.pane == pane {
            if viewModel.preflightCheckMachine.status(for: item).isFailed { return true }
        }
        return false
    }
}

// MARK: - DisplayLink-Safe Config Center Subcomponents

private struct ComputeConfigPaneNavModel: Identifiable, Sendable {
    let pane: ComputeConfigPane; let title: String; let systemImage: String; let isSelected: Bool; let hasProblem: Bool
    var id: ComputeConfigPane { pane }
}

private struct ComputeAccountRowModel: Identifiable, Sendable {
    let account: ComputeAccountSummary
    let accountBadge: String?
    let liveBalanceCU: Double?
    let activeSlotCount: Int
    let activeRateCU: Double
    let showLeadingDivider: Bool
    let checkStatus: ComputeCheckStatus?
    let isSwitchingDefault: Bool
    let isDefaultSwitchConfirmed: Bool
    var id: String { account.id }
}

private struct ComputeCodingAgentChipModel: Identifiable, Sendable {
    let agent: CodingAgentKind; let isInstalled: Bool; let isEnabled: Bool; let helpText: String
    var id: CodingAgentKind { agent }
}

private struct ComputeCodingAgentToggleChip: View {
    let title: String; let isInstalled: Bool; let isEnabled: Bool; let helpText: String; let isDark: Bool; let accent: Color
    let onToggle: @MainActor @Sendable () -> Void
    @State private var isHovered = false

    nonisolated init(title: String, isInstalled: Bool, isEnabled: Bool, helpText: String, isDark: Bool, accent: Color, onToggle: @escaping @MainActor @Sendable () -> Void) {
        self.title = title; self.isInstalled = isInstalled; self.isEnabled = isEnabled; self.helpText = helpText; self.isDark = isDark; self.accent = accent; self.onToggle = onToggle
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let bg = isEnabled ? accent.opacity(isDark ? 0.20 : 0.12) : (isHovered ? HimalayaColor.hoverNeutral(isDark) : HimalayaColor.segmentedTrack(isDark).opacity(0.6))
        Button(action: onToggle) {
            HStack(spacing: 5) {
                Circle().fill(isInstalled ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textTertiary(isDark).opacity(0.45)).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: isEnabled ? .semibold : .regular))
                    .foregroundStyle(isEnabled ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
            }
            .padding(.horizontal, 9).frame(height: 28).background(bg, in: shape)
            .overlay(shape.strokeBorder(isEnabled ? accent.opacity(0.45) : HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(helpText).accessibilityLabel(helpText).onHover { isHovered = $0 }
    }
}

private struct ComputeCheckStatusIndicator: View {
    let status: ComputeCheckStatus; let l10n: L10n; let isDark: Bool

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .unchecked:
                Circle().strokeBorder(HimalayaColor.textTertiary(isDark), lineWidth: 1.4).frame(width: 10, height: 10).accessibilityHidden(true)
                Text(l10n.computeCheckUnchecked).font(.system(size: 12)).foregroundStyle(HimalayaColor.textTertiary(isDark))
            case .checking:
                LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark))
            case .passed:
                LeadingIndicatorSlot(idleContent: .none, isLoading: false, isConfirmed: true, checkmarkSize: 11, checkmarkColor: HimalayaColor.statusGreen(isDark))
                Text(l10n.computeCheckPassed).font(.system(size: 12, weight: .medium)).foregroundStyle(HimalayaColor.statusGreen(isDark))
            case .failed(let kind):
                let color = (kind == .timeout) ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark)
                HimalayaIcon("xmark.circle.fill", size: 12).foregroundStyle(color).accessibilityHidden(true)
                Text(l10n.computeCheckFailureLabel(kind)).font(.system(size: 12, weight: .medium)).foregroundStyle(color)
            }
        }
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct ComputeAccountRow: View {
    let account: ComputeAccountSummary
    let accountBadge: String?
    let liveBalanceCU: Double?
    let activeSlotCount: Int
    let activeRateCU: Double
    let showLeadingDivider: Bool
    let checkStatus: ComputeCheckStatus?
    let isSwitchingDefault: Bool
    let isDefaultSwitchConfirmed: Bool
    let isAnyDefaultSwitchInFlight: Bool
    let isCompact: Bool
    let l10n: L10n
    let isDark: Bool
    let accent: Color
    let onCreateSlot: @MainActor @Sendable () -> Void
    let onReauth: @MainActor @Sendable () -> Void
    let onSetDefault: @MainActor @Sendable () -> Void
    let onRemove: @MainActor @Sendable () -> Void

    nonisolated init(
        account: ComputeAccountSummary, accountBadge: String?, liveBalanceCU: Double?,
        activeSlotCount: Int, activeRateCU: Double, showLeadingDivider: Bool, checkStatus: ComputeCheckStatus?,
        isSwitchingDefault: Bool, isDefaultSwitchConfirmed: Bool, isAnyDefaultSwitchInFlight: Bool,
        isCompact: Bool, l10n: L10n, isDark: Bool, accent: Color,
        onCreateSlot: @escaping @MainActor @Sendable () -> Void,
        onReauth: @escaping @MainActor @Sendable () -> Void,
        onSetDefault: @escaping @MainActor @Sendable () -> Void,
        onRemove: @escaping @MainActor @Sendable () -> Void
    ) {
        self.account = account; self.accountBadge = accountBadge; self.liveBalanceCU = liveBalanceCU
        self.activeSlotCount = activeSlotCount; self.activeRateCU = activeRateCU
        self.showLeadingDivider = showLeadingDivider; self.checkStatus = checkStatus
        self.isSwitchingDefault = isSwitchingDefault; self.isDefaultSwitchConfirmed = isDefaultSwitchConfirmed
        self.isAnyDefaultSwitchInFlight = isAnyDefaultSwitchInFlight
        self.isCompact = isCompact; self.l10n = l10n; self.isDark = isDark; self.accent = accent
        self.onCreateSlot = onCreateSlot; self.onReauth = onReauth; self.onSetDefault = onSetDefault; self.onRemove = onRemove
    }

    var body: some View {
        VStack(spacing: 0) {
            if showLeadingDivider { HimalayaRowDivider() }
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 8) {
                    if let accountBadge {
                        Text(accountBadge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(accent)
                            .frame(width: 20, height: 20)
                            .background(accent.opacity(isDark ? 0.18 : 0.12), in: Circle())
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(account.email)
                                .font(.system(size: 13, weight: account.isActive ? .semibold : .regular))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if account.isActive {
                                HStack(spacing: 3) {
                                    if isDefaultSwitchConfirmed {
                                        HimalayaIcon("checkmark", size: 9)
                                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                                            .accessibilityHidden(true)
                                    }
                                    Text(l10n.computeAccountDefaultBadge)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isDefaultSwitchConfirmed ? HimalayaColor.statusGreen(isDark) : accent)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (isDefaultSwitchConfirmed ? HimalayaColor.statusGreen(isDark) : accent).opacity(isDark ? 0.16 : 0.11),
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .fixedSize()
                            }
                        }
                        if activeSlotCount > 0 {
                            Text(l10n.computeAccountActiveSlotsRate(count: activeSlotCount, rateCU: activeRateCU))
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.statusGreen(isDark))
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 10) {
                        if let balance = liveBalanceCU {
                            Text("\(String(format: "%.1f", balance)) CU")
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        if let checkStatus {
                            ComputeCheckStatusIndicator(status: checkStatus, l10n: l10n, isDark: isDark)
                        }
                    }
                }
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 6) { accountActions }
                    .padding(.leading, accountBadge != nil ? 28 : 0)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: HimalayaControlHeight.rowMin, alignment: .leading)
        }
    }

    @ViewBuilder
    private var accountActions: some View {
        HimalayaSecondaryButton(l10n.computeAccountNewSlotAction, systemImage: "plus", isDisabled: account.isExpired, action: onCreateSlot)
        if !account.isActive {
            HimalayaSecondaryButton(
                l10n.computeSetDefaultAccountAction,
                isLoading: isSwitchingDefault,
                isDisabled: isAnyDefaultSwitchInFlight || account.isExpired,
                action: onSetDefault
            )
        }
        HimalayaSecondaryButton(l10n.computeReauthAccountAction, action: onReauth)
        HimalayaDestructiveButton(l10n.computeRemoveAction, prominence: .subtle, action: onRemove)
    }
}
