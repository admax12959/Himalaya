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

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = colorSchemeContrast == .increased
        let stageShape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let cardPadding: CGFloat = isCompact ? 16 : 28
        let isStandbyIdle = (viewModel.pipelineMachine.state == .idle && viewModel.sniperMachine.state == .idle)
        let idleReadiness: ComputeSlotStageReadiness? = isStandbyIdle ? viewModel.selectedSlotStageReadiness : nil

        VStack(alignment: .leading, spacing: 0) {
            stageHeader(isDark: isDark)

            stageBody(isDark: isDark, idleEstimate: idleReadiness?.vramEstimate)
                .padding(.top, 20)
                .padding(.bottom, 22)
                .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.pipelineMachine.state)

            Spacer(minLength: 8)

            if showsStageFooter {
                HimalayaRowDivider()
                stageFooter(isDark: isDark, idleReadiness: idleReadiness)
                    .frame(minHeight: HimalayaControlHeight.standard)
                    .padding(.top, 16)
            }
        }
        .padding(cardPadding)
        .frame(maxWidth: .infinity, minHeight: isCompact ? 360 : 400, alignment: .topLeading)
        .background(HimalayaColor.cardSurface(isDark), in: stageShape)
        .overlay(stageShape.strokeBorder(HimalayaColor.borderSubtle(isDark, increasedContrast: increasedContrast), lineWidth: 1).allowsHitTesting(false))
        .overlay(alignment: .top) {
            Rectangle().fill(HimalayaColor.topSpecular(isDark)).frame(height: 1).padding(.horizontal, 24).allowsHitTesting(false)
        }
    }

    // MARK: - Stage Header

    private func stageHeader(isDark: Bool) -> some View {
        let recipeOptions: [HimalayaSegmentedOption<ComputeRecipe>] = [
            HimalayaSegmentedOption(.llm, title: l10n.computeRecipeLLM),
            HimalayaSegmentedOption(.comfyui, title: l10n.computeRecipeComfyUI),
            HimalayaSegmentedOption(.notebook, title: l10n.computeRecipeNotebook)
        ]
        let isRecipeLocked = viewModel.pipelineMachine.isBusy || viewModel.sniperMachine.state.isActive
        let billingTruth = resolvedBillingTruth(isDark: isDark)

        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 12, spacerMinLength: 12) {
            HimalayaSegmentedControl(options: recipeOptions, selection: $viewModel.selectedRecipe)
                .disabled(isRecipeLocked)
                .help(isRecipeLocked ? l10n.computeRecipeLockedSlotHelp : l10n.computeRecipeSwitchHelp)
        } trailing: {
            if let billingTruth {
                HStack(spacing: 7) {
                    Circle().fill(billingTruth.0).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(billingTruth.1).font(.system(size: 12, weight: .medium)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(minHeight: isCompact ? nil : 34)
    }

    private func resolvedBillingTruth(isDark: Bool) -> (Color, String)? {
        let rateStr = String(format: "%.1f", viewModel.currentRateCUPerHour)
        switch viewModel.pipelineMachine.state {
        case .ready:
            return (HimalayaColor.statusGreen(isDark), "\(l10n.computeTruthBillingLivePrefix) · \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .channelUnavailable:
            return (HimalayaColor.statusAmber(isDark), "\(l10n.computeTruthChannelUnavailable) · \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .workloadFailed(_, _, let reason, _):
            let truthLabel = (reason == .driveMountTimedOut) ? l10n.computeTruthDriveTimedOut : l10n.computeTruthWorkloadFailed
            return (HimalayaColor.statusAmber(isDark), "\(truthLabel) · \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .recoveringTunnel:
            return (HimalayaColor.statusAmber(isDark), l10n.computeTruthReconnecting)
        case .mountingDrive, .bootstrapping, .exposing, .reattaching, .windingDown, .canceling(_, .newRunBilled):
            return (theme.accent, "\(l10n.computeTruthBillingApproxPrefix) \(rateStr) \(l10n.computeCUPerHourUnit)")
        case .parkedForShuttle(_, let keepaliveActive, _):
            return (theme.accent, keepaliveActive ? l10n.computeTruthShuttleKeepalive : l10n.computeTruthShuttleOffline)
        case .handedOff(_, let toDevice, _):
            let displayDevice = toDevice.isEmpty ? l10n.computeShuttleOtherMacFallback : toDevice
            return (HimalayaColor.textTertiary(isDark), l10n.computeTruthHandedOff(device: displayDevice))
        case .idle, .sessionLost, .failed, .preflight, .allocating, .receipt,
             .canceling(_, .newRunPreBilling), .canceling(_, .inFlightAllocation), .canceling(_, .reattachDetachment):
            return nil
        }
    }

    // MARK: - Stage Body (5 Unified Morphing States)

    @ViewBuilder
    private func stageBody(isDark: Bool, idleEstimate: ComputeVRAMEstimate?) -> some View {
        switch viewModel.pipelineMachine.state {
        case .idle:
            let sniperState = viewModel.sniperMachine.state
            if sniperState.isArmed {
                armedSniperBody(sniperState: sniperState, isDark: isDark)
            } else if sniperState.isWaiting || sniperState.isProbing {
                activeSniperBody(reason: nil, sniperState: sniperState, isDark: isDark)
            } else if case .stopped(let stopReason) = sniperState, stopReason != .acquired && stopReason != .cancelled {
                stoppedSniperStandbyBody(stopReason: stopReason, isDark: isDark)
            } else {
                let estimate = idleEstimate ?? viewModel.currentVRAMEstimate
                VStack(alignment: .leading, spacing: 18) {
                    ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .editable, isCompact: isCompact, precomputedEstimate: estimate)
                    ComputeVRAMSpectrumView(estimate: estimate, l10n: l10n, isFetchingMetadata: viewModel.isFetchingCurrentModelMetadata)
                    ComputeSniperStandbyRow(viewModel: viewModel, l10n: l10n, isCompact: isCompact, isDark: isDark)
                }
            }
        case .preflight, .allocating, .mountingDrive, .bootstrapping, .exposing, .reattaching, .canceling:
            VStack(alignment: .leading, spacing: 18) {
                ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .progress(activeStep: resolvedProgressStep()), isCompact: isCompact)
                ComputeStartingProgressBlockView(viewModel: viewModel, telemetry: viewModel.telemetry, l10n: l10n, isCompact: isCompact, isDark: isDark, accent: theme.accent, reduceMotion: reduceMotion)
            }
        case .workloadFailed(_, _, let reason, let afterBootstrap):
            workloadFailedBody(reason: reason, afterBootstrap: afterBootstrap, isDark: isDark)
        case .ready, .recoveringTunnel:
            runningBody(isDark: isDark)
        case .channelUnavailable:
            channelUnavailableBody(isDark: isDark)
        case .parkedForShuttle(_, let keepaliveActive, _):
            shuttleParkedBody(keepaliveActive: keepaliveActive, isDark: isDark)
        case .handedOff(_, let toDeviceName, _):
            shuttleHandedOffBody(toDeviceName: toDeviceName, isDark: isDark)
        case .windingDown(_, _, let saveToDrive):
            HStack(spacing: 10) {
                LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                Text(saveToDrive ? l10n.computeWindingDownSaving : l10n.computeWindingDownStopping)
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
            }
            .padding(.vertical, 12)
        case .receipt(_, let durationSeconds, let costCU, _):
            receiptBody(durationSeconds: durationSeconds, costCU: costCU, isDark: isDark)
        case .sessionLost(_, _, let costCU):
            sessionLostBody(costCU: costCU, isDark: isDark)
        case .failed(let reason):
            failedBody(reason: reason, isDark: isDark)
        }
    }

    // MARK: Running & Channel-Unavailable States

    private func runningBody(isDark: Bool) -> some View {
        let isRecovering: Bool = if case .recoveringTunnel = viewModel.pipelineMachine.state { true } else { false }
        let isReadyConfirmed = viewModel.pipelineMachine.isReadyConfirmationActive && !isRecovering
        let isCopyConfirmed = viewModel.activeHitstopPhase.isCopyConfirmed
        let accessURL = viewModel.effectiveAccessURLString
        let isCFPrimary = viewModel.isUsingCloudflareAsPrimaryEndpoint
        let heroKicker: String = isCFPrimary
            ? (isReadyConfirmed ? l10n.computeRunningCloudflareReadyKicker : l10n.computeRunningCloudflareActiveKicker)
            : (isReadyConfirmed ? l10n.computeRunningReadyKicker : l10n.computeRunningLocalKicker)

        return VStack(alignment: .leading, spacing: 18) {
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
            if viewModel.isBalanceFloorWarningActive && viewModel.guardsConfig.balanceFloorCU > 0 {
                balanceFloorWarningCallout(isDark: isDark)
            }
            if viewModel.modelSwapMachine.state != .idle {
                ComputeModelSwapBannerView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, isDark: isDark)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    if isReadyConfirmed {
                        HimalayaIcon("checkmark.circle.fill", size: 12).foregroundStyle(HimalayaColor.statusGreen(isDark)).accessibilityHidden(true)
                    }
                    Text(heroKicker)
                        .font(.system(size: 12, weight: (isReadyConfirmed || isCFPrimary) ? .semibold : .regular))
                        .foregroundStyle(isReadyConfirmed ? HimalayaColor.statusGreen(isDark) : (isCFPrimary ? theme.accent : HimalayaColor.textTertiary(isDark)))
                    if viewModel.wasAcquiredBySniper && isReadyConfirmed {
                        HStack(spacing: 4) {
                            LeadingIndicatorSlot(idleContent: .none, isLoading: false, isConfirmed: true, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                            Text(l10n.computeSniperAcquiredBadge).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(HimalayaColor.statusGreen(isDark))
                        }
                        .padding(.leading, 4)
                    }
                }
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 12) {
                    Text(accessURL)
                        .font(.system(size: isCompact ? 20 : 26, weight: .medium, design: .monospaced)).monospacedDigit()
                        .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        .opacity(isRecovering ? HimalayaOpacity.disabled : 1.0)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: isRecovering)
                } trailing: {
                    heroAddressActions(isCopyConfirmed: isCopyConfirmed, isRecovering: isRecovering)
                }
            }

            if viewModel.effectiveExecutionConfig.recipe == .llm {
                codingAgentsRunningRow(isRecovering: isRecovering, isDark: isDark)
            }
            ComputeRunningMeterStripView(viewModel: viewModel, telemetry: viewModel.telemetry, l10n: l10n, isCompact: isCompact, isDark: isDark)
            runtimeTelemetryStrip(isDark: isDark)
            ComputeDualChannelPanelView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, isDark: isDark)
        }
    }

    @ViewBuilder
    private func runtimeTelemetryStrip(isDark: Bool) -> some View {
        let regionText = viewModel.activeRuntimeRegion?.displayLabel(preferChinese: l10n.prefersChineseCities)
        let tokText: String? = viewModel.activeMeasuredTokPerSec.flatMap { ($0.isFinite && $0 > 0) ? String(format: "%.1f tok/s", $0) : nil }
        let ctxText: String? = viewModel.activeActualContextWindow.flatMap { $0 > 0 ? l10n.computeTelemetryContextShort(tokens: $0) : nil }
        let calibratedText: String? = viewModel.isCurrentRateCalibrated ? l10n.computeTelemetryCalibratedRateBadge(rate: viewModel.currentRateCUPerHour) : nil

        if regionText != nil || tokText != nil || ctxText != nil || calibratedText != nil {
            SentenceFlowLayout(horizontalSpacing: 10, lineSpacing: 6) {
                if let regionText {
                    telemetryMetaChip(symbol: "globe", text: regionText, isDark: isDark)
                }
                if let tokText {
                    telemetryMetaChip(symbol: "gauge.with.dots.needle.67percent", text: tokText, isDark: isDark)
                }
                if let ctxText {
                    telemetryMetaChip(symbol: "text.alignleft", text: ctxText, isDark: isDark)
                }
                if let calibratedText {
                    telemetryMetaChip(symbol: "waveform.path.ecg", text: calibratedText, isDark: isDark)
                        .help(l10n.computeTelemetryCalibratedRateHelp)
                }
            }
        }
    }

    private func telemetryMetaChip(symbol: String, text: String, isDark: Bool) -> some View {
        HStack(spacing: 5) {
            HimalayaIcon(symbol, size: 11)
                .foregroundStyle(HimalayaColor.textTertiary(isDark))
                .accessibilityHidden(true)
            Text(text)
                .font(.system(size: 11.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(HimalayaColor.segmentedTrack(isDark).opacity(0.60), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func shuttleParkedBody(keepaliveActive: Bool, isDark: Bool) -> some View {
        let tint = theme.accent
        return VStack(alignment: .leading, spacing: 16) {
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
            ComputeTintedCallout(tint: tint, isDark: isDark, borderOpacity: 0.28) {
                HStack(alignment: .top, spacing: 10) {
                    HimalayaIcon(keepaliveActive ? "heart.text.square.fill" : "moon.zzz.fill", size: 16)
                        .foregroundStyle(tint)
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(keepaliveActive ? l10n.computeShuttleParkedKeepaliveTitle : l10n.computeShuttleParkedOfflineTitle)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(keepaliveActive ? l10n.computeShuttleParkedKeepaliveBody : l10n.computeShuttleParkedOfflineBody)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            runtimeTelemetryStrip(isDark: isDark)
        }
    }

    private func shuttleHandedOffBody(toDeviceName: String, isDark: Bool) -> some View {
        let displayDevice = toDeviceName.isEmpty ? l10n.computeShuttleOtherMacFallback : toDeviceName
        let tint = HimalayaColor.textSecondary(isDark)
        return VStack(alignment: .leading, spacing: 16) {
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
            ComputeTintedCallout(tint: tint, isDark: isDark, fillOpacityDark: 0.10, fillOpacityLight: 0.05, borderOpacity: 0.24) {
                HStack(alignment: .top, spacing: 10) {
                    HimalayaIcon("laptopcomputer.and.arrow.down", size: 16)
                        .foregroundStyle(HimalayaColor.textSecondary(isDark))
                        .padding(.top, 1)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.computeShuttleHandedOffTitle(device: displayDevice))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                        Text(l10n.computeShuttleHandedOffBody)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            runtimeTelemetryStrip(isDark: isDark)
        }
    }

    private func balanceFloorWarningCallout(isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        return ComputeTintedCallout(tint: amber, isDark: isDark, verticalPadding: 10, borderOpacity: 0.30) {
            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 14).foregroundStyle(amber).padding(.top, 1).accessibilityHidden(true)
                Text(l10n.computeBalanceFloorWarningBanner(floor: viewModel.guardsConfig.balanceFloorCU))
                    .font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func workloadFailedBody(reason: ColabPipelineFailureReason, afterBootstrap: Bool, isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let presentation = viewModel.resolvedFailureErrorPresentation(for: reason, l10n: l10n)
        let bannerTitle = (reason == .driveMountTimedOut) ? l10n.computeWorkloadFailedDriveTitle : l10n.computeWorkloadFailedBannerTitle
        let bodyText: String = if reason == .driveMountTimedOut {
            afterBootstrap ? l10n.computeWorkloadFailedDriveAfterBootstrapBody : l10n.computeWorkloadFailedDriveBody
        } else {
            l10n.computeWorkloadFailedBannerBody
        }
        return VStack(alignment: .leading, spacing: 16) {
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
            if viewModel.isBalanceFloorWarningActive && viewModel.guardsConfig.balanceFloorCU > 0 {
                balanceFloorWarningCallout(isDark: isDark)
            }
            ComputeTintedCallout(tint: amber, isDark: isDark, borderOpacity: 0.30) {
                HStack(alignment: .top, spacing: 10) {
                    HimalayaIcon("checkmark.shield.fill", size: 16).foregroundStyle(amber).padding(.top, 1).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bannerTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                        Text(bodyText).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            ComputeRunningMeterStripView(viewModel: viewModel, telemetry: viewModel.telemetry, l10n: l10n, isCompact: isCompact, isDark: isDark)
            if reason != .driveMountTimedOut && viewModel.effectiveExecutionConfig.recipe == .llm {
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
                    HStack(spacing: 4) {
                        Text(l10n.computeContextLengthLabel)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(1)
                        HimalayaHelpPopoverTrigger(
                            accessibilityLabel: l10n.computeContextLengthLabel,
                            helpText: l10n.computeContextLengthLabel,
                            arrowEdge: .bottom
                        ) {
                            Text(l10n.computeContextLengthHelp)
                                .font(.system(size: 12))
                                .foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: 248, alignment: .leading)
                                .padding(12)
                        }
                    }
                } trailing: {
                    ComputeContextLengthSegmentedControl(selection: $viewModel.draftContextLength, l10n: l10n, isDisabled: false)
                }
            }
            HimalayaErrorCardView(summary: presentation.summary, details: presentation.details, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
            HStack { ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n); Spacer(minLength: 0) }
        }
    }

    private func workloadFailedFooter(reason: ColabPipelineFailureReason, afterBootstrap: Bool) -> some View {
        let retryBlockedByInvalidArgs = !viewModel.isExtraLlamaArgsValid
        let retryCluster = SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
            if reason == .driveMountTimedOut {
                let skipLabel = afterBootstrap ? l10n.computeWorkloadSkipDriveConnectAction : l10n.computeWorkloadSkipDriveDeployAction
                HimalayaPrimaryButton(l10n.computeWorkloadRetryDriveAction, systemImage: "arrow.clockwise") { viewModel.retryFailedWorkload() }
                HimalayaSecondaryButton(skipLabel, systemImage: "play.fill", isDisabled: !afterBootstrap && retryBlockedByInvalidArgs) { viewModel.skipDriveAndRetryBootstrap() }
            } else {
                HimalayaPrimaryButton(l10n.computeWorkloadRetryDeployAction, systemImage: "arrow.clockwise", isDisabled: retryBlockedByInvalidArgs) { viewModel.retryFailedWorkload() }
            }
        }
        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 8) {
            retryCluster
        } trailing: {
            HimalayaDestructiveButton(l10n.computeStopAndReleaseGPUAction, systemImage: "stop.fill", prominence: .subtle, fullWidth: isCompact) {
                viewModel.presentStopConfirmation()
            }
        }
    }

    private func channelUnavailableBody(isDark: Bool) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let errorDetails = viewModel.resolvedChannelUnavailableErrorDetails(l10n: l10n)
        return VStack(alignment: .leading, spacing: 16) {
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
            if viewModel.isBalanceFloorWarningActive && viewModel.guardsConfig.balanceFloorCU > 0 {
                balanceFloorWarningCallout(isDark: isDark)
            }
            if viewModel.modelSwapMachine.state != .idle {
                ComputeModelSwapBannerView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, isDark: isDark)
            }
            ComputeTintedCallout(tint: green, isDark: isDark, borderOpacity: 0.30) {
                HStack(alignment: .top, spacing: 10) {
                    HimalayaIcon("checkmark.shield.fill", size: 16).foregroundStyle(green).padding(.top, 1).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.computeChannelUnavailableBannerTitle).font(.system(size: 14, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                        Text(l10n.computeChannelUnavailableBannerBody).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            ComputeRunningMeterStripView(viewModel: viewModel, telemetry: viewModel.telemetry, l10n: l10n, isCompact: isCompact, isDark: isDark)
            ComputeDualChannelPanelView(viewModel: viewModel, l10n: l10n, isCompact: isCompact, isDark: isDark)
            if let errorDetails {
                HimalayaErrorCardView(summary: viewModel.resolvedChannelUnavailableErrorSummary(l10n: l10n), details: errorDetails, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
            }
        }
    }

    private func channelUnavailableFooter(isDark: Bool) -> some View {
        let cfFailed = viewModel.tunnelMachine.state.cloudflarePhase == .failed
            || viewModel.tunnelMachine.state.cloudflarePhase == .expired
            || viewModel.effectiveExecutionConfig.enableCloudflareTunnel
        let recoveryCluster = SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
            if cfFailed {
                HimalayaPrimaryButton(l10n.computeChannelRetryCloudflareAction, systemImage: "cloud") { viewModel.retryOrEnableCloudflareChannel() }
                HimalayaSecondaryButton(l10n.computeChannelRetrySSHAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.forceReconnectNow() }
            } else {
                HimalayaPrimaryButton(l10n.computeChannelRetrySSHAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.forceReconnectNow() }
                HimalayaSecondaryButton(l10n.computeChannelEnableCloudflareAction, systemImage: "cloud") { viewModel.retryOrEnableCloudflareChannel() }
            }
            ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n)
            HimalayaSecondaryButton(l10n.computeOpenProxySettings, action: onOpenProxySettings)
        }
        let trailingActions = HStack(spacing: 8) {
            HimalayaDestructiveButton(l10n.computeStopAndReleaseGPUAction, systemImage: "stop.fill", prominence: .subtle, fullWidth: isCompact) {
                viewModel.presentStopConfirmation()
            }
            if viewModel.canHotSwapModelInCurrentState {
                HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                    Button(l10n.computeHotSwapMenuAction) { viewModel.openModelBrowser(isHotSwap: true) }.disabled(viewModel.isModelHotSwapInFlight)
                    Divider()
                    Button(l10n.computeCopyDiagnosticBundleAction) { viewModel.copyDiagnosticBundle(l10n: l10n) }
                    Button(l10n.computeViewLogsAction, action: onOpenLogs)
                }
            }
        }
        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 8) { recoveryCluster } trailing: { trailingActions }
    }

    @ViewBuilder
    private func heroAddressActions(isCopyConfirmed: Bool, isRecovering: Bool) -> some View {
        HStack(spacing: 8) {
            if viewModel.effectiveExecutionConfig.recipe == .llm {
                HimalayaPrimaryButton(isCopyConfirmed ? l10n.computeCopiedShort : l10n.computeCopyAddress, systemImage: "doc.on.doc", isConfirmed: isCopyConfirmed, isDisabled: isRecovering) { viewModel.copyAccessAddress() }
                HimalayaSecondaryButton(l10n.computeCopyCurl, systemImage: "terminal", isDisabled: isRecovering) { viewModel.copyCurlCommand() }
            } else {
                HimalayaPrimaryButton(l10n.computeOpenInBrowser, systemImage: "safari", isDisabled: isRecovering) {
                    if let url = URL(string: viewModel.effectiveAccessURLString) { NSWorkspace.shared.open(url) }
                }
                HimalayaSecondaryButton(isCopyConfirmed ? l10n.computeCopiedShort : l10n.computeCopyAddress, systemImage: "doc.on.doc", isConfirmed: isCopyConfirmed, isDisabled: isRecovering) { viewModel.copyAccessAddress() }
            }
        }
    }

    @ViewBuilder
    private func codingAgentsRunningRow(isRecovering: Bool, isDark: Bool) -> some View {
        let isOwner = (viewModel.codingAgentOwnerSlotID == viewModel.selectedSlotID)
        let isOwnershipConfirmed = (viewModel.codingAgentOwnershipConfirmedSlotID == viewModel.selectedSlotID)
        let hasOwnershipError = (viewModel.codingAgentOwnershipErrorSlotID == viewModel.selectedSlotID)
        let ownershipErrorText = hasOwnershipError
            ? (viewModel.codingAgentOwnershipErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? l10n.computeAgentsOwnershipFailedFallback)
            : nil
        let otherOwnerAlias = !isOwner ? viewModel.codingAgentOwnerSlot?.displayAlias : nil
        let imported = viewModel.importedCodingAgents, hasImported = !imported.isEmpty
        let hasFailure = viewModel.codingAgentStatuses.values.contains { $0.phase == .failed }
        let isBusy = viewModel.codingAgentActionPhase == .importing || viewModel.codingAgentActionPhase == .cleaning

        VStack(alignment: .leading, spacing: 6) {
            if !isOwner {
                let nonOwnerSummary = otherOwnerAlias.map { l10n.computeAgentsOtherOwnerSummary(alias: $0) } ?? l10n.computeAgentsUnownedSummary
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10, spacerMinLength: 6) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(HimalayaColor.textTertiary(isDark).opacity(0.55))
                            .frame(width: 7, height: 7)
                            .accessibilityHidden(true)
                        Text(nonOwnerSummary)
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .lineLimit(isCompact ? 2 : 1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                } trailing: {
                    HimalayaSecondaryButton(
                        l10n.computeAgentsSetPrimaryOwnerAction,
                        systemImage: "arrow.left.arrow.right",
                        isDisabled: isBusy || isRecovering,
                        fullWidth: isCompact
                    ) {
                        _ = viewModel.transferCodingAgentOwnership(to: viewModel.selectedSlotID)
                    }
                }
            } else {
                let dotColor = hasImported ? HimalayaColor.statusGreen(isDark) : ((hasFailure || hasOwnershipError) ? HimalayaColor.statusAmber(isDark) : HimalayaColor.textTertiary(isDark).opacity(0.6))
                let summary = hasImported
                    ? l10n.computeAgentsImportedSummary(names: imported.map(\.displayName).joined(separator: l10n.computeListSeparator), count: imported.count)
                    : l10n.computeAgentsNoneImportedSummary

                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10, spacerMinLength: 6) {
                    HStack(spacing: 6) {
                        ComputeTokenPopoverTrigger(token: .codingAgents, arrowEdge: .bottom, viewModel: viewModel, l10n: l10n) { hovered, active, open in
                            Button(action: open) {
                                HStack(spacing: 7) {
                                    if isOwnershipConfirmed {
                                        LeadingIndicatorSlot(
                                            idleContent: .none,
                                            isLoading: false,
                                            isConfirmed: true,
                                            checkmarkSize: 11,
                                            checkmarkColor: HimalayaColor.statusGreen(isDark)
                                        )
                                    } else {
                                        Circle().fill(dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
                                    }
                                    Text(isOwnershipConfirmed ? l10n.computeAgentsPrimaryOwnerConfirmed : summary)
                                        .font(.system(size: 12.5, weight: (hasImported || isOwnershipConfirmed) ? .medium : .regular))
                                        .foregroundStyle(isOwnershipConfirmed ? HimalayaColor.statusGreen(isDark) : (hasImported ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)))
                                        .lineLimit(1).truncationMode(.tail)
                                    if !isCompact && viewModel.slots.count > 1 {
                                        Text(l10n.computeAgentsPrimaryOwnerBadge)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(HimalayaColor.statusGreen(isDark))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(HimalayaColor.statusGreen(isDark).opacity(isDark ? 0.16 : 0.10), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                    }
                                    HimalayaIcon("chevron.down", size: 9).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(HimalayaColor.segmentedTrack(isDark).opacity((hovered || active) ? 0.90 : 0.60), in: RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(HimalayaPressButtonStyle())
                            .help(l10n.computeAgentsManageAction)
                            .accessibilityLabel("\(summary), \(l10n.computeAgentsManageAction)")
                        }
                    }
                } trailing: {
                    if hasImported {
                        HimalayaSecondaryButton(l10n.computeAgentsCleanupAction, isDisabled: isBusy) { viewModel.cleanupCodingAgents(agents: nil) }
                    } else {
                        HimalayaSecondaryButton(l10n.computeAgentsImportAction, isDisabled: isBusy || isRecovering || viewModel.installedCodingAgents.isEmpty) { viewModel.importSelectedCodingAgents() }
                    }
                }
            }

            if let ownershipErrorText {
                HStack(spacing: 8) {
                    HimalayaIcon("exclamationmark.triangle.fill", size: 12)
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .accessibilityHidden(true)
                    Text(ownershipErrorText)
                        .font(.system(size: 12))
                        .foregroundStyle(HimalayaColor.statusAmber(isDark))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 6)
                    HimalayaSecondaryButton(l10n.retryAction, isDisabled: isBusy || isRecovering) {
                        if isOwner {
                            viewModel.importSelectedCodingAgents()
                        } else {
                            _ = viewModel.transferCodingAgentOwnership(to: viewModel.selectedSlotID)
                        }
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    // MARK: Receipt, SessionLost, Sniper & Failed States

    private func receiptBody(durationSeconds: Int, costCU: Double, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                HimalayaIcon("checkmark.circle.fill", size: 22).foregroundStyle(HimalayaColor.statusGreen(isDark)).accessibilityHidden(true)
                Text(l10n.computeReceiptSummary(duration: ComputeViewModel.formatDuration(durationSeconds), costCU: costCU))
                    .font(.system(size: 20, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark))
            }
            if viewModel.lastStopCleanedAgentCount > 0 {
                Text(l10n.computeAgentsReceiptCleaned(viewModel.lastStopCleanedAgentCount)).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusGreen(isDark))
            }
            syncedArtifactsSavedRow(showLeadingCheck: false, isDark: isDark)
            ComputeSentenceComposerView(viewModel: viewModel, l10n: l10n, mode: .receipt, isCompact: isCompact)
        }
    }

    private func sessionLostBody(costCU: Double, isDark: Bool) -> some View {
        let savedSuffix = viewModel.lastSavedToDriveAt.map { " · \(ComputeViewModel.formatClockHHMM($0))" } ?? ""
        return VStack(alignment: .leading, spacing: 12) {
            Text(l10n.computeSessionLostTitle).font(.system(size: 22, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
            Text("\(l10n.computeMeterCost): \(String(format: "%.2f CU", costCU))\(savedSuffix)").font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
            syncedArtifactsSavedRow(showLeadingCheck: true, isDark: isDark)
            HimalayaErrorCardView(summary: l10n.computeSessionLostTitle, details: viewModel.lastErrorDetails, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
            HStack { ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n); Spacer(minLength: 0) }
        }
    }

    @ViewBuilder
    private func syncedArtifactsSavedRow(showLeadingCheck: Bool, isDark: Bool) -> some View {
        if viewModel.sessionSyncedArtifactsCount > 0 {
            let bytesText = ComputeViewModel.formatByteCount(viewModel.sessionSyncedArtifactsBytes)
            HStack(spacing: 10) {
                if showLeadingCheck {
                    HimalayaIcon("checkmark.circle.fill", size: 13).foregroundStyle(HimalayaColor.statusGreen(isDark)).accessibilityHidden(true)
                }
                Text(l10n.computeArtifactSyncSavedBanner(viewModel.sessionSyncedArtifactsCount, sizeText: bytesText))
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusGreen(isDark))
                if showLeadingCheck { Spacer(minLength: 8) }
                HimalayaSecondaryButton(l10n.computeArtifactSyncOpenFolderAction, systemImage: "folder") { viewModel.openLocalArtifactDirectory() }
            }
        }
    }

    private var showsStageFooter: Bool {
        switch viewModel.pipelineMachine.state { case .canceling, .windingDown, .receipt: false; default: true }
    }

    private func armedSniperBody(sniperState: ComputeSniperMachine.State, isDark: Bool) -> some View {
        let gpuLabel = sniperState.currentCandidate?.accelerator.cliFlagValue ?? viewModel.draftConfig.accelerator.cliFlagValue
        let schedule: SniperWindowSchedule = if case .armed(_, let s, _, _, _, _, _, _, _) = sniperState { s } else { viewModel.sniperScheduleConfig.schedule }
        let keepAwake: Bool = if case .armed(_, _, _, _, _, let k, _, _, _) = sniperState { k } else { viewModel.sniperScheduleConfig.keepMacAwakeInWindow }
        let candidates: [SniperCandidate] = if case .armed(_, _, _, let c, _, _, _, _, _) = sniperState { c } else { viewModel.compatibleSniperLadder }
        let windowText = ComputeSniperSchedulePopover.formatWindowRange(schedule)
        let recurrenceText = l10n.computeSniperRecurrenceOption(schedule.recurrence)
        let ladderText = candidates.map(ComputeSniperSchedulePopover.formatCandidate).joined(separator: " → ")

        return VStack(alignment: .leading, spacing: 14) {
            ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 6, regularSpacing: 12) {
                Text(l10n.computeSniperArmedHeading(gpu: gpuLabel)).font(.system(size: 19, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(isCompact ? nil : 1)
            } trailing: {
                HStack(spacing: isCompact ? 8 : 6) {
                    Text("\(windowText) · \(recurrenceText)\(isCompact ? "" : " ·")").font(.system(size: 12.5)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                    ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                }
            }
            ComputeSniperProgressBlock(telemetry: viewModel.telemetry, mode: .armed(windowText: windowText), totalSeconds: max(1, viewModel.sniperScheduleConfig.cadence.baseSeconds), l10n: l10n, isDark: isDark, accent: theme.accent, reduceMotion: reduceMotion)
            HStack(spacing: 8) {
                Text(l10n.computeSniperLadderPreview(ladderText)).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                if keepAwake { Text("· \(l10n.computeSniperKeepAwakeActiveBadge)").font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)) }
            }
            .lineLimit(2)
        }
    }

    private func stoppedSniperStandbyBody(stopReason: ComputeSniperMachine.StopReason, isDark: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(resolvedSniperStoppedHeading(stopReason)).font(.system(size: 20, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
            HStack(alignment: .top, spacing: 8) {
                HimalayaIcon("exclamationmark.circle.fill", size: 14).foregroundStyle(HimalayaColor.statusAmber(isDark)).padding(.top, 2).accessibilityHidden(true)
                Text(resolvedSniperStoppedSummary(stopReason)).font(.system(size: 13)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func failedBody(reason: ColabPipelineFailureReason, isDark: Bool) -> some View {
        let sniperState = viewModel.sniperMachine.state
        if sniperState.isArmed {
            armedSniperBody(sniperState: sniperState, isDark: isDark)
        } else if sniperState.isWaiting || sniperState.isProbing {
            activeSniperBody(reason: reason, sniperState: sniperState, isDark: isDark)
        } else {
            let presentation = viewModel.resolvedFailureErrorPresentation(for: reason, l10n: l10n)
            let ctx412 = viewModel.concurrencyLimit412Context
            let is412Concurrency = (ctx412?.isLikelyConcurrencyLimit == true)
            let stoppedReason: ComputeSniperMachine.StopReason? = {
                if case .stopped(let sr) = sniperState, sr != .acquired && sr != .cancelled { return sr }
                return nil
            }()
            VStack(alignment: .leading, spacing: 14) {
                Text(stoppedReason.map(resolvedSniperStoppedHeading) ?? l10n.computeFailedTitle)
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                if let ctx412, is412Concurrency {
                    concurrencyLimit412Callout(context: ctx412, isDark: isDark)
                } else {
                    HimalayaErrorCardView(summary: presentation.summary, details: presentation.details, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
                }
                HStack { ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n); Spacer(minLength: 0) }
                if let sr = stoppedReason {
                    HStack(alignment: .top, spacing: 8) {
                        HimalayaIcon("exclamationmark.circle.fill", size: 14).foregroundStyle(HimalayaColor.statusAmber(isDark)).padding(.top, 2).accessibilityHidden(true)
                        Text(resolvedSniperStoppedSummary(sr)).font(.system(size: 12.5)).foregroundStyle(HimalayaColor.statusAmber(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if reason.supportsAutoRetry && !is412Concurrency {
                    let cadenceLabel = l10n.computeSniperCadenceShort(viewModel.sniperScheduleConfig.cadence)
                    ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
                        HStack(spacing: 8) {
                            ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                            Text(l10n.computeAutoRetryMaxLimitCaption(ComputeSniperMachine.defaultImmediateMaxAttempts))
                                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
                        }
                    } trailing: {
                        HimalayaSecondaryButton(l10n.computeAutoRetryStartButton(cadenceLabel), systemImage: "clock.arrow.circlepath", fullWidth: isCompact) {
                            viewModel.startImmediateSniper()
                        }
                    }
                }
            }
        }
    }

    private func concurrencyLimit412Callout(context: ComputeSlot412DiagnosticContext, isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let failedEmail = viewModel.accounts.first(where: { $0.id == context.accountID })?.email ?? context.accountID
        let activeCount = max(1, max(context.observedActiveAssignments ?? 0, context.localActiveSlotCountOnAccount))
        let primaryAlt = context.primarySuggestedAlternateAccount
        let secondaryAlts: [ComputeAlternateAccountActionModel] = context.suggestedAlternateAccounts.dropFirst().map { alt in
            let bal = viewModel.usageSnapshot(for: alt.id)?.balanceCU ?? alt.lastKnownBalanceCU
            return ComputeAlternateAccountActionModel(
                id: alt.id,
                title: l10n.compute412SwitchAndRetryAction(email: alt.email, balanceCU: bal)
            )
        }
        let onSwitchAndRetry: @MainActor @Sendable (String) -> Void = { [viewModel] accountID in
            viewModel.switchSlotAccountAndRetryAfter412(slotID: viewModel.selectedSlotID, toAccountID: accountID, startImmediately: true)
        }

        return ComputeTintedCallout(tint: amber, isDark: isDark, verticalPadding: 12, borderOpacity: 0.34) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 8) {
                    HimalayaIcon("exclamationmark.triangle.fill", size: 14)
                        .foregroundStyle(amber)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n.compute412ConcurrencyTitle)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(l10n.compute412ConcurrencyBody(email: failedEmail, activeCount: activeCount))
                            .font(.system(size: 12.5))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let primaryAlt {
                    let primaryBal = viewModel.usageSnapshot(for: primaryAlt.id)?.balanceCU ?? primaryAlt.lastKnownBalanceCU
                    SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                        HimalayaPrimaryButton(
                            l10n.compute412SwitchAndRetryAction(email: primaryAlt.email, balanceCU: primaryBal),
                            systemImage: "arrow.triangle.2.circlepath",
                            fullWidth: isCompact
                        ) {
                            onSwitchAndRetry(primaryAlt.id)
                        }
                        ForEach(secondaryAlts) { @Sendable alt in
                            Compute412AlternateAccountButton(title: alt.title) {
                                onSwitchAndRetry(alt.id)
                            }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l10n.compute412AddAlternateHint)
                            .font(.system(size: 12))
                            .foregroundStyle(HimalayaColor.textSecondary(isDark))
                            .fixedSize(horizontal: false, vertical: true)
                        HimalayaPrimaryButton(l10n.computeAddAccountAction, systemImage: "plus", fullWidth: isCompact) {
                            viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil)
                        }
                    }
                }
            }
        }
    }

    private func activeSniperBody(reason: ColabPipelineFailureReason?, sniperState: ComputeSniperMachine.State, isDark: Bool) -> some View {
        let gpuLabel = sniperState.currentCandidate?.accelerator.cliFlagValue ?? viewModel.effectiveExecutionConfig.accelerator.cliFlagValue
        let backoff: ComputeSniperMachine.BackoffReason? = if case .waiting(_, _, _, _, _, _, _, _, _, _, _, _, _, _, let b) = sniperState { b } else { nil }
        let mode: ComputeSniperProgressBlock.DisplayMode = sniperState.isProbing ? .probing : .waiting(reasonShort: viewModel.resolvedSniperReasonShort(for: reason, backoff: backoff, l10n: l10n))

        return VStack(alignment: .leading, spacing: 16) {
            ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 6, regularSpacing: 12) {
                Text(l10n.computeAutoRetryHeading(gpu: gpuLabel)).font(.system(size: 19, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(isCompact ? nil : 1)
            } trailing: {
                HStack(spacing: 4) {
                    Text("\(l10n.computeAutoRetryAttemptBadge(current: sniperState.currentAttempt, max: sniperState.maxAttempts)) ·")
                        .font(.system(size: isCompact ? 12.5 : 13)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                    ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                }
            }
            let waitTotalSeconds = max(1, viewModel.sniperWaitTotalSeconds > 0 ? viewModel.sniperWaitTotalSeconds : viewModel.sniperScheduleConfig.cadence.baseSeconds)
            ComputeSniperProgressBlock(telemetry: viewModel.telemetry, mode: mode, totalSeconds: waitTotalSeconds, l10n: l10n, isDark: isDark, accent: theme.accent, reduceMotion: reduceMotion)
        }
    }

    private func resolvedSniperStoppedHeading(_ reason: ComputeSniperMachine.StopReason) -> String {
        switch reason {
        case .windowExpired: l10n.computeSniperWindowExpiredHeading
        case .hardBlocked: l10n.computeSniperHardBlockedHeading
        case .exhausted, .acquired, .cancelled: l10n.computeAutoRetryExhaustedHeading
        }
    }

    private func resolvedSniperStoppedSummary(_ reason: ComputeSniperMachine.StopReason) -> String {
        switch reason {
        case .windowExpired(let n): l10n.computeSniperWindowExpiredSummary(n)
        case .exhausted(let n): l10n.computeAutoRetryExhaustedSummary(n)
        case .hardBlocked(let b): l10n.computeSniperHardBlockedSummary(b)
        case .acquired: l10n.computeSniperAcquiredBadge
        case .cancelled: l10n.computeCancelledNoCharge
        }
    }

    // MARK: - Stage Footer (CE #14: Unified Sniper Schedule Popover Trigger)

    @ViewBuilder
    private func stageFooter(isDark: Bool, idleReadiness: ComputeSlotStageReadiness?) -> some View {
        switch viewModel.pipelineMachine.state {
        case .idle:
            let sniperState = viewModel.sniperMachine.state
            if sniperState.isArmed {
                sniperScheduleEditFooter(leadingTitle: l10n.computeAutoRetryStopShort) { viewModel.cancelSniper() }
            } else if sniperState.isWaiting || sniperState.isProbing {
                activeSniperFooter(isAttempting: sniperState.isProbing)
            } else if case .stopped(let sr) = sniperState, sr != .acquired && sr != .cancelled {
                sniperScheduleEditFooter(leadingTitle: l10n.computeReturnToStandby) { viewModel.dismissStoppedSniperToIdle() }
            } else {
                let readiness = idleReadiness ?? viewModel.selectedSlotStageReadiness
                let verdict = readiness.launchGateVerdict
                let busyHint = readiness.standbyBusyAccountHint
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 12, regularSpacing: 14, spacerMinLength: 10) {
                    standbyReasonSlot(verdict: verdict, busyHint: busyHint, isDark: isDark)
                } trailing: {
                    if case .blocked(.cliToolchainUnavailable) = verdict, viewModel.isFirstRunToolchainMissing {
                        // First run: the hero CTA becomes the guided install (neutral, never a red error).
                        HimalayaPrimaryButton(l10n.toolchainInstallEllipsisAction, systemImage: "arrow.down.circle", size: .hero, fullWidth: isCompact) {
                            viewModel.openToolchainManager()
                        }
                    } else {
                        HimalayaPrimaryButton(l10n.computeStartRun, systemImage: "play.fill", size: .hero, isDisabled: verdict.isBlocked || !viewModel.isExtraLlamaArgsValid, fullWidth: isCompact) {
                            viewModel.requestStartRun()
                        }
                        .help(isCompact ? "" : "⌘↩")
                    }
                }
            }
        case .preflight, .allocating, .reattaching:
            HStack {
                Spacer()
                HimalayaSecondaryButton(l10n.computeCancelRun) { viewModel.requestCancelActiveRun() }.help("Esc")
            }
        case .mountingDrive, .bootstrapping, .exposing:
            HStack {
                Spacer()
                HimalayaDestructiveButton(l10n.computeStopAndReleaseGPUAction, systemImage: "stop.fill", prominence: .subtle) {
                    viewModel.presentStopConfirmation()
                }
            }
        case .workloadFailed(_, _, let reason, let afterBootstrap):
            workloadFailedFooter(reason: reason, afterBootstrap: afterBootstrap)
        case .canceling, .windingDown, .receipt:
            Color.clear.frame(height: 1)
        case .ready, .recoveringTunnel:
            runningFooter(isDark: isDark)
        case .channelUnavailable:
            channelUnavailableFooter(isDark: isDark)
        case .parkedForShuttle(_, let keepaliveActive, _):
            ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 10) {
                HimalayaSecondaryButton(
                    keepaliveActive ? l10n.computeShuttleSwitchOfflineAction : l10n.computeShuttleSwitchKeepaliveAction,
                    systemImage: keepaliveActive ? "moon.zzz" : "heart.text.square",
                    isLoading: viewModel.isShuttleActionInFlight,
                    isDisabled: viewModel.isShuttleActionInFlight,
                    fullWidth: isCompact
                ) {
                    viewModel.parkForShuttle(mode: keepaliveActive ? .offline : .keepalive)
                }
            } trailing: {
                HimalayaPrimaryButton(
                    l10n.computeShuttlePullBackAction,
                    systemImage: "arrow.down.left.circle.fill",
                    size: .hero,
                    isDisabled: viewModel.isShuttleActionInFlight,
                    fullWidth: isCompact
                ) {
                    viewModel.resumeOrTakeoverFromShuttle()
                }
                .help(l10n.computeShuttlePullBackHelp)
            }
        case .handedOff:
            // Carbon iron rule: NEVER render any red stop/release button in `.handedOff`!
            ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 10) {
                HimalayaSecondaryButton(l10n.computeReturnToStandby, fullWidth: isCompact) {
                    viewModel.resetFromTerminalState()
                }
            } trailing: {
                HimalayaPrimaryButton(
                    l10n.computeShuttlePullBackAction,
                    systemImage: "arrow.down.left.circle.fill",
                    size: .hero,
                    fullWidth: isCompact
                ) {
                    viewModel.resumeOrTakeoverFromShuttle()
                }
                .help(l10n.computeShuttlePullBackHelp)
            }
        case .sessionLost, .failed:
            let isSessionLost: Bool = if case .sessionLost = viewModel.pipelineMachine.state { true } else { false }
            let is412Concurrency = (viewModel.concurrencyLimit412Context?.isLikelyConcurrencyLimit == true)
            let sniperState = viewModel.sniperMachine.state
            if sniperState.isArmed {
                sniperScheduleEditFooter(leadingTitle: l10n.computeAutoRetryStopShort) {
                    if case .failed = viewModel.pipelineMachine.state { viewModel.resetFromTerminalState() } else { viewModel.cancelSniper() }
                }
            } else if sniperState.isWaiting || sniperState.isProbing {
                activeSniperFooter(isAttempting: sniperState.isProbing)
            } else if isCompact {
                VStack(alignment: .leading, spacing: 10) {
                    if is412Concurrency {
                        HimalayaSecondaryButton(l10n.computeRerunSameConfig, systemImage: "arrow.clockwise", fullWidth: true) { viewModel.rerunAfterSessionLost() }
                    } else {
                        HimalayaPrimaryButton(l10n.computeRerunSameConfig, systemImage: "arrow.clockwise", size: .hero, fullWidth: true) { viewModel.rerunAfterSessionLost() }
                    }
                    if isSessionLost {
                        HimalayaSecondaryButton(l10n.computeScanAndReattachAction, systemImage: "antenna.radiowaves.left.and.right", fullWidth: true) { viewModel.scanAndReattachAfterSessionLost() }
                    }
                    HimalayaSecondaryButton(l10n.computeReturnToStandby, fullWidth: true) { viewModel.resetFromTerminalState() }
                }
            } else {
                HStack(spacing: 10) {
                    HimalayaSecondaryButton(l10n.computeReturnToStandby) { viewModel.resetFromTerminalState() }
                    if isSessionLost {
                        HimalayaSecondaryButton(l10n.computeScanAndReattachAction, systemImage: "antenna.radiowaves.left.and.right") { viewModel.scanAndReattachAfterSessionLost() }
                    }
                    Spacer()
                    if is412Concurrency {
                        HimalayaSecondaryButton(l10n.computeRerunSameConfig, systemImage: "arrow.clockwise") { viewModel.rerunAfterSessionLost() }
                    } else {
                        HimalayaPrimaryButton(l10n.computeRerunSameConfig, systemImage: "arrow.clockwise", size: .hero) { viewModel.rerunAfterSessionLost() }
                    }
                }
            }
        }
    }

    private func sniperScheduleEditFooter(leadingTitle: String, leadingAction: @escaping () -> Void) -> some View {
        ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
            HimalayaSecondaryButton(leadingTitle, fullWidth: isCompact, action: leadingAction).help("Esc")
        } trailing: {
            ComputeTokenPopoverTrigger(token: .sniperSchedule, arrowEdge: .bottom, viewModel: viewModel, l10n: l10n) { _, _, open in
                HimalayaSecondaryButton(l10n.computeSniperEditScheduleAction, systemImage: "clock.badge.checkmark", fullWidth: isCompact, action: open)
            }
        }
    }

    private func activeSniperFooter(isAttempting: Bool) -> some View {
        let stopAction = {
            if case .failed = viewModel.pipelineMachine.state { viewModel.resetFromTerminalState() } else { viewModel.cancelSniper() }
        }
        return HStack(spacing: isCompact ? 8 : 10) {
            HimalayaSecondaryButton(l10n.computeAutoRetryStopShort, fullWidth: isCompact, action: stopAction).help("Esc")
            if !isCompact { Spacer() }
            HimalayaSecondaryButton(
                l10n.computeAutoRetryApplyNowButton,
                isLoading: isAttempting,
                isDisabled: isAttempting || viewModel.pipelineMachine.isBusy,
                fullWidth: isCompact
            ) {
                viewModel.triggerSniperNow()
            }
            .help(isCompact ? "" : "⌘↩")
        }
    }

    @ViewBuilder
    private func standbyReasonSlot(verdict: ComputeLaunchGateVerdict, busyHint: ComputeStandbyBusyAccountHint?, isDark: Bool) -> some View {
        if let argsError = viewModel.extraLlamaArgsValidationError {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    HimalayaIcon("exclamationmark.circle.fill", size: 13).foregroundStyle(HimalayaColor.statusRed(isDark)).accessibilityHidden(true)
                    Text("\(l10n.computeBlockInvalidExtraLlamaArgs): \(l10n.computeExtraLlamaArgsValidationMessage(argsError))")
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                }
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) { viewModel.openConfigCenter(pane: .networkAndEnv) }
            }
        } else {
        switch verdict {
        case .blocked(.toolchainBusy):
            toolchainProgressFooterLine(isDark: isDark)
        case .blocked(.cliToolchainUnavailable) where viewModel.isFirstRunToolchainMissing:
            HStack(spacing: 7) {
                HimalayaIcon("arrow.down.circle", size: 13).foregroundStyle(theme.accent).accessibilityHidden(true)
                Text(l10n.toolchainStageFirstRunHint)
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
            }
        case .blocked(let reason):
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    HimalayaIcon("exclamationmark.circle.fill", size: 13).foregroundStyle(HimalayaColor.statusRed(isDark)).accessibilityHidden(true)
                    Text(blockReasonText(reason)).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark)).fixedSize(horizontal: false, vertical: true)
                }
                blockQuickFixButtons(reason)
            }
        case .requiresUnknownVRAMConfirmation(let rate, let runnableSeconds):
            VStack(alignment: .leading, spacing: 6) {
                if viewModel.isFetchingCurrentModelMetadata || viewModel.isAwaitingMetadataBeforeLaunch {
                    HStack(spacing: 7) {
                        LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                        Text(l10n.computeVRAMFetchingLegend).font(.system(size: 13)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                } else {
                    HStack(spacing: 7) {
                        HimalayaIcon("exclamationmark.triangle.fill", size: 13).foregroundStyle(HimalayaColor.statusAmber(isDark)).accessibilityHidden(true)
                        Text(l10n.computeEstimateReadyText(rate: rate, runnableDuration: runnableSeconds.map { ComputeViewModel.formatRunnableHoursMinutes($0, l10n: l10n) }))
                            .font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.statusAmber(isDark))
                    }
                }
                if let busyHint {
                    standbyBusyAccountHintLine(hint: busyHint, isDark: isDark)
                }
            }
        case .ready(let rate, let runnableSeconds):
            VStack(alignment: .leading, spacing: 6) {
                switch viewModel.footerNotice {
                case .cancelledNoCharge:
                    Text(l10n.computeCancelledNoCharge).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                case .cancelledReattachDetached:
                    Text(l10n.computeCancelledReattachNote).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                case .errorMessage(let msg):
                    Text(msg).font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark))
                case .none:
                    Text(l10n.computeEstimateReadyText(rate: rate, runnableDuration: runnableSeconds.map { ComputeViewModel.formatRunnableHoursMinutes($0, l10n: l10n) }))
                        .font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                }
                if let busyHint {
                    standbyBusyAccountHintLine(hint: busyHint, isDark: isDark)
                }
            }
        }
        }
    }

    private func standbyBusyAccountHintLine(hint: ComputeStandbyBusyAccountHint, isDark: Bool) -> some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let currentBadge = viewModel.accountBadge(for: hint.accountID) ?? hint.accountEmail
        let warningText = l10n.computeStandbyBusyAccountWarning(badge: currentBadge, activeCount: hint.activeSessionCount)
        let pillShape = Capsule(style: .circular)

        return SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 4) {
            HStack(spacing: 5) {
                HimalayaIcon("exclamationmark.triangle.fill", size: 11.5)
                    .foregroundStyle(amber)
                    .accessibilityHidden(true)
                Text(warningText)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(amber)
                    .lineLimit(1)
            }
            if let alt = hint.suggestedAlternateAccount {
                let altBadge = viewModel.accountBadge(for: alt.id) ?? alt.email
                let pillTitle = l10n.computeStandbySwitchAccountPill(badge: altBadge, balanceCU: hint.suggestedAlternateBalanceCU)
                Button {
                    HimalayaHaptics.snap()
                    _ = viewModel.setSelectedSlotAccount(alt.id)
                } label: {
                    HStack(spacing: 4) {
                        HimalayaIcon("arrow.left.arrow.right", size: 9.5)
                            .accessibilityHidden(true)
                        Text(pillTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .lineLimit(1)
                    }
                    .foregroundStyle(theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.accent.opacity(isDark ? 0.16 : 0.11), in: pillShape)
                    .overlay(pillShape.strokeBorder(theme.accent.opacity(0.32), lineWidth: 1).allowsHitTesting(false))
                    .contentShape(pillShape)
                }
                .buttonStyle(HimalayaPressButtonStyle())
                .himalayaKeyboardFocusRing(shape: pillShape)
                .help("\(alt.email) · \(pillTitle)")
                .accessibilityLabel("\(pillTitle), \(alt.email)")
            }
        }
    }

    private func blockReasonText(_ reason: ComputeBlockReason) -> String {
        switch reason {
        case .networkOffline: return l10n.computeBlockOffline
        case .toolchainBusy: return l10n.toolchainStagePreparing
        case .socks5MissingPySocks: return l10n.computeBlockPySocks
        case .cliToolchainUnavailable: return l10n.computeBlockCLIMissing
        case .keyringLocked: return l10n.computeBlockKeyringLocked
        case .noActiveAccount: return l10n.computeBlockNoAccount
        case .accountExpired: return l10n.computeBlockAccountExpired
        case .sshKeyUnsupported: return l10n.computeBlockSSHKey
        case .missingHFToken(let name): return l10n.computeBlockMissingHFToken(name)
        case .invalidPort(let err):
            if let conflictingAlias = viewModel.conflictingPortSlotAlias(for: viewModel.selectedSlotID) {
                let portNum = Int(viewModel.draftPortInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? viewModel.draftConfig.localPort
                return l10n.computeSlotPortConflictMessage(port: portNum, ownerAlias: conflictingAlias)
            }
            return err == .reservedByColab8080 ? l10n.computeBlockPort8080 : l10n.computeBlockPortRange
        case .balanceUnknown(let floor): return l10n.computeBlockBalanceUnknown(floor: floor)
        case .balanceBelowFloor(let bal, let floor): return l10n.computeBlockBalanceFloor(balance: bal, floor: floor)
        case .insufficientVRAM(let req, let cap, _, _, _): return l10n.computeBlockVRAMInsufficient(required: req, capacity: cap)
        case .incompatibleModelFormat: return l10n.computeBlockIncompatibleLLMFormat
        }
    }

    @ViewBuilder
    private func blockQuickFixButtons(_ reason: ComputeBlockReason) -> some View {
        SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
            switch reason {
            case .networkOffline:
                HimalayaSecondaryButton(l10n.retryAction) { Task { await viewModel.refreshEnvironmentSnapshot() } }
                HimalayaSecondaryButton(l10n.computeOpenProxySettings, action: onOpenProxySettings)
            case .socks5MissingPySocks, .cliToolchainUnavailable, .keyringLocked:
                HimalayaSecondaryButton(l10n.toolchainFixAction) { viewModel.openToolchainManager() }
            case .toolchainBusy:
                HimalayaSecondaryButton(l10n.toolchainViewProgressAction) { viewModel.openToolchainManager() }
            case .noActiveAccount:
                HimalayaSecondaryButton(l10n.computeFixSignIn) { viewModel.beginOAuthAccountFlow(reauthorizingAccountID: nil) }
            case .accountExpired:
                let targetAccountID = viewModel.accountSummary(for: viewModel.selectedSlotID)?.id ?? viewModel.activeAccount?.id
                HimalayaSecondaryButton(l10n.computeReauthAccountAction) { viewModel.beginOAuthAccountFlow(reauthorizingAccountID: targetAccountID) }
            case .sshKeyUnsupported:
                HimalayaSecondaryButton(l10n.computeFixGenerateKey) { viewModel.ensureEd25519SSHKey(regenerate: false) }
            case .missingHFToken:
                HimalayaSecondaryButton(l10n.computeFixAddToken) { viewModel.presentSheet(.secretEditor(.huggingFace)) }
            case .invalidPort:
                if viewModel.conflictingPortSlotAlias(for: viewModel.selectedSlotID) != nil {
                    HimalayaSecondaryButton(l10n.computeSlotAutoPickFreePortAction) { viewModel.autoPickFreePortForSelectedSlot() }
                }
                HimalayaSecondaryButton(l10n.computePopPortTitle) { viewModel.sendUXEvent(.openPopover(.port)) }
            case .balanceUnknown:
                let refreshing = (viewModel.usageRefreshPhase == .refreshing)
                let slotAccount = viewModel.accountSummary(for: viewModel.selectedSlotID)
                HimalayaSecondaryButton(l10n.computeFixRefreshBalance, systemImage: "arrow.clockwise", isLoading: refreshing, isDisabled: refreshing || slotAccount == nil) { viewModel.refreshUsageAndSessions() }
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) { viewModel.openConfigCenter(pane: .costGuards) }
            case .balanceBelowFloor:
                HimalayaSecondaryButton(l10n.computeFixOpenConfig) { viewModel.openConfigCenter(pane: .costGuards) }
            case .insufficientVRAM(_, _, let quant, let canLock80GB, _):
                if let quant { HimalayaSecondaryButton(l10n.computeFixSwitchQuant(quant.rawValue)) { viewModel.selectQuantization(quant) } }
                if canLock80GB {
                    HimalayaSecondaryButton(l10n.computeFixLock80GB) { viewModel.setRequire80GB(true) }
                } else if let gpu = reason.recommendedUpgradeAccelerator {
                    let title = gpu == .a100 ? l10n.computeFixUpgradeA100 : (gpu == .g4 ? l10n.computeFixUpgradeG4 : l10n.computeFixUpgradeGPU(gpu.cliFlagValue))
                    HimalayaSecondaryButton(title) { viewModel.selectAccelerator(gpu); if gpu == .a100 { viewModel.setRequire80GB(true) } }
                }
            case .incompatibleModelFormat:
                HimalayaSecondaryButton(l10n.computeFixChooseModelAction) { viewModel.openModelBrowser(isHotSwap: false) }
            }
        }
    }

    /// Toolchain run continuing in the background after its sheet was closed: one calm line + "View progress" / "Stop waiting".
    private func toolchainProgressFooterLine(isDark: Bool) -> some View {
        let text: String = if case .running(_, let op, let steps, _, _, _, _, _) = viewModel.toolchainMachine.canvas {
            l10n.toolchainStageProgress(op, step: min(steps.count, (steps.firstIndex(of: .active) ?? steps.lastIndex(of: .done) ?? 0) + 1), total: steps.count)
        } else {
            l10n.toolchainStagePreparing
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LeadingIndicatorSlot(idleContent: .dot(color: theme.accent, diameter: 7), isLoading: true, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                Text(text).font(.system(size: 13, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(isCompact ? 2 : 1).truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                HimalayaSecondaryButton(l10n.toolchainViewProgressAction) { viewModel.openToolchainManager() }
                HimalayaSecondaryButton(l10n.toolchainStopWaitingAction) { viewModel.cancelToolchainWait() }
            }
        }
    }

    private func runningFooter(isDark: Bool) -> some View {
        let recoverAttempt: Int? = if case .recoveringTunnel(_, _, let a) = viewModel.pipelineMachine.state { viewModel.tunnelMachine.state.reconnectAttempt ?? a } else { nil }
        let sshOK = viewModel.tunnelMachine.isSSHConnected, cfOK = viewModel.tunnelMachine.isCloudflareActive
        let healthText: String = if let a = recoverAttempt { l10n.computeHealthReconnecting(attempt: a) }
            else if sshOK && cfOK { l10n.computeChannelDualHealthy }
            else if cfOK { l10n.computeChannelOnlyCloudflareHealthy }
            else if sshOK { l10n.computeChannelOnlySSHHealthy }
            else { l10n.computeHealthHealthy }
        let healthDot = (recoverAttempt != nil) ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusGreen(isDark)
        let stopLabel = (viewModel.effectiveExecutionConfig.effectiveSaveBeforeShutdown && viewModel.driveConsentMachine.state == .mounted) ? l10n.computeStopAndSave : l10n.computeStopDirectButton
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.control, style: .continuous)

        let healthTrigger = ComputeTokenPopoverTrigger(token: .connectionHealth, arrowEdge: .top, viewModel: viewModel, l10n: l10n) { hovered, active, open in
            Button(action: open) {
                HStack(spacing: 7) {
                    Circle().fill(healthDot).frame(width: 7, height: 7).accessibilityHidden(true)
                    Text(healthText).font(.system(size: 13)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1).truncationMode(.tail)
                    HimalayaIcon("chevron.down", size: 9).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
                }
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background((hovered || active) ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
                .contentShape(Rectangle())
            }
            .buttonStyle(HimalayaPressButtonStyle())
            .help(l10n.computeHealthButtonHelp)
            .accessibilityLabel("\(healthText), \(l10n.computeHealthButtonHelp)")
        }

        let shuttleMenu = Menu {
            Button {
                viewModel.parkForShuttle(mode: .keepalive)
            } label: {
                Label(l10n.computeShuttleParkKeepaliveAction, systemImage: "heart.text.square")
            }
            Button {
                viewModel.parkForShuttle(mode: .offline)
            } label: {
                Label(l10n.computeShuttleParkOfflineAction, systemImage: "moon.zzz")
            }
        } label: {
            HStack(spacing: 6) {
                HimalayaIcon("arrow.left.arrow.right", size: 11.5)
                    .foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .accessibilityHidden(true)
                Text(l10n.computeShuttleMenuTitle)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(HimalayaColor.textPrimary(isDark))
                    .lineLimit(1)
                HimalayaIcon("chevron.down", size: 9)
                    .foregroundStyle(HimalayaColor.textTertiary(isDark))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 10)
            .frame(height: HimalayaControlHeight.standard)
            .background(HimalayaColor.controlSurface(isDark), in: shape)
            .overlay(shape.strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1).allowsHitTesting(false))
            .frame(minHeight: HimalayaHitTarget.minimum)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(HimalayaPressButtonStyle())
        .disabled(viewModel.isShuttleActionInFlight)
        .help(l10n.computeShuttleMenuHelp)
        .accessibilityLabel("\(l10n.computeShuttleMenuTitle), \(l10n.computeShuttleMenuHelp)")

        let trailingControls = HStack(spacing: 8) {
            shuttleMenu
            HimalayaDestructiveButton(stopLabel, systemImage: "stop.fill", prominence: .subtle) { viewModel.presentStopConfirmation() }
            HimalayaIconMenuButton(systemImage: "ellipsis", helpText: l10n.moreActions) {
                if viewModel.canHotSwapModelInCurrentState {
                    Button(l10n.computeHotSwapMenuAction) { viewModel.openModelBrowser(isHotSwap: true) }.disabled(viewModel.isModelHotSwapInFlight)
                    Divider()
                }
                Button(l10n.computeRenew2Hours) { viewModel.extendActiveSessionWatchdog() }
                Button(l10n.computeReconnectTunnel) { viewModel.forceReconnectNow() }
                if viewModel.supportsArtifactSyncForActiveRecipe {
                    Divider()
                    Button(l10n.computeArtifactSyncNowAction) { viewModel.triggerManualArtifactSync() }.disabled(viewModel.artifactSyncPhase == .syncing)
                    Button(l10n.computeArtifactSyncOpenFolderAction) { viewModel.openLocalArtifactDirectory() }
                }
                Divider()
                Button(l10n.computeCopyDiagnosticBundleAction) { viewModel.copyDiagnosticBundle(l10n: l10n) }
                Button(l10n.computeViewLogsAction, action: onOpenLogs)
            }
        }

        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 10, regularSpacing: 10, spacerMinLength: 8) {
            healthTrigger
        } trailing: {
            trailingControls
        }
    }

    private func resolvedProgressStep() -> ComputeSentenceStep {
        switch viewModel.pipelineMachine.state {
        case .preflight, .allocating: .gpu
        case .mountingDrive: .drive
        case .bootstrapping: .model
        case .exposing, .reattaching, .canceling: .port
        default: .gpu
        }
    }
}

// MARK: - Isolated High-Frequency Subviews (1Hz / 4Hz)

private struct ComputeStartingProgressBlockView: View {
    let viewModel: ComputeViewModel; let telemetry: ComputeLiveTelemetryModel; let l10n: L10n
    let isCompact: Bool; let isDark: Bool; let accent: Color; let reduceMotion: Bool

    var body: some View {
        let isDriveAmber: Bool = {
            guard viewModel.pipelineMachine.state.activeEndpoint != nil else { return false }
            switch viewModel.driveConsentMachine.state {
            case .awaitingUserConsent, .linkExpired: return true
            default: return false
            }
        }()
        VStack(alignment: .leading, spacing: 10) {
            ComputeProgressTrack(fraction: resolvedProgressFraction(), fillColor: isDriveAmber ? HimalayaColor.statusAmber(isDark) : accent, isDark: isDark, height: 2, reduceMotion: reduceMotion)
                .equatable()
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(resolvedStartingHumanText()).font(.system(size: 14)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(2)
                Spacer(minLength: 8)
                if let startedAt = viewModel.runStartedAt { ComputeStartingElapsedText(startedAt: startedAt, isDark: isDark) }
            }
            if case .mountingDrive = viewModel.pipelineMachine.state, viewModel.driveConsentMachine.isInFlight {
                let isSilentImmediateVerify: Bool = {
                    if case .verifyingMount = viewModel.driveConsentMachine.state, viewModel.activeDriveChallenge == nil {
                        return true
                    }
                    return false
                }()
                if !isSilentImmediateVerify {
                    ComputeDriveConsentInlineBar(viewModel: viewModel, telemetry: telemetry, l10n: l10n, isCompact: isCompact, isDark: isDark)
                }
            }
        }
    }

    private func resolvedProgressFraction() -> Double {
        switch viewModel.pipelineMachine.state {
        case .preflight: return 0.12
        case .allocating: return 0.25
        case .mountingDrive(_, _, let after): return after ? 0.82 : 0.40
        case .bootstrapping(_, _, let pendingDrive):
            let sub = telemetry.workloadProgress?.fractionCompleted ?? 0.3
            return pendingDrive ? (0.30 + sub * 0.45) : (0.45 + sub * 0.40)
        case .exposing, .reattaching: return 0.90
        case .canceling: return 0.50
        default: return 1.0
        }
    }

    private func resolvedStartingHumanText() -> String {
        let retryPrefix = viewModel.sniperMachine.state.isProbing
            ? l10n.computeAutoRetryStartingPrefix(attempt: viewModel.sniperMachine.state.currentAttempt, max: viewModel.sniperMachine.state.maxAttempts) : ""
        switch viewModel.pipelineMachine.state {
        case .preflight: return retryPrefix + l10n.computeStagePreflight
        case .allocating(_, let attempt): return retryPrefix + l10n.computeStageAllocating(gpu: viewModel.effectiveExecutionConfig.accelerator.cliFlagValue, attempt: attempt)
        case .mountingDrive:
            switch viewModel.driveConsentMachine.state {
            case .verifyingMount: return l10n.computeDriveVerifyingBadge
            case .waitingForAuthLink: return l10n.computeDriveConsentWaitingPrompt
            default: return l10n.computeStageMountingDrive
            }
        case .bootstrapping:
            if let prog = telemetry.workloadProgress {
                switch prog.stage {
                case .pullingModel:
                    if let dl = prog.downloadedGB, let total = prog.totalGB, total > 0 { return "\(l10n.computeStagePullingModel) \(String(format: "%.1f / %.1f GB", dl, total))" }
                    return l10n.computeStagePullingModel
                case .startingServer, .healthChecking: return l10n.computeStageStartingService
                case .installingWatchdog: return l10n.computeStagePullingModel
                }
            }
            return l10n.computeStagePullingModel
        case .exposing: return l10n.computeStageExposingTunnel
        case .reattaching: return l10n.computeStageReattaching
        case .canceling: return l10n.computeStageCanceling
        default: return ""
        }
    }
}

private struct ComputeStartingElapsedText: View {
    let startedAt: Date; let isDark: Bool
    @State private var elapsedSeconds = 0

    var body: some View {
        Text(ComputeViewModel.formatDuration(elapsedSeconds))
            .font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
            .task(id: startedAt) {
                while !Task.isCancelled {
                    let next = max(0, Int(Date().timeIntervalSince(startedAt)))
                    if elapsedSeconds != next { elapsedSeconds = next }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

private struct ComputeDualChannelPanelView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n; let isCompact: Bool; let isDark: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HimalayaRadius.cardInner, style: .continuous)
        let sshPhase = viewModel.tunnelMachine.state.sshPhase
        let cfPhase = viewModel.tunnelMachine.state.cloudflarePhase

        VStack(alignment: .leading, spacing: 0) {
            sshChannelRow(phase: sshPhase, cfActive: cfPhase.isActive).padding(.horizontal, 12).padding(.vertical, 10)
            HimalayaRowDivider().padding(.horizontal, 12)
            cloudflareChannelRow(phase: cfPhase).padding(.horizontal, 12).padding(.vertical, 10)
            HimalayaRowDivider().padding(.horizontal, 12)
            HStack(spacing: 6) {
                HimalayaIcon("network", size: 11).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
                Text(viewModel.activeCLIRouteCaption(l10n: l10n)).font(.system(size: 11)).monospacedDigit()
                    .foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1).truncationMode(.middle)
                HimalayaHelpPopoverTrigger(accessibilityLabel: l10n.computeChannelPreserveHelpTitle, helpText: l10n.computeChannelPreserveHelpTitle, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n.computeChannelPreserveHelpTitle).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                        Text(l10n.computeChannelPreserveHelpBody).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(width: 320, alignment: .leading)
                    .padding(12)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .background(HimalayaColor.inputSurface(isDark), in: shape)
        .overlay(shape.strokeBorder(HimalayaColor.borderSubtle(isDark), lineWidth: 1).allowsHitTesting(false))
    }

    private func channelLeading(isInFlight: Bool, dotColor: Color, label: String, urlText: String?, statusText: String, isErrorText: Bool, errorDetail: String? = nil) -> some View {
        HStack(spacing: 8) {
            if isInFlight {
                LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: HimalayaColor.statusAmber(isDark))
            } else {
                Circle().fill(dotColor).frame(width: 7, height: 7).accessibilityHidden(true)
            }
            Text(label).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize()
            if let urlText {
                Text(urlText).font(.system(size: 12, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            } else {
                Text(statusText).font(.system(size: 12))
                    .foregroundStyle(isErrorText ? HimalayaColor.statusRed(isDark) : HimalayaColor.textSecondary(isDark))
                    .lineLimit(isCompact ? 2 : 1).truncationMode(.tail)
                if isErrorText, let detail = errorDetail?.trimmingCharacters(in: .whitespacesAndNewlines), !detail.isEmpty {
                    HimalayaHelpPopoverTrigger(accessibilityLabel: l10n.showDetails, helpText: l10n.showDetails, arrowEdge: .bottom) {
                        HimalayaScrollView(.vertical, indicators: .overlay) {
                            Text(detail).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(width: 320).frame(maxHeight: 160).padding(12)
                    }
                }
            }
        }
    }

    private func sshChannelRow(phase: ColabSSHChannelPhase, cfActive: Bool) -> some View {
        let dot: Color = switch phase {
        case .connected: HimalayaColor.statusGreen(isDark)
        case .connecting, .reconnecting: HimalayaColor.statusAmber(isDark)
        case .failed: HimalayaColor.statusRed(isDark)
        case .disabled: HimalayaColor.textTertiary(isDark).opacity(0.6)
        }
        let status: String = switch phase {
        case .connected: l10n.computeChannelConnectedShort
        case .connecting: l10n.computeChannelConnectingShort
        case .reconnecting(let a): l10n.computeChannelSSHReconnectingShort(a)
        case .failed: cfActive ? l10n.computeChannelSSHOfflineSafeNote : l10n.computeChannelFailedShort
        case .disabled: l10n.computeChannelOfflineShort
        }
        let isSSHShownInHero = (phase == .connected && !viewModel.isUsingCloudflareAsPrimaryEndpoint)
        let condensedSSHStatus = ":\(viewModel.effectiveExecutionConfig.localPort) · \(status)"
        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
            channelLeading(
                isInFlight: phase.isInFlight,
                dotColor: dot,
                label: l10n.computeChannelSSHLabel,
                urlText: (phase == .connected && !isSSHShownInHero) ? viewModel.localSSHAccessURLString : nil,
                statusText: isSSHShownInHero ? condensedSSHStatus : status,
                isErrorText: phase == .failed && !cfActive,
                errorDetail: phase == .failed ? viewModel.lastSSHErrorDetails : nil
            )
        } trailing: {
            if phase == .connected {
                HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.computeCopySSHAddressHelp) { viewModel.copySSHAddress() }
            } else if phase == .failed || phase == .disabled {
                HimalayaSecondaryButton(l10n.computeChannelRetrySSHAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.forceReconnectNow() }
            }
        }
    }

    private func cloudflareChannelRow(phase: ColabCloudflareExposurePhase) -> some View {
        let dot: Color = switch phase {
        case .active: HimalayaColor.statusGreen(isDark)
        case .starting: HimalayaColor.statusAmber(isDark)
        case .failed: HimalayaColor.statusRed(isDark)
        case .disabled, .expired: HimalayaColor.textTertiary(isDark).opacity(0.6)
        }
        let isRateLimited = (phase == .failed && viewModel.lastCloudflareFailureWasRateLimit && !viewModel.hasCFToken)
        let status: String = switch phase {
        case .active: l10n.computeChannelActiveShort
        case .starting: l10n.computeChannelStartingShort
        case .failed: isRateLimited ? l10n.computeChannelRateLimitedShort : l10n.computeChannelFailedShort
        case .expired: l10n.computeChannelExpiredShort
        case .disabled: l10n.computeChannelCloudflareDisabledNote
        }
        let pubURL = (phase == .active) ? viewModel.activePublicExposure?.publicURL.absoluteString : nil
        return ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
            channelLeading(isInFlight: phase.isInFlight, dotColor: dot, label: l10n.computeChannelCloudflareLabel, urlText: pubURL, statusText: status, isErrorText: phase == .failed, errorDetail: phase == .failed ? viewModel.lastCloudflareErrorDetails : nil)
        } trailing: {
            if isCompact {
                if phase != .starting { SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) { cloudflareActionControls(phase: phase) } }
            } else {
                HStack(spacing: 6) { cloudflareActionControls(phase: phase) }
            }
        }
    }

    @ViewBuilder
    private func cloudflareActionControls(phase: ColabCloudflareExposurePhase) -> some View {
        if phase == .active, let pub = viewModel.activePublicExposure {
            ComputePublicExposureCountdownText(telemetry: viewModel.telemetry, expiresAt: pub.expiresAt, l10n: l10n, isDark: isDark)
            HimalayaIconButton(systemImage: "doc.on.doc", helpText: l10n.computeCopyCloudflareURLHelp) { viewModel.copyPublicExposureURL() }
            HimalayaIconButton(systemImage: "safari", helpText: l10n.computeOpenInBrowserHelp) { NSWorkspace.shared.open(pub.publicURL) }
            HimalayaSecondaryButton(l10n.computeChannelRestartAction) { viewModel.retryOrEnableCloudflareChannel() }
            HimalayaSecondaryButton(l10n.computeClosePublicLink) { viewModel.closeActivePublicExposure(expired: false) }
        } else if phase == .failed || phase == .expired {
            if phase == .failed && viewModel.lastCloudflareFailureWasRateLimit && !viewModel.hasCFToken {
                HimalayaSecondaryButton(l10n.computeCFTokenConfigureShortAction, systemImage: "key.fill") {
                    viewModel.resetSecretRemovePhase()
                    viewModel.presentSheet(.secretEditor(.cloudflareTunnel))
                }
            }
            HimalayaSecondaryButton(l10n.computeChannelRetryCloudflareAction, systemImage: "arrow.clockwise") { viewModel.retryOrEnableCloudflareChannel() }
        } else if phase == .disabled {
            HimalayaSecondaryButton(l10n.computeChannelEnableCloudflareAction, systemImage: "cloud") { viewModel.retryOrEnableCloudflareChannel() }
        }
    }
}

private struct ComputePublicExposureCountdownText: View {
    let telemetry: ComputeLiveTelemetryModel; let expiresAt: Date?; let l10n: L10n; let isDark: Bool

    var body: some View {
        if let expiresAt {
            let _ = telemetry.liveElapsedSeconds
            Text(ComputeViewModel.formatDuration(max(0, Int(expiresAt.timeIntervalSinceNow))))
                .font(.system(size: 12)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark))
        } else {
            HimalayaBadge(l10n.computeChannelCloudflareSessionBadge, tone: .neutral).fixedSize().help(l10n.computeChannelCloudflareSessionBadgeHelp)
        }
    }
}

private struct ComputeDriveConsentInlineBar: View {
    let viewModel: ComputeViewModel; let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n; let isCompact: Bool; let isDark: Bool

    var body: some View {
        let amber = HimalayaColor.statusAmber(isDark)
        let isExpired: Bool = if case .linkExpired = viewModel.driveConsentMachine.state { true } else { false }
        let isVerifying: Bool = if case .verifyingMount = viewModel.driveConsentMachine.state { true } else { false }
        let isWaiting: Bool = if case .waitingForAuthLink = viewModel.driveConsentMachine.state { true } else { viewModel.activeDriveChallenge?.authorizationURL == nil }
        let promptText: String = if isExpired {
            l10n.computeDriveConsentExpiredPrompt
        } else if case .waitingForAuthLink = viewModel.driveConsentMachine.state {
            l10n.computeDriveConsentWaitingPrompt
        } else {
            l10n.computeDriveConsentPrompt(for: viewModel.effectiveExecutionConfig.recipe)
        }
        let errorPresentation: (summary: String, details: String?)? = {
            guard isExpired,
                  let raw = viewModel.lastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            if let split = raw.range(of: "\n\n") {
                let head = String(raw[..<split.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(raw[split.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty { return (head, tail.isEmpty ? nil : tail) }
            }
            if let code = raw.range(of: " [code: ") {
                let head = String(raw[..<code.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let tail = String(raw[code.lowerBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !head.isEmpty { return (head, tail) }
            }
            return (raw, nil)
        }()

        ComputeTintedCallout(tint: amber, isDark: isDark, verticalPadding: 10, fillOpacityLight: 0.09, borderOpacity: 0.32) {
            VStack(alignment: .leading, spacing: 10) {
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 6, regularSpacing: 8, alignment: .top) {
                    HStack(alignment: .top, spacing: 8) {
                        HimalayaIcon("exclamationmark.circle.fill", size: 14).foregroundStyle(amber).padding(.top, 2).accessibilityHidden(true)
                        Text(promptText)
                            .font(.system(size: 13, weight: .medium)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                } trailing: {
                    ComputeDriveCountdownBadgeView(telemetry: telemetry, isVerifying: isVerifying, l10n: l10n, isDark: isDark)
                }

                if let err = errorPresentation {
                    HimalayaErrorCardView(
                        summary: err.summary,
                        details: err.details,
                        showDetailsLabel: l10n.showDetails,
                        hideDetailsLabel: l10n.hideDetails,
                        copyHelpText: l10n.copyError
                    )
                }

                if isCompact {
                    SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                        driveActionButtons(isExpired: isExpired, isWaiting: isWaiting, isVerifying: isVerifying)
                        HimalayaSecondaryButton(l10n.computeDriveSkipContinue) { viewModel.skipDriveConsentAndContinue() }
                    }
                } else {
                    HStack(spacing: 8) {
                        driveActionButtons(isExpired: isExpired, isWaiting: isWaiting, isVerifying: isVerifying)
                        Spacer(minLength: 4)
                        HimalayaSecondaryButton(l10n.computeDriveSkipContinue) { viewModel.skipDriveConsentAndContinue() }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func driveActionButtons(isExpired: Bool, isWaiting: Bool, isVerifying: Bool) -> some View {
        if isExpired {
            HimalayaSecondaryButton(l10n.computeDriveRenewLink, systemImage: "arrow.clockwise") { viewModel.renewDriveConsentLink() }
        } else {
            HimalayaSecondaryButton(l10n.computeDriveOpenAuthPage, systemImage: "arrow.up.right.square", isLoading: isWaiting, isDisabled: isWaiting || isVerifying) { viewModel.openDriveAuthorizationURL() }
            HimalayaSecondaryButton(l10n.computeDriveVerifyMount, systemImage: "checkmark.shield", isLoading: isVerifying, isDisabled: isWaiting || isVerifying) { viewModel.confirmDriveConsentAuthorized() }
        }
    }
}

private struct ComputeDriveCountdownBadgeView: View {
    let telemetry: ComputeLiveTelemetryModel; let isVerifying: Bool; let l10n: L10n; let isDark: Bool
    var body: some View {
        Text(isVerifying ? l10n.computeDriveVerifyingBadge : l10n.computeDriveAutoCancelCountdown(ComputeViewModel.formatDuration(telemetry.driveRemainingSeconds)))
            .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(HimalayaColor.statusAmber(isDark))
    }
}

// MARK: - GPU Sniper Standby & Progress Controls (CE #14 Unified Popover Mutex)

private struct ComputeSniperStandbyRow: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n; let isCompact: Bool; let isDark: Bool

    var body: some View {
        let toggleCluster = HStack(spacing: 8) {
            Toggle(l10n.computeAutoRetryToggleLabel, isOn: $viewModel.immediateAutoRetryToggle).labelsHidden().toggleStyle(HimalayaSwitchToggleStyle()).disabled(viewModel.pipelineMachine.isBusy)
            Text(l10n.computeAutoRetryToggleLabel).font(.system(size: 12.5, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(1)
            HimalayaHelpPopoverTrigger(accessibilityLabel: l10n.computeAutoRetryToggleLabel, helpText: l10n.computeAutoRetryToggleLabel, arrowEdge: .bottom) {
                Text(l10n.computeAutoRetryHelp).font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    .fixedSize(horizontal: false, vertical: true).frame(width: 260, alignment: .leading).padding(12)
            }
        }
        let scheduleTrigger = ComputeTokenPopoverTrigger(token: .sniperSchedule, arrowEdge: .bottom, viewModel: viewModel, l10n: l10n) { _, _, open in
            HimalayaSecondaryButton(l10n.computeSniperScheduleButton, systemImage: "clock.badge.checkmark", isDisabled: viewModel.pipelineMachine.isBusy, action: open)
                .help(l10n.computeSniperScheduleButtonHelp)
        }

        ComputeLeadingTrailingFlowLayout(horizontalSpacing: 10, lineSpacing: 8) {
            HStack(spacing: 8) {
                toggleCluster
                if viewModel.immediateAutoRetryEnabled {
                    ComputeSniperCadenceMenu(viewModel: viewModel, l10n: l10n, isDark: isDark)
                }
            }
            scheduleTrigger
        }
        .padding(.top, 2)
    }
}

private struct ComputeSniperCadenceMenu: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n; let isDark: Bool
    @State private var isHovered = false

    var body: some View {
        let current = viewModel.sniperScheduleConfig.cadence
        let label = l10n.computeSniperEveryCadence(current)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)

        let options = buildOptions(current: current)
        let onSelect: @MainActor @Sendable (SniperCadence) -> Void = { [viewModel] cadence in
            HimalayaHaptics.snap()
            viewModel.updateSniperCadence(cadence)
        }

        Menu {
            ForEach(options, id: \.cadence) { @Sendable option in
                Button { onSelect(option.cadence) } label: {
                    if option.isSelected { Label(option.title, systemImage: "checkmark") } else { Text(option.title) }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(label).font(.system(size: 13, weight: .medium)).monospacedDigit()
                    .foregroundStyle(isHovered ? HimalayaColor.textPrimary(isDark) : HimalayaColor.textSecondary(isDark)).lineLimit(1)
                HimalayaIcon("chevron.down", size: 9).foregroundStyle(HimalayaColor.textTertiary(isDark)).accessibilityHidden(true)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(isHovered ? HimalayaColor.hoverNeutral(isDark) : Color.clear, in: shape)
            .frame(minHeight: HimalayaHitTarget.minimum).contentShape(Rectangle())
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeAutoRetryIntervalMenuHelp).accessibilityLabel("\(label), \(l10n.computeAutoRetryIntervalMenuHelp)")
        .onHover { isHovered = $0 }
    }

    private func buildOptions(current: SniperCadence) -> [(cadence: SniperCadence, title: String, isSelected: Bool)] {
        var options: [(cadence: SniperCadence, title: String, isSelected: Bool)] = []
        for cadence in SniperCadence.allCases {
            options.append((cadence, l10n.computeSniperEveryCadence(cadence), current == cadence))
        }
        return options
    }
}

private struct ComputeSniperProgressBlock: View {
    enum DisplayMode: Equatable { case armed(windowText: String), waiting(reasonShort: String), probing }
    let telemetry: ComputeLiveTelemetryModel; let mode: DisplayMode; let totalSeconds: Int
    let l10n: L10n; let isDark: Bool; let accent: Color; let reduceMotion: Bool

    var body: some View {
        let remaining = max(0, telemetry.sniperRemainingSeconds), total = max(1, totalSeconds)
        let progress: Double = switch mode {
        case .probing: 1.0
        case .armed: 0.08
        case .waiting: max(0.03, min(1.0, Double(total - remaining) / Double(total)))
        }
        let subtitle: String = switch mode {
        case .armed(let wt): l10n.computeSniperArmedCountdown(remaining: ComputeViewModel.formatDuration(remaining), windowText: wt)
        case .waiting(let r): l10n.computeAutoRetryWaitingSubtitle(reason: r, remaining: ComputeViewModel.formatDuration(remaining))
        case .probing: l10n.computeAutoRetryAttemptingSubtitle
        }
        VStack(alignment: .leading, spacing: 10) {
            ComputeProgressTrack(fraction: progress, fillColor: accent, isDark: isDark, height: 2, reduceMotion: reduceMotion).equatable()
            HStack(spacing: 8) {
                if mode == .probing {
                    LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                }
                Text(subtitle).font(.system(size: 13)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark)).lineLimit(2)
            }
        }
    }
}

// MARK: - P3: Static 4-Cell Running Meter Strip with Isolated 1Hz Leaf Texts

private struct ComputeRunningMeterStripView: View {
    let viewModel: ComputeViewModel; let telemetry: ComputeLiveTelemetryModel
    let l10n: L10n; let isCompact: Bool; let isDark: Bool

    var body: some View {
        // Compute VRAM summary ONCE (never calls `currentVRAMEstimate` twice or at 1Hz!).
        let est = viewModel.currentVRAMEstimate
        let vramTotal = Int((viewModel.activeMeasuredVRAMGB ?? est.capacityGB).rounded())
        let vramUsed = est.breakdown.map { String(format: "%.1f", $0.requiredGB) } ?? "—"
        let vramValue = "\(vramUsed) / \(vramTotal)"

        let elapsedCell = meterCell(label: l10n.computeMeterElapsed) {
            ComputeMeterElapsedLeaf(telemetry: telemetry, isDark: isDark)
        }
        let costCell = meterCell(label: l10n.computeMeterCost) {
            ComputeMeterCostLeaf(telemetry: telemetry, isDark: isDark)
        }
        let vramCell = meterCell(label: l10n.computeMeterVRAM) {
            HStack(alignment: .center, spacing: 6) {
                Text(vramValue).font(.system(size: 19, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
                Text("GB").font(.system(size: 12, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
            }
        }
        let isUnlimited = viewModel.isActiveRunMaxRunUnlimited && viewModel.watchdogDeadlineAt == nil
        let remainingCell = meterCell(label: l10n.computeMeterRemaining) {
            HStack(alignment: .center, spacing: 6) {
                ComputeMeterRemainingLeaf(telemetry: telemetry, deadline: viewModel.watchdogDeadlineAt, isUnlimited: isUnlimited, unlimitedLabel: l10n.computeGuardUnlimitedShort, isDark: isDark)
                if viewModel.watchdogDeadlineAt != nil {
                    renewButton
                }
            }
        }

        if isCompact {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 14) { elapsedCell; costCell }
                HStack(alignment: .top, spacing: 14) { vramCell; remainingCell }
            }
        } else {
            HStack(alignment: .top, spacing: 14) { elapsedCell; costCell; vramCell; remainingCell }
        }
    }

    private func meterCell<Value: View>(label: String, @ViewBuilder value: () -> Value) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark)).lineLimit(1)
            value().frame(minHeight: HimalayaHitTarget.minimum, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var renewButton: some View {
        let phase = viewModel.renewalPhase
        return Button { viewModel.extendActiveSessionWatchdog() } label: {
            Text(phase == .confirmed ? l10n.computeRenewedShort : l10n.computeRenewAction)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(phase == .confirmed ? HimalayaColor.statusGreen(isDark) : HimalayaColor.textSecondary(isDark))
                .padding(.horizontal, 7).frame(height: 22)
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(HimalayaColor.borderControl(isDark), lineWidth: 1).allowsHitTesting(false))
                .frame(minWidth: HimalayaHitTarget.minimum, minHeight: HimalayaHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(HimalayaPressButtonStyle())
        .help(l10n.computeRenew2Hours).accessibilityLabel(l10n.computeRenew2Hours)
        .disabled(phase == .renewing)
    }
}

private struct ComputeMeterElapsedLeaf: View {
    let telemetry: ComputeLiveTelemetryModel; let isDark: Bool
    var body: some View {
        Text(ComputeViewModel.formatDuration(telemetry.liveElapsedSeconds))
            .font(.system(size: 19, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
    }
}

private struct ComputeMeterCostLeaf: View {
    let telemetry: ComputeLiveTelemetryModel; let isDark: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Text(String(format: "%.2f", telemetry.liveBilledCostCU))
                .font(.system(size: 19, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1)
            Text("CU").font(.system(size: 12, weight: .medium)).foregroundStyle(HimalayaColor.textSecondary(isDark))
        }
    }
}

private struct ComputeMeterRemainingLeaf: View {
    let telemetry: ComputeLiveTelemetryModel; let deadline: Date?; let isUnlimited: Bool; let unlimitedLabel: String; let isDark: Bool
    var body: some View {
        let _ = telemetry.liveElapsedSeconds
        let text = deadline.map { ComputeViewModel.formatDuration(max(0, Int($0.timeIntervalSinceNow))) } ?? (isUnlimited ? unlimitedLabel : "—")
        Text(text).font(.system(size: 19, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).minimumScaleFactor(0.8)
    }
}

// MARK: - Pure-Shape VRAM Spectrum Bar (DisplayLink-Safe, Zero Canvas)

struct ComputeVRAMSpectrumView: View {
    let estimate: ComputeVRAMEstimate; let l10n: L10n; var isFetchingMetadata: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct ResolvedSegment: Identifiable, Sendable { let id: String; let ratio: Double; let color: Color }

    var body: some View {
        let isDark = colorScheme == .dark
        let barShape = RoundedRectangle(cornerRadius: 3, style: .continuous)

        VStack(alignment: .leading, spacing: 8) {
            switch estimate {
            case .unknown:
                ZStack {
                    barShape.fill(HimalayaColor.segmentedTrack(isDark))
                    ComputeDiagonalStripesShape().stroke(HimalayaColor.textTertiary(isDark).opacity(0.45), lineWidth: 2).clipShape(barShape)
                }
                .frame(height: 6)
                if isFetchingMetadata {
                    HStack(spacing: 6) {
                        LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: theme.accent)
                        Text(l10n.computeVRAMFetchingLegend).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textSecondary(isDark))
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(l10n.computeVRAMUnknownLegend).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.statusAmber(isDark))
                        if estimate.isConservativeWorstCase {
                            Text("· \(l10n.computeVRAMConservativeNote)").font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                        }
                    }
                }
            case .incompatibleFormat:
                barShape.fill(HimalayaColor.statusRed(isDark).opacity(0.35)).frame(height: 6)
                HStack(spacing: 6) {
                    HimalayaIcon("exclamationmark.circle.fill", size: 12).foregroundStyle(HimalayaColor.statusRed(isDark)).accessibilityHidden(true)
                    Text(l10n.computeVRAMIncompatibleLLMGGUFLegend).font(.system(size: 11.5, weight: .medium)).foregroundStyle(HimalayaColor.statusRed(isDark))
                }
            case .estimated(let b):
                let segments = resolvedSegments(for: b, isDark: isDark)
                let ratios = segments.map(\.ratio)
                barShape.fill(HimalayaColor.segmentedTrack(isDark))
                    .frame(maxWidth: .infinity).frame(height: 6)
                    .overlay(alignment: .leading) {
                        ComputeProportionalBarLayout(ratios: ratios, spacing: 2) {
                            ForEach(segments) { @Sendable seg in
                                barShape.fill(seg.color)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 6, maxHeight: 6)
                        .clipShape(barShape)
                        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: b)
                        .allowsHitTesting(false)
                    }
                SentenceFlowLayout(horizontalSpacing: 12, lineSpacing: 4) {
                    legendChip(color: theme.accent, text: "\(l10n.computeVRAMWeights) \(String(format: "%.1f", b.weightsGB)) GB", isDark: isDark)
                    legendChip(color: theme.accent.opacity(0.55), text: "\(l10n.computeVRAMContext) \(String(format: "%.1f", b.kvCacheGB)) GB", isDark: isDark)
                    legendChip(color: HimalayaColor.textTertiary(isDark).opacity(0.7), text: "\(l10n.computeVRAMSystem) \(String(format: "%.1f", b.systemOverheadGB)) GB", isDark: isDark)
                    if b.fits {
                        legendChip(
                            color: isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.09),
                            borderColor: HimalayaColor.borderControl(isDark),
                            text: "\(l10n.computeVRAMFree) \(String(format: "%.1f", b.freeGB)) GB",
                            isDark: isDark
                        )
                    } else {
                        Text("\(l10n.computeVRAMOverflow) \(String(format: "%.1f", b.overflowGB)) GB").font(.system(size: 11.5, weight: .semibold)).monospacedDigit().foregroundStyle(HimalayaColor.statusRed(isDark))
                    }
                    if b.isConservativeWorstCase {
                        Text(l10n.computeVRAMConservativeNote).font(.system(size: 11.5)).foregroundStyle(HimalayaColor.textTertiary(isDark))
                    }
                }
            }
        }
    }

    private func resolvedSegments(for b: ComputeVRAMBreakdown, isDark: Bool) -> [ResolvedSegment] {
        let cap = (b.capacityGB.isFinite && b.capacityGB > 0) ? b.capacityGB : 0
        let req = (b.requiredGB.isFinite && b.requiredGB > 0) ? b.requiredGB : 0
        let denom = max(1.0, max(cap, req))
        let scale = b.fits ? 1.0 : max(0.0, min(1.0, cap / denom))
        let wRatio = (b.weightsGB.isFinite && b.weightsGB > 0) ? (b.weightsGB / denom) * scale : 0
        let kRatio = (b.kvCacheGB.isFinite && b.kvCacheGB > 0) ? (b.kvCacheGB / denom) * scale : 0
        let sRatio = (b.systemOverheadGB.isFinite && b.systemOverheadGB > 0) ? (b.systemOverheadGB / denom) * scale : 0
        let oRatio = (!b.fits && b.overflowGB.isFinite && b.overflowGB > 0) ? (b.overflowGB / denom) : 0
        var segments: [ResolvedSegment] = []
        if wRatio > 0 { segments.append(ResolvedSegment(id: "weights", ratio: wRatio, color: theme.accent)) }
        if kRatio > 0 { segments.append(ResolvedSegment(id: "kv", ratio: kRatio, color: theme.accent.opacity(0.55))) }
        if sRatio > 0 { segments.append(ResolvedSegment(id: "system", ratio: sRatio, color: HimalayaColor.textTertiary(isDark).opacity(0.70))) }
        if oRatio > 0 { segments.append(ResolvedSegment(id: "overflow", ratio: oRatio, color: HimalayaColor.statusRed(isDark))) }
        return segments
    }

    private func legendChip(color: Color, borderColor: Color? = nil, text: String, isDark: Bool) -> some View {
        let swatchShape = RoundedRectangle(cornerRadius: 2, style: .continuous)
        return HStack(spacing: 5) {
            swatchShape
                .fill(color)
                .overlay(
                    swatchShape
                        .strokeBorder(borderColor ?? .clear, lineWidth: borderColor == nil ? 0 : 1)
                        .allowsHitTesting(false)
                )
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(text).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(HimalayaColor.textTertiary(isDark))
        }
    }
}

/// DisplayLink-safe single-pass proportional bar layout (zero `@State` width, zero pixel-level geometry callbacks).
private struct ComputeProportionalBarLayout: Layout, Sendable {
    let ratios: [Double]
    let spacing: CGFloat

    nonisolated init(ratios: [Double], spacing: CGFloat = 2) {
        self.ratios = ratios
        self.spacing = spacing
    }

    nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let w = (proposal.width.map { $0.isFinite && $0 >= 0 ? $0 : 0 }) ?? 0
        let h = (proposal.height.map { $0.isFinite && $0 >= 0 ? $0 : 6 }) ?? 6
        return CGSize(width: w, height: h)
    }

    nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty, bounds.width.isFinite, bounds.width > 0, bounds.height.isFinite, bounds.height >= 0 else { return }
        let count = min(subviews.count, ratios.count)
        guard count > 0 else { return }
        let usable = max(0, bounds.width - CGFloat(max(0, count - 1)) * spacing)
        guard usable > 0 else { return }

        var widths: [CGFloat] = []
        widths.reserveCapacity(count)
        var sum: CGFloat = 0
        for idx in 0..<count {
            let r = (ratios[idx].isFinite && ratios[idx] > 0) ? min(1.0, ratios[idx]) : 0
            let w = r > 0 ? max(min(usable, 3), usable * r) : 0
            widths.append(w)
            sum += w
        }
        if sum > usable, sum > 0 {
            let scale = usable / sum
            for idx in widths.indices { widths[idx] = max(0, widths[idx] * scale) }
        }
        var cursorX = bounds.minX
        for idx in 0..<count {
            let w = widths[idx]
            subviews[idx].place(
                at: CGPoint(x: cursorX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: w, height: bounds.height)
            )
            cursorX += w + spacing
        }
    }
}

/// DisplayLink-safe single-line leading/trailing row that only wraps onto a second tight line when subviews actually overflow.
private struct ComputeLeadingTrailingFlowLayout: Layout, Sendable {
    let horizontalSpacing: CGFloat
    let lineSpacing: CGFloat

    nonisolated init(horizontalSpacing: CGFloat = 10, lineSpacing: CGFloat = 8) {
        self.horizontalSpacing = horizontalSpacing
        self.lineSpacing = lineSpacing
    }

    nonisolated func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let sizes = subviews.map { sanitize($0.sizeThatFits(.unspecified)) }
        let maxW = (proposal.width.map { $0.isFinite && $0 > 0 ? $0 : .greatestFiniteMagnitude }) ?? .greatestFiniteMagnitude
        if sizes.count == 2 {
            let singleLineWidth = sizes[0].width + horizontalSpacing + sizes[1].width
            if singleLineWidth <= maxW {
                let resolvedW = (proposal.width.map { $0.isFinite && $0 >= 0 ? $0 : singleLineWidth }) ?? singleLineWidth
                return CGSize(width: resolvedW, height: max(sizes[0].height, sizes[1].height))
            }
            let resolvedW = (proposal.width.map { $0.isFinite && $0 >= 0 ? $0 : max(sizes[0].width, sizes[1].width) }) ?? max(sizes[0].width, sizes[1].width)
            return CGSize(width: resolvedW, height: sizes[0].height + lineSpacing + sizes[1].height)
        }
        let totalW = sizes.reduce(0) { $0 + $1.width } + CGFloat(max(0, sizes.count - 1)) * horizontalSpacing
        let maxH = sizes.map(\.height).max() ?? 0
        return CGSize(width: min(maxW, totalW), height: maxH)
    }

    nonisolated func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty, bounds.width.isFinite, bounds.width >= 0 else { return }
        let sizes = subviews.map { sanitize($0.sizeThatFits(.unspecified)) }
        if sizes.count == 2 {
            let leading = sizes[0], trailing = sizes[1]
            let fitsSingleLine = (leading.width + horizontalSpacing + trailing.width) <= bounds.width
            if fitsSingleLine {
                let rowH = max(leading.height, trailing.height)
                let leadingY = bounds.minY + floor(max(0, rowH - leading.height) * 0.5)
                let trailingY = bounds.minY + floor(max(0, rowH - trailing.height) * 0.5)
                let trailingX = max(bounds.minX + leading.width + horizontalSpacing, bounds.maxX - trailing.width)
                subviews[0].place(at: CGPoint(x: bounds.minX, y: leadingY), anchor: .topLeading, proposal: ProposedViewSize(leading))
                subviews[1].place(at: CGPoint(x: trailingX, y: trailingY), anchor: .topLeading, proposal: ProposedViewSize(trailing))
            } else {
                subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(width: min(leading.width, bounds.width), height: leading.height))
                subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + leading.height + lineSpacing), anchor: .topLeading, proposal: ProposedViewSize(width: min(trailing.width, bounds.width), height: trailing.height))
            }
            return
        }
        var cursorX = bounds.minX
        for (idx, size) in sizes.enumerated() {
            subviews[idx].place(at: CGPoint(x: cursorX, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(size))
            cursorX += size.width + horizontalSpacing
        }
    }

    private nonisolated func sanitize(_ raw: CGSize) -> CGSize {
        CGSize(width: (raw.width.isFinite && raw.width > 0) ? raw.width : 0, height: (raw.height.isFinite && raw.height > 0) ? raw.height : 0)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct ComputeDiagonalStripesShape: Shape, Sendable {
    nonisolated init() {}
    nonisolated func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        var path = Path(); var x: CGFloat = -rect.height
        while x < rect.width + rect.height {
            path.move(to: CGPoint(x: x, y: rect.maxY)); path.addLine(to: CGPoint(x: x + rect.height, y: rect.minY)); x += 8
        }
        return path
    }
}

// MARK: - Inline Model Hot-Swap Banner (P1: Isolated 4Hz Progress Leaf)

private struct ComputeModelSwapBannerView: View {
    @Bindable var viewModel: ComputeViewModel
    let l10n: L10n; let isCompact: Bool; let isDark: Bool
    @Environment(\.himalayaTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            switch viewModel.modelSwapMachine.state {
            case .idle: EmptyView()
            case .swapping(_, _, let target, let stage, let oldStill, _):
                inFlightCard(target: target, stage: stage, oldStillServing: oldStill, isCanceling: false)
            case .canceling(_, _, let target, let oldStill, _):
                inFlightCard(target: target, stage: .downloading, oldStillServing: oldStill, isCanceling: true)
            case .reconciling:
                reconcilingCard()
            case .succeeded(_, _, let target):
                let green = HimalayaColor.statusGreen(isDark)
                ComputeTintedCallout(tint: green, isDark: isDark, verticalPadding: 14) {
                    HStack(alignment: .center, spacing: 10) {
                        LeadingIndicatorSlot(idleContent: .none, isLoading: false, isConfirmed: true, checkmarkSize: 13, checkmarkColor: green)
                        Text(l10n.computeHotSwapBannerSucceeded(model: target.displayName))
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            case .failed(_, _, _, let reason, let oldStill, let rolledBack, _):
                failedRecoveryCard(reason: reason, oldModelStillServing: oldStill, rolledBack: rolledBack)
            }
        }
        .animation(HimalayaMotion.standard(reduceMotion: reduceMotion), value: viewModel.modelSwapMachine.state)
    }

    private func reconcilingCard() -> some View {
        let accent = theme.accent
        return ComputeTintedCallout(tint: accent, isDark: isDark, verticalPadding: 14, fillOpacityDark: 0.10, fillOpacityLight: 0.06, borderOpacity: 0.24) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                    Text(l10n.computeHotSwapBannerReconcilingTitle)
                        .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark))
                }
                Text(l10n.computeHotSwapBannerReconcilingBody)
                    .font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func inFlightCard(target: ComputeModelSwapTarget, stage: ColabModelSwapMachine.Stage, oldStillServing: Bool, isCanceling: Bool) -> some View {
        let accent = theme.accent
        return ComputeTintedCallout(tint: accent, isDark: isDark, verticalPadding: 14, fillOpacityDark: 0.10, fillOpacityLight: 0.06, borderOpacity: 0.24) {
            VStack(alignment: .leading, spacing: 10) {
                ComputeAdaptiveStack(isCompact: isCompact, compactSpacing: 8, regularSpacing: 10) {
                    HStack(spacing: 8) {
                        LeadingIndicatorSlot(idleContent: .none, isLoading: true, isConfirmed: false, checkmarkColor: HimalayaColor.statusGreen(isDark), spinnerTint: accent)
                        Text(l10n.computeHotSwapBannerSwappingTitle(model: target.displayName))
                            .font(.system(size: 13.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).lineLimit(1).truncationMode(.middle)
                        if isCompact { Spacer(minLength: 4) }
                    }
                } trailing: {
                    HStack(spacing: 8) {
                        ComputeModelSwapStageCaptionLeaf(telemetry: viewModel.telemetry, stage: stage, l10n: l10n, accent: accent)
                        if isCompact { Spacer(minLength: 4) }
                        HimalayaSecondaryButton(isCanceling ? l10n.computeHotSwapCancelingLabel : l10n.computeHotSwapCancelAction) {
                            viewModel.cancelModelHotSwap()
                        }
                        .disabled(isCanceling)
                    }
                }
                ComputeModelSwapProgressLeaf(telemetry: viewModel.telemetry, stage: stage, oldStillServing: oldStillServing, l10n: l10n, isDark: isDark, accent: accent, reduceMotion: reduceMotion)
            }
        }
    }

    private func failedRecoveryCard(reason: ColabModelSwapMachine.FailureReason, oldModelStillServing: Bool, rolledBack: Bool) -> some View {
        let green = HimalayaColor.statusGreen(isDark)
        let tone = oldModelStillServing ? HimalayaColor.statusAmber(isDark) : HimalayaColor.statusRed(isDark)
        let summary = l10n.computeHotSwapFailureSummary(reason)
        let details = viewModel.modelSwapLastErrorDetails?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasDetails = (details?.isEmpty == false)
        let showPickSmaller = (reason == .serverStartOrOOMFailed || reason == .vramOverflow)

        return ComputeTintedCallout(tint: tone, isDark: isDark, verticalPadding: 14, fillOpacityDark: 0.10, fillOpacityLight: 0.06, borderOpacity: 0.28) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SentenceFlowLayout(horizontalSpacing: 6, lineSpacing: 6) {
                        ComputeStatusPill(text: l10n.computeHotSwapGPUPreservedPill, tint: green, isDark: isDark)
                        if rolledBack {
                            ComputeStatusPill(text: l10n.computeHotSwapRolledBackBadge, tint: green, isDark: isDark)
                        }
                    }
                    if !hasDetails {
                        Text(summary).font(.system(size: 13.5, weight: .semibold)).foregroundStyle(HimalayaColor.textPrimary(isDark)).fixedSize(horizontal: false, vertical: true)
                    }
                    Text(rolledBack ? l10n.computeHotSwapRolledBackBody : (oldModelStillServing ? l10n.computeHotSwapFailedOldStillServingBody : l10n.computeHotSwapFailedOldStoppedBody))
                        .font(.system(size: 12)).foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
                }
                if let details, !details.isEmpty {
                    HimalayaErrorCardView(summary: summary, details: details, showDetailsLabel: l10n.showDetails, hideDetailsLabel: l10n.hideDetails, copyHelpText: l10n.copyError)
                }
                SentenceFlowLayout(horizontalSpacing: 8, lineSpacing: 8) {
                    if oldModelStillServing {
                        if reason == .missingHFToken {
                            HimalayaPrimaryButton(l10n.computeHotSwapConfigureTokenLink, systemImage: "key.fill") { viewModel.openConfigCenter(pane: .keysAndPublic) }
                            HimalayaSecondaryButton(l10n.computeHotSwapRetryAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.retryFailedModelSwap() }
                        } else {
                            HimalayaPrimaryButton(l10n.computeHotSwapRetryAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.retryFailedModelSwap() }
                        }
                        HimalayaSecondaryButton(l10n.computeHotSwapChooseOtherAction) { viewModel.openModelBrowser(isHotSwap: true) }
                        ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n)
                        HimalayaSecondaryButton(l10n.computeHotSwapDismissFailureAction) { viewModel.dismissModelSwapFailure() }
                    } else {
                        if viewModel.modelSwapMachine.canRestorePreviousModel {
                            HimalayaPrimaryButton(l10n.computeHotSwapRestorePreviousAction, systemImage: "arrow.uturn.backward") { viewModel.restorePreviousModelAfterSwapFailure() }
                        }
                        if reason != .sessionLost404 {
                            HimalayaSecondaryButton(l10n.computeHotSwapRetryAction, systemImage: "arrow.triangle.2.circlepath") { viewModel.retryFailedModelSwap() }
                        }
                        if reason == .missingHFToken {
                            HimalayaSecondaryButton(l10n.computeHotSwapConfigureTokenLink, systemImage: "key.fill") { viewModel.openConfigCenter(pane: .keysAndPublic) }
                        }
                        HimalayaSecondaryButton(showPickSmaller ? l10n.computeHotSwapPickSmallerAction : l10n.computeHotSwapChooseOtherAction, systemImage: "arrow.triangle.2.circlepath") {
                            viewModel.openModelBrowser(isHotSwap: true)
                        }
                        ComputeDiagnosticCopyButton(viewModel: viewModel, l10n: l10n)
                    }
                }
            }
        }
    }
}

/// P1: Isolated 4Hz stage-percentage caption leaf.
private struct ComputeModelSwapStageCaptionLeaf: View {
    let telemetry: ComputeLiveTelemetryModel; let stage: ColabModelSwapMachine.Stage; let l10n: L10n; let accent: Color
    var body: some View {
        let base: String = switch stage {
        case .downloading: l10n.computeHotSwapStageDownloading
        case .restartingServer: l10n.computeHotSwapStageRestarting
        case .healthChecking: l10n.computeHotSwapStageHealthChecking
        }
        let text: String = if let f = telemetry.modelSwapProgress?.fractionCompleted, f.isFinite, f > 0 {
            "\(base) · \(Int((min(1.0, max(0.0, f)) * 100).rounded()))%"
        } else { base }
        Text(text).font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(accent).fixedSize()
    }
}

/// P1: Isolated 4Hz progress bar + subtitle leaf observing `telemetry.modelSwapProgress`.
private struct ComputeModelSwapProgressLeaf: View {
    let telemetry: ComputeLiveTelemetryModel; let stage: ColabModelSwapMachine.Stage; let oldStillServing: Bool
    let l10n: L10n; let isDark: Bool; let accent: Color; let reduceMotion: Bool

    var body: some View {
        let progress = telemetry.modelSwapProgress
        let fraction: Double = if let f = progress?.fractionCompleted, f.isFinite, f > 0 {
            min(1.0, max(0.06, f))
        } else {
            switch stage { case .downloading: 0.16; case .restartingServer: 0.72; case .healthChecking: 0.92 }
        }
        let subtitle: String = switch stage {
        case .downloading:
            oldStillServing
                ? l10n.computeHotSwapBannerDownloadingServing(downloadedGB: progress?.downloadedGB.map { String(format: "%.1f", $0) }, totalGB: progress?.totalGB.map { String(format: "%.1f", $0) })
                : l10n.computeHotSwapBannerDownloadingDiskReclaim
        case .restartingServer: l10n.computeHotSwapBannerRestartingServer
        case .healthChecking: l10n.computeHotSwapBannerHealthChecking
        }
        VStack(alignment: .leading, spacing: 10) {
            ComputeProgressTrack(fraction: fraction, fillColor: accent, isDark: isDark, height: 3, reduceMotion: reduceMotion).equatable()
            Text(subtitle).font(.system(size: 12)).monospacedDigit().foregroundStyle(HimalayaColor.textSecondary(isDark)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct ComputeAlternateAccountActionModel: Identifiable, Sendable, Equatable {
    let id: String
    let title: String
}

private struct Compute412AlternateAccountButton: View {
    let title: String
    let action: @MainActor @Sendable () -> Void

    nonisolated init(title: String, action: @escaping @MainActor @Sendable () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        HimalayaSecondaryButton(title, systemImage: "arrow.triangle.2.circlepath", action: action)
    }
}
