import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

// MARK: - Sheet Router (100% Backed by HimalayaSheetChrome)

struct ComputeSheetRouterView: View {
    let sheet: ComputeSheetPresentation
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    var body: some View {
        switch sheet {
        case .oauth(let reauthorizingAccountID):
            ComputeOAuthAuthorizationSheet(
                reauthorizingAccountID: reauthorizingAccountID,
                viewModel: viewModel,
                l10n: l10n
            )
        case .secretEditor(let kind):
            ComputeSecretEditorSheet(
                kind: kind,
                viewModel: viewModel,
                l10n: l10n
            )
        case .stopConfirmation:
            ComputeStopConfirmationSheet(
                viewModel: viewModel,
                l10n: l10n
            )
        case .unknownVRAMConfirmation:
            ComputeUnknownVRAMConfirmationSheet(
                viewModel: viewModel,
                l10n: l10n
            )
        case .switchAccount(let account):
            ComputeSwitchAccountSheet(
                account: account,
                viewModel: viewModel,
                l10n: l10n
            )
        case .removeAccount(let account):
            ComputeRemoveAccountSheet(
                account: account,
                viewModel: viewModel,
                l10n: l10n
            )
        }
    }
}

// MARK: - 1. Real OAuth Copy-Paste Authorization Code Sheet (#28 Red Line 4)

struct ComputeOAuthAuthorizationSheet: View {
    let reauthorizingAccountID: String?
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var authorizationCodeInput: String = ""

    var body: some View {
        let isDark = colorScheme == .dark
        let trimmedCode = authorizationCodeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSubmitting: Bool = if case .submittingCode = viewModel.oauthPhase { true } else { false }
        let isRequesting: Bool = if case .requestingURL = viewModel.oauthPhase { true } else { false }
        let authURL: URL? = switch viewModel.oauthPhase {
        case .awaitingCode(let url, _), .submittingCode(let url): url
        default: nil
        }

        HimalayaSheetChrome(
            title: l10n.computeOAuthSheetTitle,
            systemImage: "person.badge.key",
            iconTone: .accent,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.cancelOAuthFlow() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(
                    l10n.computeOAuthSubmit,
                    systemImage: "checkmark",
                    isLoading: isSubmitting,
                    isDisabled: trimmedCode.isEmpty || isRequesting || isSubmitting
                ) {
                    viewModel.submitOAuthAuthorizationCode(
                        authorizationCodeInput,
                        reauthorizingAccountID: reauthorizingAccountID
                    )
                }
                .keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 14) {
                Text(l10n.computeOAuthStep1)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    HimalayaSecondaryButton(
                        l10n.computeDriveOpenAuthPage,
                        systemImage: "arrow.up.right.square",
                        isLoading: isRequesting,
                        isDisabled: authURL == nil
                    ) {
                        if let authURL {
                            NSWorkspace.shared.open(authURL)
                        }
                    }

                    if let authURL {
                        HimalayaIconButton(
                            systemImage: "doc.on.doc",
                            helpText: l10n.copyAction
                        ) {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(authURL.absoluteString, forType: .string)
                            HimalayaToastCenter.shared.show(l10n.copiedToast, tone: .success)
                        }
                    }
                }

                HimalayaRowDivider()

                Text(l10n.computeOAuthStep2)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeOAuthCodeLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))

                    TextField(l10n.computeOAuthCodePlaceholder, text: $authorizationCodeInput)
                        .font(.system(size: 12.5, design: .monospaced))
                        .himalayaInputChrome()
                        .accessibilityLabel(l10n.computeOAuthCodeLabel)
                }

                if case .failed(let message) = viewModel.oauthPhase {
                    HimalayaErrorCardView(
                        summary: message,
                        copyHelpText: l10n.copyError
                    )
                }
            }
        }
    }
}

// MARK: - 2. Secret Token Editor Sheet (HF_TOKEN / CF_TUNNEL_TOKEN)

struct ComputeSecretEditorSheet: View {
    let kind: ComputeSecretKind
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @State private var tokenValue: String = ""

    var body: some View {
        let isDark = colorScheme == .dark
        let title = kind == .huggingFace
            ? l10n.computeCheckItemName(.hfToken)
            : l10n.computeCheckItemName(.cfToken)
        let guideText = kind == .huggingFace
            ? l10n.computeHFTokenGuide
            : l10n.computeCFTokenGuide
        let openPageTitle = kind == .huggingFace
            ? l10n.computeHFTokenOpenPage
            : l10n.computeCFTokenOpenPage
        let openPageURL = kind == .huggingFace
            ? URL(string: "https://huggingface.co/settings/tokens")
            : URL(string: "https://one.dash.cloudflare.com/")
        let trimmed = tokenValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)

        HimalayaSheetChrome(
            title: title,
            systemImage: "key.fill",
            iconTone: .accent,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(
                    l10n.save,
                    systemImage: "checkmark",
                    isLoading: isSubmitting,
                    isDisabled: trimmed.isEmpty || isSubmitting
                ) {
                    viewModel.saveSecret(kind: kind, value: trimmed)
                }
                .keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(guideText)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                if let openPageURL {
                    HimalayaSecondaryButton(openPageTitle, systemImage: "arrow.up.right.square") {
                        NSWorkspace.shared.open(openPageURL)
                    }
                }

                SecureField(l10n.computeTokenSheetPlaceholder, text: $tokenValue)
                    .font(.system(size: 12.5, design: .monospaced))
                    .himalayaInputChrome()
                    .accessibilityLabel(title)
                    .disabled(isSubmitting)
                    .onSubmit {
                        if !trimmed.isEmpty && !isSubmitting {
                            viewModel.saveSecret(kind: kind, value: trimmed)
                        }
                    }

                if case .failed(let summary, let details) = viewModel.configSheetActionPhase {
                    HimalayaErrorCardView(
                        summary: summary,
                        details: details,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyError
                    )
                }

                Text(l10n.computeConfigKeysHelp)
                    .font(.system(size: 11.5))
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 3. Stop Machine Confirmation Sheet (Destructive Isolated in Leading Footer, Zero .defaultAction)

struct ComputeStopConfirmationSheet: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let willSave = viewModel.draftConfig.effectiveSaveBeforeShutdown && viewModel.driveConsentMachine.state == .mounted
        let destructiveTitle = willSave ? l10n.computeStopAndSave : l10n.computeStopDirectButton

        HimalayaSheetChrome(
            title: l10n.computeStopSheetTitle,
            systemImage: "stop.circle.fill",
            iconTone: .red,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.activeSheet = nil },
            leadingFooter: { stopDestructiveFooterButton(title: destructiveTitle) },
            primaryFooter: { keepRunningPrimaryFooterButton }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(willSave ? l10n.computeStopSheetBodySave : l10n.computeStopSheetBodyDirect)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)

                let costStr = String(format: "%.2f CU", viewModel.liveBilledCostCU)
                let durStr = ComputeViewModel.formatDuration(viewModel.liveElapsedSeconds)
                Text("\(l10n.computeMeterElapsed): \(durStr) · \(l10n.computeMeterCost): \(costStr)")
                    .font(.system(size: 12.5))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        }
    }

    private var keepRunningPrimaryFooterButton: some View {
        HimalayaPrimaryButton(l10n.computeStopSheetKeepRunning) {
            viewModel.activeSheet = nil
        }
        .keyboardShortcut(.defaultAction)
    }

    private func stopDestructiveFooterButton(title: String) -> some View {
        HimalayaDestructiveButton(title, systemImage: "stop.fill", prominence: .solid) {
            viewModel.confirmWindDownStop(reason: .manualStop)
        }
    }
}

// MARK: - 4. Unknown VRAM Metadata Confirmation Sheet

struct ComputeUnknownVRAMConfirmationSheet: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark

        HimalayaSheetChrome(
            title: l10n.computeUnknownVRAMSheetTitle,
            systemImage: "exclamationmark.triangle.fill",
            iconTone: .amber,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.activeSheet = nil },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(l10n.computeUnknownVRAMContinue, systemImage: "play.fill") {
                    viewModel.activeSheet = nil
                    viewModel.requestStartRun(confirmUnknownVRAM: true)
                }
                .keyboardShortcut(.defaultAction)
            }
        ) {
            Text(l10n.computeUnknownVRAMSheetBody)
                .font(.system(size: 13))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - 5. Account Switch & Remove Confirmation Sheets

struct ComputeSwitchAccountSheet: View {
    let account: ComputeAccountSummary
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)

        HimalayaSheetChrome(
            title: l10n.computeSwitchAccountAction,
            systemImage: "person.2.fill",
            iconTone: .accent,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { EmptyView() },
            primaryFooter: {
                HimalayaPrimaryButton(
                    l10n.computeSwitchAccountAction,
                    isLoading: isSubmitting,
                    isDisabled: isSubmitting || viewModel.pipelineMachine.isBusy
                ) {
                    viewModel.confirmSwitchAccount(account)
                }
                .keyboardShortcut(.defaultAction)
            }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(account.email)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                if case .failed(let summary, let details) = viewModel.configSheetActionPhase {
                    HimalayaErrorCardView(
                        summary: summary,
                        details: details,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyError
                    )
                }
            }
        }
    }
}

struct ComputeRemoveAccountSheet: View {
    let account: ComputeAccountSummary
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let isSubmitting = (viewModel.configSheetActionPhase == .submitting)

        HimalayaSheetChrome(
            title: l10n.computeRemoveAction,
            systemImage: "person.crop.circle.badge.minus",
            iconTone: .red,
            size: .standard,
            cancelTitle: l10n.cancel,
            closeHelpText: l10n.close,
            onClose: { viewModel.dismissActiveSheet() },
            leadingFooter: { removeAccountDestructiveFooterButton(isSubmitting: isSubmitting) },
            primaryFooter: { cancelRemovePrimaryFooterButton }
        ) {
            VStack(alignment: .leading, spacing: 12) {
                Text(account.email)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                if case .failed(let summary, let details) = viewModel.configSheetActionPhase {
                    HimalayaErrorCardView(
                        summary: summary,
                        details: details,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyError
                    )
                }
            }
        }
    }

    private var cancelRemovePrimaryFooterButton: some View {
        HimalayaPrimaryButton(l10n.cancel) {
            viewModel.dismissActiveSheet()
        }
        .keyboardShortcut(.defaultAction)
    }

    private func removeAccountDestructiveFooterButton(isSubmitting: Bool) -> some View {
        HimalayaDestructiveButton(
            l10n.computeConfirmRemoveAction,
            prominence: .solid,
            isLoading: isSubmitting,
            isDisabled: isSubmitting || viewModel.pipelineMachine.isBusy
        ) {
            viewModel.confirmRemoveAccount(account)
        }
    }
}
