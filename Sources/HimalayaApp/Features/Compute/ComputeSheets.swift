import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Sheet Router (100% Backed by HimalayaSheetChrome)

struct ComputeSheetRouterView: View {
    let sheet: ComputeSheetPresentation; @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    var onOpenProxySettings: () -> Void = {}

    var body: some View {
        switch sheet {
        case .oauth(let acctID): ComputeOAuthAuthorizationSheet(reauthorizingAccountID: acctID, viewModel: viewModel, l10n: l10n)
        case .secretEditor(let kind): ComputeSecretEditorSheet(kind: kind, viewModel: viewModel, l10n: l10n)
        case .stopConfirmation: ComputeStopConfirmationSheet(viewModel: viewModel, l10n: l10n)
        case .unknownVRAMConfirmation: ComputeUnknownVRAMConfirmationSheet(viewModel: viewModel, l10n: l10n)
        case .switchAccount(let acct): ComputeSwitchAccountSheet(account: acct, viewModel: viewModel, l10n: l10n)
        case .removeAccount(let acct): ComputeRemoveAccountSheet(account: acct, viewModel: viewModel, l10n: l10n)
        case .toolchainManager: ComputeToolchainSheet(viewModel: viewModel, l10n: l10n, onOpenProxySettings: onOpenProxySettings)
        case .modelBrowser(let isHotSwap): ComputeModelBrowserSheet(isHotSwap: isHotSwap, viewModel: viewModel, l10n: l10n)
        }
    }
}

private struct ComputeSheetActionErrorBlock: View {
    let phase: ComputeConfigSheetActionPhase; let l10n: L10n

    var body: some View {
        if case .failed(let summary, let details) = phase {
            HimalayaErrorCardView(summary: summary, details: details, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
        }
    }
}

// MARK: - 1. Real OAuth Copy-Paste Authorization Code Sheet

struct ComputeOAuthAuthorizationSheet: View {
    let reauthorizingAccountID: String?; @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @State private var authorizationCodeInput = ""

    var body: some View {
        let isDark = colorScheme == .dark
        let trimmedCode = authorizationCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSubmitting: Bool = if case .submittingCode = viewModel.oauthPhase { true } else { false }
        let isRequesting: Bool = if case .requestingURL = viewModel.oauthPhase { true } else { false }
        let authURL: URL? = switch viewModel.oauthPhase { case .awaitingCode(let u, _), .submittingCode(let u): u; default: nil }

        HimalayaSheetChrome(
            title: l10n.computeOAuthSheetTitle, systemImage: "person.badge.key", iconTone: .accent, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.cancelOAuthFlow() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(l10n.computeOAuthSubmit, systemImage: "checkmark", isLoading: isSubmitting, isDisabled: trimmedCode.isEmpty || isRequesting || isSubmitting) {
                    viewModel.submitOAuthAuthorizationCode(authorizationCodeInput, reauthorizingAccountID: reauthorizingAccountID)
                }.keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                Text(l10n.computeOAuthStep1).font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    HimalayaSecondaryButton(l10n.computeDriveOpenAuthPage, systemImage: "arrow.up.right.square", isLoading: isRequesting, isDisabled: authURL == nil) {
                        if let authURL { NSWorkspace.shared.open(authURL) }
                    }
                    if let authURL {
                        HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.copyAction) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(authURL.absoluteString, forType: .string)
                            HimalayaToastCenter.shared.show(l10n.copiedToast, tone: .success)
                        }
                    }
                }
                HimalayaRowDivider()
                Text(l10n.computeOAuthStep2).font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeOAuthCodeLabel).font(.system(size: 12, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    TextField(l10n.computeOAuthCodePlaceholder, text: $authorizationCodeInput)
                        .font(.system(size: 12.5, design: .monospaced)).himalayaInputChrome().accessibilityLabel(l10n.computeOAuthCodeLabel)
                }
                if case .failed(let message) = viewModel.oauthPhase { HimalayaErrorCardView(summary: message, copyHelpText: l10n.copyError) }
            }
        }
    }
}

// MARK: - 2. Secret Token Editor Sheet

struct ComputeSecretEditorSheet: View {
    let kind: ComputeSecretKind; @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme
    @State private var tokenValue = ""

    var body: some View {
        let isDark = colorScheme == .dark
        let webhookProvider = viewModel.larkWebhookConfig.provider
        let (title, openURL, guide, openLabel, placeholder): (String, URL?, String, String, String) = switch kind {
        case .huggingFace:
            (l10n.computeCheckItemName(.hfToken), URL(string: "https://huggingface.co/settings/tokens"), l10n.computeHFTokenGuide, l10n.computeHFTokenOpenPage, l10n.computeTokenSheetPlaceholder)
        case .cloudflareTunnel:
            (l10n.computeCFTokenLabel, URL(string: "https://one.dash.cloudflare.com/"), l10n.computeCFTokenGuide, l10n.computeCFTokenOpenPage, l10n.computeCFTokenPlaceholder)
        case .larkWebhookURL:
            (
                "\(l10n.computeWebhookProviderLabel(webhookProvider)) \(l10n.computeLarkWebhookURLLabel)",
                l10n.computeWebhookDocsURL(for: webhookProvider),
                l10n.computeWebhookURLGuide(for: webhookProvider),
                l10n.computeWebhookOpenDocs(for: webhookProvider),
                l10n.computeWebhookURLPlaceholder(for: webhookProvider)
            )
        case .larkWebhookSecret:
            (
                "\(l10n.computeWebhookProviderLabel(webhookProvider)) \(l10n.computeLarkWebhookSecretLabel)",
                l10n.computeWebhookDocsURL(for: webhookProvider),
                l10n.computeWebhookSecretGuide(for: webhookProvider),
                l10n.computeWebhookOpenDocs(for: webhookProvider),
                l10n.computeLarkWebhookSecretPlaceholder
            )
        }
        let trimmed = tokenValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)

        HimalayaSheetChrome(
            title: title, systemImage: "key.fill", iconTone: .accent, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(l10n.save, systemImage: "checkmark", isLoading: isSubmitting, isDisabled: trimmed.isEmpty || isSubmitting) {
                    viewModel.saveSecret(kind: kind, value: trimmed)
                }.keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(guide).font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                if let openURL {
                    HimalayaSecondaryButton(openLabel, systemImage: "arrow.up.right.square") {
                        NSWorkspace.shared.open(openURL)
                    }
                }
                SecureField(placeholder, text: $tokenValue)
                    .font(.system(size: 12.5, design: .monospaced)).himalayaInputChrome()
                    .accessibilityLabel(title).disabled(isSubmitting)
                    .onSubmit { if !trimmed.isEmpty && !isSubmitting { viewModel.saveSecret(kind: kind, value: trimmed) } }
                ComputeSheetActionErrorBlock(phase: viewModel.configSheetActionPhase, l10n: l10n)
                Text(l10n.computeConfigKeysHelp).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 3. Stop Machine Confirmation Sheet (P4: 1Hz Leaf Text Isolation)

struct ComputeStopConfirmationSheet: View {
    @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let targetSlot = viewModel.stopConfirmationTargetSlot
        let willSave = targetSlot.effectiveExecutionConfig.effectiveSaveBeforeShutdown && targetSlot.driveConsentMachine.state == .mounted
        let destructiveTitle = willSave ? l10n.computeStopAndSave : l10n.computeStopDirectButton
        let gpuLabel = (targetSlot.activeAllocationAccelerator ?? targetSlot.effectiveExecutionConfig.accelerator).cliFlagValue
        let otherActiveCount = viewModel.otherActiveBillingSlotCountExcludingStopTarget

        HimalayaSheetChrome(
            title: l10n.computeStopSheetTitle, systemImage: "stop.circle.fill", iconTone: .red, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.activeSheet = nil },
            leadingFooter: { stopDestructiveButton(title: destructiveTitle, targetSlot: targetSlot) },
            primaryFooter: { keepRunningPrimaryButton }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                if viewModel.slots.count > 1 {
                    Text(l10n.computeStopSheetSlotTarget(alias: targetSlot.displayAlias, gpu: gpuLabel, port: targetSlot.localPort))
                        .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                }
                Text(willSave ? l10n.computeStopSheetBodySave : l10n.computeStopSheetBodyDirect)
                    .font(.system(size: 13)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                if otherActiveCount > 0 {
                    Text(l10n.computeStopSheetOtherSlotsUnaffected(count: otherActiveCount))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                ComputeStopMeterLeafText(telemetry: targetSlot.telemetry, l10n: l10n, isDark: isDark)
            }
        }
    }

    private var keepRunningPrimaryButton: some View {
        HimalayaPrimaryButton(l10n.computeStopSheetKeepRunning) { viewModel.activeSheet = nil }.keyboardShortcut(.defaultAction)
    }

    private func stopDestructiveButton(title: String, targetSlot: ComputeSlotModel) -> some View {
        HimalayaDestructiveButton(title, systemImage: "stop.fill", prominence: .solid) {
            let token = UserReleaseToken(source: .stopConfirmationSheet, endpoint: targetSlot.pipelineMachine.activeEndpoint)
            viewModel.stopSlot(targetSlot.id, token: token, reason: .manualStop)
        }
    }
}

private struct ComputeStopMeterLeafText: View {
    let telemetry: ComputeLiveTelemetryModel; let l10n: L10n; let isDark: Bool
    var body: some View {
        Text("\(l10n.computeMeterElapsed): \(ComputeViewModel.formatDuration(telemetry.liveElapsedSeconds)) · \(l10n.computeMeterCost): \(String(format: "%.2f CU", telemetry.liveBilledCostCU))")
            .font(.system(size: 12.5)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
    }
}

// MARK: - 4. Unknown VRAM & Account Confirmation Sheets

struct ComputeUnknownVRAMConfirmationSheet: View {
    @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HimalayaSheetChrome(
            title: l10n.computeUnknownVRAMSheetTitle, systemImage: "exclamationmark.triangle.fill", iconTone: .amber, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.activeSheet = nil },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(l10n.computeUnknownVRAMContinue, systemImage: "play.fill") {
                    viewModel.confirmUnknownVRAMAndProceed()
                }.keyboardShortcut(.defaultAction)
            }
        ) {
            Text(l10n.computeUnknownVRAMSheetBody).font(.system(size: 13))
                .foregroundStyle(HimalayaColor.textPrimary(colorScheme == .dark)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ComputeSwitchAccountSheet: View {
    let account: ComputeAccountSummary; @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)
        let affectedSnipers = viewModel.unboundArmedSniperSlotsAffectingDefaultSwitch()
        let sniperLabels = affectedSnipers.map { "\($0.displayAlias) (:\($0.localPort))" }.joined(separator: l10n.computeListSeparator)

        HimalayaSheetChrome(
            title: l10n.computeSwitchAccountAction, systemImage: "person.2.fill", iconTone: .accent, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(l10n.computeSwitchAccountAction, isLoading: isSubmitting, isDisabled: isSubmitting) {
                    viewModel.confirmSwitchAccount(account)
                }.keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(account.email).font(.system(size: 13.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                Text(l10n.computeSwitchAccountMultiSlotNote)
                    .font(.system(size: 12.5))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                if !affectedSnipers.isEmpty {
                    ComputeTintedCallout(tint: HimalayaColor.statusAmber(isDark), isDark: isDark, verticalPadding: 10, borderOpacity: 0.34) {
                        HStack(alignment: .top, spacing: 8) {
                            HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                                .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeSwitchAccountArmedSnipersWarning(slots: sniperLabels))
                                .font(.system(size: 12.5))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                ComputeSheetActionErrorBlock(phase: viewModel.configSheetActionPhase, l10n: l10n)
            }
        }
    }
}

struct ComputeRemoveAccountSheet: View {
    let account: ComputeAccountSummary; @Bindable var viewModel: ComputeViewModel; let l10n: L10n
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)
        let blockingSlots = viewModel.activeBlockingSlotTabs(forAccount: account.id)
        let armedSnipers = viewModel.armedSniperSlotTabs(forAccount: account.id)
        let hasBlockingSlots = !blockingSlots.isEmpty || viewModel.hasActiveLeaseOrBillingSlot(forAccount: account.id)
        let blockingSlotLabels = blockingSlots.map { "\($0.displayAlias) (:\($0.localPort))" }.joined(separator: l10n.computeListSeparator)
        let sniperSlotLabels = armedSnipers.map { "\($0.displayAlias) (:\($0.localPort))" }.joined(separator: l10n.computeListSeparator)

        HimalayaSheetChrome(
            title: l10n.computeRemoveAction, systemImage: "person.crop.circle.badge.minus", iconTone: .red, size: .standard,
            cancelTitle: l10n.cancel, closeHelpText: l10n.close, onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { removeAccountDestructiveButton(isSubmitting: isSubmitting, hasBlockingSlots: hasBlockingSlots) },
            primaryFooter: { cancelRemovePrimaryButton }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(account.email).font(.system(size: 13.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                if !blockingSlots.isEmpty {
                    ComputeTintedCallout(tint: HimalayaColor.statusRed(isDark), isDark: isDark, verticalPadding: 10, borderOpacity: 0.34) {
                        HStack(alignment: .top, spacing: 8) {
                            HimalayaIcon("exclamationmark.circle.fill", size: 14)
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeRemoveAccountActiveSlotsBlocked(slots: blockingSlotLabels))
                                .font(.system(size: 12.5))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if hasBlockingSlots {
                    ComputeTintedCallout(tint: HimalayaColor.statusRed(isDark), isDark: isDark, verticalPadding: 10, borderOpacity: 0.34) {
                        HStack(alignment: .top, spacing: 8) {
                            HimalayaIcon("exclamationmark.circle.fill", size: 14)
                                .foregroundStyle(HimalayaColor.statusRed(isDark))
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeAccountRemoveBusyError)
                                .font(.system(size: 12.5))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else if !armedSnipers.isEmpty {
                    ComputeTintedCallout(tint: HimalayaColor.statusAmber(isDark), isDark: isDark, verticalPadding: 10, borderOpacity: 0.34) {
                        HStack(alignment: .top, spacing: 8) {
                            HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                                .foregroundStyle(HimalayaColor.statusAmber(isDark))
                                .padding(.top, 1)
                                .accessibilityHidden(true)
                            Text(l10n.computeRemoveAccountArmedSnipersWarning(slots: sniperSlotLabels))
                                .font(.system(size: 12.5))
                                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                ComputeSheetActionErrorBlock(phase: viewModel.configSheetActionPhase, l10n: l10n)
            }
        }
    }

    private var cancelRemovePrimaryButton: some View {
        HimalayaPrimaryButton(l10n.cancel) { viewModel.dismissActiveSheet() }.keyboardShortcut(.defaultAction)
    }

    private func removeAccountDestructiveButton(isSubmitting: Bool, hasBlockingSlots: Bool) -> some View {
        HimalayaDestructiveButton(l10n.computeConfirmRemoveAction, prominence: .solid, isLoading: isSubmitting, isDisabled: isSubmitting || hasBlockingSlots) {
            viewModel.confirmRemoveAccount(account)
        }
    }
}
