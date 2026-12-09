import AppKit
import HimalayaCore
import HimalayaDesign
import SwiftUI

/// The single morphing V9 Stage Card ("机位卡").
/// Unifies Standby, Starting, Running, WindingDown/Receipt (2s hitstop), and SessionLost/Failed in place.
struct ComputeStageCardView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let onOpenProxySettings: () -> Void
    let onOpenLogs: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isHealthPopoverShown = false
    @State private var isHealthHovered = false
    @State private var isHealthClickOpened = false
    @State private var isAgentsPopoverShown = false
    @State private var isAgentsHovered = false
    @State private var isAgentsClickOpened = false
    @State private var isSniperPopoverPresented = false
    @State private var isStoppedSniperPopoverPresented = false

    private var isHealthPopoverActive: Bool {
        viewModel.stageUXMachine.popoverPhase.activeToken == .connectionHealth
    }

    private var isAgentsPopoverActive: Bool {
        viewModel.stageUXMachine.popoverPhase.activeToken == .codingAgents
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let stageShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let cardPadding: CGFloat = isCompact ? 16 : 28

        VStack(alignment: .leading, spacing: 0) {
            stageHeader(isDark: isDark)

            stageBody(isDark: isDark)
                .padding(.top, 20)
                .padding(.bottom, 22)

            Spacer(minLength: 8)

            if showsStageFooter {
                HimalayaRowDivider()

                stageFooter(isDark: isDark)
                    .frame(minHeight: HimalayaControlHeight.standard)
                    .padding(.top, 16)
            }
        }
        .padding(cardPadding)
        .frame(maxWidth: .infinity, minHeight: isCompact ? 360 : 400, alignment: .topLeading)
        .background(HimalayaColor.cardSurface(isDark), in: stageShape)
        .overlay(
            stageShape.strokeBorder(
                HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast),
                lineWidth: 1
            )
        )
        .overlay(alignment: .top) {
            Rectangle()
                .fill(HimalayaColor.topSpecular(isDark))
                .frame(height: 1)
                .padding(.horizontal, 24)
                .allowsHitTesting(false)
        }
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.pipelineMachine.state)
    }

    // MARK: - Stage Header (Recipe Segmented Control + Billing Truth Slot Only When Actively Billing)

    @ViewBuilder
    private func stageHeader(isDark: Bool) -> some View {
        let recipeOptions: [HimalayaSegmentedOption<ComputeRecipe>] = [
            HimalayaSegmentedOption(.llm, title: l10n.computeRecipeLLM),
            HimalayaSegmentedOption(.comfyui, title: l10n.computeRecipeComfyUI),
            HimalayaSegmentedOption(.notebook, title: l10n.computeRecipeNotebook)
        ]
        let isRecipeLocked = viewModel.pipelineMachine.isBusy || viewModel.sniperMachine.state.isActive
        let billingTruth = resolvedBillingTruth(isDark: isDark)

        if isCompact {
            VStack(alignment: .leading, spacing: 10) {
                HimalayaSegmentedControl(
                    options: recipeOptions,
                    selection: $viewModel.selectedRecipe
                )
                .disabled(isRecipeLocked)

                if let billingTruth {
                    billingTruthSlot(dotColor: billingTruth.0, text: billingTruth.1, isDark: isDark)
                }
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                HimalayaSegmentedControl(
                    options: recipeOptions,
                    selection: $viewModel.selectedRecipe
                )
                .disabled(isRecipeLocked)

                Spacer(minLength: 12)

                if let billingTruth {
                    billingTruthSlot(dotColor: billingTruth.0, text: billingTruth.1, isDark: isDark)
                }
            }
            .frame(minHeight: 34)
        }
    }

    private func billingTruthSlot(dotColor: Color, text: String, isDark: Bool) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    /// Surfaces the billing truth capsule strictly during active billing states; suppresses "Not billing" noise in standby, auto-retry, failed, or pre-billing states.
    private func resolvedBillingTruth(isDark: Bool) -> (Color, String)? {
        let rateStr = String(format: "%.1f", viewModel.currentRateCUPerHour)
        switch viewModel.pipelineMachine.state {
        case .ready:
            return (HimalayaColor.statusGreen(isDark), "\(l10n.computeTruthBillingLivePrefix) · \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .channelUnavailable:
            return (HimalayaColor.statusAmber(isDark), "\(l10n.computeTruthChannelUnavailable) · \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .recoveringTunnel:
            return (HimalayaColor.statusAmber(isDark), l10n.computeTruthReconnecting)
        case .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling(_, .newRunBilled):
            return (theme.accent, "\(l10n.computeTruthBillingApproxPrefix) \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .idle, .sessionLost, .failed, .preflight, .allocating, .receipt,
             .canceling(_, .newRunPreBilling), .canceling(_, .inFlightAllocation), .canceling(_, .reattachDetachment):
            return nil
        }
    }

    // MARK: - Stage Body (5 Unified Morphing States)

    @ViewBuilder
    private func stageBody(isDark: Bool) -> some View {
        switch viewModel.pipelineMachine.state {
        case .idle:
            if viewModel.sniperMachine.state.isArmed {
                armedSniperBody(sniperState: viewModel.sniperMachine.state, isDark: isDark)
            } else if viewModel.sniperMachine.state.isWaiting || viewModel.sniperMachine.state.isProbing {
                activeSniperBody(reason: nil, sniperState: viewModel.sniperMachine.state, isDark: isDark)
            } else if case .stopped(let stopReason) = viewModel.sniperMachine.state,
                      stopReason != .acquired && stopReason != .cancelled
            {
                stoppedSniperStandbyBody(stopReason: stopReason, isDark: isDark)
            } else {
                VStack(alignment: .leading, spacing: 18) {
                    ComputeSentenceComposerView(
                        viewModel: viewModel,
                        l10n: l10n,
                        mode: .editable,
                        isCompact: isCompact
                    )
                    ComputeVRAMSpectrumView(
                        estimate: viewModel.currentVRAMEstimate,
                        l10n: l10n
                    )
                    ComputeSniperStandbyRow(
                        viewModel: viewModel,
                        l10n: l10n,
                        isCompact: isCompact,
                        isDark: isDark,
                        isSniperPopoverPresented: $isSniperPopoverPresented
                    )
                }
            }

        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .canceling:
            startingBody(isDark: isDark)

        case .ready, .recoveringTunnel:
            runningBody(isDark: isDark)

        case .channelUnavailable:
            channelUnavailableBody(isDark: isDark)

        case .windingDown(_, _, let saveToDrive):
            windingDownBody(saveToDrive: saveToDrive, isDark: isDark)

        case .receipt(_, let durationSeconds, let costCU, _):
            receiptBody(durationSeconds: durationSeconds, costCU: costCU, isDark: isDark)

        case .sessionLost(_, _, let costCU):
            sessionLostBody(costCU: costCU, isDark: isDark)

        case .failed(let reason):
            failedBody(reason: reason, isDark: isDark)
        }
    }

    // MARK: Starting State

    @ViewBuilder
    private func startingBody(isDark: Bool) -> some View {
        let activeStep = resolvedProgressStep()

        VStack(alignment: .leading, spacing: 18) {
            ComputeSentenceComposerView(
                viewModel: viewModel,
                l10n: l10n,
                mode: .progress(activeStep: activeStep),
                isCompact: isCompact
            )

            ComputeStartingProgressBlockView(
                viewModel: viewModel,
                telemetry: viewModel.telemetry,
                l10n: l10n,
                isCompact: isCompact,
                isDark: isDark,
                accent: theme.accent,
                reduceMotion: reduceMotion
            )
        }
    }

    // MARK: Running State

    @ViewBuilder
    private func runningBody(isDark: Bool) -> some View {
        let isRecovering: Bool = if case .recoveringTunnel = viewModel.pipelineMachine.state { true } else { false }
        let isReadyConfirmed = viewModel.pipelineMachine.isReadyConfirmationActive && !isRecovering
        let isCopyConfirmed = viewModel.stageUXMachine.hitstopPhase.isCopyConfirmed
        let accessURL = viewModel.effectiveAccessURLString
        let isCloudflarePrimary = viewModel.isUsingCloudflareAsPrimaryEndpoint
        let heroKickerText: String = if isCloudflarePrimary {
            isReadyConfirmed ? l10n.computeRunningCloudflareReadyKicker : l10n.computeRunningCloudflareActiveKicker
        } else {
            isReadyConfirmed ? l10n.computeRunningReadyKicker : l10n.computeRunningLocalKicker
        }

        VStack(alignment: .leading, spacing: 18) {
            ComputeSentenceComposerView(
                viewModel: viewModel,
                l10n: l10n,
                mode: .receipt,
                isCompact: isCompact
            )

            if viewModel.modelSwapMachine.state != .idle {
                ComputeModelSwapBannerView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isCompact: isCompact,
                    isDark: isDark
                )
            }

            // Hero Access Address Row
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if isReadyConfirmed {
                        HimalayaIcon("checkmark.circle.fill", size: 12)
                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                            .accessibilityHidden(true)
                    }
                    Text(heroKickerText)
                        .font(.system(size: 12, weight: (isReadyConfirmed || isCloudflarePrimary) ? .semibold : .regular))
                        .foregroundStyle(
                            isReadyConfirmed
                                ? HimalayaColor.statusGreen(isDark)
                                : (isCloudflarePrimary ? theme.accent : HimalayaColor.textTertiary(isDark))
                        )
                    if viewModel.wasAcquiredBySniper && isReadyConfirmed {
                        HStack(spacing: 4) {
                            LeadingIndicatorSlot(
                                idleContent: .none,
                                isLoading: false,
                                isConfirmed: true,
                                checkmarkColor: HimalayaColor.statusGreen(isDark),
                                spinnerTint: theme.accent
                            )
                            Text(l10n.computeSniperAcquiredBadge)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(HimalayaColor.statusGreen(isDark))
                        }
                        .padding(.leading, 4)
                    }
                }

                if isCompact {
                    VStack(alignment: .leading, spacing: 10) {
                        heroAddressText(accessURL, isRecovering: isRecovering, isDark: isDark)
                        heroAddressActions(isCopyConfirmed: isCopyConfirmed, isRecovering: isRecovering)
                    }
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        heroAddressText(accessURL, isRecovering: isRecovering, isDark: isDark)
                        Spacer(minLength: 8)
                        heroAddressActions(isCopyConfirmed: isCopyConfirmed, isRecovering: isRecovering)
                    }
                }
            }

            // Local Coding Agents Binding Row (LLM only)
            if viewModel.effectiveExecutionConfig.recipe == .llm {
                codingAgentsRunningRow(isRecovering: isRecovering, isDark: isDark)
            }

            // Borderless 4-Column (or 2x2 Compact) Live Meter — isolated subview observing `telemetry` directly so 1Hz ticks never redraw the full card
            ComputeRunningMeterStripView(
                viewModel: viewModel,
                telemetry: viewModel.telemetry,
                l10n: l10n,
                isCompact: isCompact,
                isDark: isDark
            )

            // Self-Explanatory Dual-Channel Status Panel (Local SSH + Cloudflare)
            ComputeDualChannelPanelView(
                viewModel: viewModel,
                l10n: l10n,
                isCompact: isCompact,
                isDark: isDark
            )
        }
    }

    // MARK: Preserve-GPU-First Channel Unavailable Recovery Card

    @ViewBuilder
    private func channelUnavailableBody(isDark: Bool) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let bannerShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let errorDetails = viewModel.resolvedChannelUnavailableErrorDetails(l10n: l10n)

        VStack(alignment: .leading, spacing: 16) {
            ComputeSentenceComposerView(
                viewModel: viewModel,
                l10n: l10n,
                mode: .receipt,
                isCompact: isCompact
            )

            if viewModel.modelSwapMachine.state != .idle {
                ComputeModelSwapBannerView(
                    viewModel: viewModel,
                    l10n: l10n,
                    isCompact: isCompact,
                    isDark: isDark
                )
            }

            // Prominent reassuring Preserve-GPU-First banner
            HStack(alignment: .top, spacing: 10) {
                HimalayaIcon("checkmark.shield.fill", size: 16)
                    .foregroundStyle(green)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n.computeChannelUnavailableBannerTitle)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                    Text(l10n.computeChannelUnavailableBannerBody)
                        .font(.system(size: 12.5))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(green.opacity(isDark ? 0.12 : 0.08), in: bannerShape)
            .overlay(bannerShape.strokeBorder(green.opacity(0.30), lineWidth: 1))

            // Live Billing Meter stays visible & 100% transparent while GPU is preserved
            ComputeRunningMeterStripView(
                viewModel: viewModel,
                telemetry: viewModel.telemetry,
                l10n: l10n,
                isCompact: isCompact,
                isDark: isDark
            )

            // Dual-channel status breakdown with per-channel quick retry
            ComputeDualChannelPanelView(
                viewModel: viewModel,
                l10n: l10n,
                isCompact: isCompact,
                isDark: isDark
            )

            if let errorDetails {
                HimalayaErrorCardView(
                    summary: viewModel.resolvedChannelUnavailableErrorSummary(l10n: l10n),
                    details: errorDetails,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )
            }
        }
    }

    @ViewBuilder
    private func channelUnavailableFooter(isDark: Bool) -> some View {
        let cfFailed = viewModel.tunnelMachine.state.cloudflarePhase == .failed
            || viewModel.tunnelMachine.state.cloudflarePhase == .expired
            || viewModel.effectiveExecutionConfig.enableCloudflareTunnel
        let diagnosticLabel = viewModel.isDiagnosticBundleCopied
            ? l10n.computeDiagnosticBundleCopiedShort
            : l10n.computeCopyDiagnosticBundleAction

        if isCompact {
            VStack(alignment: .leading, spacing: 10) {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                    if cfFailed {
                        HimalayaPrimaryButton(
                            l10n.computeChannelRetryCloudflareAction,
                            systemImage: "cloud"
                        ) {
                            viewModel.retryOrEnableCloudflareChannel()
                        }
                        HimalayaSecondaryButton(
                            l10n.computeChannelRetrySSHAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retrySSHChannel()
                        }
                    } else {
                        HimalayaPrimaryButton(
                            l10n.computeChannelRetrySSHAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retrySSHChannel()
                        }
                        HimalayaSecondaryButton(
                            l10n.computeChannelEnableCloudflareAction,
                            systemImage: "cloud"
                        ) {
                            viewModel.retryOrEnableCloudflareChannel()
                        }
                    }
                    HimalayaSecondaryButton(
                        diagnosticLabel,
                        systemImage: "doc.on.clipboard",
                        isConfirmed: viewModel.isDiagnosticBundleCopied
                    ) {
                        viewModel.copyDiagnosticBundle(l10n: l10n)
                    }
                    HimalayaSecondaryButton(l10n.computeOpenProxySettings) {
                        onOpenProxySettings()
                    }
                }

                HStack(spacing: 8) {
                    HimalayaDestructiveButton(
                        l10n.computeStopAndReleaseGPUAction,
                        systemImage: "stop.fill",
                        prominence: .subtle,
                        fullWidth: true
                    ) {
                        viewModel.presentStopConfirmation()
                    }
                    if viewModel.canHotSwapModelInCurrentState {
                        HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                            Button(l10n.computeHotSwapMenuAction) {
                                viewModel.sendUXEvent(.openPopover(.hotSwapModel))
                            }
                            .disabled(viewModel.isModelHotSwapInFlight)
                            Divider()
                            Button(l10n.computeCopyDiagnosticBundleAction) {
                                viewModel.copyDiagnosticBundle(l10n: l10n)
                            }
                            Button(l10n.computeViewLogsAction) {
                                onOpenLogs()
                            }
                        }
                    }
                }
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                    if cfFailed {
                        HimalayaPrimaryButton(
                            l10n.computeChannelRetryCloudflareAction,
                            systemImage: "cloud"
                        ) {
                            viewModel.retryOrEnableCloudflareChannel()
                        }
                        HimalayaSecondaryButton(
                            l10n.computeChannelRetrySSHAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retrySSHChannel()
                        }
                    } else {
                        HimalayaPrimaryButton(
                            l10n.computeChannelRetrySSHAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retrySSHChannel()
                        }
                        HimalayaSecondaryButton(
                            l10n.computeChannelEnableCloudflareAction,
                            systemImage: "cloud"
                        ) {
                            viewModel.retryOrEnableCloudflareChannel()
                        }
                    }
                    HimalayaSecondaryButton(
                        diagnosticLabel,
                        systemImage: "doc.on.clipboard",
                        isConfirmed: viewModel.isDiagnosticBundleCopied
                    ) {
                        viewModel.copyDiagnosticBundle(l10n: l10n)
                    }
                    HimalayaSecondaryButton(l10n.computeOpenProxySettings) {
                        onOpenProxySettings()
                    }
                }

                Spacer(minLength: 8)

                HimalayaDestructiveButton(
                    l10n.computeStopAndReleaseGPUAction,
                    systemImage: "stop.fill",
                    prominence: .subtle
                ) {
                    viewModel.presentStopConfirmation()
                }

                if viewModel.canHotSwapModelInCurrentState {
                    HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                        Button(l10n.computeHotSwapMenuAction) {
                            viewModel.sendUXEvent(.openPopover(.hotSwapModel))
                        }
                        .disabled(viewModel.isModelHotSwapInFlight)
                        Divider()
                        Button(l10n.computeCopyDiagnosticBundleAction) {
                            viewModel.copyDiagnosticBundle(l10n: l10n)
                        }
                        Button(l10n.computeViewLogsAction) {
                            onOpenLogs()
                        }
                    }
                }
            }
        }
    }

    private func heroAddressText(_ address: String, isRecovering: Bool, isDark: Bool) -> some View {
        Text(address)
            .font(.system(size: isCompact ? 20 : 26, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textPrimary(isDark))
            .opacity(isRecovering ? HimalayaOpacity.disabled : 1.0)
            .lineLimit(1)
            .truncationMode(.middle)
            .textSelection(.enabled)
            .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: isRecovering)
    }

    @ViewBuilder
    private func heroAddressActions(isCopyConfirmed: Bool, isRecovering: Bool) -> some View {
        HStack(spacing: 8) {
            if viewModel.effectiveExecutionConfig.recipe == .llm {
                HimalayaPrimaryButton(
                    isCopyConfirmed ? l10n.computeCopiedShort : l10n.computeCopyAddress,
                    systemImage: "doc.on.doc",
                    isConfirmed: isCopyConfirmed,
                    isDisabled: isRecovering
                ) {
                    viewModel.copyAccessAddress()
                }
                HimalayaSecondaryButton(
                    l10n.computeCopyCurl,
                    systemImage: "terminal",
                    isDisabled: isRecovering
                ) {
                    viewModel.copyCurlCommand()
                }
            } else {
                HimalayaPrimaryButton(
                    l10n.computeOpenInBrowser,
                    systemImage: "safari",
                    isDisabled: isRecovering
                ) {
                    if let url = URL(string: viewModel.effectiveAccessURLString) {
                        NSWorkspace.shared.open(url)
                    }
                }
                HimalayaSecondaryButton(
                    isCopyConfirmed ? l10n.computeCopiedShort : l10n.computeCopyAddress,
                    systemImage: "doc.on.doc",
                    isConfirmed: isCopyConfirmed,
                    isDisabled: isRecovering
                ) {
                    viewModel.copyAccessAddress()
                }
            }
        }
    }

    @ViewBuilder
    private func codingAgentsRunningRow(isRecovering: Bool, isDark: Bool) -> some View {
        let imported = viewModel.importedCodingAgents
        let hasImported = !imported.isEmpty
        let hasFailure = viewModel.codingAgentStatuses.values.contains { $0.phase == .failed }
        let isBusy = viewModel.codingAgentActionPhase == .importing || viewModel.codingAgentActionPhase == .cleaning
        let dotColor: Color = if hasImported {
            HimalayaColor.statusGreen(isDark)
        } else if hasFailure {
            HimalayaColor.statusAmber(isDark)
        } else {
            HimalayaColor.textTertiary(isDark).opacity(0.6)
        }
        let summaryText: String = if hasImported {
            l10n.computeAgentsImportedSummary(
                names: imported.map(\.displayName).joined(separator: l10n.computeListSeparator),
                count: imported.count
            )
        } else {
            l10n.computeAgentsNoneImportedSummary
        }
        let triggerActive = isAgentsHovered || isAgentsPopoverActive
        let triggerButton = Button {
            HimalayaHaptics.tap()
            isAgentsClickOpened = true
            viewModel.sendUXEvent(.openPopover(.codingAgents))
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(summaryText)
                    .font(.system(size: 12.5, weight: hasImported ? .medium : .regular))
                    .foregroundStyle(hasImported ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                HimalayaColor.segmentedTrack(isDark).opacity(triggerActive ? 0.90 : 0.60),
                in: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeAgentsManageAction)
        .accessibilityLabel("\(summaryText), \(l10n.computeAgentsManageAction)")
        .onHover { hovering in
            isAgentsHovered = hovering
            if isAgentsPopoverActive {
                if hovering {
                    viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.codingAgents))
                } else if !isAgentsClickOpened {
                    viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                }
            }
        }
        .popover(isPresented: $isAgentsPopoverShown, arrowEdge: .bottom) {
            ComputeTokenPopoverRouter(token: .codingAgents, viewModel: viewModel, l10n: l10n)
                .onHover { hovering in
                    if hovering {
                        viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.codingAgents))
                    } else if !isAgentsClickOpened {
                        viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                    }
                }
        }
        .onChange(of: isAgentsPopoverActive) { _, active in
            if active {
                isAgentsClickOpened = true
            }
            if isAgentsPopoverShown != active {
                isAgentsPopoverShown = active
            }
        }
        .onChange(of: isAgentsPopoverShown) { _, shown in
            if !shown {
                isAgentsClickOpened = false
                if isAgentsPopoverActive {
                    viewModel.sendUXEvent(.closePopover)
                }
            }
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                triggerButton
                if hasImported {
                    HimalayaSecondaryButton(
                        l10n.computeAgentsCleanupAction,
                        isDisabled: isBusy
                    ) {
                        viewModel.cleanupCodingAgents(agents: nil)
                    }
                } else {
                    HimalayaSecondaryButton(
                        l10n.computeAgentsImportAction,
                        isDisabled: isBusy || isRecovering || viewModel.installedCodingAgents.isEmpty
                    ) {
                        viewModel.importSelectedCodingAgents()
                    }
                }
            }
        } else {
            HStack(spacing: 10) {
                triggerButton

                Spacer(minLength: 6)

                if hasImported {
                    HimalayaSecondaryButton(
                        l10n.computeAgentsCleanupAction,
                        isDisabled: isBusy
                    ) {
                        viewModel.cleanupCodingAgents(agents: nil)
                    }
                } else {
                    HimalayaSecondaryButton(
                        l10n.computeAgentsImportAction,
                        isDisabled: isBusy || isRecovering || viewModel.installedCodingAgents.isEmpty
                    ) {
                        viewModel.importSelectedCodingAgents()
                    }
                }
            }
        }
    }

    // MARK: Ending / Receipt / SessionLost / Failed States

    private func windingDownBody(saveToDrive: Bool, isDark: Bool) -> some View {
        HStack(spacing: 10) {
            LeadingIndicatorSlot(
                idleContent: .none,
                isLoading: true,
                isConfirmed: false,
                checkmarkColor: HimalayaColor.statusGreen(isDark),
                spinnerTint: theme.accent
            )
            Text(saveToDrive ? l10n.computeWindingDownSaving : l10n.computeWindingDownStopping)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
        }
        .padding(.vertical, 12)
    }

    private func receiptBody(durationSeconds: Int, costCU: Double, isDark: Bool) -> some View {
        let duration = ComputeViewModel.formatDuration(durationSeconds)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HimalayaIcon("checkmark.circle.fill", size: 22)
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeReceiptSummary(duration: duration, costCU: costCU))
                    .font(.system(size: 20, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
            }
            if viewModel.lastStopCleanedAgentCount > 0 {
                Text(l10n.computeAgentsReceiptCleaned(viewModel.lastStopCleanedAgentCount))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusGreen(isDark))
            }
            if viewModel.sessionSyncedArtifactsCount > 0 {
                let bytesText = ByteCountFormatter.string(
                    fromByteCount: viewModel.sessionSyncedArtifactsBytes,
                    countStyle: .file
                )
                HStack(spacing: 10) {
                    Text(l10n.computeArtifactSyncSavedBanner(viewModel.sessionSyncedArtifactsCount, sizeText: bytesText))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    HimalayaSecondaryButton(l10n.computeArtifactSyncOpenFolderAction, systemImage: "folder") {
                        viewModel.openLocalArtifactDirectory()
                    }
                }
            }
            ComputeSentenceComposerView(
                viewModel: viewModel,
                l10n: l10n,
                mode: .receipt,
                isCompact: isCompact
            )
        }
    }

    private func sessionLostBody(costCU: Double, isDark: Bool) -> some View {
        let costStr = String(format: "%.2f CU", costCU)
        let savedSuffix: String = if let saved = viewModel.lastSavedToDriveAt {
            " · \(ComputeViewModel.formatClockHHMM(saved))"
        } else {
            ""
        }
        return VStack(alignment: .leading, spacing: 12) {
            Text(l10n.computeSessionLostTitle)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            Text("\(l10n.computeMeterCost): \(costStr)\(savedSuffix)")
                .font(.system(size: 13))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))

            if viewModel.sessionSyncedArtifactsCount > 0 {
                let bytesText = ByteCountFormatter.string(
                    fromByteCount: viewModel.sessionSyncedArtifactsBytes,
                    countStyle: .file
                )
                HStack(spacing: 10) {
                    HimalayaIcon("checkmark.circle.fill", size: 13)
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                        .accessibilityHidden(true)
                    Text(l10n.computeArtifactSyncSavedBanner(viewModel.sessionSyncedArtifactsCount, sizeText: bytesText))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusGreen(isDark))
                    Spacer(minLength: 8)
                    HimalayaSecondaryButton(l10n.computeArtifactSyncOpenFolderAction, systemImage: "folder") {
                        viewModel.openLocalArtifactDirectory()
                    }
                }
            }

            HimalayaErrorCardView(
                summary: l10n.computeSessionLostTitle,
                details: viewModel.lastErrorDetails,
                showDetailsLabel: l10n.showDetails,
                hideDetailsLabel: l10n.hideDetails,
                copyHelpText: l10n.copyError
            )

            HStack {
                HimalayaSecondaryButton(
                    viewModel.isDiagnosticBundleCopied
                        ? l10n.computeDiagnosticBundleCopiedShort
                        : l10n.computeCopyDiagnosticBundleAction,
                    systemImage: "doc.on.clipboard",
                    isConfirmed: viewModel.isDiagnosticBundleCopied
                ) {
                    viewModel.copyDiagnosticBundle(l10n: l10n)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var showsStageFooter: Bool {
        switch viewModel.pipelineMachine.state {
        case .canceling, .windingDown, .receipt:
            return false
        default:
            return true
        }
    }

    private var isActiveSniperState: Bool {
        viewModel.sniperMachine.state.isActive
    }

    @ViewBuilder
    private func armedSniperBody(
        sniperState: ComputeSniperMachine.State,
        isDark: Bool
    ) -> some View {
        let gpuLabel = sniperState.currentCandidate?.accelerator.cliFlagValue ?? viewModel.draftConfig.accelerator.cliFlagValue
        let schedule: SniperWindowSchedule = if case .armed(_, let sched, _, _, _, _, _, _, _) = sniperState {
            sched
        } else {
            viewModel.sniperScheduleConfig.schedule
        }
        let keepAwake: Bool = if case .armed(_, _, _, _, _, let awake, _, _, _) = sniperState {
            awake
        } else {
            viewModel.sniperScheduleConfig.keepMacAwakeInWindow
        }
        let candidates: [SniperCandidate] = if case .armed(_, _, _, let cands, _, _, _, _, _) = sniperState {
            cands
        } else {
            viewModel.compatibleSniperLadder
        }
        let windowText = ComputeSniperSchedulePopover.formatWindowRange(schedule)
        let recurrenceText = l10n.computeSniperRecurrenceOption(schedule.recurrence)
        let ladderText = candidates.map(ComputeSniperSchedulePopover.formatCandidate).joined(separator: " → ")

        VStack(alignment: .leading, spacing: 14) {
            if isCompact {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeSniperArmedHeading(gpu: gpuLabel))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    HStack(spacing: 8) {
                        Text("\(windowText) · \(recurrenceText)")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Text(l10n.computeSniperArmedHeading(gpu: gpuLabel))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Text("\(windowText) · \(recurrenceText) ·")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                }
            }

            ComputeSniperProgressBlock(
                telemetry: viewModel.telemetry,
                mode: .armed(windowText: windowText),
                totalSeconds: max(1, viewModel.sniperScheduleConfig.cadence.baseSeconds),
                l10n: l10n,
                isDark: isDark,
                accent: theme.accent,
                reduceMotion: reduceMotion
            )

            HStack(spacing: 8) {
                Text(l10n.computeSniperLadderPreview(ladderText))
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                if keepAwake {
                    Text("· \(l10n.computeSniperKeepAwakeActiveBadge)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                }
            }
            .lineLimit(2)
        }
    }

    @ViewBuilder
    private func stoppedSniperStandbyBody(
        stopReason: ComputeSniperMachine.StopReason,
        isDark: Bool
    ) -> some View {
        let heading = resolvedSniperStoppedHeading(stopReason)
        let summary = resolvedSniperStoppedSummary(stopReason)

        VStack(alignment: .leading, spacing: 12) {
            Text(heading)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))

            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("exclamationmark.circle.fill", size: 14)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(.system(size: 13))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func failedBody(reason: ColabPipelineFailureReason, isDark: Bool) -> some View {
        let sniperState = viewModel.sniperMachine.state
        if sniperState.isActive {
            activeSniperBody(reason: reason, sniperState: sniperState, isDark: isDark)
        } else {
            let presentation = viewModel.resolvedFailureErrorPresentation(for: reason, l10n: l10n)
            let headingText: String = {
                if case .stopped(let stopReason) = sniperState,
                   stopReason != .acquired && stopReason != .cancelled
                {
                    return resolvedSniperStoppedHeading(stopReason)
                }
                return l10n.computeFailedTitle
            }()

            VStack(alignment: .leading, spacing: 14) {
                Text(headingText)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))

                HimalayaErrorCardView(
                    summary: presentation.summary,
                    details: presentation.details,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )

                HStack {
                    HimalayaSecondaryButton(
                        viewModel.isDiagnosticBundleCopied
                            ? l10n.computeDiagnosticBundleCopiedShort
                            : l10n.computeCopyDiagnosticBundleAction,
                        systemImage: "doc.on.clipboard",
                        isConfirmed: viewModel.isDiagnosticBundleCopied
                    ) {
                        viewModel.copyDiagnosticBundle(l10n: l10n)
                    }
                    Spacer(minLength: 0)
                }

                if case .stopped(let stopReason) = sniperState,
                   stopReason != .acquired && stopReason != .cancelled
                {
                    HStack(alignment: .top, spacing: 8) {
                        HimalayaIcon("exclamationmark.circle.fill", size: 14)
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .padding(.top, 2)
                            .accessibilityHidden(true)
                        Text(resolvedSniperStoppedSummary(stopReason))
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.statusAmber(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if reason.supportsAutoRetry {
                    let cadenceLabel = l10n.computeSniperCadenceShort(viewModel.sniperScheduleConfig.cadence)
                    if isCompact {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                                Text(l10n.computeAutoRetryMaxLimitCaption(ComputeSniperMachine.defaultImmediateMaxAttempts))
                                    .font(.system(size: 11.5))
                                    .monospacedDigit()
                                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            }
                            HimalayaSecondaryButton(
                                l10n.computeAutoRetryStartButton(cadenceLabel),
                                systemImage: "clock.arrow.circlepath",
                                fullWidth: true
                            ) {
                                viewModel.startImmediateSniper()
                            }
                        }
                    } else {
                        HStack(alignment: .center, spacing: 10) {
                            ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                            Text(l10n.computeAutoRetryMaxLimitCaption(ComputeSniperMachine.defaultImmediateMaxAttempts))
                                .font(.system(size: 11.5))
                                .monospacedDigit()
                                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                            Spacer(minLength: 8)
                            HimalayaSecondaryButton(
                                l10n.computeAutoRetryStartButton(cadenceLabel),
                                systemImage: "clock.arrow.circlepath"
                            ) {
                                viewModel.startImmediateSniper()
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func activeSniperBody(
        reason: ColabPipelineFailureReason?,
        sniperState: ComputeSniperMachine.State,
        isDark: Bool
    ) -> some View {
        let gpuLabel = sniperState.currentCandidate?.accelerator.cliFlagValue ?? viewModel.effectiveExecutionConfig.accelerator.cliFlagValue
        let attempt = sniperState.currentAttempt
        let maxAttempts = sniperState.maxAttempts
        let cadence = viewModel.sniperScheduleConfig.cadence
        let backoff: ComputeSniperMachine.BackoffReason? = if case .waiting(_, _, _, _, _, _, _, _, _, _, _, _, _, _, let reasonBackoff) = sniperState {
            reasonBackoff
        } else {
            nil
        }
        let reasonShort = viewModel.resolvedSniperReasonShort(for: reason, backoff: backoff, l10n: l10n)
        let mode: ComputeSniperProgressBlock.DisplayMode = sniperState.isProbing
            ? .probing
            : .waiting(reasonShort: reasonShort)

        VStack(alignment: .leading, spacing: 16) {
            if isCompact {
                VStack(alignment: .leading, spacing: 6) {
                    Text(l10n.computeAutoRetryHeading(gpu: gpuLabel))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))

                    HStack(spacing: 4) {
                        Text("\(l10n.computeAutoRetryAttemptBadge(current: attempt, max: maxAttempts)) ·")
                            .font(.system(size: 12.5))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    Text(l10n.computeAutoRetryHeading(gpu: gpuLabel))
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    HStack(spacing: 4) {
                        Text("\(l10n.computeAutoRetryAttemptBadge(current: attempt, max: maxAttempts)) ·")
                            .font(.system(size: 13))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                }
            }

            ComputeSniperProgressBlock(
                telemetry: viewModel.telemetry,
                mode: mode,
                totalSeconds: cadence.baseSeconds,
                l10n: l10n,
                isDark: isDark,
                accent: theme.accent,
                reduceMotion: reduceMotion
            )
        }
    }

    private func resolvedSniperStoppedHeading(_ reason: ComputeSniperMachine.StopReason) -> String {
        switch reason {
        case .windowExpired:
            return l10n.computeSniperWindowExpiredHeading
        case .hardBlocked:
            return l10n.computeSniperHardBlockedHeading
        case .exhausted, .acquired, .cancelled:
            return l10n.computeAutoRetryExhaustedHeading
        }
    }

    private func resolvedSniperStoppedSummary(_ reason: ComputeSniperMachine.StopReason) -> String {
        switch reason {
        case .windowExpired(let attempts):
            return l10n.computeSniperWindowExpiredSummary(attempts)
        case .exhausted(let attempts):
            return l10n.computeAutoRetryExhaustedSummary(attempts)
        case .hardBlocked(let blockReason):
            return l10n.computeSniperHardBlockedSummary(blockReason)
        case .acquired:
            return l10n.computeSniperAcquiredBadge
        case .cancelled:
            return l10n.computeCancelledNoCharge
        }
    }

    // MARK: - Stage Footer (Priority Reason Slot + Hero Primary CTA)

    @ViewBuilder
    private func stageFooter(isDark: Bool) -> some View {
        switch viewModel.pipelineMachine.state {
        case .idle:
            if viewModel.sniperMachine.state.isArmed {
                if isCompact {
                    VStack(alignment: .leading, spacing: 8) {
                        HimalayaSecondaryButton(l10n.computeAutoRetryStopShort, fullWidth: true) {
                            viewModel.cancelSniper()
                        }
                        .help("Esc")
                        HimalayaSecondaryButton(
                            l10n.computeSniperEditScheduleAction,
                            systemImage: "clock.badge.checkmark",
                            fullWidth: true
                        ) {
                            isSniperPopoverPresented = true
                        }
                        .popover(isPresented: $isSniperPopoverPresented, arrowEdge: .bottom) {
                            ComputeSniperSchedulePopover(
                                viewModel: viewModel,
                                l10n: l10n,
                                isPresented: $isSniperPopoverPresented
                            )
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        HimalayaSecondaryButton(l10n.computeAutoRetryStopShort) {
                            viewModel.cancelSniper()
                        }
                        .help("Esc")
                        Spacer()
                        HimalayaSecondaryButton(
                            l10n.computeSniperEditScheduleAction,
                            systemImage: "clock.badge.checkmark"
                        ) {
                            isSniperPopoverPresented = true
                        }
                        .popover(isPresented: $isSniperPopoverPresented, arrowEdge: .bottom) {
                            ComputeSniperSchedulePopover(
                                viewModel: viewModel,
                                l10n: l10n,
                                isPresented: $isSniperPopoverPresented
                            )
                        }
                    }
                }
            } else if viewModel.sniperMachine.state.isWaiting || viewModel.sniperMachine.state.isProbing {
                activeSniperFooter(isAttempting: viewModel.sniperMachine.state.isProbing)
            } else if case .stopped(let stopReason) = viewModel.sniperMachine.state,
                      stopReason != .acquired && stopReason != .cancelled
            {
                if isCompact {
                    VStack(alignment: .leading, spacing: 8) {
                        HimalayaSecondaryButton(l10n.computeReturnToStandby, fullWidth: true) {
                            viewModel.dismissStoppedSniperToIdle()
                        }
                        .help("Esc")
                        HimalayaSecondaryButton(
                            l10n.computeSniperEditScheduleAction,
                            systemImage: "clock.badge.checkmark",
                            fullWidth: true
                        ) {
                            isStoppedSniperPopoverPresented = true
                        }
                        .popover(isPresented: $isStoppedSniperPopoverPresented, arrowEdge: .bottom) {
                            ComputeSniperSchedulePopover(
                                viewModel: viewModel,
                                l10n: l10n,
                                isPresented: $isStoppedSniperPopoverPresented
                            )
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        HimalayaSecondaryButton(l10n.computeReturnToStandby) {
                            viewModel.dismissStoppedSniperToIdle()
                        }
                        .help("Esc")
                        Spacer()
                        HimalayaSecondaryButton(
                            l10n.computeSniperEditScheduleAction,
                            systemImage: "clock.badge.checkmark"
                        ) {
                            isStoppedSniperPopoverPresented = true
                        }
                        .popover(isPresented: $isStoppedSniperPopoverPresented, arrowEdge: .bottom) {
                            ComputeSniperSchedulePopover(
                                viewModel: viewModel,
                                l10n: l10n,
                                isPresented: $isStoppedSniperPopoverPresented
                            )
                        }
                    }
                }
            } else if isCompact {
                VStack(alignment: .leading, spacing: 12) {
                    standbyReasonSlot(isDark: isDark)
                    HimalayaPrimaryButton(
                        l10n.computeStartRun,
                        systemImage: "play.fill",
                        size: .hero,
                        isDisabled: viewModel.launchGateVerdict.isBlocked,
                        fullWidth: true
                    ) {
                        viewModel.requestStartRun()
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 14) {
                    standbyReasonSlot(isDark: isDark)
                    Spacer(minLength: 10)
                    HimalayaPrimaryButton(
                        l10n.computeStartRun,
                        systemImage: "play.fill",
                        size: .hero,
                        isDisabled: viewModel.launchGateVerdict.isBlocked
                    ) {
                        viewModel.requestStartRun()
                    }
                    .help("⌘↩")
                }
            }

        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching:
            HStack {
                Spacer()
                HimalayaSecondaryButton(l10n.computeCancelRun) {
                    viewModel.requestCancelActiveRun()
                }
                .help("Esc")
            }

        case .canceling, .windingDown, .receipt:
            Color.clear
                .frame(height: 1)

        case .ready, .recoveringTunnel:
            runningFooter(isDark: isDark)

        case .channelUnavailable:
            channelUnavailableFooter(isDark: isDark)

        case .sessionLost, .failed:
            if isActiveSniperState {
                activeSniperFooter(isAttempting: viewModel.sniperMachine.state.isProbing)
            } else if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    HimalayaPrimaryButton(
                        l10n.computeRerunSameConfig,
                        systemImage: "arrow.clockwise",
                        size: .hero,
                        fullWidth: true
                    ) {
                        viewModel.rerunAfterSessionLost()
                    }
                    HimalayaSecondaryButton(l10n.computeReturnToStandby, fullWidth: true) {
                        viewModel.resetFromTerminalState()
                    }
                }
            } else {
                HStack(spacing: 10) {
                    HimalayaSecondaryButton(l10n.computeReturnToStandby) {
                        viewModel.resetFromTerminalState()
                    }
                    Spacer()
                    HimalayaPrimaryButton(l10n.computeRerunSameConfig, systemImage: "arrow.clockwise", size: .hero) {
                        viewModel.rerunAfterSessionLost()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func activeSniperFooter(isAttempting: Bool) -> some View {
        let stopAction: () -> Void = {
            if case .failed = viewModel.pipelineMachine.state {
                viewModel.resetFromTerminalState()
            } else {
                viewModel.cancelSniper()
            }
        }
        if isCompact {
            HStack(spacing: 8) {
                HimalayaSecondaryButton(l10n.computeAutoRetryStopShort, fullWidth: true, action: stopAction)
                    .help("Esc")

                HimalayaSecondaryButton(
                    l10n.computeAutoRetryApplyNowButton,
                    isDisabled: isAttempting || viewModel.pipelineMachine.isBusy,
                    fullWidth: true
                ) {
                    viewModel.triggerSniperNow()
                }
            }
        } else {
            HStack(spacing: 10) {
                HimalayaSecondaryButton(l10n.computeAutoRetryStopShort, action: stopAction)
                    .help("Esc")

                Spacer()

                HimalayaSecondaryButton(
                    l10n.computeAutoRetryApplyNowButton,
                    isDisabled: isAttempting || viewModel.pipelineMachine.isBusy
                ) {
                    viewModel.triggerSniperNow()
                }
            }
        }
    }

    @ViewBuilder
    private func standbyReasonSlot(isDark: Bool) -> some View {
        switch viewModel.launchGateVerdict {
        case .blocked(let reason):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    HimalayaIcon("exclamationmark.circle.fill", size: 13)
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .accessibilityHidden(true)
                    Text(blockReasonText(reason))
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.statusRed(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }
                blockQuickFixButtons(reason)
            }

        case .requiresUnknownVRAMConfirmation(let rate, let runnableSeconds):
            let runnableText = runnableSeconds.map { ComputeViewModel.formatRunnableHoursMinutes($0, l10n: l10n) }
            HStack(spacing: 7) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 13)
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeEstimateReadyText(rate: rate, runnableDuration: runnableText))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.statusAmber(isDark))
            }

        case .ready(let rate, let runnableSeconds):
            switch viewModel.footerNotice {
            case .cancelledNoCharge:
                Text(l10n.computeCancelledNoCharge)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            case .cancelledReattachDetached:
                Text(l10n.computeCancelledReattachNote)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            case .errorMessage(let msg):
                Text(msg)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.statusRed(isDark))
            case .none:
                let runnableText = runnableSeconds.map { ComputeViewModel.formatRunnableHoursMinutes($0, l10n: l10n) }
                Text(l10n.computeEstimateReadyText(rate: rate, runnableDuration: runnableText))
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        }
    }

    private func blockReasonText(_ reason: ComputeBlockReason) -> String {
        switch reason {
        case .networkOffline: return l10n.computeBlockOffline
        case .socks5MissingPySocks: return l10n.computeBlockPySocks
        case .cliToolchainUnavailable: return l10n.computeBlockCLIMissing
        case .keyringLocked: return l10n.computeBlockKeyringLocked
        case .noActiveAccount: return l10n.computeBlockNoAccount
        case .accountExpired: return l10n.computeBlockAccountExpired
        case .sshKeyUnsupported: return l10n.computeBlockSSHKey
        case .missingHFToken(let name): return l10n.computeBlockMissingHFToken(name)
        case .invalidPort(let err):
            return err == .reservedByColab8080 ? l10n.computeBlockPort8080 : l10n.computeBlockPortRange
        case .balanceUnknown(let floor):
            return l10n.computeBlockBalanceUnknown(floor: floor)
        case .balanceBelowFloor(let balance, let floor):
            return l10n.computeBlockBalanceFloor(balance: balance, floor: floor)
        case .insufficientVRAM(let req, let cap, _, _, _):
            return l10n.computeBlockVRAMInsufficient(required: req, capacity: cap)
        }
    }

    @ViewBuilder
    private func blockQuickFixButtons(_ reason: ComputeBlockReason) -> some View {
        SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
            switch reason {
            case .networkOffline:
                HimalayaSecondaryButton(l10n.retryAction) {
                    Task { await viewModel.refreshEnvironmentSnapshot() }
                }
                HimalayaSecondaryButton(l10n.computeOpenProxySettings) {
                    onOpenProxySettings()
                }
            case .socks5MissingPySocks, .cliToolchainUnavailable, .keyringLocked:
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) {
                    viewModel.openConfigCenter(pane: .networkAndEnv)
                }
            case .noActiveAccount:
                HimalayaSecondaryButton(l10n.computeFixSignIn) {
                    viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil)
                }
            case .accountExpired:
                HimalayaSecondaryButton(l10n.computeReauthAccountAction) {
                    viewModel.beginOAuthAccountFlow(reauthorizingAccountID: viewModel.activeAccount?.id)
                }
            case .sshKeyUnsupported:
                HimalayaSecondaryButton(l10n.computeFixGenerateKey) {
                    viewModel.ensureEd25519SSHKey(regenerate: false)
                }
            case .missingHFToken:
                HimalayaSecondaryButton(l10n.computeFixAddToken) {
                    viewModel.presentSheet(.secretEditor(.huggingFace))
                }
            case .invalidPort:
                HimalayaSecondaryButton(l10n.computePopPortTitle) {
                    viewModel.sendUXEvent(.openPopover(.port))
                }
            case .balanceUnknown:
                let isRefreshing = viewModel.usageRefreshPhase == .refreshing
                HimalayaSecondaryButton(
                    l10n.computeFixRefreshBalance,
                    systemImage: "arrow.clockwise",
                    isLoading: isRefreshing,
                    isDisabled: isRefreshing || viewModel.activeAccount == nil
                ) {
                    viewModel.refreshUsageAndSessions()
                }
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) {
                    viewModel.openConfigCenter(pane: .costGuards)
                }
            case .balanceBelowFloor:
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) {
                    viewModel.openConfigCenter(pane: .costGuards)
                }
            case .insufficientVRAM(_, _, let suggestedQuant, let canLock80GB, _):
                if let quant = suggestedQuant {
                    HimalayaSecondaryButton(l10n.computeFixSwitchQuant(quant.rawValue)) {
                        viewModel.selectQuantization(quant)
                    }
                }
                if canLock80GB {
                    HimalayaSecondaryButton(l10n.computeFixLock80GB) {
                        viewModel.setRequire80GB(true)
                    }
                } else if let targetGPU = reason.recommendedUpgradeAccelerator {
                    switch targetGPU {
                    case .a100:
                        HimalayaSecondaryButton(l10n.computeFixUpgradeA100) {
                            viewModel.selectAccelerator(.a100)
                            viewModel.setRequire80GB(true)
                        }
                    case .g4:
                        HimalayaSecondaryButton(l10n.computeFixUpgradeG4) {
                            viewModel.selectAccelerator(.g4)
                        }
                    default:
                        HimalayaSecondaryButton(l10n.computeFixUpgradeGPU(targetGPU.cliFlagValue)) {
                            viewModel.selectAccelerator(targetGPU)
                        }
                    }
                }
            }
        }
    }

    private func runningFooter(isDark: Bool) -> some View {
        let isRecoveringAttempt: Int? = if case .recoveringTunnel(_, _, let attempt) = viewModel.pipelineMachine.state {
            viewModel.tunnelMachine.state.reconnectAttempt ?? attempt
        } else {
            nil
        }
        let sshConnected = viewModel.tunnelMachine.isSSHConnected
        let cfActive = viewModel.tunnelMachine.isCloudflareActive
        let healthText: String = if let attempt = isRecoveringAttempt {
            l10n.computeHealthReconnecting(attempt: attempt)
        } else if sshConnected && cfActive {
            l10n.computeChannelDualHealthy
        } else if cfActive {
            l10n.computeChannelOnlyCloudflareHealthy
        } else if sshConnected {
            l10n.computeChannelOnlySSHHealthy
        } else {
            l10n.computeHealthHealthy
        }
        let healthDot = isRecoveringAttempt != nil ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusGreen(isDark)
        let stopLabel = (viewModel.effectiveExecutionConfig.effectiveSaveBeforeShutdown && viewModel.driveConsentMachine.state == .mounted)
            ? l10n.computeStopAndSave
            : l10n.computeStopDirectButton

        let healthActive = isHealthHovered || isHealthPopoverActive
        let healthShape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        return HStack(spacing: 10) {
            Button {
                HimalayaHaptics.tap()
                isHealthClickOpened = true
                viewModel.sendUXEvent(.openPopover(.connectionHealth))
            } label: {
                HStack(spacing: 7) {
                    Circle()
                        .fill(healthDot)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(healthText)
                        .font(.system(size: 13))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HimalayaIcon("chevron.down", size: 9)
                        .foregroundStyle(HimalayaColor.textTertiary(isDark))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    healthActive ? HimalayaColor.hoverNeutral(isDark) : Color.clear,
                    in: healthShape
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .help(l10n.computeHealthButtonHelp)
            .accessibilityLabel("\(healthText), \(l10n.computeHealthButtonHelp)")
            .onHover { hovering in
                isHealthHovered = hovering
                if isHealthPopoverActive {
                    if hovering {
                        viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.connectionHealth))
                    } else if !isHealthClickOpened {
                        viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                    }
                }
            }
            .popover(isPresented: $isHealthPopoverShown, arrowEdge: .top) {
                ComputeTokenPopoverRouter(token: .connectionHealth, viewModel: viewModel, l10n: l10n)
                    .onHover { hovering in
                        if hovering {
                            viewModel.sendUXEvent(.pointerEnteredPopoverOrAnchor(.connectionHealth))
                        } else if !isHealthClickOpened {
                            viewModel.sendUXEvent(.pointerLeftPopoverAndAnchor)
                        }
                    }
            }
            .onChange(of: isHealthPopoverActive) { _, active in
                if active {
                    isHealthClickOpened = true
                }
                if isHealthPopoverShown != active {
                    isHealthPopoverShown = active
                }
            }
            .onChange(of: isHealthPopoverShown) { _, shown in
                if !shown {
                    isHealthClickOpened = false
                    if isHealthPopoverActive {
                        viewModel.sendUXEvent(.closePopover)
                    }
                }
            }

            Spacer(minLength: 8)

            HimalayaDestructiveButton(stopLabel, systemImage: "stop.fill", prominence: .subtle) {
                viewModel.presentStopConfirmation()
            }

            HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                if viewModel.canHotSwapModelInCurrentState {
                    Button(l10n.computeHotSwapMenuAction) {
                        viewModel.sendUXEvent(.openPopover(.hotSwapModel))
                    }
                    .disabled(viewModel.isModelHotSwapInFlight)
                    Divider()
                }
                Button(l10n.computeRenew2Hours) {
                    viewModel.extendActiveSessionWatchdog()
                }
                Button(l10n.computeReconnectTunnel) {
                    viewModel.triggerManualTunnelReconnect()
                }
                if viewModel.supportsArtifactSyncForActiveRecipe {
                    Divider()
                    Button(l10n.computeArtifactSyncNowAction) {
                        viewModel.triggerManualArtifactSync()
                    }
                    .disabled(viewModel.artifactSyncPhase == .syncing)
                    Button(l10n.computeArtifactSyncOpenFolderAction) {
                        viewModel.openLocalArtifactDirectory()
                    }
                }
                Divider()
                Button(l10n.computeCopyDiagnosticBundleAction) {
                    viewModel.copyDiagnosticBundle(l10n: l10n)
                }
                Button(l10n.computeViewLogsAction) {
                    onOpenLogs()
                }
            }
        }
    }

    // MARK: - Helpers

    private func resolvedProgressStep() -> ComputeSentenceStep {
        switch viewModel.pipelineMachine.state {
        case .preflight, .allocating:
            return .gpu
        case .mountingDrive:
            return .drive
        case .bootstrapping:
            return .model
        case .exposing, .reattaching, .canceling:
            return .port
        default:
            return .gpu
        }
    }
}

// MARK: - Isolated High-Frequency Subviews (1Hz Meter / 4Hz Progress / 1Hz Drive Countdown)

/// Isolated subview reading 4Hz `telemetry.workloadProgress` and passing `telemetry` to Drive countdown
/// so parent `ComputeStageCardView` and `ComputeSentenceComposerView` never invalidate on progress or countdown ticks.
private struct ComputeStartingProgressBlockView: View {
    let viewModel: ComputeViewModel
    let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool

    var body: some View {
        let fraction = resolvedProgressFraction()
        let isDriveAmber = (viewModel.pipelineMachine.state.activeEndpoint != nil && viewModel.driveConsentMachine.isInFlight)
        let statusText = resolvedStartingHumanText()

        VStack(alignment: .leading, spacing: 10) {
            ComputeStartingProgressBarTrack(
                fraction: fraction,
                isDriveAmber: isDriveAmber,
                isDark: isDark,
                accent: accent,
                reduceMotion: reduceMotion
            )
            .equatable()

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(statusText)
                    .font(.system(size: 14))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(2)

                Spacer(minLength: 8)

                if let startedAt = viewModel.runStartedAt {
                    ComputeStartingElapsedText(startedAt: startedAt, isDark: isDark)
                }
            }

            if case .mountingDrive = viewModel.pipelineMachine.state,
               viewModel.driveConsentMachine.isInFlight
            {
                ComputeDriveConsentInlineBar(
                    viewModel: viewModel,
                    telemetry: telemetry,
                    l10n: l10n,
                    isCompact: isCompact,
                    isDark: isDark
                )
            }
        }
    }

    private func resolvedProgressFraction() -> Double {
        switch viewModel.pipelineMachine.state {
        case .preflight: return 0.12
        case .allocating: return 0.25
        case .mountingDrive(_, _, let afterBootstrap):
            // ComfyUI mounts Drive before bootstrap (0.40); LLM/Notebook mounts Drive after bootstrap (0.82).
            return afterBootstrap ? 0.82 : 0.40
        case .bootstrapping(_, _, let pendingDriveMount):
            let sub = telemetry.workloadProgress?.fractionCompleted ?? 0.3
            // Strictly monotonic progress across both deferred-Drive and Drive-first orders.
            return pendingDriveMount ? (0.30 + sub * 0.45) : (0.45 + sub * 0.40)
        case .exposing, .reattaching: return 0.90
        case .canceling: return 0.50
        default: return 1.0
        }
    }

    private func resolvedStartingHumanText() -> String {
        let retryPrefix: String
        if viewModel.sniperMachine.state.isProbing {
            let state = viewModel.sniperMachine.state
            retryPrefix = l10n.computeAutoRetryStartingPrefix(attempt: state.currentAttempt, max: state.maxAttempts)
        } else {
            retryPrefix = ""
        }
        switch viewModel.pipelineMachine.state {
        case .preflight:
            return retryPrefix + l10n.computeStagePreflight
        case .allocating(_, let attempt):
            return retryPrefix + l10n.computeStageAllocating(gpu: viewModel.effectiveExecutionConfig.accelerator.cliFlagValue, attempt: attempt)
        case .mountingDrive:
            return l10n.computeStageMountingDrive
        case .bootstrapping:
            if let prog = telemetry.workloadProgress {
                switch prog.stage {
                case .pullingModel:
                    if let dl = prog.downloadedGB, let total = prog.totalGB, total > 0 {
                        return "\(l10n.computeStagePullingModel) \(String(format: "%.1f / %.1f GB", dl, total))"
                    }
                    return l10n.computeStagePullingModel
                case .startingServer, .healthChecking:
                    return l10n.computeStageStartingService
                case .installingWatchdog:
                    return l10n.computeStagePullingModel
                }
            }
            return l10n.computeStagePullingModel
        case .exposing:
            return l10n.computeStageExposingTunnel
        case .reattaching:
            return l10n.computeStageReattaching
        case .canceling:
            return l10n.computeStageCanceling
        default:
            return ""
        }
    }
}

private struct ComputeStartingProgressBarTrack: View, Equatable {
    let fraction: Double
    let isDriveAmber: Bool
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool

    nonisolated static func == (lhs: ComputeStartingProgressBarTrack, rhs: ComputeStartingProgressBarTrack) -> Bool {
        lhs.fraction == rhs.fraction
            && lhs.isDriveAmber == rhs.isDriveAmber
            && lhs.isDark == rhs.isDark
            && lhs.accent == rhs.accent
            && lhs.reduceMotion == rhs.reduceMotion
    }

    var body: some View {
        let barColor = isDriveAmber ? HimalayaColor.statusAmber(isDark) : accent
        // 2pt progress bar scaled along leading anchor (zero horizontal layout jitter)
        ZStack(alignment: .leading) {
            Capsule()
                .fill(HimalayaColor.segmentedTrack(isDark))
                .frame(height: 2)
            Capsule()
                .fill(barColor)
                .frame(height: 2)
                .scaleEffect(x: max(0.05, min(1.0, fraction)), y: 1.0, anchor: .leading)
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: fraction)
        }
    }
}

/// Isolated 1Hz starting elapsed-time leaf view driven by structured `.task(id: startedAt)`
/// so elapsed time ticks smoothly during `allocating`/`exposing` without redrawing the parent stage card.
private struct ComputeStartingElapsedText: View {
    let startedAt: Date
    let isDark: Bool

    @State private var elapsedSeconds: Int = 0

    var body: some View {
        Text(ComputeViewModel.formatDuration(elapsedSeconds))
            .font(.system(size: 13))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.textTertiary(isDark))
            .task(id: startedAt) {
                while !Task.isCancelled {
                    let nextElapsed = max(0, Int(Date().timeIntervalSince(startedAt)))
                    if elapsedSeconds != nextElapsed {
                        elapsedSeconds = nextElapsed
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

/// Self-explanatory dual-channel status panel showing Local SSH and Cloudflare channels independently.
private struct ComputeDualChannelPanelView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let sshPhase = viewModel.tunnelMachine.state.sshPhase
        let cfPhase = viewModel.tunnelMachine.state.cloudflarePhase

        VStack(alignment: .leading, spacing: 0) {
            sshChannelRow(phase: sshPhase, cfActive: cfPhase.isActive)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            HimalayaRowDivider()
                .padding(.horizontal, 12)

            cloudflareChannelRow(phase: cfPhase)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            HimalayaRowDivider()
                .padding(.horizontal, 12)

            HStack(spacing: 6) {
                HimalayaIcon("network", size: 11)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
                Text(viewModel.activeCLIRouteCaption(l10n: l10n))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HimalayaHelpPopoverTrigger(
                    accessibilityLabel: l10n.computeChannelPreserveHelpTitle,
                    helpText: l10n.computeChannelPreserveHelpTitle,
                    arrowEdge: .bottom
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.computeChannelPreserveHelpTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(l10n.computeChannelPreserveHelpBody)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: 320, alignment: .leading)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1))
    }

    @ViewBuilder
    private func sshChannelRow(phase: ColabSSHChannelPhase, cfActive: Bool) -> some View {
        let dotColor: Color = switch phase {
        case .connected:
            HimalayaColor.statusGreen(isDark)
        case .connecting, .reconnecting:
            HimalayaColor.statusAmber(isDark)
        case .failed:
            HimalayaColor.statusRed(isDark)
        case .disabled:
            HimalayaColor.textTertiary(isDark).opacity(0.6)
        }

        let statusText: String = switch phase {
        case .connected:
            l10n.computeChannelConnectedShort
        case .connecting:
            l10n.computeChannelConnectingShort
        case .reconnecting(let attempt):
            l10n.computeChannelSSHReconnectingShort(attempt)
        case .failed:
            cfActive ? l10n.computeChannelSSHOfflineSafeNote : l10n.computeChannelFailedShort
        case .disabled:
            l10n.computeChannelOfflineShort
        }

        let leadingInfo = HStack(spacing: 8) {
            if phase.isInFlight {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: HimalayaColor.statusAmber(isDark)
                )
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }

            Text(l10n.computeChannelSSHLabel)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize()

            if phase == .connected {
                Text(viewModel.localSSHAccessURLString)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else {
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(
                        phase == .failed && !cfActive
                            ? HimalayaColor.statusRed(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.tail)
            }
        }

        let actions = HStack(spacing: 6) {
            if phase == .connected {
                HimalayaIconButton(
                    systemImage: "doc.on.doc",
                    helpText: l10n.computeCopySSHAddressHelp
                ) {
                    viewModel.copySSHAddress()
                }
            } else if phase == .failed || phase == .disabled {
                HimalayaSecondaryButton(
                    l10n.computeChannelRetrySSHAction,
                    systemImage: "arrow.triangle.2.circlepath"
                ) {
                    viewModel.retrySSHChannel()
                }
            }
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                leadingInfo
                if phase == .connected || phase == .failed || phase == .disabled {
                    actions
                }
            }
        } else {
            HStack(spacing: 10) {
                leadingInfo
                Spacer(minLength: 8)
                actions
            }
        }
    }

    @ViewBuilder
    private func cloudflareChannelRow(phase: ColabCloudflareExposurePhase) -> some View {
        let dotColor: Color = switch phase {
        case .active:
            HimalayaColor.statusGreen(isDark)
        case .starting:
            HimalayaColor.statusAmber(isDark)
        case .failed:
            HimalayaColor.statusRed(isDark)
        case .disabled, .expired:
            HimalayaColor.textTertiary(isDark).opacity(0.6)
        }

        let statusText: String = switch phase {
        case .active:
            l10n.computeChannelActiveShort
        case .starting:
            l10n.computeChannelStartingShort
        case .failed:
            l10n.computeChannelFailedShort
        case .expired:
            l10n.computeChannelExpiredShort
        case .disabled:
            l10n.computeChannelCloudflareDisabledNote
        }

        let leadingInfo = HStack(spacing: 8) {
            if phase.isInFlight {
                LeadingIndicatorSlot(
                    idleContent: .none,
                    isLoading: true,
                    isConfirmed: false,
                    checkmarkColor: HimalayaColor.statusGreen(isDark),
                    spinnerTint: HimalayaColor.statusAmber(isDark)
                )
            } else {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
            }

            Text(l10n.computeChannelCloudflareLabel)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize()

            if phase == .active, let pub = viewModel.activePublicExposure {
                Text(pub.publicURL.absoluteString)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else {
                Text(statusText)
                    .font(.system(size: 12))
                    .foregroundStyle(
                        phase == .failed
                            ? HimalayaColor.statusRed(isDark)
                            : HimalayaColor.textSecondary(isDark)
                    )
                    .lineLimit(isCompact ? 2 : 1)
                    .truncationMode(.tail)
            }
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 8) {
                leadingInfo
                if phase != .starting {
                    SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) {
                        cloudflareActionControls(phase: phase)
                    }
                }
            }
        } else {
            HStack(spacing: 10) {
                leadingInfo
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    cloudflareActionControls(phase: phase)
                }
            }
        }
    }

    @ViewBuilder
    private func cloudflareActionControls(phase: ColabCloudflareExposurePhase) -> some View {
        if phase == .active, let pub = viewModel.activePublicExposure {
            ComputePublicExposureCountdownText(
                telemetry: viewModel.telemetry,
                expiresAt: pub.expiresAt,
                l10n: l10n,
                isDark: isDark
            )
            HimalayaIconButton(
                systemImage: "doc.on.doc",
                helpText: l10n.computeCopyCloudflareURLHelp
            ) {
                viewModel.copyPublicExposureURL()
            }
            HimalayaIconButton(
                systemImage: "safari",
                helpText: l10n.computeOpenInBrowserHelp
            ) {
                NSWorkspace.shared.open(pub.publicURL)
            }
            HimalayaSecondaryButton(l10n.computeChannelRestartAction) {
                viewModel.retryOrEnableCloudflareChannel()
            }
            HimalayaSecondaryButton(l10n.computeClosePublicLink) {
                viewModel.closeCloudflareChannel()
            }
        } else if phase == .failed || phase == .expired {
            HimalayaSecondaryButton(
                l10n.computeChannelRetryCloudflareAction,
                systemImage: "arrow.clockwise"
            ) {
                viewModel.retryOrEnableCloudflareChannel()
            }
        } else if phase == .disabled {
            HimalayaSecondaryButton(
                l10n.computeChannelEnableCloudflareAction,
                systemImage: "cloud"
            ) {
                viewModel.retryOrEnableCloudflareChannel()
            }
        }
    }
}

/// Isolated 1Hz leaf view for Cloudflare exposure lifetime badge or timed countdown.
/// When `expiresAt == nil` (session-lifetime mode), renders a static badge without observing 1Hz ticks.
private struct ComputePublicExposureCountdownText: View {
    let telemetry: ComputeLiveTelemetryModel
    let expiresAt: Date?
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        if let expiresAt {
            let _ = telemetry.liveElapsedSeconds
            let remSec = max(0, Int(expiresAt.timeIntervalSinceNow))
            Text(ComputeViewModel.formatDuration(remSec))
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
        } else {
            HimalayaBadge(l10n.computeChannelCloudflareSessionBadge, tone: .neutral)
                .fixedSize()
                .help(l10n.computeChannelCloudflareSessionBadgeHelp)
        }
    }
}

private struct ComputeDriveConsentInlineBar: View {
    let viewModel: ComputeViewModel
    let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool

    var body: some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let isExpired: Bool = if case .linkExpired = viewModel.driveConsentMachine.state { true } else { false }
        let isVerifying: Bool = if case .verifyingMount = viewModel.driveConsentMachine.state { true } else { false }
        let isWaitingForLink: Bool = if case .waitingForAuthLink = viewModel.driveConsentMachine.state {
            true
        } else {
            viewModel.activeDriveChallenge == nil
        }
        let barShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        VStack(alignment: .leading, spacing: 10) {
            if isCompact {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 8) {
                        HimalayaIcon("exclamationmark.circle.fill", size: 14)
                            .foregroundStyle(amber)
                            .padding(.top, 2)
                            .accessibilityHidden(true)

                        Text(isExpired ? l10n.computeDriveConsentExpiredPrompt : l10n.computeDriveConsentPrompt)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ComputeDriveCountdownBadgeView(telemetry: telemetry, l10n: l10n, isDark: isDark)
                }
            } else {
                HStack(alignment: .top, spacing: 8) {
                    HimalayaIcon("exclamationmark.circle.fill", size: 14)
                        .foregroundStyle(amber)
                        .padding(.top, 2)
                        .accessibilityHidden(true)

                    Text(isExpired ? l10n.computeDriveConsentExpiredPrompt : l10n.computeDriveConsentPrompt)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    ComputeDriveCountdownBadgeView(telemetry: telemetry, l10n: l10n, isDark: isDark)
                }
            }

            // Outlined secondary buttons strictly prevent color collision with Alpenglow #F5A623 accent
            if isCompact {
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                    driveConsentActionButtons(
                        isExpired: isExpired,
                        isWaitingForLink: isWaitingForLink,
                        isVerifying: isVerifying
                    )
                    HimalayaSecondaryButton(l10n.computeDriveSkipContinue) {
                        viewModel.skipDriveConsentAndContinue()
                    }
                }
            } else {
                HStack(spacing: 8) {
                    driveConsentActionButtons(
                        isExpired: isExpired,
                        isWaitingForLink: isWaitingForLink,
                        isVerifying: isVerifying
                    )

                    Spacer(minLength: 4)

                    HimalayaSecondaryButton(l10n.computeDriveSkipContinue) {
                        viewModel.skipDriveConsentAndContinue()
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(amber.opacity(isDark ? 0.12 : 0.09), in: barShape)
        .overlay(barShape.strokeBorder(amber.opacity(0.32), lineWidth: 1))
    }

    @ViewBuilder
    private func driveConsentActionButtons(
        isExpired: Bool,
        isWaitingForLink: Bool,
        isVerifying: Bool
    ) -> some View {
        if isExpired {
            HimalayaSecondaryButton(l10n.computeDriveRenewLink, systemImage: "arrow.clockwise") {
                viewModel.renewDriveConsentLink()
            }
        } else {
            HimalayaSecondaryButton(
                l10n.computeDriveOpenAuthPage,
                systemImage: "arrow.up.right.square",
                isLoading: isWaitingForLink,
                isDisabled: isWaitingForLink || isVerifying
            ) {
                viewModel.openDriveAuthorizationURL()
            }
            HimalayaSecondaryButton(
                l10n.computeDriveVerifyMount,
                systemImage: "checkmark.shield",
                isLoading: isVerifying,
                isDisabled: isWaitingForLink || isVerifying
            ) {
                viewModel.confirmDriveConsentAuthorized()
            }
        }
    }
}

private struct ComputeDriveCountdownBadgeView: View {
    let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n
    let isDark: Bool

    var body: some View {
        let remaining = telemetry.driveRemainingSeconds
        Text(l10n.computeDriveAutoCancelCountdown(ComputeViewModel.formatDuration(remaining)))
            .font(.system(size: 12, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(HimalayaColor.statusAmber(isDark))
    }
}

// MARK: - GPU Sniper ("抢算力" & "定时抢卡") Standby & Progress Controls

private struct ComputeSniperStandbyRow: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool
    @Binding var isSniperPopoverPresented: Bool

    @State private var localEnabled = false

    var body: some View {
        let toggleCluster = HStack(spacing: 8) {
            Toggle(l10n.computeAutoRetryToggleLabel, isOn: $localEnabled)
                .labelsHidden()
                .toggleStyle(HimalayaSwitchToggleStyle())
                .disabled(viewModel.pipelineMachine.isBusy)

            Text(l10n.computeAutoRetryToggleLabel)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)

            HimalayaHelpPopoverTrigger(
                accessibilityLabel: l10n.computeAutoRetryToggleLabel,
                helpText: l10n.computeAutoRetryToggleLabel,
                arrowEdge: .bottom
            ) {
                Text(l10n.computeAutoRetryHelp)
                    .font(.system(size: 12))
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 260, alignment: .leading)
                    .padding(12)
            }
        }

        let scheduleTrigger = HimalayaSecondaryButton(
            l10n.computeSniperScheduleButton,
            systemImage: "clock.badge.checkmark",
            isDisabled: viewModel.pipelineMachine.isBusy
        ) {
            isSniperPopoverPresented = true
        }
        .help(l10n.computeSniperScheduleButtonHelp)
        .popover(isPresented: $isSniperPopoverPresented, arrowEdge: .bottom) {
            ComputeSniperSchedulePopover(
                viewModel: viewModel,
                l10n: l10n,
                isPresented: $isSniperPopoverPresented
            )
        }

        VStack(alignment: .leading, spacing: 8) {
            if isCompact {
                toggleCluster
                HStack(spacing: 8) {
                    if viewModel.immediateAutoRetryEnabled {
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                    Spacer(minLength: 4)
                    scheduleTrigger
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    toggleCluster
                    if viewModel.immediateAutoRetryEnabled {
                        ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                    }
                    Spacer(minLength: 8)
                    scheduleTrigger
                }
            }
        }
        .padding(.top, 2)
        .onAppear {
            localEnabled = viewModel.immediateAutoRetryEnabled
        }
        .onChange(of: viewModel.immediateAutoRetryEnabled) { _, external in
            if localEnabled != external {
                localEnabled = external
            }
        }
        .onChange(of: localEnabled) { _, next in
            guard next != viewModel.immediateAutoRetryEnabled else { return }
            viewModel.setImmediateAutoRetryEnabled(next)
            if localEnabled != viewModel.immediateAutoRetryEnabled {
                localEnabled = viewModel.immediateAutoRetryEnabled
            }
        }
    }
}

/// Inline pull-down menu for selecting the sniper probe cadence.
private struct ComputeSniperCadenceMenu: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isDark: Bool

    @State private var isHovered = false

    var body: some View {
        let currentCadence = viewModel.sniperScheduleConfig.cadence
        let labelText = l10n.computeSniperEveryCadence(currentCadence)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        Menu {
            cadenceOptionButton(.balanced, current: currentCadence)
            cadenceOptionButton(.steady, current: currentCadence)
            cadenceOptionButton(.conservative, current: currentCadence)
        } label: {
            HStack(spacing: 4) {
                Text(labelText)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(1)
                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeAutoRetryIntervalMenuHelp)
        .accessibilityLabel("\(labelText), \(l10n.computeAutoRetryIntervalMenuHelp)")
        .onHover { isHovered = $0 }
    }

    @ViewBuilder
    private func cadenceOptionButton(_ cadence: SniperCadence, current: SniperCadence) -> some View {
        let title = l10n.computeSniperEveryCadence(cadence)
        Button {
            HimalayaHaptics.snap()
            viewModel.updateSniperCadence(cadence)
        } label: {
            if current == cadence {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// Isolated 1Hz leaf view for active/armed sniper progress bar, 150ms spinner gating, and countdown line
/// so 1Hz ticks never redraw `ComputeStageCardView`.
private struct ComputeSniperProgressBlock: View {
    enum DisplayMode: Equatable {
        case armed(windowText: String)
        case waiting(reasonShort: String)
        case probing
    }

    let telemetry: ComputeLiveTelemetryModel
    let mode: DisplayMode
    let totalSeconds: Int
    let l10n: L10n
    let isDark: Bool
    let accent: Color
    let reduceMotion: Bool

    var body: some View {
        let remaining = max(0, telemetry.sniperRemainingSeconds)
        let total = max(1, totalSeconds)
        let progress: Double = switch mode {
        case .probing:
            1.0
        case .armed:
            0.08
        case .waiting:
            max(0.03, min(1.0, Double(total - remaining) / Double(total)))
        }
        let isProbing: Bool = (mode == .probing)
        let subtitle: String = switch mode {
        case .armed(let windowText):
            l10n.computeSniperArmedCountdown(
                remaining: ComputeViewModel.formatDuration(remaining),
                windowText: windowText
            )
        case .waiting(let reasonShort):
            l10n.computeAutoRetryWaitingSubtitle(
                reason: reasonShort,
                remaining: ComputeViewModel.formatDuration(remaining)
            )
        case .probing:
            l10n.computeAutoRetryAttemptingSubtitle
        }

        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(HimalayaColor.segmentedTrack(isDark))
                    .frame(height: 2)
                Capsule()
                    .fill(accent)
                    .frame(height: 2)
                    .scaleEffect(x: progress, y: 1.0, anchor: .leading)
                    .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: progress)
            }

            HStack(spacing: 8) {
                if isProbing {
                    LeadingIndicatorSlot(
                        idleContent: .none,
                        isLoading: true,
                        isConfirmed: false,
                        checkmarkColor: HimalayaColor.statusGreen(isDark),
                        spinnerTint: accent
                    )
                }
                Text(subtitle)
                    .font(.system(size: 13))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(2)
            }
        }
    }
}

/// Isolated 1Hz running meter strip observing `telemetry` directly so `liveElapsedSeconds` and
/// `liveBilledCostCU` updates only redraw changed meter cells via `.equatable()` instead of invalidating the full stage card.
private struct ComputeRunningMeterStripView: View {
    let viewModel: ComputeViewModel
    let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool

    var body: some View {
        let elapsedStr = ComputeViewModel.formatDuration(telemetry.liveElapsedSeconds)
        let costStr = String(format: "%.2f", telemetry.liveBilledCostCU)
        let vramTotal = Int((viewModel.activeMeasuredVRAMGB ?? viewModel.currentVRAMEstimate.capacityGB).rounded())
        let vramUsed = viewModel.currentVRAMEstimate.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "—"
        let remStr = viewModel.effectiveRemainingSeconds.map { ComputeViewModel.formatDuration($0) } ?? "—"

        let cells: [MeterCellData] = [
            MeterCellData(id: "elapsed", label: l10n.computeMeterElapsed, value: elapsedStr, unit: nil, showsRenew: false),
            MeterCellData(id: "cost", label: l10n.computeMeterCost, value: costStr, unit: "CU", showsRenew: false),
            MeterCellData(id: "vram", label: l10n.computeMeterVRAM, value: "\(vramUsed) / \(vramTotal)", unit: "GB", showsRenew: false),
            MeterCellData(id: "remaining", label: l10n.computeMeterRemaining, value: remStr, unit: nil, showsRenew: true)
        ]

        let columns: [GridItem] = isCompact
            ? [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)]
            : [
                GridItem(.flexible(), spacing: 14),
                GridItem(.flexible(), spacing: 14),
                GridItem(.flexible(), spacing: 14),
                GridItem(.flexible(), spacing: 14)
            ]

        let currentRenewalPhase = viewModel.renewalPhase
        let renewLabel = l10n.computeRenewAction
        let renewedLabel = l10n.computeRenewedShort
        let renewHelpLabel = l10n.computeRenew2Hours
        let onRenewAction: @MainActor @Sendable () -> Void = { [viewModel] in
            viewModel.extendActiveSessionWatchdog()
        }

        LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
            ForEach(cells) { @Sendable cell in
                ComputeMeterCellView(
                    cell: cell,
                    isDark: isDark,
                    renewalPhase: currentRenewalPhase,
                    renewLabel: renewLabel,
                    renewedLabel: renewedLabel,
                    renewHelpLabel: renewHelpLabel,
                    onRenew: onRenewAction
                )
                .equatable()
            }
        }
    }
}

// MARK: - Meter Cell & Pure-Shape VRAM Spectrum Bar

private struct MeterCellData: Identifiable, Sendable, Equatable {
    let id: String
    let label: String
    let value: String
    let unit: String?
    let showsRenew: Bool
}

private struct ComputeMeterCellView: View, Equatable {
    let cell: MeterCellData
    let isDark: Bool
    let renewalPhase: ComputeRenewalPhase
    let renewLabel: String
    let renewedLabel: String
    let renewHelpLabel: String
    let onRenew: @MainActor @Sendable () -> Void

    nonisolated init(
        cell: MeterCellData,
        isDark: Bool,
        renewalPhase: ComputeRenewalPhase,
        renewLabel: String,
        renewedLabel: String,
        renewHelpLabel: String,
        onRenew: @escaping @MainActor @Sendable () -> Void
    ) {
        self.cell = cell
        self.isDark = isDark
        self.renewalPhase = renewalPhase
        self.renewLabel = renewLabel
        self.renewedLabel = renewedLabel
        self.renewHelpLabel = renewHelpLabel
        self.onRenew = onRenew
    }

    nonisolated static func == (lhs: ComputeMeterCellView, rhs: ComputeMeterCellView) -> Bool {
        lhs.cell == rhs.cell
            && lhs.isDark == rhs.isDark
            && lhs.renewalPhase == rhs.renewalPhase
            && lhs.renewLabel == rhs.renewLabel
            && lhs.renewedLabel == rhs.renewedLabel
            && lhs.renewHelpLabel == rhs.renewHelpLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(cell.label)
                .font(.system(size: 11.5))
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .lineLimit(1)

            HStack(alignment: .center, spacing: 6) {
                Text(cell.value)
                    .font(.system(size: 19, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)

                if let unit = cell.unit {
                    Text(unit)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                }

                if cell.showsRenew {
                    Button(action: onRenew) {
                        Text(renewalPhase == .confirmed ? renewedLabel : renewLabel)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(
                                renewalPhase == .confirmed
                                    ? HimalayaColor.statusGreen(isDark)
                                    : HimalayaColor.textSecondary(isDark)
                            )
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1)
                            )
                            .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(HimalayaPressButtonStyle())
                    .help(renewHelpLabel)
                    .accessibilityLabel(renewHelpLabel)
                    .disabled(renewalPhase == .renewing)
                }
            }
            .frame(minHeight: HimalayaHitTarget.minimum, alignment: .leading)
        }
    }
}

/// 6pt VRAM spectrum bar with pure-Shape diagonal stripes when model metadata is unknown (zero Canvas).
struct ComputeVRAMSpectrumView: View {
    let estimate: ComputeVRAMEstimate
    let l10n: L10n

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var barWidth: CGFloat = 0

    private struct SpectrumSegment: Identifiable, Sendable {
        let id: String
        let ratio: Double
        let color: Color
    }

    private struct ResolvedSpectrumSegment: Identifiable, Sendable {
        let id: String
        let width: CGFloat
        let color: Color
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let barShape = RoundedRectangle(cornerRadius: 3, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            switch estimate {
            case .unknown:
                ZStack {
                    barShape.fill(HimalayaColor.segmentedTrack(isDark))
                    ComputeDiagonalStripesShape()
                        .stroke(HimalayaColor.textTertiary(isDark).opacity(0.45), lineWidth: 2)
                        .clipShape(barShape)
                }
                .frame(height: 6)

                HStack(spacing: 6) {
                    Text(l10n.computeVRAMUnknownLegend)
                        .font(.system(size: 11.5))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                    if estimate.isConservativeWorstCase {
                        Text("· \(l10n.computeVRAMConservativeNote)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                }

            case .estimated(let breakdown):
                let segments = normalizedSegments(for: breakdown, isDark: isDark)
                let segmentWidths = resolvedSegmentWidths(segments: segments, totalTrackWidth: barWidth)
                let resolvedSegments = zip(segments, segmentWidths).map { seg, width in
                    ResolvedSpectrumSegment(id: seg.id, width: width, color: seg.color)
                }

                // Measure width exclusively on the fixed outer track so inner segments can never inflate layout.
                barShape
                    .fill(HimalayaColor.segmentedTrack(isDark))
                    .frame(maxWidth: .infinity)
                    .frame(height: 6)
                    .onGeometryChange(for: CGFloat.self) { @Sendable proxy in
                        proxy.size.width
                    } action: { width in
                        let clean = width.isFinite && width > 0 ? width : 0
                        if abs(barWidth - clean) > 0.5 {
                            barWidth = clean
                        }
                    }
                    .overlay(alignment: .leading) {
                        HStack(spacing: 2) {
                            ForEach(resolvedSegments) { @Sendable segment in
                                barShape
                                    .fill(segment.color)
                                    .frame(width: segment.width, height: 6)
                            }
                        }
                        .frame(maxWidth: max(0, barWidth), alignment: .leading)
                        .clipShape(barShape)
                        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: breakdown)
                    }

                SentenceFlowLayout(horizontalSpacing: 12, lineSpacing: 4) {
                    legendChip(color: theme.accent, text: "\(l10n.computeVRAMWeights) \(String(format: "%.1f", breakdown.weightsGB)) GB", isDark: isDark)
                    legendChip(color: theme.accent.opacity(0.55), text: "\(l10n.computeVRAMContext) \(String(format: "%.1f", breakdown.kvCacheGB)) GB", isDark: isDark)
                    legendChip(color: HimalayaColor.textTertiary(isDark).opacity(0.7), text: "\(l10n.computeVRAMSystem) \(String(format: "%.1f", breakdown.systemOverheadGB)) GB", isDark: isDark)
                    if breakdown.fits {
                        legendChip(color: HimalayaColor.segmentedTrack(isDark), text: "\(l10n.computeVRAMFree) \(String(format: "%.1f", breakdown.freeGB)) GB", isDark: isDark)
                    } else {
                        Text("\(l10n.computeVRAMOverflow) \(String(format: "%.1f", breakdown.overflowGB)) GB")
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(HimalayaColor.statusRed(isDark))
                    }
                    if breakdown.isConservativeWorstCase {
                        Text(l10n.computeVRAMConservativeNote)
                            .font(.system(size: 11.5))
                            .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                }
            }
        }
    }

    private func normalizedSegments(for breakdown: ComputeVRAMBreakdown, isDark: Bool) -> [SpectrumSegment] {
        let capGB = breakdown.capacityGB.isFinite && breakdown.capacityGB > 0 ? breakdown.capacityGB : 0
        let reqGB = breakdown.requiredGB.isFinite && breakdown.requiredGB > 0 ? breakdown.requiredGB : 0
        let wGB = breakdown.weightsGB.isFinite && breakdown.weightsGB > 0 ? breakdown.weightsGB : 0
        let kGB = breakdown.kvCacheGB.isFinite && breakdown.kvCacheGB > 0 ? breakdown.kvCacheGB : 0
        let sGB = breakdown.systemOverheadGB.isFinite && breakdown.systemOverheadGB > 0 ? breakdown.systemOverheadGB : 0
        let oGB = !breakdown.fits && breakdown.overflowGB.isFinite && breakdown.overflowGB > 0 ? breakdown.overflowGB : 0

        let denom = max(1.0, max(capGB, reqGB))
        // When overflowing (`fits == false`), scale in-capacity segments to `capGB / reqGB` and
        // allocate `oGB / reqGB` to the overflow segment so total ratio sum never exceeds `1.0`.
        let inCapacityScale = breakdown.fits ? 1.0 : max(0.0, min(1.0, capGB / denom))

        var segments: [SpectrumSegment] = []
        let wRatio = max(0.0, min(1.0, (wGB / denom) * inCapacityScale))
        if wRatio > 0 {
            segments.append(SpectrumSegment(id: "weights", ratio: wRatio, color: theme.accent))
        }
        let kRatio = max(0.0, min(1.0, (kGB / denom) * inCapacityScale))
        if kRatio > 0 {
            segments.append(SpectrumSegment(id: "kv", ratio: kRatio, color: theme.accent.opacity(0.55)))
        }
        let sRatio = max(0.0, min(1.0, (sGB / denom) * inCapacityScale))
        if sRatio > 0 {
            segments.append(SpectrumSegment(id: "system", ratio: sRatio, color: HimalayaColor.textTertiary(isDark).opacity(0.70)))
        }
        let oRatio = max(0.0, min(1.0, oGB / denom))
        if oRatio > 0 {
            segments.append(SpectrumSegment(id: "overflow", ratio: oRatio, color: HimalayaColor.statusRed(isDark)))
        }
        return segments
    }

    private func resolvedSegmentWidths(segments: [SpectrumSegment], totalTrackWidth: CGFloat) -> [CGFloat] {
        guard !segments.isEmpty, totalTrackWidth.isFinite, totalTrackWidth > 0 else {
            return Array(repeating: 0, count: segments.count)
        }
        let spacing: CGFloat = 2
        let totalGap = CGFloat(max(0, segments.count - 1)) * spacing
        let usableWidth = max(0, totalTrackWidth - totalGap)
        guard usableWidth > 0 else {
            return Array(repeating: 0, count: segments.count)
        }

        let rawWidths = segments.map { segment -> CGFloat in
            let w = usableWidth * segment.ratio
            return w.isFinite && w > 0 ? max(min(usableWidth, 3), w) : 0
        }
        let sum = rawWidths.reduce(0, +)
        if sum > usableWidth, sum > 0 {
            let scale = usableWidth / sum
            return rawWidths.map { max(0, $0 * scale) }
        }
        return rawWidths
    }

    private func legendChip(color: Color, text: String, isDark: Bool) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
    }
}

private struct ComputeDiagonalStripesShape: Shape, Sendable {
    nonisolated init() {}

    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        var path = Path()
        let spacing: CGFloat = 8
        var x: CGFloat = -rect.height
        while x < rect.width + rect.height {
            path.move(to: CGPoint(x: x, y: rect.maxY))
            path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY))
            x += spacing
        }
        return path
    }
}

// MARK: - Inline Model Hot-Swap Feedback & Preserve-GPU Recovery Banner

private struct ComputeModelSwapBannerView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n
    let isCompact: Bool
    let isDark: Bool

    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        Group {
            switch viewModel.modelSwapMachine.state {
            case .idle:
                EmptyView()

            case .swapping(_, _, let target, let stage, let oldModelStillServing, _):
                inFlightCard(
                    target: target,
                    stage: stage,
                    oldModelStillServing: oldModelStillServing,
                    isCanceling: false,
                    shape: shape
                )

            case .canceling(_, _, let target, let oldModelStillServing, _):
                inFlightCard(
                    target: target,
                    stage: .downloading,
                    oldModelStillServing: oldModelStillServing,
                    isCanceling: true,
                    shape: shape
                )

            case .succeeded(_, _, let target):
                succeededCard(target: target, shape: shape)

            case .failed(_, _, _, let reason, let oldModelStillServing, _):
                failedRecoveryCard(
                    reason: reason,
                    oldModelStillServing: oldModelStillServing,
                    shape: shape
                )
            }
        }
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.modelSwapMachine.state)
    }

    @ViewBuilder
    private func inFlightCard(
        target: ComputeModelSwapTarget,
        stage: ColabModelSwapMachine.Stage,
        oldModelStillServing: Bool,
        isCanceling: Bool,
        shape: RoundedRectangle
    ) -> some View {
        let accent = theme.accent
        let progress = viewModel.modelSwapProgress
        let fraction: Double = {
            if let f = progress?.fractionCompleted, f.isFinite, f > 0 {
                return min(1.0, max(0.06, f))
            }
            switch stage {
            case .downloading: return 0.16
            case .restartingServer: return 0.72
            case .healthChecking: return 0.92
            }
        }()
        let stageCaption: String = {
            if let f = progress?.fractionCompleted, f.isFinite, f > 0 {
                let pct = Int((min(1.0, max(0.0, f)) * 100).rounded())
                return "\(stageLabel(for: stage)) · \(pct)%"
            }
            return stageLabel(for: stage)
        }()
        let subtitle: String = {
            switch stage {
            case .downloading:
                if oldModelStillServing {
                    let dl = progress?.downloadedGB.map { String(format: "%.1f", $0) }
                    let tot = progress?.totalGB.map { String(format: "%.1f", $0) }
                    return l10n.computeHotSwapBannerDownloadingServing(downloadedGB: dl, totalGB: tot)
                }
                return l10n.computeHotSwapBannerDownloadingDiskReclaim
            case .restartingServer:
                return l10n.computeHotSwapBannerRestartingServer
            case .healthChecking:
                return l10n.computeHotSwapBannerHealthChecking
            }
        }()

        VStack(alignment: .leading, spacing: 10) {
            if isCompact {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        LeadingIndicatorSlot(
                            idleContent: .none,
                            isLoading: true,
                            isConfirmed: false,
                            checkmarkColor: HimalayaColor.statusGreen(isDark),
                            spinnerTint: accent
                        )
                        Text(l10n.computeHotSwapBannerSwappingTitle(model: target.displayName))
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                    }
                    HStack(spacing: 8) {
                        Text(stageCaption)
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(accent)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(
                            isCanceling ? l10n.computeHotSwapCancelingLabel : l10n.computeHotSwapCancelAction
                        ) {
                            viewModel.cancelModelHotSwap()
                        }
                        .disabled(isCanceling)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 10) {
                    LeadingIndicatorSlot(
                        idleContent: .none,
                        isLoading: true,
                        isConfirmed: false,
                        checkmarkColor: HimalayaColor.statusGreen(isDark),
                        spinnerTint: accent
                    )
                    Text(l10n.computeHotSwapBannerSwappingTitle(model: target.displayName))
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    Text(stageCaption)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .fixedSize()

                    HimalayaSecondaryButton(
                        isCanceling ? l10n.computeHotSwapCancelingLabel : l10n.computeHotSwapCancelAction
                    ) {
                        viewModel.cancelModelHotSwap()
                    }
                    .disabled(isCanceling)
                }
            }

            // 3pt Pure-Shape Determinate Progress Bar (DisplayLink-Safe, Zero GeometryReader)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(HimalayaColor.segmentedTrack(isDark))
                    .frame(height: 3)
                Capsule()
                    .fill(accent)
                    .frame(height: 3)
                    .scaleEffect(x: fraction, y: 1.0, anchor: .leading)
                    .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: fraction)
            }

            Text(subtitle)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(isDark ? 0.10 : 0.06), in: shape)
        .overlay(shape.strokeBorder(accent.opacity(0.24), lineWidth: 1))
    }

    @ViewBuilder
    private func succeededCard(target: ComputeModelSwapTarget, shape: RoundedRectangle) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        HStack(alignment: .center, spacing: 10) {
            LeadingIndicatorSlot(
                idleContent: .none,
                isLoading: false,
                isConfirmed: true,
                checkmarkSize: 13,
                checkmarkColor: green
            )
            Text(l10n.computeHotSwapBannerSucceeded(model: target.displayName))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HimalayaColor.textPrimary(isDark))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(green.opacity(isDark ? 0.12 : 0.08), in: shape)
        .overlay(shape.strokeBorder(green.opacity(0.28), lineWidth: 1))
    }

    @ViewBuilder
    private func failedRecoveryCard(
        reason: ColabModelSwapMachine.FailureReason,
        oldModelStillServing: Bool,
        shape: RoundedRectangle
    ) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let toneColor = oldModelStillServing ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark)
        let summary = l10n.computeHotSwapFailureSummary(reason)
        let diagnosticLabel = viewModel.isDiagnosticBundleCopied
            ? l10n.computeDiagnosticBundleCopiedShort
            : l10n.computeCopyDiagnosticBundleAction
        let pillShape = Capsule()

        let details = viewModel.modelSwapLastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetails = (details?.isEmpty == false)
        let showPickSmaller = (reason == .serverStartOrOOMFailed || reason == .vramOverflow)

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(green)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(l10n.computeHotSwapGPUPreservedPill)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(green)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(green.opacity(isDark ? 0.14 : 0.10), in: pillShape)
                    .overlay(pillShape.strokeBorder(green.opacity(0.28), lineWidth: 1))

                    Spacer(minLength: 4)
                }

                // Render `summary` ONCE: either inside `HimalayaErrorCardView` (when details exist) or directly here.
                if !hasDetails {
                    Text(summary)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(
                    oldModelStillServing
                        ? l10n.computeHotSwapFailedOldStillServingBody
                        : l10n.computeHotSwapFailedOldStoppedBody
                )
                .font(.system(size: 12))
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .fixedSize(horizontal: false, vertical: true)
            }

            if let details, !details.isEmpty {
                HimalayaErrorCardView(
                    summary: summary,
                    details: details,
                    showDetailsLabel: l10n.showDetails,
                    hideDetailsLabel: l10n.hideDetails,
                    copyHelpText: l10n.copyError
                )
            }

            SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                if oldModelStillServing {
                    if reason == .missingHFToken {
                        HimalayaPrimaryButton(
                            l10n.computeHotSwapConfigureTokenLink,
                            systemImage: "key.fill"
                        ) {
                            viewModel.openConfigCenter(pane: .keysAndPublic)
                        }
                        HimalayaSecondaryButton(
                            l10n.computeHotSwapRetryAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retryFailedModelSwap()
                        }
                    } else {
                        HimalayaPrimaryButton(
                            l10n.computeHotSwapRetryAction,
                            systemImage: "arrow.triangle.2.circlepath"
                        ) {
                            viewModel.retryFailedModelSwap()
                        }
                    }
                    HimalayaSecondaryButton(l10n.computeHotSwapChooseOtherAction) {
                        viewModel.sendUXEvent(.openPopover(.hotSwapModel))
                    }
                    HimalayaSecondaryButton(
                        diagnosticLabel,
                        systemImage: "doc.on.clipboard",
                        isConfirmed: viewModel.isDiagnosticBundleCopied
                    ) {
                        viewModel.copyDiagnosticBundle(l10n: l10n)
                    }
                    HimalayaSecondaryButton(l10n.computeHotSwapDismissFailureAction) {
                        viewModel.dismissModelSwapFailure()
                    }
                } else {
                    if viewModel.modelSwapMachine.canRestorePreviousModel {
                        HimalayaPrimaryButton(
                            l10n.computeHotSwapRestorePreviousAction,
                            systemImage: "arrow.uturn.backward"
                        ) {
                            viewModel.restorePreviousModelAfterSwapFailure()
                        }
                    }
                    if reason == .missingHFToken {
                        HimalayaSecondaryButton(
                            l10n.computeHotSwapConfigureTokenLink,
                            systemImage: "key.fill"
                        ) {
                            viewModel.openConfigCenter(pane: .keysAndPublic)
                        }
                    }
                    HimalayaSecondaryButton(
                        showPickSmaller ? l10n.computeHotSwapPickSmallerAction : l10n.computeHotSwapChooseOtherAction,
                        systemImage: "arrow.triangle.2.circlepath"
                    ) {
                        viewModel.sendUXEvent(.openPopover(.hotSwapModel))
                    }
                    HimalayaSecondaryButton(
                        diagnosticLabel,
                        systemImage: "doc.on.clipboard",
                        isConfirmed: viewModel.isDiagnosticBundleCopied
                    ) {
                        viewModel.copyDiagnosticBundle(l10n: l10n)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(toneColor.opacity(isDark ? 0.10 : 0.06), in: shape)
        .overlay(shape.strokeBorder(toneColor.opacity(0.28), lineWidth: 1))
    }

    private func stageLabel(for stage: ColabModelSwapMachine.Stage) -> String {
        switch stage {
        case .downloading:
            return l10n.computeHotSwapStageDownloading
        case .restartingServer:
            return l10n.computeHotSwapStageRestarting
        case .healthChecking:
            return l10n.computeHotSwapStageHealthChecking
        }
    }
}
